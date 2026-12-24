# ==============================================================================
# EKS MODULE — RetailCorp Production Platform
#
# DESIGN DECISIONS:
#
# 1. SYSTEM NODE GROUP (managed, always on):
#    Runs platform-critical controllers: Karpenter, CoreDNS, AWS LBC,
#    Istio control plane, ArgoCD, Cluster Autoscaler (disabled — using Karpenter).
#    Sized at 2× m6i.xlarge (4 vCPU, 16 GB) for HA across 2 AZs.
#    Karpenter CANNOT manage its own node — it must run on a pre-existing node.
#
# 2. KARPENTER handles ALL application workload nodes dynamically.
#    See the karpenter module for NodePool definitions.
#
# 3. AUTHENTICATION MODE = API_AND_CONFIG_MAP:
#    Supports both old aws-auth ConfigMap and new Access Entries API.
#    Future-proof without breaking existing tooling.
#
# 4. CONTROL PLANE LOGGING: All 5 log types enabled → CloudWatch.
#    Audit logs are essential for SOC2/PCI-DSS compliance.
#
# 5. ADDONS installed here via aws_eks_addon (not Helm) where AWS manages them:
#    - vpc-cni (pod networking)
#    - coredns (service discovery)
#    - kube-proxy
#    - aws-ebs-csi-driver (persistent volumes)
#    - eks-pod-identity-agent (replaces IRSA for pods)
#    Helm-based addons (LBC, ExternalDNS, Karpenter, Istio, ArgoCD) are in
#    their respective modules.
# ==============================================================================

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
}

# ------------------------------------------------------------------------------
# EKS CLUSTER IAM ROLE
# The control plane assumes this role to manage AWS resources on your behalf
# (create ENIs in subnets, write CloudWatch logs, etc.)
# ------------------------------------------------------------------------------
resource "aws_iam_role" "cluster" {
  name = "${var.eks_cluster_name}-cluster-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = var.tags
}

resource "aws_iam_role_policy_attachment" "cluster_policy" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_iam_role_policy_attachment" "cluster_vpc_resource_controller" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKSVPCResourceController"
}

# ------------------------------------------------------------------------------
# EKS CLUSTER
# ------------------------------------------------------------------------------
resource "aws_eks_cluster" "main" {
  name     = var.eks_cluster_name
  version  = var.cluster_version
  role_arn = aws_iam_role.cluster.arn

  vpc_config {
    subnet_ids              = var.app_subnet_ids
    endpoint_private_access = var.cluster_endpoint_private_access
    endpoint_public_access  = var.cluster_endpoint_public_access
    public_access_cidrs     = var.cluster_endpoint_public_access_cidrs

    # EKS creates a cross-account ENI in each app subnet for control-plane communication.
    # The cluster security group controls traffic between control plane and nodes.
  }

  kubernetes_network_config {
    service_ipv4_cidr = var.cluster_service_ipv4_cidr
    ip_family         = "ipv4"
  }

  # All 5 log types → CloudWatch for audit and operations visibility
  enabled_cluster_log_types = ["api", "audit", "authenticator", "controllerManager", "scheduler"]

  access_config {
    # API_AND_CONFIG_MAP: supports both aws-auth ConfigMap and Access Entries API.
    # Keeps backward compat with tooling while enabling fine-grained Access Entries.
    authentication_mode                         = "API_AND_CONFIG_MAP"
    bootstrap_cluster_creator_admin_permissions = true
  }

  tags = merge(var.tags, {
    Name = var.eks_cluster_name
  })

  depends_on = [
    aws_iam_role_policy_attachment.cluster_policy,
    aws_iam_role_policy_attachment.cluster_vpc_resource_controller,
  ]
}

# ------------------------------------------------------------------------------
# SYSTEM NODE GROUP IAM ROLE
# Worker nodes assume this role to call AWS APIs (pull ECR images, write logs, etc.)
# ------------------------------------------------------------------------------
resource "aws_iam_role" "node_group" {
  name = "${var.eks_cluster_name}-nodegroup-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = var.tags
}

