# ==============================================================================
# ECR MODULE — RetailCorp Production Platform
#
# WHAT ECR IS:
#   AWS Elastic Container Registry — a private Docker image registry.
#   Like DockerHub but private, inside your AWS account.
#   Your CI pipeline builds Docker images and pushes them here.
#   EKS nodes pull images from here when deploying pods.
#
# WHY NOT DOCKERHUB:
#   1. DockerHub rate-limits unauthenticated pulls (100/6h free tier).
#      At scale, nodes fail to pull images → pods stuck in ImagePullBackOff.
#   2. DockerHub is a public registry — your images would be public by default.
#   3. ECR is in the same AWS region as EKS → pulls are free (no data transfer cost).
#   4. ECR integrates with IAM — node role gets pull access automatically.
#   5. ECR has built-in Trivy-equivalent scanning (ECR Enhanced Scanning).
#
# ONE REPO PER SERVICE:
#   Each microservice has its own ECR repository.
#   This matches how the CI pipeline pushes — one image per service build.
#   Tags: git SHA (immutable, traceable) + "latest" (mutable, for reference).
#
# LIFECYCLE POLICY:
#   Without a lifecycle policy, ECR fills up with thousands of old image tags.
#   Each image layer is stored separately — a 200MB Java image × 1000 builds
#   = 200GB of storage × $0.10/GB/month = $20/month just for old images.
#   We keep only the last 30 tagged images and expire untagged layers after 1 day.
# ==============================================================================

locals {
  # All 24 service names — one ECR repo per service
  services = [
    "ui",
    "catalog-service",
    "search-service",
    "cart-service",
    "checkout-service",
    "payment-service",
    "order-service",
    "inventory-service",
    "auth-service",
    "user-profile-service",
    "recommendations-service",
    "reviews-service",
    "pricing-service",
    "offers-service",
    "wishlist-service",
    "notification-service",
    "shipping-service",
    "tracking-service",
    "returns-service",
    "fraud-detection-service",
    "loyalty-service",
    "analytics-ingestion-service",
    "warehouse-service",
    "product-import-service",
  ]
}

# ── ECR REPOSITORIES ──────────────────────────────────────────────────────────
resource "aws_ecr_repository" "services" {
  for_each = toset(local.services)

  name                 = "retailcorp/${each.key}"
  image_tag_mutability = "MUTABLE"
  # MUTABLE = we can push "latest" tag to same repo repeatedly.
  # IMMUTABLE would prevent overwriting a tag — stricter but breaks "latest".
  # In production: use git SHA tags (immutable by convention) + keep MUTABLE
  # so "latest" can be updated for quick reference.

  # ECR Enhanced Scanning — scans every image push for CVEs automatically
  # Same as running Trivy manually but integrated into ECR
  image_scanning_configuration {
    scan_on_push = true
  }

  # Encrypt images at rest using AWS KMS
  encryption_configuration {
    encryption_type = "KMS"
    # Using AWS-managed key (aws/ecr). For compliance requiring customer-managed
    # keys (CMK), replace with a KMS key ARN.
    kms_key = null
  }

  tags = merge(var.tags, {
    Name        = "retailcorp/${each.key}"
    Service     = each.key
    Environment = var.environment
  })
}

# ── LIFECYCLE POLICIES ────────────────────────────────────────────────────────
# Applied to every repository — keeps storage costs under control
resource "aws_ecr_lifecycle_policy" "services" {
  for_each   = aws_ecr_repository.services
  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        # Rule 1: Keep only the last 30 tagged images per service
        # On a team pushing multiple times per day, 30 images = ~1 week of history
        # Enough for rollbacks without paying for 6 months of old images
        rulePriority = 1
        description  = "Keep last 30 tagged images"
        selection = {
          tagStatus     = "tagged"
          tagPrefixList = ["v", "sha-", "latest"]   # Match all our tag patterns
          countType     = "imageCountMoreThan"
          countNumber   = 30
        }
        action = { type = "expire" }
      },
      {
        # Rule 2: Expire untagged images after 1 day
        # Untagged images are created when a tagged image is overwritten.
        # They are orphaned layers — no value, just cost.
        rulePriority = 2
        description  = "Expire untagged images after 1 day"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 1
        }
        action = { type = "expire" }
      }
    ]
  })
}

