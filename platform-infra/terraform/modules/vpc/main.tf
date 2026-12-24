# ==============================================================================
# VPC MODULE — RetailCorp Production Platform
# Region: ap-south-1 (Mumbai)
#
# ARCHITECTURE:
#   3 Availability Zones × 3 Subnet Tiers = 9 subnets
#
#   Tier 1 — PUBLIC:   ALBs, NAT Gateway EIPs. No pods, no nodes.
#   Tier 2 — APP:      EKS worker nodes (Karpenter), all application pods.
#   Tier 3 — DATA:     RDS Aurora, ElastiCache Redis, MSK Kafka.
#                      Zero outbound internet — isolated by design.
#
# WHY PER-AZ NAT GATEWAYS:
#   A single NAT Gateway is a single point of failure. If us-east/ap-south
#   loses one AZ, all app-tier pods in every AZ lose internet access.
#   Per-AZ NAT Gateways ensure each AZ is fully self-contained.
#   Cost: ~$32/month per extra NAT GW. Worth it for production SLA.
#
# WHY A SEPARATE DATA TIER:
#   Isolating RDS/Redis/Kafka into their own subnets with no NAT route
#   means even if an app pod is compromised, it cannot exfiltrate data
#   to the internet from the data layer. Defense in depth.
# ==============================================================================

# ------------------------------------------------------------------------------
# VPC
# ------------------------------------------------------------------------------
resource "aws_vpc" "main" {
  cidr_block           = var.vpc_cidr
  enable_dns_hostnames = true # Required for EKS nodes to register with control plane
  enable_dns_support   = true # Required for Route53 Private Hosted Zones

  tags = merge(var.tags, {
    Name        = "${var.business_name}-${var.environment}-vpc"
    Environment = var.environment
  })
}

# ------------------------------------------------------------------------------
# INTERNET GATEWAY — one per VPC, shared across public subnets
# ------------------------------------------------------------------------------
resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id

  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-igw"
  })
}

# ------------------------------------------------------------------------------
# PUBLIC SUBNETS
# One per AZ. Hosts ALBs and the NAT Gateway for each AZ.
# map_public_ip_on_launch = false — ALB nodes don't need public IPs directly.
# ------------------------------------------------------------------------------
resource "aws_subnet" "public" {
  count = length(var.azs)

  vpc_id                  = aws_vpc.main.id
  cidr_block              = var.public_subnet_cidrs[count.index]
  availability_zone       = var.azs[count.index]
  map_public_ip_on_launch = false # ALB controller handles IPs; no need for auto-assign

  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-public-${var.azs[count.index]}"
    Tier = "public"

    # AWS LBC auto-discovery tag for INTERNET-FACING load balancers
    "kubernetes.io/role/elb" = "1"

    # EKS cluster ownership tag — required for LBC subnet auto-discovery
    "kubernetes.io/cluster/${var.eks_cluster_name}" = "shared"
  })
}

# ------------------------------------------------------------------------------
# APP-TIER PRIVATE SUBNETS
# EKS worker nodes (Karpenter-managed) and all application pods live here.
# ------------------------------------------------------------------------------
resource "aws_subnet" "app" {
  count = length(var.azs)

  vpc_id            = aws_vpc.main.id
  cidr_block        = var.app_subnet_cidrs[count.index]
  availability_zone = var.azs[count.index]

  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-app-${var.azs[count.index]}"
    Tier = "app"

    # AWS LBC auto-discovery tag for INTERNAL load balancers
    "kubernetes.io/role/internal-elb" = "1"

    # EKS cluster ownership tag — Karpenter uses this + internal-elb to pick
    # only app-tier subnets for node provisioning (never public subnets)
    "kubernetes.io/cluster/${var.eks_cluster_name}" = "owned"

    # Karpenter discovery tag — EC2NodeClass subnetSelectorTerms references this
    "karpenter.sh/discovery" = var.eks_cluster_name
  })
}

# ------------------------------------------------------------------------------
# DATA-TIER PRIVATE SUBNETS
# RDS Aurora, ElastiCache Redis, MSK Kafka.
# NO route to NAT Gateway — zero outbound internet by design.
# ------------------------------------------------------------------------------
resource "aws_subnet" "data" {
  count = length(var.azs)

  vpc_id            = aws_vpc.main.id
  cidr_block        = var.data_subnet_cidrs[count.index]
  availability_zone = var.azs[count.index]

  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-data-${var.azs[count.index]}"
    Tier = "data"
    # Note: No kubernetes.io tags here — EKS nodes never go in the data tier
  })
}

# ------------------------------------------------------------------------------
# ELASTIC IPs for NAT Gateways — one per AZ
# Using domain = "vpc" (required since 2022; older "standard" is deprecated)
# ------------------------------------------------------------------------------
resource "aws_eip" "nat" {
  count  = length(var.azs)
  domain = "vpc"

  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-nat-eip-${var.azs[count.index]}"
  })

  depends_on = [aws_internet_gateway.igw]
}

