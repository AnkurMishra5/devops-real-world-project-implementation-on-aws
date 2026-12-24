variable "business_name"    { type = string }
variable "environment"      { type = string }
variable "aws_region"       { type = string }
variable "eks_cluster_name" { type = string }
variable "eks_cluster_endpoint" { type = string }
variable "node_group_role_name" {
  description = "IAM role name of the managed system node group — added to Karpenter access entry so Karpenter-provisioned nodes can join the cluster"
  type        = string
}
variable "tags" { type = map(string); default = {} }
