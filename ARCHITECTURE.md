# RetailCorp Platform — Architecture

**Company scenario:** RetailCorp India — an e-commerce platform (Flipkart/Myntra scale)
running 22 microservices on AWS EKS in `ap-south-1` (Mumbai).

**Your role:** Platform Engineer — built and owns the infrastructure, delivery pipeline,
observability stack, and service mesh. Application teams deploy their services by
pushing to Git; the platform handles everything below that.

---

## Repository structure

Three repositories mirror real company practice:

| Repo | Owned by | Purpose |
|---|---|---|
| `platform-infra` | Platform Engineering | Terraform for all AWS infrastructure |
| `retail-app` | Retail Engineering | Helm charts for 22 microservices |
| `platform-gitops` | Platform Engineering | ArgoCD App of Apps — what runs in the cluster |

---

## Architecture diagram

```
Internet
   │
   ▼
┌──────────────────────────────────────────────────────────────────────┐
│  AWS ap-south-1 — RetailCorp Production VPC (10.10.0.0/16)          │
│                                                                        │
│  ┌─────────────────────────────────────────────────────────────────┐  │
│  │  PUBLIC SUBNETS (10.10.0–2.x/24) — ap-south-1a/b/c             │  │
│  │  • NLB (Istio IngressGateway)                                   │  │
│  │  • ALB (ArgoCD UI, Grafana)                                     │  │
│  │  • NAT Gateway × 3 (one per AZ)                                 │  │
│  └─────────────────────────────────────────────────────────────────┘  │
│              │                        │                                │
│              ▼                        ▼                                │
│  ┌─────────────────────────────────────────────────────────────────┐  │
│  │  APP-TIER PRIVATE SUBNETS (10.10.10–33.x/22) — per AZ          │  │
│  │                                                                  │  │
│  │  EKS CLUSTER: retailcorp-prod-eks                               │  │
│  │                                                                  │  │
│  │  ┌─────────────────────┐  ┌──────────────────────────────────┐  │  │
│  │  │ SYSTEM NODE GROUP   │  │ KARPENTER NODES (dynamic)        │  │  │
│  │  │ 2× m6i.xlarge       │  │ m6i/c6i/m5/c5 large→4xlarge     │  │  │
│  │  │ (on-demand, always) │  │ Spot + On-demand NodePools       │  │  │
│  │  │                     │  │                                  │  │  │
│  │  │ • Karpenter         │  │ • 22 Retail microservices        │  │  │
│  │  │ • CoreDNS           │  │ • Istio sidecars (auto-injected) │  │  │
│  │  │ • AWS LBC           │  │ • HPA (min 2, max 50)           │  │  │
│  │  │ • Istio control     │  │ • PodDisruptionBudgets          │  │  │
│  │  │   plane (istiod)    │  │ • TopologySpreadConstraints     │  │  │
│  │  │ • ArgoCD            │  │                                  │  │  │
│  │  │ • Prometheus stack  │  │                                  │  │  │
│  │  └─────────────────────┘  └──────────────────────────────────┘  │  │
│  └─────────────────────────────────────────────────────────────────┘  │
│              │                                                         │
│              ▼                                                         │
│  ┌─────────────────────────────────────────────────────────────────┐  │
│  │  DATA-TIER PRIVATE SUBNETS (10.10.100–102.x/24) — per AZ       │  │
│  │  NO outbound internet route                                     │  │
│  │  • Aurora MySQL (catalog, order, payment DBs)                   │  │
│  │  • Aurora PostgreSQL (reviews, loyalty DBs)                     │  │
│  │  • ElastiCache Redis (cart, catalog cache, auth sessions)       │  │
│  │  • MSK Kafka (order events, analytics events)                   │  │
│  └─────────────────────────────────────────────────────────────────┘  │
└──────────────────────────────────────────────────────────────────────┘

S3 (ap-south-1):
  • retailcorp-prod-loki-logs      (90-day log retention)
  • retailcorp-prod-tempo-traces   (30-day trace retention)
  • retailcorp-terraform-state     (Terraform remote state)
```

---

## Component decisions

### VPC — 3 tiers, 3 AZs, per-AZ NAT Gateways

**Three subnet tiers:**
- Public: ALBs, NLBs, NAT Gateway EIPs. No pods or nodes.
- App-private: All EKS nodes (system + Karpenter). Outbound via NAT Gateway.
- Data-private: RDS, Redis, Kafka. No internet route — cannot exfiltrate data even if compromised.

