variable "environment"              { type = string }
variable "cluster_endpoint"         { type = string }
variable "cluster_ca_data"          { type = string }
variable "cluster_auth_token"       { type = string }
variable "cluster_ready_dependency" { type = any; default = null }
variable "argocd_hostname"          { type = string; default = "argocd.retailcorp.in" }
variable "acm_certificate_arn"      { type = string }
variable "slack_webhook_url"        { type = string; default = "" }
variable "oidc_client_id"           { type = string }
variable "oidc_issuer_url"          { type = string }
