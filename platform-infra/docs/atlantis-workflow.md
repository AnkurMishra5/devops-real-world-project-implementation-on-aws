# Atlantis — Terraform PR Workflow

## How it works (step by step)

```
Engineer: git checkout -b add-rds-instance
Engineer: vim terraform/envs/ap-south-1/prod/vpc/main.tf
Engineer: git push origin add-rds-instance
Engineer: opens PR on GitHub

GitHub → webhook POST → https://atlantis.retailcorp.in/events
                              │
                              ▼
                        Atlantis server (running in EKS)
                              │
                              ├── detects changed files
                              ├── matches to project: prod-vpc
                              ├── runs: terraform init
                              ├── runs: terraform fmt -check
                              ├── runs: terraform validate
                              └── runs: terraform plan -out=tfplan

Atlantis posts PR comment:
┌─────────────────────────────────────────────────────────┐
│ Atlantis: 1 project(s) planned successfully             │
│                                                         │
│ ### prod-vpc                                            │
│ Plan: 2 to add, 1 to change, 0 to destroy              │
│                                                         │
│ + aws_db_subnet_group.main                              │
│   cidr_block = "10.10.100.0/24"                        │
│                                                         │
│ ~ aws_vpc.main                                          │
│   tags = { ... }                                        │
│                                                         │
│ To apply: comment "atlantis apply -p prod-vpc"          │
└─────────────────────────────────────────────────────────┘

Senior engineer reviews plan output in PR.
If plan looks correct, they approve the PR AND comment:
  "atlantis apply -p prod-vpc"

Atlantis:
  ├── verifies PR is approved (apply_requirements: approved)
  ├── verifies PR is mergeable (no conflicts)
  ├── runs: terraform apply tfplan
  └── posts result as PR comment

Engineer merges PR after apply succeeds.
```

## GitHub webhook setup

1. Go to GitHub repo settings → Webhooks → Add webhook
2. Payload URL: `https://atlantis.retailcorp.in/events`
3. Content type: `application/json`
4. Secret: same value stored in `retailcorp/prod/atlantis` Secrets Manager key `github_webhook_secret`
5. Events: select "Let me select individual events"
   - Pull requests ✅
   - Issue comments ✅
   - Pull request reviews ✅
   - Push ✅

## Atlantis commands (what to comment in PR)

| Comment | What it does |
|---|---|
| `atlantis plan` | Re-runs plan for all affected projects |
| `atlantis plan -p prod-vpc` | Plan only the vpc project |
| `atlantis apply` | Apply all planned projects |
| `atlantis apply -p prod-eks` | Apply only eks project |
| `atlantis unlock` | Unlocks the project if a plan is stuck |

## Security model

- Atlantis verifies the GitHub webhook signature using HMAC-SHA256
- Only `retailcorp/*` repos are in the allowlist (`orgAllowlist`)
- Apply requires PR approval (`apply_requirements: approved`)
- Atlantis runs with an IAM role (Pod Identity) scoped to platform-infra resources
- GitHub token is stored in AWS Secrets Manager, never in code or Helm values
