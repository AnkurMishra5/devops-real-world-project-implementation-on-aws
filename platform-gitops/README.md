# RetailCorp Platform GitOps

ArgoCD App of Apps control plane. This repository is the single source of truth
for what runs in the cluster. Every deployment, rollback, and config change is a Git commit.

## Repository layout

```
platform-gitops/
├── apps/
│   ├── root-app.yaml           # Bootstrap: apply this once manually
│   ├── platform/               # Platform components (ArgoCD manages these)
│   │   ├── projects-app.yaml   # sync-wave: -9  — creates AppProjects first
│   │   ├── karpenter-app.yaml  # sync-wave: -5  — node provisioner
│   │   ├── istio-app.yaml      # sync-wave: -4  — service mesh
│   │   └── observability-app.yaml # sync-wave: -3
│   └── retail/                 # 22 microservice Applications
│       ├── ui-app.yaml         # sync-wave: 1 (starts after backends)
│       ├── payment-service-app.yaml
│       └── ... (all 22 services)
└── projects/
    ├── retail-project.yaml     # Scopes retail team to retail namespace only
    └── platform-project.yaml  # Platform team has access to infra namespaces
```

## Bootstrap (one-time)

```bash
# Point kubectl at the prod cluster
aws eks update-kubeconfig --region ap-south-1 --name retailcorp-prod-eks

# Apply the root app — this single command starts everything
kubectl apply -n argocd -f apps/root-app.yaml
```

ArgoCD then:
1. Syncs `apps/` → creates all child Applications
2. Each child Application syncs its own source (platform-infra or retail-app charts)
3. Sync waves ensure correct order: projects → karpenter → istio → observability → retail

## Adding a new service

1. Add a Helm chart under `retail-app/services/<new-service>/`
2. Add an Application manifest to `platform-gitops/apps/retail/<new-service>-app.yaml`
3. Commit and push both — ArgoCD deploys within 3 minutes

No `kubectl apply`, no CI deploy script, no manual steps.

## Sync windows

Deployments to production are blocked during IST 18:30–20:30 Mon–Fri (peak traffic hours).
Platform engineering can override with a manual sync. This is configured in `projects/retail-project.yaml`.