**Per-AZ NAT Gateways:** A single NAT Gateway is a single point of failure. If the AZ hosting
it goes down, all three AZs lose outbound internet simultaneously. Per-AZ NAT Gateways contain
the blast radius to one AZ. Each AZ also gets its own private route table pointing to its own NAT.

**VPC Flow Logs:** All traffic metadata goes to CloudWatch (90-day retention). Used for security
auditing, anomaly detection, and compliance (SOC2, PCI-DSS).

---

### EKS — System node group + Karpenter

**System node group (2× m6i.xlarge, always on-demand):**
Hosts only platform controllers: Karpenter, CoreDNS, Istio control plane, AWS LBC, ArgoCD,
Prometheus. Tainted with `CriticalAddonsOnly=true:NoSchedule` so application pods never land here.
Karpenter cannot manage its own host — it must run on a pre-existing node.

**Karpenter for all application workloads:**
Watches for Pending pods, provisions the right EC2 instance in ~30 seconds (vs Cluster Autoscaler's
3–5 minutes), and bin-packs pods efficiently. When nodes are underutilized for 5 minutes,
consolidates them. Instance families: `m6i`, `c6i`, `m6a`, `c6a` — dedicated vCPUs, no
CPU credit throttling like `t3` burstable instances.

**Two NodePools:**
- `spot` (weight 100 — preferred): stateless services. 60–70% cheaper. Spot interruption is
  handled via SQS + EventBridge → Karpenter gracefully drains nodes on 2-minute warning.
  Disruption budget: 5% during IST business hours (9am–11pm Mon–Fri).
- `ondemand` (weight 50 — fallback): payment, checkout, order, fraud-detection.
  Spot interruption mid-transaction would cause data loss or double-charge.

---

### Istio — Service mesh

**mTLS STRICT cluster-wide:**
Single `PeerAuthentication` resource in `istio-system` namespace enforces mutual TLS for
every pod-to-pod call. Every sidecar presents an X.509 certificate signed by Istio CA,
rotated every 24 hours automatically. Zero application code changes required.

**AuthorizationPolicy (service-level RBAC):**
Default deny-all in `retail` namespace. Explicit allow rules per service pair.
`payment-service` only accepts connections from `checkout-service` — if any other pod
tries to call it, Istio drops the connection before it reaches the application.

**Traffic management:**
- VirtualServices define retry policies per service (payment: no 5xx retries to avoid double-charge)
- DestinationRules define circuit breakers: 5 consecutive failures → pod ejected from pool for 3 minutes
- Canary deployments: `catalog-service` runs 95% stable / 5% canary, controlled by weight in VirtualService

**Istio IngressGateway exposed via NLB (not ALB):**
ALB operates at L7 and would terminate TLS before Istio. NLB is L4 — it passes raw TCP,
so Istio terminates TLS itself inside the cluster. This preserves end-to-end mTLS visibility
and means Istio CA manages all certificates, not ACM.

---

### ArgoCD — GitOps delivery

**App of Apps pattern:**
One `root-app.yaml` applied manually once. It points to `platform-gitops/apps/`.
That folder contains Application manifests for every service and platform component.
ArgoCD syncs them, creating those Applications, which sync their Helm charts.
Adding a new service = one file added to Git = deployed within 3 minutes.

**Sync waves enforce startup order:**
`-9` projects → `-5` karpenter → `-4` istio → `-3` observability → `0` backend services → `1` ui.
This prevents pods from starting before their dependencies (Istio sidecar must be ready before
retail pods, Karpenter must be ready before pods are scheduled).

**AppProjects enforce team boundaries:**
`retail` project restricts deployments to the `retail` namespace only.
`platform` project has access to `kube-system`, `argocd`, `istio-system`, `observability`.
Retail developers cannot deploy into platform namespaces — enforced at ArgoCD level.

**Sync windows:**
Deployments blocked during IST 18:30–20:30 Mon–Fri (peak traffic). Platform engineering
can override. This prevents accidental deploys during the highest-traffic window of the day.

---

### Observability — Four pillars

| Signal | Tool | Storage | Retention |
|---|---|---|---|
| Metrics | Prometheus + kube-prometheus-stack | Prometheus PVC (100Gi gp3) | 15 days |
| Logs | Fluent Bit → Loki | S3 | 90 days |
| Traces | Istio/OTLP → OTel Collector → Tempo | S3 | 30 days |
| AWS native | CloudWatch Container Insights + X-Ray | CloudWatch | 30 days |

