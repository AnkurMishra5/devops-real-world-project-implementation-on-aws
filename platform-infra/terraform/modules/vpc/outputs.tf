output "vpc_id" {
  description = "VPC ID — referenced by EKS cluster, Security Groups, and all other modules"
  value       = aws_vpc.main.id
}

output "vpc_cidr" {
  description = "VPC CIDR block — used in Security Group ingress rules for intra-VPC traffic"
  value       = aws_vpc.main.cidr_block
}

output "public_subnet_ids" {
  description = "Public subnet IDs (one per AZ) — used by AWS LBC for internet-facing ALBs"
  value       = aws_subnet.public[*].id
}

output "app_subnet_ids" {
  description = "App-tier private subnet IDs (one per AZ) — EKS node groups and Karpenter nodes provision here"
  value       = aws_subnet.app[*].id
}

output "data_subnet_ids" {
  description = "Data-tier private subnet IDs (one per AZ) — RDS, ElastiCache, MSK subnet groups use these"
  value       = aws_subnet.data[*].id
}

output "nat_gateway_ids" {
  description = "NAT Gateway IDs (one per AZ) — used for auditing outbound traffic sources"
  value       = aws_nat_gateway.nat[*].id
}

output "nat_gateway_public_ips" {
  description = "Public EIPs of NAT Gateways — add these to external service IP allowlists"
  value       = aws_eip.nat[*].public_ip
}

output "internet_gateway_id" {
  description = "Internet Gateway ID"
  value       = aws_internet_gateway.igw.id
}

output "app_route_table_ids" {
  description = "Per-AZ app-tier route table IDs — one per AZ, each pointing to its own NAT GW"
  value       = aws_route_table.app[*].id
}

output "data_route_table_id" {
  description = "Data-tier route table ID — has no internet route"
  value       = aws_route_table.data.id
}

output "vpc_flow_log_group_name" {
  description = "CloudWatch log group name for VPC Flow Logs"
  value       = var.enable_vpc_flow_logs ? aws_cloudwatch_log_group.vpc_flow_logs[0].name : ""
}
