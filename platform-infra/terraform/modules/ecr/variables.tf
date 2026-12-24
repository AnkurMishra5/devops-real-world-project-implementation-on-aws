variable "business_name"      { type = string }
variable "environment"        { type = string }
variable "aws_region"         { type = string }
variable "eks_node_role_arn"  {
  description = "IAM role ARN of EKS node group — gets ECR pull permissions"
  type        = string
}
variable "tags"               { type = map(string); default = {} }
