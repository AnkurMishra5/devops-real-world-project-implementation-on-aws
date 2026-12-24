# ==============================================================================
# HELM-BASED ADDONS — AWS Load Balancer Controller + ExternalDNS
#
# These are installed via Helm (not EKS managed addons) because they require
# custom configuration that the EKS addon API doesn't expose.
# ==============================================================================

data "aws_eks_cluster_auth" "main" {
  name = aws_eks_cluster.main.name
}

provider "helm" {
  kubernetes {
    host                   = aws_eks_cluster.main.endpoint
    cluster_ca_certificate = base64decode(aws_eks_cluster.main.certificate_authority[0].data)
    token                  = data.aws_eks_cluster_auth.main.token
  }
}

provider "kubernetes" {
  host                   = aws_eks_cluster.main.endpoint
  cluster_ca_certificate = base64decode(aws_eks_cluster.main.certificate_authority[0].data)
  token                  = data.aws_eks_cluster_auth.main.token
}

# ------------------------------------------------------------------------------
# AWS LOAD BALANCER CONTROLLER (AWS LBC)
# Watches Ingress and Service(LoadBalancer) resources and creates ALBs/NLBs.
# Replaces the deprecated in-tree cloud controller for ELB provisioning.
# ------------------------------------------------------------------------------
data "aws_iam_policy_document" "lbc_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lbc" {
  name               = "${var.eks_cluster_name}-lbc-role"
  assume_role_policy = data.aws_iam_policy_document.lbc_assume.json
  tags               = var.tags
}

# The LBC requires a broad IAM policy to manage ELBs, target groups, security groups.
# AWS publishes this policy — we reference it from their GitHub.
resource "aws_iam_policy" "lbc" {
  name = "${var.eks_cluster_name}-lbc-policy"

  policy = file("${path.module}/iam-policies/lbc-policy.json")
  tags   = var.tags
}

resource "aws_iam_role_policy_attachment" "lbc" {
  role       = aws_iam_role.lbc.name
  policy_arn = aws_iam_policy.lbc.arn
}

resource "aws_eks_pod_identity_association" "lbc" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.lbc.arn
}

resource "helm_release" "lbc" {
  name       = "aws-load-balancer-controller"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = "1.8.1" # Pin to tested version — update via runbook during EKS upgrades
  namespace  = "kube-system"

  set {
    name  = "clusterName"
    value = var.eks_cluster_name
  }
  set {
    name  = "serviceAccount.create"
    value = "true"
  }
  set {
    name  = "serviceAccount.name"
    value = "aws-load-balancer-controller"
  }
  set {
    name  = "region"
    value = var.aws_region
  }
  set {
    name  = "vpcId"
    value = var.vpc_id
  }
  # Run only on system nodes — LBC is a platform component
  set {
    name  = "tolerations[0].key"
    value = "CriticalAddonsOnly"
  }
  set {
    name  = "tolerations[0].operator"
    value = "Exists"
  }
  set {
    name  = "tolerations[0].effect"
    value = "NoSchedule"
  }
  set {
    name  = "nodeSelector.role"
    value = "system"
  }

  depends_on = [
    aws_eks_node_group.system,
    aws_eks_addon.pod_identity_agent,
    aws_eks_pod_identity_association.lbc,
  ]
}

# ------------------------------------------------------------------------------
# EXTERNALDNS
# Automatically creates/updates Route53 records when Ingress or Service
# resources are created with the external-dns annotation.
# In production: use a Route53 Hosted Zone per environment for isolation.
# ------------------------------------------------------------------------------
resource "aws_iam_role" "external_dns" {
  name = "${var.eks_cluster_name}-external-dns-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })

  tags = var.tags
}

resource "aws_iam_policy" "external_dns" {
  name = "${var.eks_cluster_name}-external-dns-policy"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["route53:ChangeResourceRecordSets"]
        Resource = ["arn:aws:route53:::hostedzone/*"]
      },
      {
        Effect   = "Allow"
        Action   = ["route53:ListHostedZones", "route53:ListResourceRecordSets", "route53:ListTagsForResource"]
        Resource = ["*"]
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "external_dns" {
  role       = aws_iam_role.external_dns.name
  policy_arn = aws_iam_policy.external_dns.arn
}

resource "aws_eks_pod_identity_association" "external_dns" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "external-dns"
  service_account = "external-dns"
  role_arn        = aws_iam_role.external_dns.arn
}