**Grafana** pre-loaded with dashboards: Kubernetes cluster overview, Istio service mesh,
Karpenter node activity, JVM metrics. Datasources: Prometheus, Loki, Tempo — all three
in one UI with trace-to-log correlation. When an alert fires: metrics → traces → logs
without leaving Grafana.

**AlertManager** routes:
- `critical` severity → PagerDuty on-call rotation
- `warning` severity → `#platform-alerts` Slack channel

**OTel Collector fans out to both Tempo and AWS X-Ray.** This means traces are visible
in the Grafana UI (for developers) and in the AWS Console (for ops/management). The
application sends to one endpoint (`otel-collector:4318`) regardless of which backend
stores the trace.

---

## 22 Microservices

| Service | Language | Node type | Backing store | Notes |
|---|---|---|---|---|
| ui | Node.js | Spot | — | SSR React frontend |
| catalog-service | Go | Spot | Aurora MySQL + Redis | Product data |
| search-service | Java | Spot | OpenSearch | Full-text + faceted |
| cart-service | Go | Spot | Redis | Session-scoped |
| checkout-service | Go | On-demand | — | Orchestrates payment + order |
| payment-service | Java | On-demand | Aurora PostgreSQL | PCI-DSS scope, Razorpay/UPI |
| order-service | Go | On-demand | Aurora PostgreSQL | Order lifecycle |
| inventory-service | Go | On-demand | DynamoDB | Real-time stock levels |
| auth-service | Go | On-demand | Redis | JWT, OAuth2, sessions |
| user-profile-service | Go | Spot | Aurora MySQL | Addresses, preferences |
| recommendations-service | Python | Spot | SageMaker | ML-based recommendations |
| reviews-service | Go | Spot | Aurora PostgreSQL | Ratings + moderation |
| pricing-service | Java | Spot | Redis | Dynamic pricing rules |
| offers-service | Go | Spot | DynamoDB | Coupons, flash sales |
| wishlist-service | Go | Spot | DynamoDB | Saved items |
| notification-service | Go | Spot | SQS | Email/SMS/push via SES+SNS+FCM |
| shipping-service | Go | On-demand | — | Delhivery, BlueDart integration |
| tracking-service | Go | Spot | DynamoDB + SQS | Carrier webhooks |
| returns-service | Go | On-demand | Aurora PostgreSQL | Returns + refunds |
| fraud-detection-service | Python | On-demand | SageMaker | Real-time scoring |
| loyalty-service | Java | Spot | Aurora PostgreSQL | Points, tiers |
| analytics-ingestion-service | Go | Spot | Kinesis Firehose → S3 | Clickstream pipeline |
| warehouse-service | Java | On-demand | Aurora PostgreSQL | Internal B2B |
| product-import-service | Python | Spot | S3 + SQS | Bulk seller onboarding |

---

## CI/CD flow

```
Developer pushes code
       │
       ▼
GitHub Actions (CI)
  • Build Docker image
  • Run unit tests
  • Trivy vulnerability scan
  • Push image to ECR (ap-south-1)
  • Update image tag in retail-app/services/<name>/values-prod.yaml
  • Commit + push to retail-app repo
       │
       ▼
ArgoCD detects Git change (polls every 3 min)
  • Diffs current cluster state vs desired state in Git
  • Runs helm template → generates manifests
  • Applies diff (rolling update on Deployment)
  • Waits for Deployment rollout to complete
  • Marks sync as Succeeded or Failed
  • Sends Slack notification
```

The developer never runs `kubectl`. They push code — the platform handles the rest.

---

## Security posture

| Layer | Control |
|---|---|
| Network | VPC — data tier has no internet route. Private subnets for all nodes. |
| Node | IMDSv2 required (httpTokens: required). Containers cannot reach IMDS. |
| Pod | SecurityContext: runAsNonRoot, readOnlyRootFilesystem, drop ALL capabilities. |
| Service-to-service | Istio mTLS STRICT. AuthorizationPolicy deny-all + explicit whitelist. |
| Secrets | AWS Secrets Manager via Secrets Store CSI. Never in ConfigMaps or env vars. |
| Container images | Trivy scan in CI. Only ECR (private) — no DockerHub. |
| IAM | EKS Pod Identity per service. Least-privilege per-service roles. |
| Audit | EKS control plane logs (all 5 types) → CloudWatch. VPC Flow Logs → CloudWatch. |
| Deployment gates | ArgoCD sync windows block deploys during peak traffic hours. |
