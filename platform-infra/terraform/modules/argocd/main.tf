# ==============================================================================
# ARGOCD MODULE — RetailCorp Production Platform
#
# WHAT ARGOCD DOES (explain to interviewer):
#   ArgoCD is the GitOps engine. It watches Git repositories and ensures the
#   cluster state always matches what's declared in Git. If someone manually
#   changes a Kubernetes resource (kubectl apply/edit), ArgoCD detects the
#   drift and reverts it automatically (selfHeal: true). Every deployment,
#   rollback, and config change is a Git commit — full audit trail.
#
# PRODUCTION SETUP vs LEARNING SETUP:
#   Learning: kubectl apply from internet URL, port-forward to access UI.
#   Production:
#     - Helm install with pinned chart version (reproducible)
#     - ALB Ingress with TLS for the web UI
#     - AppProject RBAC (which teams can deploy to which namespaces)
#     - SSO via Dex + OIDC (engineers log in with Google/GitHub — no shared password)
#     - App of Apps pattern (ArgoCD manages ALL other ArgoCD Applications)
#     - Notifications to Slack on deploy success/failure
#     - High availability (3 replicas of argocd-server)
#
# APP OF APPS PATTERN:
#   One "root" ArgoCD Application points to platform-gitops/apps/
#   That folder contains individual Application manifests for every service.
#   Adding a new service = adding a file to Git = ArgoCD deploys it.
#   No manual kubectl, no CI scripts that run kubectl apply.
# ==============================================================================

provider "helm" {
  kubernetes {
    host                   = var.cluster_endpoint
    cluster_ca_certificate = base64decode(var.cluster_ca_data)
    token                  = var.cluster_auth_token
  }
}

provider "kubernetes" {
  host                   = var.cluster_endpoint
  cluster_ca_certificate = base64decode(var.cluster_ca_data)
  token                  = var.cluster_auth_token
}

# ------------------------------------------------------------------------------
# ARGOCD HELM INSTALL
# Chart version 7.x ships ArgoCD v2.11 — stable, widely used in production.
# ------------------------------------------------------------------------------
resource "helm_release" "argocd" {
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = "7.4.4"
  namespace        = "argocd"
  create_namespace = true
  timeout          = 600  # ArgoCD takes ~5min to fully start

  values = [
    templatefile("${path.module}/values/argocd-values.yaml.tpl", {
      environment      = var.environment
      argocd_hostname  = var.argocd_hostname
      slack_webhook_url = var.slack_webhook_url
      oidc_client_id   = var.oidc_client_id
      oidc_issuer_url  = var.oidc_issuer_url
    })
  ]

  depends_on = [var.cluster_ready_dependency]
}

# ------------------------------------------------------------------------------
# ARGOCD ALB INGRESS
# Exposes the ArgoCD server UI via HTTPS through the AWS ALB.
# TLS cert is managed by ACM — ARN passed in as a variable.
# ------------------------------------------------------------------------------
resource "kubernetes_ingress_v1" "argocd" {
  metadata {
    name      = "argocd-server-ingress"
    namespace = "argocd"
    annotations = {
      "kubernetes.io/ingress.class"                        = "alb"
      "alb.ingress.kubernetes.io/scheme"                   = "internet-facing"
      "alb.ingress.kubernetes.io/target-type"              = "ip"
      "alb.ingress.kubernetes.io/backend-protocol"         = "HTTPS"
      "alb.ingress.kubernetes.io/listen-ports"             = jsonencode([{ HTTPS = 443 }])
      "alb.ingress.kubernetes.io/certificate-arn"          = var.acm_certificate_arn
      "alb.ingress.kubernetes.io/ssl-policy"               = "ELBSecurityPolicy-TLS13-1-2-2021-06"
      "alb.ingress.kubernetes.io/healthcheck-path"         = "/healthz"
      "alb.ingress.kubernetes.io/healthcheck-protocol"     = "HTTPS"
    }
  }
  spec {
    rule {
      host = var.argocd_hostname
      http {
        path {
          path      = "/"
          path_type = "Prefix"
          backend {
            service {
              name = "argocd-server"
              port { number = 443 }
            }
          }
        }
      }
    }
  }

  depends_on = [helm_release.argocd]
}
