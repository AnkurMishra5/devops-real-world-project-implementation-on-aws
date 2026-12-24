# ==============================================================================
# ECR environment entrypoint — ap-south-1 / prod
#
# APPLY THIS FIRST before the EKS environment.
# GitHub Actions needs ECR repos to exist before the first CI run.
# EKS nodes need the GitHub Actions role ARN to be known before node IAM policy.
#
# Apply order overall:
#   ecr → vpc → eks → karpenter → istio → argocd → observability → atlantis
# ==============================================================================
terraform {
  required_version = ">= 1.6.0"
  required_providers {
    aws = { source = "hashicorp/aws"; version = "~> 5.40" }
  }
  backend "s3" {
    bucket         = "retailcorp-terraform-state-ap-south-1"
    key            = "ap-south-1/prod/ecr/terraform.tfstate"
    region         = "ap-south-1"
    dynamodb_table = "retailcorp-terraform-locks"
    encrypt        = true
  }
}

provider "aws" {
  region = "ap-south-1"
  default_tags {
    tags = {
      Environment  = "prod"
      Region       = "ap-south-1"
      ManagedBy    = "terraform"
      BusinessUnit = "platform-engineering"
      Project      = "retailcorp-platform"
    }
  }
}

# EKS node role ARN — read from EKS state
# ECR can be applied independently of EKS (ecr is applied first)
# so we use a variable here rather than remote_state
variable "eks_node_role_arn" {
  description = "EKS node IAM role ARN — set after EKS is applied. Leave empty on first apply."
  type        = string
  default     = ""
}

module "ecr" {
  source = "../../../../modules/ecr"

  business_name     = "retailcorp"
  environment       = "prod"
  aws_region        = "ap-south-1"
  eks_node_role_arn = var.eks_node_role_arn
  tags = {
    CostAllocation = "platform"
    Team           = "platform-engineering"
  }
}

# ── OUTPUTS ───────────────────────────────────────────────────────────────────
output "repository_urls"          { value = module.ecr.repository_urls }
output "github_actions_role_arn"  { value = module.ecr.github_actions_role_arn }
output "registry_url"             { value = module.ecr.registry_url }
