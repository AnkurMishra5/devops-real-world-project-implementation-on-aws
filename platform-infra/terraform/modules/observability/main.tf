# ==============================================================================
# OBSERVABILITY MODULE — RetailCorp Production Platform
#
# THE FOUR PILLARS (what every production company implements):
#
#   1. METRICS  → Prometheus scrapes metrics from pods every 15s.
#                 Grafana visualizes dashboards (latency, error rate, throughput).
#                 AlertManager sends PagerDuty/Slack alerts on SLO breaches.
#
#   2. LOGS     → Fluent Bit (DaemonSet) tails container logs from every node.
#                 Ships to Loki (log aggregation). Grafana queries Loki
#                 alongside metrics — same UI, correlated by time.
#
#   3. TRACES   → Istio sidecars emit spans to OpenTelemetry Collector.
#                 OTel Collector fans out to Tempo (storage) + X-Ray (AWS native).
#                 Grafana queries Tempo for distributed traces.
#                 When an alert fires, you click through metrics → logs → trace.
#
#   4. CLOUDWATCH → AWS-native metrics (EKS control plane, ALB, RDS, ElastiCache)
#                   go to CloudWatch. ADOT Collector also ships container metrics
#                   to CloudWatch Container Insights for the ops team dashboards.
#
# TOOL CHOICES (explain to interviewer):
#   kube-prometheus-stack = Prometheus + Grafana + AlertManager bundled.
#   It's the industry standard for Kubernetes monitoring — used at Cloudflare,
#   GitLab, Shopify. Pre-built dashboards for K8s, Istio, Karpenter included.
#   Loki + Tempo = Grafana Labs OSS stack. Same query language (LogQL/TraceQL),
#   same UI. Avoids switching between CloudWatch/Kibana/Jaeger/Datadog.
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
# KUBE-PROMETHEUS-STACK
# Installs: Prometheus, Grafana, AlertManager, kube-state-metrics, node-exporter
# This single chart gives you full Kubernetes observability out of the box.
# ------------------------------------------------------------------------------
resource "helm_release" "kube_prometheus_stack" {
  name             = "kube-prometheus-stack"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "61.3.2"
  namespace        = "observability"
  create_namespace = true
  timeout          = 600

  values = [file("${path.module}/values/prometheus-values.yaml")]

  # CRDs are large — skip the diff check on upgrade
  set { name = "crds.enabled"; value = "true" }

  depends_on = [var.cluster_ready_dependency]
}

# ------------------------------------------------------------------------------
# LOKI (Log Aggregation)
# Loki stores logs indexed ONLY by labels (namespace, pod, container),
# not by log content. This makes it extremely cost-effective vs Elasticsearch.
# Full-text search works via grep-style LogQL queries at query time.
# ------------------------------------------------------------------------------
resource "helm_release" "loki" {
  name             = "loki"
  repository       = "https://grafana.github.io/helm-charts"
  chart            = "loki"
  version          = "6.6.5"
  namespace        = "observability"
  timeout          = 300

  values = [
    templatefile("${path.module}/values/loki-values.yaml.tpl", {
      s3_bucket_name = var.loki_s3_bucket
      aws_region     = var.aws_region
      loki_role_arn  = aws_iam_role.loki.arn
    })
  ]

  depends_on = [helm_release.kube_prometheus_stack]
}

# ------------------------------------------------------------------------------
# FLUENT BIT (Log Collector DaemonSet)
# Runs on EVERY node. Tails /var/log/containers/*.log.
# Parses, enriches (adds k8s metadata), and ships to Loki.
# Lightweight Go binary — far less resource than Fluentd or Logstash.
# ------------------------------------------------------------------------------
resource "helm_release" "fluent_bit" {
  name             = "fluent-bit"
  repository       = "https://fluent.github.io/helm-charts"
  chart            = "fluent-bit"
  version          = "0.47.5"
  namespace        = "observability"

  values = [file("${path.module}/values/fluent-bit-values.yaml")]

  depends_on = [helm_release.loki]
}

# ------------------------------------------------------------------------------
# TEMPO (Distributed Tracing Backend)
# Receives spans from OpenTelemetry Collector, stores in S3.
# Grafana queries Tempo to show distributed traces.
# When a request is slow, you get a waterfall diagram of every hop.
# ------------------------------------------------------------------------------
resource "helm_release" "tempo" {
  name             = "tempo"
  repository       = "https://grafana.github.io/helm-charts"
  chart            = "tempo-distributed"
  version          = "1.9.10"
  namespace        = "observability"

  values = [
    templatefile("${path.module}/values/tempo-values.yaml.tpl", {
      s3_bucket_name = var.tempo_s3_bucket
      aws_region     = var.aws_region
      tempo_role_arn = aws_iam_role.tempo.arn
    })
  ]

  depends_on = [helm_release.kube_prometheus_stack]
}

