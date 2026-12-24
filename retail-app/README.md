# RetailCorp Application — Helm Charts

Helm charts for all 22 RetailCorp microservices.

## Repository layout

```
retail-app/
├── charts/
│   └── service-template/     # Shared library chart — Deployment, HPA, PDB, Service, SA templates
└── services/
    ├── ui/
    ├── catalog-service/
    ├── search-service/
    ├── cart-service/
    ├── checkout-service/
    ├── payment-service/
    ├── order-service/
    ├── inventory-service/
    ├── auth-service/
    ├── user-profile-service/
    ├── recommendations-service/
    ├── reviews-service/
    ├── pricing-service/
    ├── offers-service/
    ├── wishlist-service/
    ├── notification-service/
    ├── shipping-service/
    ├── tracking-service/
    ├── returns-service/
    ├── fraud-detection-service/
    ├── loyalty-service/
    ├── analytics-ingestion-service/
    ├── warehouse-service/
    └── product-import-service/
```

## Service chart structure

Every service chart contains three files:
- `Chart.yaml` — name, version, dependency on service-template
- `values.yaml` — service-specific values (resources, replicas, env vars, probes)
- `templates/all.yaml` — calls all library templates

No service has its own Deployment/HPA YAML. All Kubernetes resources are generated
by the shared library chart. This means:
- Bug fixes to Deployment structure (security context, topology spread, etc.) are made once in service-template
- All 22 services pick up the fix on next sync — no PR per service needed

## Node placement

| Capacity type | Services |
|---|---|
| On-demand | payment, checkout, order, inventory, auth, shipping, returns, fraud-detection, warehouse |
| Spot | ui, catalog, search, cart, recommendations, reviews, pricing, offers, wishlist, notification, tracking, loyalty, analytics-ingestion, product-import |

On-demand placement is enforced via `nodeSelector` in the Deployment spec using
the `billing/capacity-type: on-demand` label that Karpenter sets on provisioned nodes.
