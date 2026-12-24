# ==============================================================================
# KARPENTER MODULE — RetailCorp Production Platform
#
# WHAT KARPENTER DOES:
#   Watches for unschedulable pods (Pending because no node has capacity),
#   provisions the right EC2 instance in seconds, and bins-packs pods onto it.
#   When nodes are underutilized or empty, it consolidates/terminates them.
#   This replaces Cluster Autoscaler and is significantly faster (seconds vs minutes).
#
# ARCHITECTURE DECISIONS:
#
# 1. TWO NODEPOOLS:
#    - ondemand: m6i/c6i family. Used for stateful services, payment processing,
#      order management — anything where a spot interruption would be expensive.
#    - spot: m6i/c6i/m5/c5 family. Used for stateless, horizontally-scaled
#      services (UI, catalog, search, recommendations). 60-70% cost saving.
#
# 2. SYSTEM NODES RUN KARPENTER:
#    Karpenter runs on the managed node group (CriticalAddonsOnly taint).
#    It CANNOT manage its own host node — chicken-and-egg problem.
#
# 3. SQS + EVENTBRIDGE FOR SPOT INTERRUPTION:
#    AWS sends a 2-minute warning before terminating Spot instances.
#    Karpenter listens to these events via SQS and gracefully drains the node
#    before the interruption, preventing pod eviction without warning.
#
# 4. INSTANCE FAMILIES (m6i, c6i — NOT t3/t3a):
#    t3/t3a are "burstable" — they use CPU credits. Under sustained load
#    (which production always has), they throttle to baseline (20-30% vCPU).
#    m6i (general purpose) and c6i (compute-optimized) have dedicated vCPUs
#    with no throttling. This is the standard for production EKS workloads.
#
# 5. consolidateAfter: 5m (not 30s):
#    30 seconds is too aggressive — nodes get terminated mid-rollout or during
#    brief lulls in traffic. 5 minutes gives pods time to stabilize.
# ==============================================================================

data "aws_caller_identity" "current" {}
data "aws_partition" "current"       {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  name       = "${var.business_name}-${var.environment}"
}

# ------------------------------------------------------------------------------
# KARPENTER CONTROLLER IAM ROLE
# The Karpenter controller pod assumes this role (via EKS Pod Identity) to:
# - Describe/create/terminate EC2 instances
# - Manage launch templates
# - Subscribe to SQS interruption queue
# - Create/delete instance profiles
# ------------------------------------------------------------------------------
resource "aws_iam_role" "karpenter_controller" {
  name = "${var.eks_cluster_name}-karpenter-controller-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })

  tags = var.tags
}

