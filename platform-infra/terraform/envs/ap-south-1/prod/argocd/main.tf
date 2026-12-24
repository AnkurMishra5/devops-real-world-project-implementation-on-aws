terraform {
  required_version = ">= 1.6.0"
  required_providers {
    aws        = { source = "hashicorp/aws";        version = "~> 5.40" }
    helm       = { source = "hashicorp/helm";       version = "~> 2.13" }
    kubernetes = { source = "hashicorp/kubernetes"; version = "~> 2.29" }
  }
  backend "s3" {
    bucket         = "retailcorp-terraform-state-ap-south-1"
    key            = "ap-south-1/prod/argocd/terraform.tfstate"
    region         = "ap-south-1"
    dynamodb_table = "retailcorp-terraform-locks"
    encrypt        = true
  }
}

provider "aws" { region = "ap-south-1" }

data "terraform_remote_state" "eks" {
  backend = "s3"
  config  = {
    bucket = "retailcorp-terraform-state-ap-south-1"
    key    = "ap-south-1/prod/eks/terraform.tfstate"
    region = "ap-south-1"
  }
}

data "aws_eks_cluster_auth" "main" {
  name = data.terraform_remote_state.eks.outputs.cluster_name
}

# ACM cert for argocd.retailcorp.in — created separately in Route53/ACM
data "aws_acm_certificate" "argocd" {
  domain   = "argocd.retailcorp.in"
  statuses = ["ISSUED"]
}

module "argocd" {
  source = "../../../../modules/argocd"

  environment          = "prod"
  cluster_endpoint     = data.terraform_remote_state.eks.outputs.cluster_endpoint
  cluster_ca_data      = data.terraform_remote_state.eks.outputs.cluster_ca_data
  cluster_auth_token   = data.aws_eks_cluster_auth.main.token
  argocd_hostname      = "argocd.retailcorp.in"
  acm_certificate_arn  = data.aws_acm_certificate.argocd.arn
  oidc_client_id       = "argocd"
  oidc_issuer_url      = "https://accounts.google.com"  # Replace with your IdP
}