# ------------------------------------------------------------------------------
# OPENTELEMETRY COLLECTOR
# Central hub for all telemetry data:
#   - Receives spans from Istio sidecars (Zipkin format) and app SDKs (OTLP)
#   - Fans out to: Tempo (traces) + AWS X-Ray (AWS native tracing)
#   - Receives metrics from apps via OTLP → Prometheus remote_write
# This is the "telemetry router" — decouple apps from backends.
# If you switch from Tempo to Jaeger tomorrow, you change collector config,
# not every application.
# ------------------------------------------------------------------------------
resource "helm_release" "otel_collector" {
  name             = "otel-collector"
  repository       = "https://open-telemetry.github.io/opentelemetry-helm-charts"
  chart            = "opentelemetry-collector"
  version          = "0.97.1"
  namespace        = "observability"

  values = [
    templatefile("${path.module}/values/otel-collector-values.yaml.tpl", {
      aws_region    = var.aws_region
      xray_role_arn = aws_iam_role.xray.arn
    })
  ]

  depends_on = [helm_release.tempo, helm_release.kube_prometheus_stack]
}

# ------------------------------------------------------------------------------
# IAM ROLES for observability components (S3 access for Loki/Tempo)
# ------------------------------------------------------------------------------
data "aws_caller_identity" "current" {}

resource "aws_iam_role" "loki" {
  name = "${var.eks_cluster_name}-loki-role"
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

resource "aws_iam_role_policy" "loki_s3" {
  name = "${var.eks_cluster_name}-loki-s3-policy"
  role = aws_iam_role.loki.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"]
      Resource = [
        "arn:aws:s3:::${var.loki_s3_bucket}",
        "arn:aws:s3:::${var.loki_s3_bucket}/*"
      ]
    }]
  })
}

resource "aws_eks_pod_identity_association" "loki" {
  cluster_name    = var.eks_cluster_name
  namespace       = "observability"
  service_account = "loki"
  role_arn        = aws_iam_role.loki.arn
}

resource "aws_iam_role" "tempo" {
  name = "${var.eks_cluster_name}-tempo-role"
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

resource "aws_iam_role_policy" "tempo_s3" {
  name = "${var.eks_cluster_name}-tempo-s3-policy"
  role = aws_iam_role.tempo.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket"]
      Resource = [
        "arn:aws:s3:::${var.tempo_s3_bucket}",
        "arn:aws:s3:::${var.tempo_s3_bucket}/*"
      ]
    }]
  })
}

resource "aws_eks_pod_identity_association" "tempo" {
  cluster_name    = var.eks_cluster_name
  namespace       = "observability"
  service_account = "tempo"
  role_arn        = aws_iam_role.tempo.arn
}

resource "aws_iam_role" "xray" {
  name = "${var.eks_cluster_name}-xray-role"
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

resource "aws_iam_role_policy_attachment" "xray" {
  role       = aws_iam_role.xray.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

resource "aws_eks_pod_identity_association" "xray" {
  cluster_name    = var.eks_cluster_name
  namespace       = "observability"
  service_account = "otel-collector"
  role_arn        = aws_iam_role.xray.arn
}

# S3 buckets for log and trace storage
resource "aws_s3_bucket" "loki" {
  bucket = var.loki_s3_bucket
  tags   = merge(var.tags, { Name = var.loki_s3_bucket, Purpose = "loki-logs" })
}

resource "aws_s3_bucket_versioning" "loki" {
  bucket = aws_s3_bucket.loki.id
  versioning_configuration { status = "Suspended" } # Logs don't need versioning
}

resource "aws_s3_bucket_server_side_encryption_configuration" "loki" {
  bucket = aws_s3_bucket.loki.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "loki" {
  bucket = aws_s3_bucket.loki.id
  rule {
    id     = "expire-old-logs"
    status = "Enabled"
    expiration { days = 90 }   # Keep 90 days of logs — SOC2 compliance minimum
  }
}

resource "aws_s3_bucket" "tempo" {
  bucket = var.tempo_s3_bucket
  tags   = merge(var.tags, { Name = var.tempo_s3_bucket, Purpose = "tempo-traces" })
}

resource "aws_s3_bucket_server_side_encryption_configuration" "tempo" {
  bucket = aws_s3_bucket.tempo.id
  rule {
    apply_server_side_encryption_by_default { sse_algorithm = "AES256" }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "tempo" {
  bucket = aws_s3_bucket.tempo.id
  rule {
    id     = "expire-old-traces"
    status = "Enabled"
    expiration { days = 30 }  # Traces are large; 30 days is typically sufficient
  }
}