resource "aws_iam_policy" "karpenter_controller" {
  name = "${var.eks_cluster_name}-karpenter-controller-policy"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "AllowScopedEC2InstanceActions"
        Effect = "Allow"
        Action = [
          "ec2:RunInstances",
          "ec2:CreateFleet",
          "ec2:CreateLaunchTemplate",
          "ec2:DeleteLaunchTemplate",
          "ec2:TerminateInstances",
          "ec2:DeleteVolume",
        ]
        Resource = ["*"]
        Condition = {
          StringEquals = {
            "aws:RequestedRegion" = var.aws_region
            "ec2:ResourceTag/karpenter.sh/nodepool" = ["*"]
          }
        }
      },
      {
        Sid    = "AllowScopedEC2InstanceActionsWithTags"
        Effect = "Allow"
        Action = [
          "ec2:RunInstances",
          "ec2:CreateFleet",
          "ec2:CreateLaunchTemplate",
        ]
        Resource = [
          "arn:${local.partition}:ec2:${var.aws_region}::image/*",
          "arn:${local.partition}:ec2:${var.aws_region}::snapshot/*",
          "arn:${local.partition}:ec2:${var.aws_region}:*:security-group/*",
          "arn:${local.partition}:ec2:${var.aws_region}:*:subnet/*",
          "arn:${local.partition}:ec2:${var.aws_region}:*:launch-template/*",
          "arn:${local.partition}:ec2:${var.aws_region}:*:network-interface/*",
          "arn:${local.partition}:ec2:${var.aws_region}:*:instance/*",
          "arn:${local.partition}:ec2:${var.aws_region}:*:volume/*",
        ]
      },
      {
        Sid    = "AllowEC2ReadActions"
        Effect = "Allow"
        Action = [
          "ec2:DescribeImages",
          "ec2:DescribeInstances",
          "ec2:DescribeInstanceTypes",
          "ec2:DescribeInstanceTypeOfferings",
          "ec2:DescribeLaunchTemplates",
          "ec2:DescribeSecurityGroups",
          "ec2:DescribeSubnets",
          "ec2:DescribeAvailabilityZones",
          "ec2:DescribeSpotPriceHistory",
        ]
        Resource = ["*"]
      },
      {
        Sid    = "AllowSQSInterruptionQueue"
        Effect = "Allow"
        Action = [
          "sqs:DeleteMessage",
          "sqs:GetQueueAttributes",
          "sqs:GetQueueUrl",
          "sqs:ReceiveMessage",
        ]
        Resource = aws_sqs_queue.interruption.arn
      },
      {
        Sid    = "AllowPassNodeIAMRole"
        Effect = "Allow"
        Action = ["iam:PassRole"]
        Resource = aws_iam_role.karpenter_node.arn
      },
      {
        Sid    = "AllowInstanceProfileActions"
        Effect = "Allow"
        Action = [
          "iam:CreateInstanceProfile",
          "iam:DeleteInstanceProfile",
          "iam:GetInstanceProfile",
          "iam:AddRoleToInstanceProfile",
          "iam:RemoveRoleFromInstanceProfile",
          "iam:TagInstanceProfile",
        ]
        Resource = ["*"]
      },
      {
        Sid    = "AllowEKSNodeManagement"
        Effect = "Allow"
        Action = [
          "eks:DescribeCluster",
          "eks:CreateAccessEntry",
          "eks:DeleteAccessEntry",
          "eks:DescribeAccessEntry",
          "eks:AssociateAccessPolicy",
        ]
        Resource = ["arn:${local.partition}:eks:${var.aws_region}:${local.account_id}:cluster/${var.eks_cluster_name}"]
      },
      {
        Sid    = "AllowPricingRead"
        Effect = "Allow"
        Action = ["pricing:GetProducts"]
        Resource = ["*"]
      },
    ]
  })

  tags = var.tags
}

resource "aws_iam_role_policy_attachment" "karpenter_controller" {
  role       = aws_iam_role.karpenter_controller.name
  policy_arn = aws_iam_policy.karpenter_controller.arn
}

resource "aws_eks_pod_identity_association" "karpenter" {
  cluster_name    = var.eks_cluster_name
  namespace       = "karpenter"
  service_account = "karpenter"
  role_arn        = aws_iam_role.karpenter_controller.arn
}

# ------------------------------------------------------------------------------
# KARPENTER NODE IAM ROLE
# EC2 instances provisioned by Karpenter assume this role.
# Must have the same policies as the managed node group role.
# ------------------------------------------------------------------------------
resource "aws_iam_role" "karpenter_node" {
  name = "${var.eks_cluster_name}-karpenter-node-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })

  tags = var.tags
}

resource "aws_iam_role_policy_attachment" "karpenter_node_worker" {
  role       = aws_iam_role.karpenter_node.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "karpenter_node_cni" {
  role       = aws_iam_role.karpenter_node.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_iam_role_policy_attachment" "karpenter_node_ecr" {
  role       = aws_iam_role.karpenter_node.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

resource "aws_iam_role_policy_attachment" "karpenter_node_ssm" {
  role       = aws_iam_role.karpenter_node.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

# Access Entry — allows Karpenter-provisioned nodes to authenticate with the cluster
resource "aws_eks_access_entry" "karpenter_node" {
  cluster_name  = var.eks_cluster_name
  principal_arn = aws_iam_role.karpenter_node.arn
  type          = "EC2_LINUX"
  tags          = var.tags
}

# ------------------------------------------------------------------------------
# SQS QUEUE — SPOT INTERRUPTION HANDLING
# AWS sends interruption notices, rebalance recommendations, and instance
# state-change events here. Karpenter drains and replaces nodes proactively.
# ------------------------------------------------------------------------------
resource "aws_sqs_queue" "interruption" {
  name                      = "${var.eks_cluster_name}-karpenter-interruption"
  message_retention_seconds = 300 # 5 minutes — events are acted on in seconds

  tags = merge(var.tags, {
    Name = "${var.eks_cluster_name}-karpenter-interruption"
  })
}

resource "aws_sqs_queue_policy" "interruption" {
  queue_url = aws_sqs_queue.interruption.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = ["events.amazonaws.com", "sqs.amazonaws.com"] }
      Action    = "sqs:SendMessage"
      Resource  = aws_sqs_queue.interruption.arn
    }]
  })
}