resource "aws_iam_role_policy_attachment" "worker_node_policy" {
  role       = aws_iam_role.node_group.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "cni_policy" {
  role       = aws_iam_role.node_group.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_iam_role_policy_attachment" "ecr_read_only" {
  role       = aws_iam_role.node_group.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

resource "aws_iam_role_policy_attachment" "ssm_core" {
  # SSM Session Manager access — allows bastion-less SSH for debugging
  role       = aws_iam_role.node_group.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# ------------------------------------------------------------------------------
# SYSTEM NODE GROUP
# Hosts ONLY platform controllers. Tainted so app workloads don't land here.
# 2 nodes minimum across 2 AZs ensures HA for control-plane components.
#
# TAINT: CriticalAddonsOnly=true:NoSchedule
# This taint means only pods with a matching toleration can run here.
# Karpenter, CoreDNS, AWS LBC, Istio, ArgoCD all add this toleration.
# Regular app pods do NOT — they go to Karpenter nodes automatically.
# ------------------------------------------------------------------------------
resource "aws_eks_node_group" "system" {
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${var.eks_cluster_name}-system-ng"
  node_role_arn   = aws_iam_role.node_group.arn
  subnet_ids      = var.app_subnet_ids
  instance_types  = var.node_group_instance_types

  # ami_type defaults to AL2023_x86_64 — EKS-optimized Amazon Linux 2023
  ami_type        = "AL2023_x86_64"
  capacity_type   = "ON_DEMAND" # System nodes are always on-demand — never spot

  scaling_config {
    min_size     = var.system_node_group_min_size
    max_size     = var.system_node_group_max_size
    desired_size = var.system_node_group_desired_size
  }

  update_config {
    max_unavailable = 1 # Rolling update — always keep at least 1 node running
  }

  taint {
    key    = "CriticalAddonsOnly"
    value  = "true"
    effect = "NO_SCHEDULE"
  }

  labels = {
    role = "system"
    "node.kubernetes.io/purpose" = "platform"
  }

  tags = merge(var.tags, {
    Name = "${var.eks_cluster_name}-system-ng"
    # Tag required so Karpenter can identify nodes it did NOT create
    # and avoid trying to manage/disrupt the system node group
    "karpenter.sh/nodepool" = "system"
  })

  depends_on = [
    aws_iam_role_policy_attachment.worker_node_policy,
    aws_iam_role_policy_attachment.cni_policy,
    aws_iam_role_policy_attachment.ecr_read_only,
    aws_iam_role_policy_attachment.ssm_core,
  ]
}

# ------------------------------------------------------------------------------
# EKS ADD-ONS (AWS-managed)
# Using LATEST on each — in production, pin these to specific versions
# and update them as part of your EKS upgrade runbook.
# ------------------------------------------------------------------------------

# Pod Identity Agent — newer replacement for IRSA node-level credential injection
resource "aws_eks_addon" "pod_identity_agent" {
  cluster_name  = aws_eks_cluster.main.name
  addon_name    = "eks-pod-identity-agent"
  # resolve_conflicts_on_create = "OVERWRITE" ensures apply is idempotent
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  tags = var.tags
}

# VPC CNI — AWS-native pod networking. Each pod gets a VPC IP directly.
resource "aws_eks_addon" "vpc_cni" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "vpc-cni"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  tags = var.tags

  depends_on = [aws_eks_node_group.system]
}

# CoreDNS — Kubernetes service discovery
resource "aws_eks_addon" "coredns" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "coredns"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  tags = var.tags

  depends_on = [aws_eks_node_group.system]
}

# kube-proxy — iptables rules for Service ClusterIP routing
resource "aws_eks_addon" "kube_proxy" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "kube-proxy"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  tags = var.tags
}

# EBS CSI Driver — enables PersistentVolumeClaims backed by EBS gp3 volumes
resource "aws_eks_addon" "ebs_csi" {
  cluster_name                = aws_eks_cluster.main.name
  addon_name                  = "aws-ebs-csi-driver"
  service_account_role_arn    = aws_iam_role.ebs_csi.arn
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  tags = var.tags

  depends_on = [aws_eks_node_group.system]
}

# ------------------------------------------------------------------------------
# EBS CSI IAM ROLE (Pod Identity association)
# ------------------------------------------------------------------------------
resource "aws_iam_role" "ebs_csi" {
  name = "${var.eks_cluster_name}-ebs-csi-role"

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

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_pod_identity_association" "ebs_csi" {
  cluster_name    = aws_eks_cluster.main.name
  namespace       = "kube-system"
  service_account = "ebs-csi-controller-sa"
  role_arn        = aws_iam_role.ebs_csi.arn
}