# ── REPOSITORY POLICIES ───────────────────────────────────────────────────────
# Controls which AWS principals can push/pull from each repo.
# EKS node role gets pull access.
# GitHub Actions OIDC role gets push access.
# No public access — ever.
resource "aws_ecr_repository_policy" "services" {
  for_each   = aws_ecr_repository.services
  repository = each.value.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # EKS nodes pull images to run pods
        Sid    = "AllowEKSNodePull"
        Effect = "Allow"
        Principal = {
          AWS = var.eks_node_role_arn
        }
        Action = [
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage",
          "ecr:BatchCheckLayerAvailability",
        ]
      },
      {
        # GitHub Actions OIDC role pushes images during CI
        Sid    = "AllowGithubActionsPush"
        Effect = "Allow"
        Principal = {
          AWS = aws_iam_role.github_actions_ecr.arn
        }
        Action = [
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage",
          "ecr:BatchCheckLayerAvailability",
          "ecr:PutImage",
          "ecr:InitiateLayerUpload",
          "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload",
          "ecr:DescribeRepositories",
          "ecr:GetRepositoryPolicy",
          "ecr:ListImages",
        ]
      }
    ]
  })
}

# ── GITHUB ACTIONS IAM ROLE (OIDC) ────────────────────────────────────────────
# This role is assumed by GitHub Actions via OIDC — no long-lived credentials.
# GitHub generates a JWT token, AWS verifies it against the OIDC provider.
#
# INTERVIEW EXPLANATION:
#   "Our CI pipeline never stores AWS_ACCESS_KEY_ID or AWS_SECRET_ACCESS_KEY
#    as GitHub secrets. Instead, we use GitHub's OIDC provider. GitHub generates
#    a short-lived JWT for each workflow run. AWS IAM trusts this JWT because
#    we configured an OIDC identity provider pointing at GitHub. The IAM role
#    is assumed only for the duration of the workflow run. If a secret is leaked,
#    there is nothing to leak — no long-lived credentials exist."
data "aws_caller_identity" "current" {}

# OIDC Provider for GitHub Actions — created once per AWS account
resource "aws_iam_openid_connect_provider" "github_actions" {
  url = "https://token.actions.githubusercontent.com"

  client_id_list = ["sts.amazonaws.com"]

  # GitHub's OIDC thumbprint — this is a fixed value, not a secret
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1"]

  tags = var.tags
}

resource "aws_iam_role" "github_actions_ecr" {
  name = "${var.business_name}-${var.environment}-github-actions-ecr-push"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = {
        Federated = aws_iam_openid_connect_provider.github_actions.arn
      }
      Action = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          # Only allow tokens from the retailcorp GitHub org
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
        }
        StringLike = {
          # Only allow main branch of retailcorp repos
          # This prevents a fork from assuming this role
          "token.actions.githubusercontent.com:sub" = "repo:retailcorp/*:ref:refs/heads/main"
        }
      }
    }]
  })

  tags = var.tags
}

resource "aws_iam_role_policy" "github_actions_ecr" {
  name = "${var.business_name}-${var.environment}-github-actions-ecr-policy"
  role = aws_iam_role.github_actions_ecr.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # GetAuthorizationToken — required to run "docker login" to ECR
        Effect   = "Allow"
        Action   = ["ecr:GetAuthorizationToken"]
        Resource = ["*"]   # This action doesn't support resource-level restrictions
      },
      {
        # Push/pull access scoped to only retailcorp/* repos in this account+region
        Effect = "Allow"
        Action = [
          "ecr:GetDownloadUrlForLayer",
          "ecr:BatchGetImage",
          "ecr:BatchCheckLayerAvailability",
          "ecr:PutImage",
          "ecr:InitiateLayerUpload",
          "ecr:UploadLayerPart",
          "ecr:CompleteLayerUpload",
          "ecr:DescribeRepositories",
          "ecr:ListImages",
          "ecr:DescribeImages",
        ]
        Resource = [
          for repo in aws_ecr_repository.services :
          repo.arn
        ]
      }
    ]
  })
}