resource "helm_release" "external_dns" {
  name       = "external-dns"
  repository = "https://kubernetes-sigs.github.io/external-dns/"
  chart      = "external-dns"
  version    = "1.14.4"
  namespace  = "external-dns"
  create_namespace = true

  set { name = "provider";                     value = "aws" }
  set { name = "aws.region";                   value = var.aws_region }
  set { name = "policy";                       value = "sync" } # sync = delete stale records; upsert-only = safer for multi-cluster
  set { name = "serviceAccount.name";          value = "external-dns" }
  set { name = "tolerations[0].key";           value = "CriticalAddonsOnly" }
  set { name = "tolerations[0].operator";      value = "Exists" }
  set { name = "tolerations[0].effect";        value = "NoSchedule" }
  set { name = "nodeSelector.role";            value = "system" }

  depends_on = [
    aws_eks_node_group.system,
    aws_eks_pod_identity_association.external_dns,
  ]
}

# ------------------------------------------------------------------------------
# SECRETS STORE CSI DRIVER + AWS PROVIDER
# Mounts secrets from AWS Secrets Manager as files or env vars in pods.
# Eliminates hardcoded secrets in ConfigMaps or deployment manifests.
# ------------------------------------------------------------------------------
resource "helm_release" "secrets_store_csi" {
  name             = "secrets-store-csi-driver"
  repository       = "https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts"
  chart            = "secrets-store-csi-driver"
  version          = "1.4.3"
  namespace        = "kube-system"

  set { name = "syncSecret.enabled";           value = "true" }
  set { name = "enableSecretRotation";         value = "true" }
  set { name = "tolerations[0].key";           value = "CriticalAddonsOnly" }
  set { name = "tolerations[0].operator";      value = "Exists" }
  set { name = "tolerations[0].effect";        value = "NoSchedule" }

  depends_on = [aws_eks_node_group.system]
}

resource "helm_release" "secrets_store_csi_aws" {
  name             = "secrets-store-csi-driver-provider-aws"
  repository       = "https://aws.github.io/secrets-store-csi-driver-provider-aws"
  chart            = "secrets-store-csi-driver-provider-aws"
  version          = "0.3.9"
  namespace        = "kube-system"

  depends_on = [helm_release.secrets_store_csi]
}

# ------------------------------------------------------------------------------
# METRICS SERVER
# Required for HPA to work. HPA reads CPU/memory metrics from metrics-server
# to decide when to scale pods up or down.
#
# Without this: HPA exists in YAML but never fires. Pods never scale.
# `kubectl top pods` also does not work without metrics-server.
#
# kube-prometheus-stack has its own prometheus-adapter for custom metrics HPA
# but metrics-server is still needed for resource metrics (CPU/memory).
# ------------------------------------------------------------------------------
resource "helm_release" "metrics_server" {
  name             = "metrics-server"
  repository       = "https://kubernetes-sigs.github.io/metrics-server/"
  chart            = "metrics-server"
  version          = "3.12.1"
  namespace        = "kube-system"

  # metrics-server must run on system nodes (it's a platform component)
  set { name = "tolerations[0].key";      value = "CriticalAddonsOnly" }
  set { name = "tolerations[0].operator"; value = "Exists" }
  set { name = "tolerations[0].effect";   value = "NoSchedule" }
  set { name = "nodeSelector.role";       value = "system" }

  # 2 replicas for HA — if one metrics-server pod restarts, HPA keeps working
  set { name = "replicas"; value = "2" }

  # Required in EKS — certificates on the kubelet are self-signed
  # Without this flag, metrics-server rejects the kubelet's TLS cert
  set { name = "args[0]"; value = "--kubelet-insecure-tls" }

  depends_on = [aws_eks_node_group.system]
}

# ------------------------------------------------------------------------------
# CERT-MANAGER
# Automates TLS certificate lifecycle — issuance, renewal, rotation.
#
# WHAT IT MANAGES IN THIS CLUSTER:
#   - *.retailcorp.in wildcard cert → used by Istio IngressGateway (retailcorp-tls-secret)
#   - argocd.retailcorp.in          → used by ArgoCD ALB Ingress
#   - grafana.retailcorp.in         → used by Grafana ALB Ingress
#   - atlantis.retailcorp.in        → used by Atlantis ALB Ingress
#
# HOW IT WORKS:
#   1. You create a Certificate resource in Kubernetes
#   2. cert-manager reads it, talks to Let's Encrypt (or ACM Private CA)
#   3. Let's Encrypt issues the cert via DNS-01 challenge (cert-manager updates Route53)
#   4. cert-manager stores the cert as a Kubernetes Secret
#   5. Istio/ALB reads the Secret — your site has valid HTTPS
#   6. 30 days before expiry, cert-manager auto-renews without human involvement
#
# WITHOUT CERT-MANAGER:
#   You manually create certs, manually set calendar reminders, manually renew.
#   Inevitably someone forgets → 3am incident when *.retailcorp.in expires.
# ------------------------------------------------------------------------------
resource "helm_release" "cert_manager" {
  name             = "cert-manager"
  repository       = "https://charts.jetstack.io"
  chart            = "cert-manager"
  version          = "v1.15.1"
  namespace        = "cert-manager"
  create_namespace = true

  # installCRDs = true installs Certificate, Issuer, ClusterIssuer CRDs automatically
  # In production: install CRDs separately before Helm for safer upgrades
  set { name = "installCRDs"; value = "true" }

  # 2 replicas for HA
  set { name = "replicaCount"; value = "2" }

  # cert-manager needs Route53 access for DNS-01 ACME challenge
  # It creates a TXT record to prove domain ownership to Let's Encrypt
  set { name = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn"
        value = aws_iam_role.cert_manager.arn }

  set { name = "tolerations[0].key";      value = "CriticalAddonsOnly" }
  set { name = "tolerations[0].operator"; value = "Exists" }
  set { name = "tolerations[0].effect";   value = "NoSchedule" }
  set { name = "nodeSelector.role";       value = "system" }

  depends_on = [
    aws_eks_node_group.system,
    aws_eks_addon.pod_identity_agent,
  ]
}

