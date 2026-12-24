# Expose all VPC outputs so other env-level modules can read them
# via: data "terraform_remote_state" "vpc"

output "vpc_id"                  { value = module.vpc.vpc_id }
output "vpc_cidr"                { value = module.vpc.vpc_cidr }
output "public_subnet_ids"       { value = module.vpc.public_subnet_ids }
output "app_subnet_ids"          { value = module.vpc.app_subnet_ids }
output "data_subnet_ids"         { value = module.vpc.data_subnet_ids }
output "nat_gateway_ids"         { value = module.vpc.nat_gateway_ids }
output "nat_gateway_public_ips"  { value = module.vpc.nat_gateway_public_ips }
output "internet_gateway_id"     { value = module.vpc.internet_gateway_id }
output "app_route_table_ids"     { value = module.vpc.app_route_table_ids }
output "data_route_table_id"     { value = module.vpc.data_route_table_id }
output "vpc_flow_log_group_name" { value = module.vpc.vpc_flow_log_group_name }
