# ==============================================================================
# ENVIRONMENT ENTRYPOINT: ap-south-1 / prod / VPC
#
# This is the root module for the production VPC in ap-south-1 (Mumbai).
# It calls the shared vpc module and passes production-specific values.
#
# To deploy:
#   terraform init
#   terraform plan -out=tfplan
#   terraform apply tfplan
#
# Remote state is stored in S3 with DynamoDB locking.
# Other modules (EKS, RDS, etc.) read VPC outputs via terraform_remote_state.
# ==============================================================================

terraform {
  required_version = ">= 1.6.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.40"
    }
  }

  backend "s3" {
    bucket         = "retailcorp-terraform-state-ap-south-1"
    key            = "ap-south-1/prod/vpc/terraform.tfstate"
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
      Repo         = "github.com/retailcorp/platform-infra"
    }
  }
}

module "vpc" {
  source = "../../../../modules/vpc"

  business_name = "retailcorp"
  environment   = "prod"
  aws_region    = "ap-south-1"
  eks_cluster_name = "retailcorp-prod-eks"

  # ap-south-1 has 3 AZs: a, b, c
  azs = ["ap-south-1a", "ap-south-1b", "ap-south-1c"]

  # Production VPC — /16 gives 65,536 IPs. More than enough for all tiers.
  vpc_cidr = "10.10.0.0/16"

  # PUBLIC TIER — /24 each = 256 IPs per AZ. ALBs need ~8 IPs max.
  public_subnet_cidrs = [
    "10.10.0.0/24",  # ap-south-1a
    "10.10.1.0/24",  # ap-south-1b
    "10.10.2.0/24",  # ap-south-1c
  ]

  # APP TIER — /22 each = 1,024 IPs per AZ.
  # Karpenter can provision hundreds of nodes per AZ. /22 handles that comfortably.
  # At 30 pods/node with node CIDR /25 (128 IPs), you need breathing room.
  app_subnet_cidrs = [
    "10.10.10.0/22",  # ap-south-1a  → 10.10.10.0 – 10.10.13.255
    "10.10.20.0/22",  # ap-south-1b  → 10.10.20.0 – 10.10.23.255
    "10.10.30.0/22",  # ap-south-1c  → 10.10.30.0 – 10.10.33.255
  ]

  # DATA TIER — /24 each = 256 IPs per AZ.
  # RDS, ElastiCache, MSK need far fewer IPs than app nodes.
  data_subnet_cidrs = [
    "10.10.100.0/24", # ap-south-1a
    "10.10.101.0/24", # ap-south-1b
    "10.10.102.0/24", # ap-south-1c
  ]

  enable_vpc_flow_logs     = true
  flow_logs_retention_days = 90 # 90 days satisfies PCI-DSS and SOC2 requirements

  tags = {
    CostAllocation = "platform"
  }
}
