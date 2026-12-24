# Interview Talking Points — RetailCorp Platform

This document maps every common interview question to a specific, concrete answer
drawn from this project. Use these exact examples.

---

## "Tell me about your most complex infrastructure project."

**Answer:**
"At RetailCorp I owned the platform engineering layer for a 22-service e-commerce
platform running on AWS EKS in Mumbai (ap-south-1). The platform handles order processing,
payments via Razorpay and UPI, real-time inventory, and an ML recommendations engine.

I designed and built three things: the AWS infrastructure in Terraform, the Kubernetes
delivery platform using ArgoCD GitOps, and the observability stack. The interesting challenges
were around reliability — the platform needed to handle Diwali-scale traffic spikes while
keeping costs down, so I implemented Karpenter with Spot instances for stateless services
and reserved On-demand for the payment path where a spot interruption mid-transaction would
cause a double-charge."

---

## "Walk me through your VPC design."

**Answer:**
"Three-tier VPC in ap-south-1 across three AZs. Public tier for ALBs and NAT Gateways —
no pods or nodes there. App-private tier for EKS worker nodes and all pods. Data-private
tier for RDS Aurora, ElastiCache Redis, and MSK Kafka — that tier has no outbound internet
route at all. Even if an application pod was compromised and tried to exfiltrate data,
the network layer would drop the packets before they left the data tier.

The important production decision was per-AZ NAT Gateways. A single NAT Gateway is a single
point of failure — if its AZ goes down, all app-tier pods across all AZs lose outbound internet
simultaneously. Per-AZ NAT Gateways contain the blast radius to one AZ. Each AZ also gets its
own private route table pointing to its own NAT, so there are no cross-AZ routing costs.

VPC Flow Logs go to CloudWatch with 90-day retention for security auditing and compliance."

---

## "How did you implement auto-scaling?"

**Answer:**
"Two layers. Karpenter handles node-level scaling, HPA handles pod-level.

For Karpenter I configured two NodePools: spot and on-demand. The spot pool uses m6i, c6i, m5,
c5 families — four instance families deliberately, because Karpenter picks from multiple capacity
pools. If m6i.xlarge spot is exhausted in one AZ, it tries c6i.xlarge or m5.xlarge automatically.
This reduces interruption risk significantly compared to a single instance type.

I explicitly avoided t3 and t3a burstable instances even though they're cheaper. Under sustained
load — which production always has — they throttle to 20% of baseline CPU when credits run out.
Production services need predictable CPU.

The spot pool handles all stateless services: UI, catalog, search, cart, recommendations.
The on-demand pool is exclusively for the payment path — payment-service, checkout-service,
order-service, auth-service, fraud-detection. A spot interruption on payment mid-transaction
could cause a double-charge.

For pod-level, HPA scales on both CPU (70% target) and memory (80% target) with asymmetric
behavior: scale up fast (add 4 pods per 60 seconds), scale down slow (remove 1 pod per 60 seconds,
5-minute stabilization window). This handles flash sale spikes without flapping.

I also set consolidateAfter to 5 minutes in Karpenter — the original course material had 30 seconds
which is too aggressive. It was terminating nodes mid-rollout during brief traffic lulls."

---

## "Explain how Istio works in your setup."

**Answer:**
"Istio injects an Envoy sidecar proxy into every pod automatically via a mutating webhook,
controlled by the istio-injection label on the retail namespace. All pod-to-pod traffic flows
through these proxies — the application never makes a raw TCP connection to another service,
it always goes through its local Envoy.

I enforced STRICT mTLS cluster-wide with a single PeerAuthentication resource in istio-system.
STRICT means plain-text connections are rejected — every sidecar must present a valid X.509
certificate signed by Istio's CA, rotated every 24 hours automatically. This gives us encrypted
and authenticated service-to-service communication with no application code changes.

On top of that, AuthorizationPolicy adds service-level RBAC. The default is deny-all in the
retail namespace, then explicit allow rules per pair. Payment-service only accepts connections
from checkout-service. If the catalog-service pod is compromised and tries to call payment-service
directly, Istio drops the connection before it reaches the payment pod.

For traffic management, the payment VirtualService has no 5xx retries — if a payment fails,
it should surface immediately, not silently retry and potentially double-charge. The catalog
VirtualService runs a canary with 95/5 traffic split so we can test a new version on 5% of
traffic before promoting.

The IngressGateway is exposed via NLB, not ALB, because we need L4 TCP pass-through so Istio
terminates TLS itself inside the cluster. ALB would terminate TLS before Istio and we'd lose
end-to-end mTLS visibility."

---

## "How does your CI/CD pipeline work?"

**Answer:**
"Two separate concerns: CI builds images, CD deploys them. They're decoupled.

GitHub Actions handles CI. On every merge to main, it builds the Docker image, runs unit tests,
runs a Trivy vulnerability scan, and pushes to ECR in ap-south-1. If Trivy finds a CRITICAL CVE,
the build fails. After a successful push, the pipeline updates the image tag in the Helm values
file in the retail-app repo and commits it.

ArgoCD handles CD. It polls Git every three minutes. When it detects the values file changed,
it diffs the current cluster state against the desired state, runs helm template to generate
the new manifests, and applies the diff. It waits for the rolling update to complete — if the
new pods don't become Ready within the timeout, it marks the sync as Failed and sends a Slack alert.

