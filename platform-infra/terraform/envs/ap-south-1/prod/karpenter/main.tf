terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws  = { source = "hashicorp/aws";  version = "~> 5.40" }
    helm = { source = "hashicorp/helm"; version = "~> 2.13" }
  }

  backend "s3" {
    bucket         = "retailcorp-terraform-state-ap-south-1"
    key            = "ap-south-1/prod/karpenter/terraform.tfstate"
    region         = "ap-south-1"
    dynamodb_table = "retailcorp-terraform-locks"
    encrypt        = true
  }
}

provider "aws" {
  region = "ap-south-1"
  default_tags {
    tags = {
      Environment = "prod"; Region = "ap-south-1"; ManagedBy = "terraform"
      Project = "retailcorp-platform"; CostCenter = "platform-infra"
    }
  }
}

data "terraform_remote_state" "eks" {
  backend = "s3"
  config  = {
    bucket = "retailcorp-terraform-state-ap-south-1"
    key    = "ap-south-1/prod/eks/terraform.tfstate"
    region = "ap-south-1"
  }
}

module "karpenter" {
  source = "../../../../modules/karpenter"

  business_name        = "retailcorp"
  environment          = "prod"
  aws_region           = "ap-south-1"
  eks_cluster_name     = data.terraform_remote_state.eks.outputs.cluster_name
  eks_cluster_endpoint = data.terraform_remote_state.eks.outputs.cluster_endpoint
  node_group_role_name = data.terraform_remote_state.eks.outputs.node_group_role_name

  tags = { CostAllocation = "platform" }
}
