variable "environment"              { type = string }
variable "aws_region"               { type = string }
variable "eks_cluster_name"         { type = string }
variable "cluster_endpoint"         { type = string }
variable "cluster_ca_data"          { type = string }
variable "cluster_auth_token"       { type = string }
variable "cluster_ready_dependency" { type = any; default = null }
variable "loki_s3_bucket"           { type = string }
variable "tempo_s3_bucket"          { type = string }
variable "grafana_hostname"         { type = string; default = "grafana.retailcorp.in" }
variable "acm_certificate_arn"      { type = string; default = "" }
variable "tags"                     { type = map(string); default = {} }
