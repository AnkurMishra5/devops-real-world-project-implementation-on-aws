# ==============================================================================
# ArgoCD Helm values — Production
# This file is a Terraform templatefile — ${variable} syntax is replaced
# by Terraform before passing to Helm.
# ==============================================================================

global:
  nodeSelector:
    role: system
  tolerations:
    - key: CriticalAddonsOnly
      operator: Exists
      effect: NoSchedule

server:
  replicas: 3                   # 3 for HA across 3 AZs

  # Disable insecure mode — ArgoCD serves HTTPS itself, ALB passes through
  insecure: false

  extraArgs:
    - --insecure                # Required when ALB does TLS termination and sends HTTP internally
                                # Remove this if ALB is configured for HTTPS backend

  ingress:
    enabled: false              # We manage Ingress separately in Terraform for full control

  config:
    # ----------------------------------------------------------------------
    # OIDC / SSO via Dex
    # Engineers log in with their corporate Google/GitHub account.
    # No shared admin password in production — only break-glass emergency access.
    # ----------------------------------------------------------------------
    oidc.config: |
      name: RetailCorp SSO
      issuer: ${oidc_issuer_url}
      clientID: ${oidc_client_id}
      clientSecret: $oidc-client-secret   # Read from K8s Secret, not hardcoded
      requestedScopes:
        - openid
        - profile
        - email
        - groups
      requestedIDTokenClaims:
        groups:
          essential: true

    # Allowed source repositories — only our org's repos
    repositories: |
      - url: https://github.com/retailcorp/platform-gitops
        type: git
      - url: https://github.com/retailcorp/retail-app
        type: git

    # Resource tracking — annotation-based (not label) avoids conflicts
    application.resourceTrackingMethod: annotation

    # Sync timeout — how long to wait for a sync to complete
    timeout.reconciliation: 180s

  rbacConfig:
    # ----------------------------------------------------------------------
    # RBAC POLICY
    # Groups come from OIDC token claims (Google/GitHub group membership).
    # platform-engineering → admin (can manage all apps, all projects)
    # retail-backend       → developer role for retail project (deploy, sync)
    # retail-frontend      → developer role for retail project (read + sync)
    # read-only            → all engineers get read-only by default
    # ----------------------------------------------------------------------
    policy.default: role:readonly
    policy.csv: |
      # platform-engineering group gets full admin
      g, retailcorp:platform-engineering, role:admin

      # Backend team can sync/deploy retail project apps
      p, role:retail-developer, applications, sync, retail/*, allow
      p, role:retail-developer, applications, get, retail/*, allow
      p, role:retail-developer, applications, create, retail/*, allow
      p, role:retail-developer, applications, update, retail/*, allow
      p, role:retail-developer, logs, get, retail/*, allow
      g, retailcorp:retail-backend, role:retail-developer
      g, retailcorp:retail-frontend, role:retail-developer

      # Read-only for all other authenticated users
      p, role:readonly, applications, get, */*, allow
      p, role:readonly, clusters, get, *, allow
      p, role:readonly, repositories, get, *, allow

    scopes: "[groups, email]"

repoServer:
  replicas: 2                   # Repo server clones Git repos — 2 for HA

applicationSet:
  replicas: 2

notifications:
  enabled: true
  secret:
    create: false               # Secret created separately (contains webhook tokens)
  notifiers:
    service.slack: |
      token: $slack-token
  subscriptions:
    - recipients:
        - slack:platform-deployments
      triggers:
        - on-deployed
        - on-health-degraded
        - on-sync-failed
  templates:
    template.app-deployed: |
      message: |
        :white_check_mark: *{{.app.metadata.name}}* deployed successfully
        Revision: {{.app.status.sync.revision}}
        Environment: ${environment}
    template.app-health-degraded: |
      message: |
        :red_circle: *{{.app.metadata.name}}* health degraded in ${environment}
        Status: {{.app.status.health.status}}
        Message: {{.app.status.health.message}}
    template.app-sync-failed: |
      message: |
        :warning: *{{.app.metadata.name}}* sync failed in ${environment}
        Error: {{.app.status.operationState.message}}

redis-ha:
  enabled: true                 # HA Redis for ArgoCD internal state storage

controller:
  replicas: 1                   # Application controller is leader-elected, 1 is correct
