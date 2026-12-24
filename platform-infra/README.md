# RetailCorp Platform Infrastructure

Terraform for the full AWS production platform in `ap-south-1` (Mumbai).

## Repository layout

```
platform-infra/
├── terraform/
│   ├── modules/              # Reusable modules — VPC, EKS, Karpenter, Istio, ArgoCD, Observability
│   └── envs/
│       └── ap-south-1/
│           └── prod/
│               ├── vpc/          # Apply first
│               ├── eks/          # Apply second
│               ├── karpenter/    # Apply third
│               ├── istio/        # Apply fourth
│               ├── argocd/       # Apply fifth
│               └── observability/ # Apply sixth
├── karpenter-manifests/      # EC2NodeClass + NodePool — applied after Karpenter is running
└── istio-manifests/          # Gateway, PeerAuth, VirtualServices, DestinationRules, AuthPolicy
```

## Deployment order

Each environment directory is a separate Terraform root module with its own remote state.
They must be applied in order because later modules read earlier modules' state via
`terraform_remote_state`.

```
1. vpc          → creates VPC, subnets, NAT GWs, Flow Logs
2. eks          → creates EKS cluster, system node group, all addons
3. karpenter    → creates Karpenter IAM, SQS, EventBridge, Helm install
4. istio        → creates Istio Helm releases, namespaces
5. argocd       → creates ArgoCD Helm release, ALB Ingress
6. observability → creates Prometheus stack, Loki, Tempo, OTel Collector
```

After step 3, apply Karpenter manifests:
```bash
kubectl apply -f karpenter-manifests/ec2nodeclass.yaml
kubectl apply -f karpenter-manifests/nodepool-ondemand.yaml
kubectl apply -f karpenter-manifests/nodepool-spot.yaml
```

After step 4, apply Istio mesh config:
```bash
kubectl apply -f istio-manifests/peer-authentication.yaml
kubectl apply -f istio-manifests/gateway.yaml
kubectl apply -f istio-manifests/authorization-policy.yaml
kubectl apply -f istio-manifests/virtual-services/
kubectl apply -f istio-manifests/destination-rules/
```

Bootstrap GitOps (run once after step 5):
```bash
kubectl apply -n argocd -f ../platform-gitops/apps/root-app.yaml
```
After this, ArgoCD manages all further deployments.

## Remote state backend

All state lives in S3 with DynamoDB locking:
- **Bucket:** `retailcorp-terraform-state-ap-south-1`
- **DynamoDB table:** `retailcorp-terraform-locks`
- **Encryption:** AES-256 at rest

The bucket and DynamoDB table are bootstrapped once manually before first `terraform init`.