# ------------------------------------------------------------------------------
# EVENTBRIDGE RULES → SQS
# These rules capture spot interruption warnings, rebalance recommendations,
# and health events from AWS and route them to the SQS queue.
# ------------------------------------------------------------------------------
resource "aws_cloudwatch_event_rule" "spot_interruption" {
  name        = "${var.eks_cluster_name}-spot-interruption"
  description = "Karpenter: EC2 Spot Instance Interruption Warning"

  event_pattern = jsonencode({
    source      = ["aws.ec2"]
    detail-type = ["EC2 Spot Instance Interruption Warning"]
  })

  tags = var.tags
}

resource "aws_cloudwatch_event_target" "spot_interruption" {
  rule      = aws_cloudwatch_event_rule.spot_interruption.name
  target_id = "KarpenterInterruptionQueueTarget"
  arn       = aws_sqs_queue.interruption.arn
}

resource "aws_cloudwatch_event_rule" "rebalance" {
  name        = "${var.eks_cluster_name}-rebalance-recommendation"
  description = "Karpenter: EC2 Instance Rebalance Recommendation"

  event_pattern = jsonencode({
    source      = ["aws.ec2"]
    detail-type = ["EC2 Instance Rebalance Recommendation"]
  })

  tags = var.tags
}

resource "aws_cloudwatch_event_target" "rebalance" {
  rule      = aws_cloudwatch_event_rule.rebalance.name
  target_id = "KarpenterInterruptionQueueTarget"
  arn       = aws_sqs_queue.interruption.arn
}

resource "aws_cloudwatch_event_rule" "instance_state_change" {
  name        = "${var.eks_cluster_name}-instance-state-change"
  description = "Karpenter: EC2 Instance State-change Notification"

  event_pattern = jsonencode({
    source      = ["aws.ec2"]
    detail-type = ["EC2 Instance State-change Notification"]
  })

  tags = var.tags
}

resource "aws_cloudwatch_event_target" "instance_state_change" {
  rule      = aws_cloudwatch_event_rule.instance_state_change.name
  target_id = "KarpenterInterruptionQueueTarget"
  arn       = aws_sqs_queue.interruption.arn
}

resource "aws_cloudwatch_event_rule" "scheduled_change" {
  name        = "${var.eks_cluster_name}-health-scheduled-change"
  description = "Karpenter: AWS Health Event — Scheduled Change"

  event_pattern = jsonencode({
    source      = ["aws.health"]
    detail-type = ["AWS Health Event"]
  })

  tags = var.tags
}

resource "aws_cloudwatch_event_target" "scheduled_change" {
  rule      = aws_cloudwatch_event_rule.scheduled_change.name
  target_id = "KarpenterInterruptionQueueTarget"
  arn       = aws_sqs_queue.interruption.arn
}

# ------------------------------------------------------------------------------
# KARPENTER HELM INSTALL
# Installed on system nodes (CriticalAddonsOnly taint toleration).
# ------------------------------------------------------------------------------
data "aws_eks_cluster_auth" "main" {
  name = var.eks_cluster_name
}

provider "helm" {
  kubernetes {
    host                   = var.eks_cluster_endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster_auth.main.ca_certificate)
    token                  = data.aws_eks_cluster_auth.main.token
  }
}

resource "helm_release" "karpenter" {
  name             = "karpenter"
  repository       = "oci://public.ecr.aws/karpenter"
  chart            = "karpenter"
  version          = "1.0.6"  # Pin — verify compatibility with your EKS version
  namespace        = "karpenter"
  create_namespace = true

  set { name = "settings.clusterName";           value = var.eks_cluster_name }
  set { name = "settings.interruptionQueue";      value = aws_sqs_queue.interruption.name }
  set { name = "serviceAccount.annotations.eks\\.amazonaws\\.com/role-arn"; value = aws_iam_role.karpenter_controller.arn }

  # Run Karpenter only on system nodes
  set { name = "tolerations[0].key";             value = "CriticalAddonsOnly" }
  set { name = "tolerations[0].operator";         value = "Exists" }
  set { name = "tolerations[0].effect";           value = "NoSchedule" }
  set { name = "nodeSelector.role";               value = "system" }

  # 2 replicas for HA — Karpenter is stateless, leader-election handles conflicts
  set { name = "replicas";                        value = "2" }

  # Logging
  set { name = "logLevel";                        value = "info" }

  depends_on = [
    aws_eks_pod_identity_association.karpenter,
    aws_sqs_queue.interruption,
    aws_eks_access_entry.karpenter_node,
  ]
}