# ------------------------------------------------------------------------------
# NAT GATEWAYS — one per AZ in the public subnet
#
# WHY ONE PER AZ (not one total):
#   Cross-AZ NAT Gateway traffic incurs data transfer charges (~$0.01/GB).
#   More importantly, a single NAT is a single point of failure.
#   If the AZ hosting your single NAT Gateway goes down, ALL app-tier pods
#   across ALL AZs lose outbound internet access simultaneously.
#   Per-AZ NAT Gateways contain the blast radius to one AZ.
# ------------------------------------------------------------------------------
resource "aws_nat_gateway" "nat" {
  count = length(var.azs)

  allocation_id = aws_eip.nat[count.index].id
  subnet_id     = aws_subnet.public[count.index].id

  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-nat-${var.azs[count.index]}"
  })

  depends_on = [aws_internet_gateway.igw]
}

# ------------------------------------------------------------------------------
# PUBLIC ROUTE TABLE — shared across all public subnets
# All outbound traffic → Internet Gateway
# ------------------------------------------------------------------------------
resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }

  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-public-rt"
  })
}

resource "aws_route_table_association" "public" {
  count = length(var.azs)

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# ------------------------------------------------------------------------------
# APP-TIER ROUTE TABLES — one per AZ
#
# WHY PER-AZ (not one shared):
#   Each AZ has its own NAT Gateway. If you use one route table pointing to
#   NAT-GW in AZ-a, pods in AZ-b and AZ-c route through AZ-a's NAT GW,
#   incurring cross-AZ transfer costs AND introducing a dependency across AZs.
#   Per-AZ route tables + per-AZ NAT Gateways = true AZ isolation.
# ------------------------------------------------------------------------------
resource "aws_route_table" "app" {
  count  = length(var.azs)
  vpc_id = aws_vpc.main.id

  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat[count.index].id
  }

  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-app-rt-${var.azs[count.index]}"
  })
}

resource "aws_route_table_association" "app" {
  count = length(var.azs)

  subnet_id      = aws_subnet.app[count.index].id
  route_table_id = aws_route_table.app[count.index].id
}

# ------------------------------------------------------------------------------
# DATA-TIER ROUTE TABLE — shared, NO internet route
#
# The data tier has NO default route (0.0.0.0/0).
# RDS/Redis/Kafka only need to accept connections from app-tier pods —
# they never need to initiate outbound internet connections.
# This provides a hard network-level guarantee that data cannot be exfiltrated
# via the network layer, even if a database credential is compromised.
# ------------------------------------------------------------------------------
resource "aws_route_table" "data" {
  vpc_id = aws_vpc.main.id

  # Intentionally no 0.0.0.0/0 route — data tier is internet-isolated
  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-data-rt"
  })
}

resource "aws_route_table_association" "data" {
  count = length(var.azs)

  subnet_id      = aws_subnet.data[count.index].id
  route_table_id = aws_route_table.data.id
}

# ------------------------------------------------------------------------------
# VPC FLOW LOGS
#
# Captures metadata about all IP traffic in/out of VPC network interfaces.
# Used for: security auditing, anomaly detection, cost analysis (data transfer),
# and compliance (PCI-DSS, SOC2 require network logging).
#
# Flow logs do NOT capture packet contents — only metadata (src IP, dst IP,
# port, protocol, bytes, packets, action ACCEPT/REJECT).
# ------------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "vpc_flow_logs" {
  count = var.enable_vpc_flow_logs ? 1 : 0

  name              = "/aws/vpc/flow-logs/${var.business_name}-${var.environment}"
  retention_in_days = var.flow_logs_retention_days

  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-vpc-flow-logs"
  })
}

resource "aws_iam_role" "vpc_flow_logs" {
  count = var.enable_vpc_flow_logs ? 1 : 0

  name = "${var.business_name}-${var.environment}-vpc-flow-logs-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "vpc-flow-logs.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = var.tags
}

resource "aws_iam_role_policy" "vpc_flow_logs" {
  count = var.enable_vpc_flow_logs ? 1 : 0

  name = "${var.business_name}-${var.environment}-vpc-flow-logs-policy"
  role = aws_iam_role.vpc_flow_logs[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "logs:CreateLogGroup",
        "logs:CreateLogStream",
        "logs:PutLogEvents",
        "logs:DescribeLogGroups",
        "logs:DescribeLogStreams"
      ]
      Resource = "*"
    }]
  })
}

resource "aws_flow_log" "vpc" {
  count = var.enable_vpc_flow_logs ? 1 : 0

  vpc_id          = aws_vpc.main.id
  traffic_type    = "ALL" # Capture both ACCEPT and REJECT — REJECT traffic is key for security analysis
  iam_role_arn    = aws_iam_role.vpc_flow_logs[0].arn
  log_destination = aws_cloudwatch_log_group.vpc_flow_logs[0].arn

  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-flow-log"
  })
}

# ------------------------------------------------------------------------------
# DHCP OPTIONS SET
# Custom DHCP ensures all EC2 instances in the VPC use AmazonProvidedDNS.
# Required for EKS CoreDNS to work correctly and for Route53 PHZ resolution.
# ------------------------------------------------------------------------------
resource "aws_vpc_dhcp_options" "main" {
  domain_name         = "${var.aws_region}.compute.internal"
  domain_name_servers = ["AmazonProvidedDNS"]

  tags = merge(var.tags, {
    Name = "${var.business_name}-${var.environment}-dhcp-options"
  })
}

resource "aws_vpc_dhcp_options_association" "main" {
  vpc_id          = aws_vpc.main.id
  dhcp_options_id = aws_vpc_dhcp_options.main.id
}
