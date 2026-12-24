variable "environment" {
  description = "Deployment environment (prod, staging, dev)"
  type        = string
}

variable "business_name" {
  description = "Business/company name prefix for all resources"
  type        = string
}

variable "aws_region" {
  description = "AWS region to deploy the VPC into"
  type        = string
}

variable "vpc_cidr" {
  description = "Primary CIDR block for the VPC"
  type        = string
}

variable "azs" {
  description = "List of availability zones to deploy subnets into. Must have exactly 3."
  type        = list(string)
}

variable "public_subnet_cidrs" {
  description = <<-EOT
    CIDR blocks for public subnets — one per AZ.
    These subnets host the Application Load Balancers (AWS LBC) and NAT Gateway EIPs.
    Pods and nodes are NEVER placed here.
  EOT
  type        = list(string)
}

variable "app_subnet_cidrs" {
  description = <<-EOT
    CIDR blocks for application-tier private subnets — one per AZ.
    EKS worker nodes (Karpenter-managed) and all application pods live here.
    Outbound internet goes through per-AZ NAT Gateways in public subnets.
  EOT
  type        = list(string)
}

variable "data_subnet_cidrs" {
  description = <<-EOT
    CIDR blocks for data-tier private subnets — one per AZ.
    RDS, ElastiCache (Redis), and MSK (Kafka) clusters live here.
    No NAT Gateway route — data tier has NO outbound internet by design.
    Only accepts inbound traffic from the app-tier subnets via Security Groups.
  EOT
  type        = list(string)
}

variable "eks_cluster_name" {
  description = "EKS cluster name. Used to tag subnets for Karpenter and AWS LBC auto-discovery."
  type        = string
}

variable "enable_vpc_flow_logs" {
  description = "Whether to enable VPC Flow Logs to CloudWatch. Always true in production."
  type        = bool
  default     = true
}

variable "flow_logs_retention_days" {
  description = "Number of days to retain VPC Flow Logs in CloudWatch. 90 days meets most compliance needs."
  type        = number
  default     = 90
}

variable "tags" {
  description = "Common tags applied to all resources. Include cost-center, team, and project at minimum."
  type        = map(string)
  default     = {}
}
