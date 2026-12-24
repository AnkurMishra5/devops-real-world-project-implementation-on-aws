# Loki distributed mode — scales independently per component
# singleBinary mode is dev-only; distributed handles production log volumes

deploymentMode: Distributed

loki:
  auth_enabled: false         # Single-tenant (one cluster, one team) — disable multi-tenancy
  storage:
    type: s3
    bucketNames:
      chunks: ${s3_bucket_name}
      ruler: ${s3_bucket_name}
      admin: ${s3_bucket_name}
    s3:
      region: ${aws_region}
  schemaConfig:
    configs:
      - from: "2024-01-01"
        store: tsdb
        object_store: s3
        schema: v13
        index:
          prefix: loki_index_
          period: 24h
  limits_config:
    retention_period: 2160h   # 90 days — matches VPC Flow Logs retention
    ingestion_rate_mb: 50
    ingestion_burst_size_mb: 100

ingester:
  replicas: 3
  persistence:
    enabled: true
    size: 10Gi
    storageClass: gp3

querier:
  replicas: 2

queryFrontend:
  replicas: 2

distributor:
  replicas: 2

compactor:
  replicas: 1
  serviceAccount:
    annotations:
      eks.amazonaws.com/role-arn: ${loki_role_arn}

serviceAccount:
  annotations:
    eks.amazonaws.com/role-arn: ${loki_role_arn}