# cert-manager IAM role — needs Route53 access to create DNS-01 challenge TXT records
resource "aws_iam_role" "cert_manager" {
  name = "${var.eks_cluster_name}-cert-manager-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })

  tags = var.tags
}

resource "aws_iam_policy" "cert_manager_route53" {
  name = "${var.eks_cluster_name}-cert-manager-route53-policy"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # List hosted zones to find which zone owns retailcorp.in
        Effect   = "Allow"
        Action   = ["route53:ListHostedZonesByName", "route53:ListHostedZones"]
        Resource = ["*"]
      },
      {
        # Create/delete TXT records for ACME DNS-01 challenge
        Effect   = "Allow"
        Action   = ["route53:ChangeResourceRecordSets", "route53:GetChange"]
        Resource = [
          "arn:aws:route53:::hostedzone/*",
          "arn:aws:route53:::change/*"
        ]
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "cert_manager" {
  role       = aws_iam_role.cert_manager.name
  policy_arn = aws_iam_policy.cert_manager_route53.arn
}

resource "aws_eks_pod_identity_association" "cert_manager" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "cert-manager"
  service_account = "cert-manager"
  role_arn        = aws_iam_role.cert_manager.arn
}

# ------------------------------------------------------------------------------
# AWS GUARDDUTY AGENT (EKS managed addon)
# Runtime security monitoring for EKS.
#
# WHAT IT DOES:
#   Installs a DaemonSet on every node that monitors runtime behavior:
#   - Which system calls pods make (syscall auditing via eBPF)
#   - Which files pods access
#   - What network connections pods make
#
#   GuardDuty sends findings to AWS Security Hub and can alert via SNS/EventBridge.
#
# EXAMPLES OF WHAT IT DETECTS:
#   - Pod runs `crypto miner binary` → "CryptoCurrency:Runtime/BitcoinTool"
#   - Pod reads /etc/shadow (credential file) → "CredentialAccess:Runtime/FileSuspiciousRead"
#   - Pod calls out to a known C2 (command and control) IP → "Backdoor:Runtime/C2Activity"
#   - Pod runs a reverse shell → "Execution:Runtime/ReverseShell"
#
# WHY WE NEED IT:
#   payment-service is PCI-DSS scoped. PCI-DSS Requirement 11.4 requires
#   intrusion detection systems. GuardDuty satisfies this requirement for EKS.
# ------------------------------------------------------------------------------
resource "aws_eks_addon" "guardduty" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "aws-guardduty-agent"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  tags = merge(var.tags, {
    Purpose = "runtime-security-pci-dss"
  })

  depends_on = [aws_eks_node_group.system]
}

# ------------------------------------------------------------------------------
# AWS EFS CSI DRIVER (EKS managed addon)
# Enables PersistentVolumeClaims backed by EFS (NFS-style shared storage).
#
# EBS vs EFS:
#   EBS = block storage, one pod at a time (ReadWriteOnce)
#       → Prometheus, ArgoCD, single-instance databases
#   EFS = shared filesystem, multiple pods simultaneously (ReadWriteMany)
#       → ML training jobs sharing a dataset, legacy apps needing shared files
#
# WE INSTALL THIS for the product-import-service learning example.
# product-import-service processes seller-uploaded files.
# Using EFS allows multiple import worker pods to read the same upload
# without copying files between pods.
# ------------------------------------------------------------------------------
resource "aws_eks_addon" "efs_csi" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "aws-efs-csi-driver"
  service_account_role_arn    = aws_iam_role.efs_csi.arn
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  tags = var.tags

  depends_on = [aws_eks_node_group.system]
}

resource "aws_iam_role" "efs_csi" {
  name = "${var.eks_cluster_name}-efs-csi-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })

  tags = var.tags
}

