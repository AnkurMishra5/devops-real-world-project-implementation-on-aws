# ==============================================================================
# ISTIO MODULE — RetailCorp Production Platform
#
# WHAT ISTIO DOES (explain to interviewer):
#   Istio is a service mesh — it inserts a sidecar proxy (Envoy) into every
#   pod automatically. All pod-to-pod traffic flows through these proxies.
#   This gives you:
#   - mTLS: every service-to-service call is encrypted AND mutually authenticated
#     without any app code changes. Even if an attacker gets inside the cluster,
#     they cannot impersonate a service.
#   - Traffic management: canary deployments, blue/green, circuit breakers,
#     retries, and timeouts configured as YAML, not code.
#   - Observability: distributed traces, service-level metrics, and topology
#     graphs (Kiali) automatically, without instrumenting each service.
#
# INSTALL ORDER (critical — do NOT change):
#   1. istio-base   → installs CRDs (VirtualService, DestinationRule, etc.)
#   2. istiod       → the control plane (pilot, citadel, galley merged into one)
#   3. istio-ingressgateway → the ingress entry point (Envoy, exposed via NLB)
#
# WHY NLB NOT ALB FOR ISTIO GATEWAY:
#   AWS ALB is L7 (HTTP). Istio Gateway needs L4 (TCP) pass-through for mTLS
#   termination to happen INSIDE the cluster at the gateway proxy, not at the LB.
#   NLB operates at L4 and passes raw TCP — Istio terminates TLS itself.
#   This gives you end-to-end mTLS visibility and cert rotation via Istio.
#
# NAMESPACE INJECTION:
#   Sidecar injection is controlled per-namespace via label:
#     istio-injection: enabled
#   The retail namespace gets this label. kube-system does NOT (platform pods
#   do not need mTLS and the sidecar overhead is wasteful there).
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
# STEP 1: istio-base — CRDs and cluster-scoped resources
# Must be installed before istiod. Without CRDs, istiod fails to start.
# ------------------------------------------------------------------------------
resource "helm_release" "istio_base" {
  name             = "istio-base"
  repository       = "https://istio-release.storage.googleapis.com/charts"
  chart            = "base"
  version          = "1.22.3"
  namespace        = "istio-system"
  create_namespace = true

  set {
    name  = "defaultRevision"
    value = "default"
  }

  # Run base components on system nodes
  set { name = "global.tolerations[0].key";      value = "CriticalAddonsOnly" }
  set { name = "global.tolerations[0].operator";  value = "Exists" }
  set { name = "global.tolerations[0].effect";    value = "NoSchedule" }
}

# ------------------------------------------------------------------------------
# STEP 2: istiod — Istio control plane
# Handles: certificate authority (Citadel), service discovery (Pilot),
# configuration distribution, and sidecar injection webhook.
# ------------------------------------------------------------------------------
resource "helm_release" "istiod" {
  name       = "istiod"
  repository = "https://istio-release.storage.googleapis.com/charts"
  chart      = "istiod"
  version    = "1.22.3"
  namespace  = "istio-system"

  # 2 replicas for HA — if one istiod pod restarts, sidecars keep working
  # (they cache config locally) but no NEW config can be distributed
  set { name = "pilot.replicaCount";           value = "2" }
  set { name = "pilot.autoscaleEnabled";       value = "true" }
  set { name = "pilot.autoscaleMin";           value = "2" }
  set { name = "pilot.autoscaleMax";           value = "5" }

  # Resource limits — istiod is lightweight but needs consistent memory
  set { name = "pilot.resources.requests.cpu";     value = "500m" }
  set { name = "pilot.resources.requests.memory";  value = "2048Mi" }
  set { name = "pilot.resources.limits.cpu";       value = "1000m" }
  set { name = "pilot.resources.limits.memory";    value = "4096Mi" }

  # Tracing — send spans to the OpenTelemetry collector in the observability stack
  set { name = "meshConfig.enableTracing";                      value = "true" }
  set { name = "meshConfig.defaultConfig.tracing.zipkin.address"; value = "otel-collector.observability.svc.cluster.local:9411" }
  set { name = "meshConfig.defaultConfig.tracing.sampling";     value = "10" } # 10% sampling in prod (100% would be too much data)

  # Access logging to stdout — picked up by Fluent Bit → Loki
  set { name = "meshConfig.accessLogFile";     value = "/dev/stdout" }
  set { name = "meshConfig.accessLogFormat";   value = "JSON" }  # Structured so Loki can parse fields

  # Run on system nodes
  set { name = "global.tolerations[0].key";      value = "CriticalAddonsOnly" }
  set { name = "global.tolerations[0].operator";  value = "Exists" }
  set { name = "global.tolerations[0].effect";    value = "NoSchedule" }
  set { name = "nodeSelector.role";               value = "system" }

  depends_on = [helm_release.istio_base]
}

