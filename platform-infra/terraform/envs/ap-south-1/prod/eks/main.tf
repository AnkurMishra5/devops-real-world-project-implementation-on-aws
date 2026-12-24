terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws        = { source = "hashicorp/aws";        version = "~> 5.40" }
    helm       = { source = "hashicorp/helm";       version = "~> 2.13" }
    kubernetes = { source = "hashicorp/kubernetes"; version = "~> 2.29" }
  }

  backend "s3" {
    bucket         = "retailcorp-terraform-state-ap-south-1"
    key            = "ap-south-1/prod/eks/terraform.tfstate"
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
      CostCenter   = "platform-infra"
      Project      = "retailcorp-platform"
    }
  }
}

# Read VPC outputs from the vpc state
data "terraform_remote_state" "vpc" {
  backend = "s3"
  config = {
    bucket  = "retailcorp-terraform-state-ap-south-1"
    key     = "ap-south-1/prod/vpc/terraform.tfstate"
    region  = "ap-south-1"
  }
}

module "eks" {
  source = "../../../../modules/eks"

  business_name    = "retailcorp"
  environment      = "prod"
  aws_region       = "ap-south-1"
  eks_cluster_name = "retailcorp-prod-eks"
  cluster_version  = "1.30"

  vpc_id            = data.terraform_remote_state.vpc.outputs.vpc_id
  app_subnet_ids    = data.terraform_remote_state.vpc.outputs.app_subnet_ids
  public_subnet_ids = data.terraform_remote_state.vpc.outputs.public_subnet_ids

  # In production, restrict public_access_cidrs to your corporate egress IPs.
  # "0.0.0.0/0" is acceptable when kubectl access is via VPN → private endpoint.
  cluster_endpoint_public_access       = true
  cluster_endpoint_private_access      = true
  cluster_endpoint_public_access_cidrs = ["0.0.0.0/0"]

  cluster_service_ipv4_cidr     = "172.20.0.0/16"
  node_group_instance_types     = ["m6i.xlarge"]
  system_node_group_min_size     = 2
  system_node_group_max_size     = 4
  system_node_group_desired_size = 2

  tags = {
    CostAllocation = "platform"
  }
}
