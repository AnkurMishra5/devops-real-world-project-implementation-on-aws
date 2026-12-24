# OpenTelemetry Collector — telemetry router
# Receives traces from Istio (Zipkin) and apps (OTLP)
# Fans out to Tempo (storage) and AWS X-Ray (AWS Console visibility)

mode: deployment
replicaCount: 2

serviceAccount:
  annotations:
    eks.amazonaws.com/role-arn: ${xray_role_arn}

config:
  receivers:
    # OTLP — standard OpenTelemetry protocol (gRPC + HTTP)
    otlp:
      protocols:
        grpc:
          endpoint: 0.0.0.0:4317
        http:
          endpoint: 0.0.0.0:4318

    # Zipkin — Istio sidecar emits in Zipkin format by default
    zipkin:
      endpoint: 0.0.0.0:9411

    # Prometheus — scrape metrics from apps that expose /metrics
    prometheus:
      config:
        scrape_configs:
          - job_name: otel-collector
            static_configs:
              - targets: ['localhost:8888']

  processors:
    # Batch spans before sending — reduces network calls
    batch:
      timeout: 5s
      send_batch_size: 1000

    # Add resource attributes to every span
    resource:
      attributes:
        - key: environment
          value: prod
          action: insert
        - key: cluster
          value: retailcorp-prod-eks
          action: insert
        - key: region
          value: ${aws_region}
          action: insert

    # Memory limiter — prevents OOM if trace volume spikes
    memory_limiter:
      limit_mib: 512
      spike_limit_mib: 128
      check_interval: 5s

  exporters:
    # Tempo — distributed trace storage
    otlp/tempo:
      endpoint: tempo-distributor.observability.svc.cluster.local:4317
      tls:
        insecure: true          # Internal cluster traffic — no TLS needed

    # AWS X-Ray — AWS native tracing (visible in AWS Console)
    awsxray:
      region: ${aws_region}
      local_mode: false

    # Prometheus remote_write — push metrics to Prometheus
    prometheusremotewrite:
      endpoint: http://kube-prometheus-stack-prometheus.observability.svc.cluster.local:9090/api/v1/write

    # Debug logging (disable in production unless troubleshooting)
    # debug:
    #   verbosity: detailed

  service:
    pipelines:
      # Traces: receive from Istio/apps → process → send to Tempo + X-Ray
      traces:
        receivers: [otlp, zipkin]
        processors: [memory_limiter, resource, batch]
        exporters: [otlp/tempo, awsxray]
      # Metrics: receive from apps → process → push to Prometheus
      metrics:
        receivers: [otlp, prometheus]
        processors: [memory_limiter, batch]
        exporters: [prometheusremotewrite]

resources:
  requests:
    cpu: 200m
    memory: 256Mi
  limits:
    cpu: 1000m
    memory: 512Mi
