variable "business_name"    { type = string }
variable "environment"      { type = string }
variable "aws_region"       { type = string }
variable "eks_cluster_name" { type = string }
variable "cluster_version"  { type = string; default = "1.30" }

variable "vpc_id"              { type = string }
variable "app_subnet_ids"      { type = list(string) }
variable "public_subnet_ids"   { type = list(string) }

variable "cluster_endpoint_public_access"       { type = bool;         default = true }
variable "cluster_endpoint_public_access_cidrs" { type = list(string); default = ["0.0.0.0/0"] }
variable "cluster_endpoint_private_access"      { type = bool;         default = true }

variable "cluster_service_ipv4_cidr" {
  description = "CIDR for Kubernetes service ClusterIPs. Must not overlap with VPC CIDR."
  type        = string
  default     = "172.20.0.0/16"
}

variable "node_group_instance_types" {
  description = <<-EOT
    Instance types for the managed system node group.
    This node group hosts ONLY platform-critical daemonsets and controllers
    (Karpenter, CoreDNS, AWS LBC, ArgoCD, Istio control plane).
    Application workloads go on Karpenter-managed nodes.
  EOT
  type        = list(string)
  default     = ["m6i.xlarge"]
}

variable "system_node_group_min_size"     { type = number; default = 2 }
variable "system_node_group_max_size"     { type = number; default = 4 }
variable "system_node_group_desired_size" { type = number; default = 2 }

variable "tags" { type = map(string); default = {} }
