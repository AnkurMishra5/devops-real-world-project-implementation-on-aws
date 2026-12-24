# ==============================================================================
# ATLANTIS MODULE
# Installs Atlantis server inside EKS on the system node group.
# Atlantis needs:
#   - GitHub webhook secret (to verify GitHub is calling, not someone else)
#   - GitHub token (to post plan output as PR comments)
#   - AWS credentials (to run terraform plan/apply against AWS)
#   - Access to the Terraform S3 state bucket
# ==============================================================================

provider "helm" {
  kubernetes {
    host                   = var.cluster_endpoint
    cluster_ca_certificate = base64decode(var.cluster_ca_data)
    token                  = var.cluster_auth_token
  }
}

provider "kubernetes" {
  host                   = var.cluster_endpoint
  cluster_ca_certificate = base64decode(var.cluster_ca_data)
  token                  = var.cluster_auth_token
}

data "aws_caller_identity" "current" {}

# ── IAM ROLE FOR ATLANTIS ──────────────────────────────────────────────────────
# Atlantis needs broad AWS permissions to run terraform plan/apply.
# Scope: only the resources managed by platform-infra.
# In production, further restrict to specific resource ARNs.
resource "aws_iam_role" "atlantis" {
  name = "${var.eks_cluster_name}-atlantis-role"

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

# Atlantis needs: EC2, EKS, IAM, S3, SQS, CloudWatch, VPC management
# In a real setup this would be scoped further. For the platform, broad access
# is necessary because Terraform manages all these resource types.
resource "aws_iam_role_policy_attachment" "atlantis_admin" {
  role       = aws_iam_role.atlantis.name
  # In production: replace with a custom policy scoped to only the resources
  # that platform-infra manages. AdministratorAccess is too broad for production.
  # We use it here to avoid a 200-line IAM policy that distracts from the architecture.
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

resource "aws_eks_pod_identity_association" "atlantis" {
  cluster_name    = var.eks_cluster_name
  namespace       = "atlantis"
  service_account = "atlantis"
  role_arn        = aws_iam_role.atlantis.arn
}

# ── ATLANTIS SECRETS (from AWS Secrets Manager) ───────────────────────────────
# GitHub webhook secret and token are stored in Secrets Manager.
# Never hardcode these in Terraform or Helm values.
data "aws_secretsmanager_secret_version" "atlantis" {
  secret_id = "retailcorp/prod/atlantis"
}

locals {
  atlantis_secrets = jsondecode(data.aws_secretsmanager_secret_version.atlantis.secret_string)
}

resource "kubernetes_secret" "atlantis" {
  metadata {
    name      = "atlantis-secrets"
    namespace = "atlantis"
  }
  data = {
    github_token          = local.atlantis_secrets.github_token
    github_webhook_secret = local.atlantis_secrets.github_webhook_secret
  }
}

# ── ATLANTIS HELM INSTALL ─────────────────────────────────────────────────────
resource "helm_release" "atlantis" {
  name             = "atlantis"
  repository       = "https://runatlantis.github.io/helm-charts"
  chart            = "atlantis"
  version          = "5.5.0"
  namespace        = "atlantis"
  create_namespace = true

  set { name = "atlantisUrl";                     value = "https://atlantis.retailcorp.in" }
  set { name = "orgAllowlist";                    value = "github.com/retailcorp/*" }
  set { name = "github.user";                     value = "retailcorp-ci-bot" }
  set { name = "github.token";                    value = "" }   # From secret below
  set { name = "github.secret";                   value = "" }   # From secret below

  # Reference the Kubernetes secret instead of plain values
  set { name = "environmentSecrets[0].name";      value = "ATLANTIS_GH_TOKEN" }
  set { name = "environmentSecrets[0].secretName"; value = "atlantis-secrets" }
  set { name = "environmentSecrets[0].secretKey";  value = "github_token" }
  set { name = "environmentSecrets[1].name";       value = "ATLANTIS_GH_WEBHOOK_SECRET" }
  set { name = "environmentSecrets[1].secretName"; value = "atlantis-secrets" }
  set { name = "environmentSecrets[1].secretKey";  value = "github_webhook_secret" }

  # Repo config — points to our atlantis.yaml in platform-infra
  set { name = "repoConfig"; value = <<-EOT
    repos:
    - id: github.com/retailcorp/platform-infra
      allowed_overrides: [workflow, apply_requirements]
      allow_custom_workflows: true
  EOT
  }

  # Run only on system nodes
  set { name = "tolerations[0].key";      value = "CriticalAddonsOnly" }
  set { name = "tolerations[0].operator"; value = "Exists" }
  set { name = "tolerations[0].effect";   value = "NoSchedule" }
  set { name = "nodeSelector.role";       value = "system" }

  # Persistent storage for Atlantis lock database
  set { name = "data.storageClassName"; value = "gp3" }
  set { name = "data.storage";          value = "5Gi" }

  # Ingress — expose Atlantis via ALB for GitHub webhooks
  set { name = "ingress.enabled";                                              value = "true" }
  set { name = "ingress.ingressClassName";                                     value = "alb" }
  set { name = "ingress.annotations.alb\\.ingress\\.kubernetes\\.io/scheme";  value = "internet-facing" }
  set { name = "ingress.annotations.alb\\.ingress\\.kubernetes\\.io/target-type"; value = "ip" }
  set { name = "ingress.annotations.alb\\.ingress\\.kubernetes\\.io/certificate-arn"; value = var.acm_certificate_arn }
  set { name = "ingress.host"; value = "atlantis.retailcorp.in" }

  depends_on = [
    kubernetes_secret.atlantis,
    aws_eks_pod_identity_association.atlantis,
  ]
}
