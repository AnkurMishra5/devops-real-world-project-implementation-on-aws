output "repository_urls" {
  description = "Map of service name → ECR repository URL. Used in CI pipeline and Helm values."
  value       = { for name, repo in aws_ecr_repository.services : name => repo.repository_url }
}

output "repository_arns" {
  description = "Map of service name → ECR repository ARN."
  value       = { for name, repo in aws_ecr_repository.services : name => repo.arn }
}

output "github_actions_role_arn" {
  description = "IAM role ARN for GitHub Actions OIDC ECR push. Set this in GitHub Actions workflow env.role-to-assume."
  value       = aws_iam_role.github_actions_ecr.arn
}

output "registry_url" {
  description = "ECR registry base URL (account.dkr.ecr.region.amazonaws.com). Used in docker login."
  value       = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.aws_region}.amazonaws.com"
}
