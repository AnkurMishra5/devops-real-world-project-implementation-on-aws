variable "eks_cluster_name"   { type = string }
variable "cluster_endpoint"   { type = string }
variable "cluster_ca_data"    { type = string }
variable "cluster_auth_token" { type = string }
variable "acm_certificate_arn" { type = string }
variable "tags"               { type = map(string); default = {} }