# ------------------------------------------------------------------------------
# STEP 3: Istio Ingress Gateway
# Entry point for all external traffic into the mesh.
# Exposed as AWS NLB (Network Load Balancer) for L4 TCP pass-through.
# TLS termination happens INSIDE the cluster at this gateway proxy.
# ------------------------------------------------------------------------------
resource "helm_release" "istio_ingressgateway" {
  name       = "istio-ingressgateway"
  repository = "https://istio-release.storage.googleapis.com/charts"
  chart      = "gateway"
  version    = "1.22.3"
  namespace  = "istio-ingress"
  create_namespace = true

  # NLB annotations — AWS LBC creates an NLB pointed at the gateway pods
  set { name = "service.annotations.service\\.beta\\.kubernetes\\.io/aws-load-balancer-type";            value = "external" }
  set { name = "service.annotations.service\\.beta\\.kubernetes\\.io/aws-load-balancer-nlb-target-type"; value = "ip" }
  set { name = "service.annotations.service\\.beta\\.kubernetes\\.io/aws-load-balancer-scheme";           value = "internet-facing" }
  set { name = "service.annotations.service\\.beta\\.kubernetes\\.io/aws-load-balancer-cross-zone-load-balancing-enabled"; value = "true" }

  # 2 replicas minimum, spread across AZs
  set { name = "replicaCount";                   value = "2" }
  set { name = "autoscaling.enabled";            value = "true" }
  set { name = "autoscaling.minReplicas";        value = "2" }
  set { name = "autoscaling.maxReplicas";        value = "10" }
  set { name = "autoscaling.targetCPUUtilizationPercentage"; value = "80" }

  set { name = "resources.requests.cpu";         value = "200m" }
  set { name = "resources.requests.memory";      value = "256Mi" }
  set { name = "resources.limits.cpu";           value = "2000m" }
  set { name = "resources.limits.memory";        value = "1024Mi" }

  # Gateway runs on Karpenter spot nodes (stateless proxy — spot interruption safe)
  set { name = "nodeSelector.billing/capacity-type"; value = "spot" }

  depends_on = [helm_release.istiod]
}

# ------------------------------------------------------------------------------
# RETAIL NAMESPACE — application workloads run here
# The istio-injection label triggers automatic sidecar injection for every
# pod created in this namespace (via the Istio mutating webhook).
# ------------------------------------------------------------------------------
resource "kubernetes_namespace" "retail" {
  metadata {
    name = "retail"
    labels = {
      "istio-injection"             = "enabled"
      "app.kubernetes.io/part-of"   = "retailcorp-platform"
      "environment"                 = var.environment
    }
  }

  depends_on = [helm_release.istiod]
}

# ------------------------------------------------------------------------------
# OBSERVABILITY NAMESPACE
# No sidecar injection here — Prometheus, Grafana, Loki don't need mTLS
# with each other (they're in the same trust domain and namespace).
# ------------------------------------------------------------------------------
resource "kubernetes_namespace" "observability" {
  metadata {
    name = "observability"
    labels = {
      "app.kubernetes.io/part-of" = "retailcorp-platform"
      "environment"               = var.environment
    }
  }
}