resource "aws_iam_role_policy_attachment" "efs_csi" {
  role       = aws_iam_role.efs_csi.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonEFSCSIDriverPolicy"
}

resource "aws_eks_pod_identity_association" "efs_csi" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "efs-csi-controller-sa"
  role_arn        = aws_iam_role.efs_csi.arn
}

# EFS filesystem for product-import-service
# Mounted as a shared volume across multiple import worker pods
resource "aws_efs_file_system" "product_imports" {
  encrypted        = true          # Encrypt at rest — required for compliance
  performance_mode = "generalPurpose"
  throughput_mode  = "bursting"    # Scales with storage — good for batch workloads

  tags = merge(var.tags, {
    Name    = "${var.eks_cluster_name}-product-imports-efs"
    Purpose = "product-import-service-shared-storage"
  })
}

# EFS mount targets — one per AZ so pods in any AZ can mount
resource "aws_efs_mount_target" "product_imports" {
  for_each = toset(var.app_subnet_ids)

  file_system_id  = aws_efs_file_system.product_imports.id
  subnet_id       = each.value
  security_groups = [aws_security_group.efs.id]
}

# Security group for EFS — only allow NFS (port 2049) from app subnet pods
resource "aws_security_group" "efs" {
  name        = "${var.eks_cluster_name}-efs-sg"
  description = "Allow NFS access from EKS nodes to EFS"
  vpc_id      = var.vpc_id

  ingress {
    description = "NFS from EKS app nodes"
    from_port   = 2049
    to_port     = 2049
    protocol    = "tcp"
    # In production: scope to the app subnet CIDR blocks instead of 0.0.0.0
    cidr_blocks = ["10.10.10.0/22", "10.10.20.0/22", "10.10.30.0/22"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = merge(var.tags, { Name = "${var.eks_cluster_name}-efs-sg" })
}

# StorageClass for EFS — used in PVC definitions
# product-import-service PVCs reference this StorageClass
resource "kubernetes_storage_class" "efs" {
  metadata {
    name = "efs-sc"
    annotations = {
      "storageclass.kubernetes.io/is-default-class" = "false"
    }
  }

  storage_provisioner    = "efs.csi.aws.com"
  reclaim_policy         = "Retain"   # Keep EFS data when PVC is deleted (safe for uploads)
  volume_binding_mode    = "Immediate"
  allow_volume_expansion = false      # EFS is elastic — no resize needed

  parameters = {
    provisioningMode = "efs-ap"       # EFS Access Points — isolated directory per PVC
    fileSystemId     = aws_efs_file_system.product_imports.id
    directoryPerms   = "700"
  }

  depends_on = [aws_eks_addon.efs_csi]
}

# ------------------------------------------------------------------------------
# MOUNTPOINT FOR AMAZON S3 CSI DRIVER (EKS managed addon)
# Mounts S3 buckets as directories inside pods.
#
# USE CASE — product-import-service:
#   Sellers upload CSV/Excel files to S3.
#   Instead of downloading files via SDK then processing:
#     Pod mounts S3 bucket as /imports/ directory
#     Pod reads files directly: open("/imports/seller123.csv")
#     Simpler code, no SDK download logic, files are streamed
#
# WHEN TO USE S3 CSI vs EFS:
#   S3 CSI  → read-heavy, files already in S3, no cross-pod sharing needed
#   EFS     → read+write, multiple pods need same file simultaneously
#
# For product-import-service: files arrive in S3 → S3 CSI is correct.
# EFS above is a learning example. In production, product-import-service
# would use S3 CSI (simpler, no EFS cost).
# ------------------------------------------------------------------------------
resource "aws_eks_addon" "mountpoint_s3_csi" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "aws-mountpoint-for-amazon-s3-csi-driver"
  service_account_role_arn    = aws_iam_role.s3_csi.arn
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  tags = var.tags

  depends_on = [aws_eks_node_group.system]
}

resource "aws_iam_role" "s3_csi" {
  name = "${var.eks_cluster_name}-s3-csi-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })

  tags = var.tags
}

resource "aws_iam_policy" "s3_csi" {
  name = "${var.eks_cluster_name}-s3-csi-policy"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # List buckets to validate the bucket exists
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = ["arn:aws:s3:::retailcorp-prod-product-imports"]
      },
      {
        # Read objects — product-import-service reads seller upload files
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = ["arn:aws:s3:::retailcorp-prod-product-imports/*"]
      }
    ]
  })
}

resource "aws_iam_role_policy_attachment" "s3_csi" {
  role       = aws_iam_role.s3_csi.name
  policy_arn = aws_iam_policy.s3_csi.arn
}

resource "aws_eks_pod_identity_association" "s3_csi" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "s3-csi-driver-sa"
  role_arn        = aws_iam_role.s3_csi.arn
}
