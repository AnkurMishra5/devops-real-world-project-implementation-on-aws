terraform {
  required_version = ">= 1.6.0"
  required_providers {
    aws        = { source = "hashicorp/aws";        version = "~> 5.40" }
    helm       = { source = "hashicorp/helm";       version = "~> 2.13" }
    kubernetes = { source = "hashicorp/kubernetes"; version = "~> 2.29" }
  }
  backend "s3" {
    bucket         = "retailcorp-terraform-state-ap-south-1"
    key            = "ap-south-1/prod/observability/terraform.tfstate"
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

data "aws_acm_certificate" "grafana" {
  domain   = "grafana.retailcorp.in"
  statuses = ["ISSUED"]
}

module "observability" {
  source = "../../../../modules/observability"

  environment          = "prod"
  aws_region           = "ap-south-1"
  eks_cluster_name     = data.terraform_remote_state.eks.outputs.cluster_name
  cluster_endpoint     = data.terraform_remote_state.eks.outputs.cluster_endpoint
  cluster_ca_data      = data.terraform_remote_state.eks.outputs.cluster_ca_data
  cluster_auth_token   = data.aws_eks_cluster_auth.main.token
  loki_s3_bucket       = "retailcorp-prod-loki-logs-ap-south-1"
  tempo_s3_bucket      = "retailcorp-prod-tempo-traces-ap-south-1"
  grafana_hostname     = "grafana.retailcorp.in"
  acm_certificate_arn  = data.aws_acm_certificate.grafana.arn
  tags                 = { CostAllocation = "platform", Team = "platform-engineering" }
}