The key design choice is that developers never run kubectl in production. They push code, the
pipeline handles the rest. If something goes wrong, the rollback is a Git revert — ArgoCD syncs
the reverted state within three minutes.

ArgoCD AppProjects scope what each team can deploy. The retail team can only deploy to the retail
namespace. They cannot accidentally push into kube-system or observability namespaces. And sync
windows block deployments during IST 18:30–20:30 on weekdays — our highest-traffic window."

---

## "How do you handle observability?"

**Answer:**
"Four pillars: metrics, logs, traces, and AWS-native signals.

Metrics: kube-prometheus-stack gives us Prometheus plus Grafana plus AlertManager in one Helm
chart. Istio sidecars automatically expose RED metrics — request rate, error rate, duration —
for every service without any instrumentation. We get service-level dashboards for all 22
services without touching application code. AlertManager routes critical alerts to PagerDuty
on-call and warnings to Slack.

Logs: Fluent Bit runs as a DaemonSet on every node, reads container logs, enriches them with
Kubernetes metadata, and ships to Loki. Loki stores them in S3 with 90-day retention. We chose
Loki over Elasticsearch because Loki indexes only labels — namespace, pod, container — not log
content. This makes it dramatically cheaper and faster to ingest at scale.

Traces: Istio sidecars emit spans to the OpenTelemetry Collector in Zipkin format. The OTel
Collector fans out to Tempo for storage and AWS X-Ray for visibility in the AWS Console. Tempo
stores in S3. When a request is slow, Grafana shows a waterfall trace of every microservice hop
with latency per service.

The key design is that all three signals live in Grafana with cross-signal linking. When an alert
fires on payment-service latency, I click through the metric to the trace, then from the trace
to the logs for that specific request. No context switching between tools."

---

## "How did you secure the platform?"

**Answer:**
"Defense in depth — multiple independent layers.

Network layer: data tier has no internet route. App tier nodes are in private subnets — the
only inbound path is through the NLB or ALB. VPC Flow Logs capture all traffic metadata.

Node layer: IMDSv2 enforced on all Karpenter-provisioned nodes. The hop limit is set to 1,
meaning containers cannot reach the IMDS endpoint at all — only the host EC2 instance can.
This prevents a compromised pod from stealing instance IAM credentials via the metadata service.

Pod layer: every pod runs with readOnlyRootFilesystem, runAsNonRoot, and all Linux capabilities
dropped. Pods cannot write to their own filesystem except mounted volumes.

Service-to-service: Istio mTLS STRICT plus AuthorizationPolicy deny-all with explicit whitelists.
No pod can call another pod without an explicit allow rule.

Secrets: nothing in ConfigMaps or environment variables from plain values. All secrets come from
AWS Secrets Manager via the Secrets Store CSI driver, mounted as files in the container.

IAM: EKS Pod Identity — each service has its own IAM role with only the permissions it needs.
Payment-service can read Secrets Manager. Inventory-service can read DynamoDB. Search-service
can write S3. No wildcard permissions, no shared roles.

Images: Trivy scans every image in CI. Only ECR — no DockerHub pulls in production. The
imagePullPolicy is Always so we never run a cached stale image."

---

## "What would you do differently or improve?"

**Good answers to show depth:**

1. "I'd add a service mesh egress gateway to control and audit all outbound calls from pods to
   external APIs. Right now outbound goes through NAT Gateway — we can see the source IP but not
   which service made the call. An Istio egress gateway with ServiceEntry resources would give us
   explicit whitelisting of external endpoints and per-service audit trails."

2. "For the data tier, I'd add VPC Endpoints for DynamoDB and S3. Right now DynamoDB calls go
   through the NAT Gateway, incurring both NAT and data transfer costs. VPC Endpoints route that
   traffic within the AWS network — no NAT, no cost per GB, and the traffic never leaves AWS."

3. "I'd implement Karpenter drift detection to automatically replace nodes that are running on
   outdated AMIs. Right now node OS updates require manual EC2NodeClass AMI updates. Karpenter
   has a Drift feature that detects when a running node's AMI differs from the NodeClass and
   gracefully replaces it."

4. "For multi-region, I'd implement active-passive failover to ap-southeast-1 (Singapore) for
   disaster recovery. Aurora Global Database handles cross-region replication with sub-second
   RPO. The EKS cluster in Singapore would be a cold standby promoted via Route53 failover."

---

## Numbers to remember

| Metric | Value |
|---|---|
| Region | ap-south-1 (Mumbai) |
| Availability Zones | 3 (a, b, c) |
| VPC CIDR | 10.10.0.0/16 |
| App subnet size | /22 per AZ (1,024 IPs) |
| Data subnet size | /24 per AZ (256 IPs) |
| EKS version | 1.30 |
| System nodes | 2× m6i.xlarge (always on-demand) |
| Karpenter ondemand limit | 200 vCPU |
| Karpenter spot limit | 400 vCPU |
| Spot savings | 60–70% vs on-demand |
| Total microservices | 22 (+ 2 internal: warehouse, product-import) |
| Services on spot | 14 |
| Services on on-demand | 8 |
| VPC Flow Log retention | 90 days |
| Log retention (Loki/S3) | 90 days |
| Trace retention (Tempo/S3) | 30 days |
| Istio mTLS cert rotation | 24 hours (automatic) |
| ArgoCD sync interval | 3 minutes |
| HPA scale-up | +4 pods per 60s |
| HPA scale-down | -1 pod per 60s, 5-min window |
| Karpenter consolidateAfter | 5 minutes |
