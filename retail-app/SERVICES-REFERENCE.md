# RetailCorp — Complete Services Reference Guide
# This file is your single source of truth for understanding every service.
# Study this before interviews. Every line here you should be able to explain.

---

## Application Stack Summary

| Language   | Count | Services |
|------------|-------|----------|
| Go         | 14    | catalog, cart, checkout, order, inventory, auth, user-profile, reviews, offers, wishlist, notification, shipping, tracking, returns, analytics-ingestion |
| Java/Maven | 5     | search, payment, pricing, loyalty, warehouse |
| Python/pip | 3     | recommendations, fraud-detection, product-import |
| Node.js/npm| 1     | ui |
| **Total**  | **24**| |

---

## Why these language choices exist (explain this in interviews)

### Go — 14 services
Go is used for services that need to be:
- Fast to start (milliseconds, not seconds like JVM)
- Memory efficient (Go binary uses 50-100MB, JVM uses 512MB minimum)
- Highly concurrent (Go goroutines handle thousands of connections cheaply)
- Compiled to a single binary (easy to containerize, tiny Docker image ~20MB)

**Real companies using Go for microservices:** Uber, Dropbox, Docker, Kubernetes itself, Cloudflare

### Java/Maven — 5 services
Java is used for services that:
- Have complex business logic with many rules (payment processing, pricing engine)
- Need mature ecosystem libraries (Spring Boot, Hibernate, Spring Security)
- Benefit from JVM optimizations for long-running processes
- Are written by larger teams where Spring Boot conventions reduce onboarding time

**Why Maven specifically:** Maven is the industry standard for Java dependency management.
Gradle is an alternative (faster) but Maven is more widely understood across teams.

**Real companies using Java/Spring Boot:** Netflix, Amazon, PayPal, most Indian banks (HDFC, ICICI use Java internally)

### Python — 3 services
Python is used exclusively for ML/AI workloads because:
- PyTorch, TensorFlow, scikit-learn only have first-class Python support
- Data scientists write models in Python — same language means no translation layer
- For non-ML work, Python is too slow and too memory-hungry for microservices

**What Python services do:** Call a SageMaker endpoint (model already deployed), process files,
run batch jobs. They do NOT serve real-time high-traffic requests directly.

### Node.js — 1 service (ui only)
The frontend is React (JavaScript framework). React SSR (Server-Side Rendering) means
the Node.js server renders the initial HTML on the server before sending to the browser.
This improves SEO and initial page load time. Node.js and React share the same language
(JavaScript) so frontend engineers can work on both without switching languages.

---

## Every Service — Full Definition

---

### 1. ui
- **Language:** Node.js 20 (LTS)
- **Framework:** React 18 with Next.js (SSR framework)
- **Build tool:** npm
- **Build command:** `npm run build`
- **Port:** 8080
- **What it does:** The storefront. Users see this. It renders product pages, the homepage,
  cart page, checkout page. It does NOT contain business logic — it calls backend services.
- **Calls:** catalog-service, cart-service, search-service, recommendations-service, auth-service
- **Node type:** Spot (stateless, any instance can serve any request)
- **Replicas:** min 3, max 50 (Diwali/flash sale traffic spikes)
- **Database:** None directly. Redis via auth-service for session validation.
- **Interview point:** "The UI is a Next.js SSR application. We chose SSR over a pure SPA
  because Google cannot index JavaScript-rendered pages well. SSR gives us SEO for product
  pages, which directly affects organic traffic from Google Search."

---

### 2. catalog-service
- **Language:** Go 1.22
- **Framework:** Standard library + Chi router
- **Build tool:** `go build`
- **Build command:** `CGO_ENABLED=0 go build -o server ./cmd/server`
- **Port:** 8080
- **What it does:** CRUD operations for products. Stores product name, description, images,
  category, SKU, attributes (size, color, brand). The source of truth for product data.
- **Calls:** Nothing (it is a leaf service — only called by others)
- **Node type:** Spot
- **Replicas:** min 3, max 40
- **Database:** Aurora MySQL (product data) + ElastiCache Redis (product cache, 5-minute TTL)
- **Why Redis cache:** A product page on a retail site may be loaded 10,000 times per minute
  during a sale. Without cache, every request hits MySQL. With cache, 99% of requests are
  served from Redis in <1ms. MySQL only gets called on cache miss.
- **Interview point:** "Catalog is our most read-heavy service. We implemented a write-through
  cache with Redis. When a product is updated in MySQL, we simultaneously update Redis. TTL
  is 5 minutes as a safety net. This reduced Aurora read replica load by ~90%."

---

### 3. search-service
- **Language:** Java 17
- **Framework:** Spring Boot 3.2
- **Build tool:** Maven 3.9
- **Build command:** `mvn clean package -DskipTests=false`
- **Port:** 8080
- **What it does:** Full-text product search. User types "blue running shoes size 10" →
  search-service queries OpenSearch, applies ranking algorithm, returns sorted results
  with facets (brand, price range, rating). Also handles autocomplete suggestions.
- **Calls:** catalog-service (to enrich results with current stock/price)
- **Node type:** Spot
- **Replicas:** min 2, max 20
- **Database:** AWS OpenSearch Service (managed Elasticsearch)
- **Why Java:** The ranking algorithm and faceting logic is complex. Spring Boot's dependency
  injection, the OpenSearch Java SDK, and mature testing libraries made Java the right choice.
- **Interview point:** "Search is backed by OpenSearch. We index products asynchronously —
  when catalog-service updates a product, it publishes an event to Kafka, and search-service
  consumes it and re-indexes. This decouples the two services — a search indexing failure
  does not affect product updates."

---

### 4. cart-service
- **Language:** Go 1.22
- **Framework:** Standard library + Chi router
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Manages shopping cart for each user session. Add item, remove item,
  update quantity, apply coupon code. Cart data is temporary — it only needs to live until
  checkout. No permanent storage needed.
- **Calls:** catalog-service (to validate product exists and get current price),
  pricing-service (to apply discounts)
- **Node type:** Spot
- **Replicas:** min 2, max 30
- **Database:** ElastiCache Redis only. No SQL database.
  Key: `cart:{user_id}`, Value: JSON of cart items. TTL: 72 hours.
- **Why Redis only:** Cart data is temporary and session-scoped. Using MySQL for carts
  would waste a database connection per request for data that expires anyway. Redis
  handles millions of cart operations per second with sub-millisecond latency.
- **Interview point:** "Cart is entirely Redis-backed. We use Redis hash structures —
  each cart is a hash of product_id → {quantity, price, snapshot}. If Redis goes down,
  users lose their cart. We decided this is acceptable — users can re-add items. Using
  a durable database for temporary cart data is over-engineering."

---

### 5. checkout-service
- **Language:** Go 1.22
- **Framework:** Standard library
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Orchestrates the checkout flow. When user clicks "Place Order":
  1. Validates cart contents (calls cart-service)
  2. Checks stock (calls inventory-service)
  3. Calculates final price (calls pricing-service)
  4. Creates order record (calls order-service)
  5. Initiates payment (calls payment-service)
  6. On payment success: confirms order, publishes order event to Kafka
  7. On payment failure: cancels order, restores inventory reservation
- **Node type:** ON-DEMAND — this is the critical path. Spot interruption mid-checkout
  = failed order = customer complaint.
- **Replicas:** min 3, max 25
- **Database:** None directly. Publishes events to SQS.
- **Interview point:** "Checkout is a saga orchestrator. If payment succeeds but order
  confirmation fails, we have a compensating transaction that refunds the payment. We
  use the outbox pattern — checkout-service writes the order event to a database table
  atomically with the order creation, then a separate process publishes it to Kafka.
  This prevents the dual-write problem."

---

### 6. payment-service
- **Language:** Java 17
- **Framework:** Spring Boot 3.2
- **Build tool:** Maven 3.9
- **Port:** 8080
- **What it does:** Processes payments via Razorpay (UPI, cards, net banking) and
  handles refunds. Maintains a local payment record for audit. PCI-DSS scope —
  this service handles card data.
- **Calls:** Razorpay API (external), fraud-detection-service (pre-auth check)
- **Node type:** ON-DEMAND — payment in progress must not be interrupted by spot termination
- **Replicas:** min 3, max 15
- **Database:** Aurora PostgreSQL (payment records, audit log)
- **Why Java:** PCI-DSS compliance auditors are most familiar with Java security patterns.
  Spring Security, Spring Data JPA for audit trails, mature cryptography libraries.
- **Security:** Razorpay API keys stored in AWS Secrets Manager, mounted via Secrets Store
  CSI Driver. Never in environment variables or ConfigMaps.
- **Interview point:** "Payment-service is PCI-DSS scoped. We enforced this at the network
  layer: Istio AuthorizationPolicy allows only checkout-service to call payment-service.
  The service runs exclusively on on-demand nodes. We do not retry on 5xx responses —
  a failed payment should surface immediately, not silently retry and potentially
  double-charge the customer."

---

### 7. order-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Manages the full order lifecycle after checkout:
  CREATED → CONFIRMED → PROCESSING → SHIPPED → DELIVERED → (RETURNED)
  Provides order history to users. Handles order cancellation within the cancellation window.
- **Calls:** inventory-service (reserve/release stock), notification-service (order updates)
- **Node type:** ON-DEMAND — order data is financial data, must not be lost
- **Replicas:** min 3, max 20
- **Database:** Aurora PostgreSQL (order records)
- **Interview point:** "Order state transitions are event-driven. When payment-service
  confirms payment, it publishes to Kafka. order-service consumes this event and transitions
  the order to CONFIRMED. This means order-service does not need to be called synchronously
  during checkout — it processes asynchronously, reducing checkout latency."

---

### 8. inventory-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Tracks real-time stock levels. Supports two operations:
  - Reserve: temporarily reduce available stock during checkout (prevents overselling)
  - Confirm: permanently deduct stock when order is confirmed
  - Release: restore reserved stock if checkout fails
- **Node type:** ON-DEMAND — stock inconsistency = overselling = customer complaints
- **Replicas:** min 3, max 25
- **Database:** DynamoDB (stock levels per SKU per warehouse)
- **Why DynamoDB:** Stock check happens on every product page and every add-to-cart.
  At peak (Diwali), this is millions of reads per minute. DynamoDB handles this with
  single-digit millisecond latency at any scale. Aurora would need read replicas + connection
  pooling to handle this load.
- **Interview point:** "We use DynamoDB conditional writes for stock reservations.
  `UpdateItem` with `ConditionExpression: available_stock >= :requested_quantity`.
  If two users try to buy the last item simultaneously, DynamoDB's atomic conditional
  write ensures only one succeeds. The other gets a ConditionalCheckFailedException
  which we surface as 'Item out of stock'."

---

### 9. auth-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** User authentication and session management.
  - Login: validates credentials → issues JWT access token (15 min) + refresh token (7 days)
  - Token validation: other services call auth-service to validate JWTs
  - OAuth2: handles Google/Facebook login
  - Logout: adds token to Redis blacklist
- **Node type:** ON-DEMAND — auth failure = nobody can log in = complete platform outage
- **Replicas:** min 3, max 20
- **Database:** Aurora MySQL (user credentials, hashed passwords) + Redis (token blacklist,
  refresh tokens, rate limiting per IP)
- **Interview point:** "We use short-lived JWTs (15 minutes) with refresh tokens stored
  in Redis. This means token revocation is immediate — we add the token to a Redis blacklist.
  With long-lived JWTs, there is no way to invalidate a stolen token until it expires.
  The Redis blacklist solves this at the cost of one Redis lookup per request."

---

### 10. user-profile-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Manages user account data: name, email, phone, saved addresses,
  communication preferences, account settings. Separate from auth — auth handles
  identity, profile handles personal data.
- **Node type:** Spot
- **Replicas:** min 2, max 15
- **Database:** Aurora MySQL

---

### 11. recommendations-service
- **Language:** Python 3.11
- **Framework:** FastAPI (async, high-performance Python web framework)
- **Build tool:** pip + requirements.txt
- **Build command:** `pip install -r requirements.txt`
- **Port:** 8080
- **What it does:** Returns personalised product recommendations.
  "Users who bought this also bought..." and "Recommended for you" sections.
  Calls a SageMaker endpoint that runs a collaborative filtering model.
  Fallback: if SageMaker is slow, returns pre-computed top-10 from Redis.
- **Node type:** Spot
- **Replicas:** min 2, max 20
- **Database:** Redis (pre-computed recommendations cache, refreshed hourly by a batch job)
- **Why Python:** The ML model (collaborative filtering) is built in Python with scikit-learn.
  The service wraps it. Python is non-negotiable for ML inference.
- **Interview point:** "Recommendations has a circuit breaker to SageMaker. If the endpoint
  takes more than 200ms (p99), we fall back to pre-computed Redis recommendations. User
  experience is slightly less personalised but the page still loads fast. We track
  SageMaker latency in Grafana and alert at p95 > 150ms."

---

### 12. reviews-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Product ratings (1-5 stars) and written reviews. Moderation queue —
  reviews go through async moderation (ML-based spam/abuse detection via SQS worker)
  before being published. Aggregate rating calculation per product.
- **Node type:** Spot
- **Replicas:** min 2, max 15
- **Database:** Aurora PostgreSQL

---

### 13. pricing-service
- **Language:** Java 17
- **Framework:** Spring Boot 3.2
- **Build tool:** Maven 3.9
- **Port:** 8080
- **What it does:** Calculates final price for a product for a specific user:
  base price → apply member tier discount (Silver/Gold/Platinum) → apply active offers
  → apply B2B contract pricing → return final price.
  Rules engine has 50+ pricing rules. Java's rule engine libraries (Drools) made
  Java the right choice.
- **Node type:** Spot
- **Replicas:** min 2, max 20
- **Database:** Redis (cached prices per SKU, 1-minute TTL)
- **Interview point:** "Pricing is called on every product page load, every cart update,
  and every checkout. At peak, it handles 50,000 req/sec. We cache computed prices
  in Redis with a 1-minute TTL. The tradeoff: a price change takes up to 1 minute to
  propagate. We decided this is acceptable for most price changes. For flash sale
  price drops, we have a cache-bust API that marketing can call to force immediate
  price refresh."

---

### 14. offers-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Coupon codes, promotional banners, flash sales, buy-X-get-Y offers.
  Validates coupon codes at checkout. Manages offer eligibility rules (new users only,
  minimum order value, specific product categories).
- **Node type:** Spot
- **Replicas:** min 2, max 15
- **Database:** DynamoDB (offers catalogue, coupon codes, usage tracking)

---

### 15. wishlist-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Users save products to wishlists. "Add to wishlist" heart button.
  Supports multiple named wishlists per user. Price drop notifications (publishes to
  notification-service when a wishlisted product's price drops).
- **Node type:** Spot
- **Replicas:** min 2, max 10
- **Database:** DynamoDB

---

### 16. notification-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Multi-channel notification delivery:
  - Email: AWS SES (order confirmation, shipping updates, password reset)
  - SMS: AWS SNS (OTP, delivery alerts)
  - Push: Firebase FCM (app notifications, promotional alerts)
  Consumes events from SQS. Does NOT send synchronously — everything is async.
- **Node type:** Spot
- **Replicas:** min 2, max 20
- **Database:** None directly. SQS as input queue. DynamoDB for notification history.
- **Why async:** Sending an email takes 200-500ms. If order-service called notification-service
  synchronously during checkout, every order would be 500ms slower. Instead, order-service
  publishes to SQS and returns immediately. Notification-service processes the queue
  independently.

---

### 17. shipping-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Shipping rate calculation (which carrier is cheapest/fastest for
  this pincode?), shipping label generation, carrier API integration (Delhivery,
  BlueDart, Ecom Express). Called at checkout for delivery estimate and cost.
- **Node type:** ON-DEMAND — checkout depends on this, spot interruption delays checkout
- **Replicas:** min 2, max 15
- **Database:** Aurora MySQL (carrier contracts, rate cards, pincode serviceability)

---

### 18. tracking-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Real-time shipment tracking. Receives webhooks from Delhivery/BlueDart
  when shipment status changes (picked up, in transit, out for delivery, delivered).
  Users see live tracking on the orders page.
- **Node type:** Spot
- **Replicas:** min 2, max 20
- **Database:** DynamoDB (tracking events per order) + SQS (incoming webhooks queued)

---

### 19. returns-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** Return request lifecycle — user raises return → warehouse approves →
  pickup scheduled → item received → refund initiated. Coordinates with warehouse-service,
  payment-service (refund), inventory-service (restock).
- **Node type:** ON-DEMAND — financial transaction (refund), must not be interrupted
- **Replicas:** min 2, max 10
- **Database:** Aurora PostgreSQL

---

### 20. fraud-detection-service
- **Language:** Python 3.11
- **Framework:** FastAPI
- **Build tool:** pip
- **Port:** 8080
- **What it does:** Real-time fraud scoring on payment attempts and account events.
  Calls a SageMaker endpoint running an XGBoost model trained on historical fraud patterns.
  Returns a fraud score (0.0-1.0). payment-service blocks transactions scoring > 0.8,
  flags for manual review at 0.5-0.8.
- **Node type:** ON-DEMAND — payment path dependency. SageMaker call latency is predictable
  on on-demand, spot interruption mid-scoring could delay payment.
- **Replicas:** min 3, max 15
- **Database:** DynamoDB (fraud signals, device fingerprints)
- **Interview point:** "Fraud detection must complete within 100ms or it blocks checkout.
  We set a hard timeout — if SageMaker takes >80ms, we return a neutral score (0.3) and
  flag the transaction for async review. We log these cases in DynamoDB and a data
  scientist reviews them daily. This balances fraud prevention with checkout speed."

---

### 21. loyalty-service
- **Language:** Java 17
- **Framework:** Spring Boot 3.2
- **Build tool:** Maven 3.9
- **Port:** 8080
- **What it does:** Loyalty points program. Points earned per rupee spent.
  Tier calculation (Silver/Gold/Platinum based on 12-month spend).
  Points redemption at checkout. Points expiry management (points expire after 1 year).
  Transaction history. Complex business rules made Java appropriate.
- **Node type:** Spot
- **Replicas:** min 2, max 15
- **Database:** Aurora PostgreSQL (points ledger, tier history)

---

### 22. analytics-ingestion-service
- **Language:** Go 1.22
- **Build tool:** `go build`
- **Port:** 8080
- **What it does:** High-throughput event ingestion. Receives clickstream events from
  the UI (page views, product clicks, add-to-cart events, search queries) and ships
  them to Kinesis Data Firehose → S3. Data team runs Athena queries on S3 for analytics.
  Handles 100,000+ events/second during peak.
- **Node type:** Spot (stateless event forwarder — spot interruption loses at most a few
  seconds of events, acceptable for analytics)
- **Replicas:** min 3, max 40
- **Database:** None. Kinesis Firehose only.
- **Why Go:** At 100k events/sec, Go's goroutine model handles concurrent connections
  with minimal memory. A Python equivalent would need 10x the nodes.

---

### 23. warehouse-service
- **Language:** Java 17
- **Framework:** Spring Boot 3.2
- **Build tool:** Maven 3.9
- **Port:** 8080
- **What it does:** Internal service (not user-facing). Warehouse management:
  slot allocation, pick list generation, packing instructions, dispatch confirmation.
  Used by warehouse staff via an internal admin UI. Complex operational workflows
  made Java/Spring appropriate.
- **Node type:** ON-DEMAND (business-critical operations, internal SLA)
- **Replicas:** min 2, max 10
- **Database:** Aurora PostgreSQL

---

### 24. product-import-service
- **Language:** Python 3.11
- **Framework:** FastAPI
- **Build tool:** pip
- **Port:** 8080
- **What it does:** Seller/vendor product onboarding. Sellers upload Excel/CSV files
  to S3. product-import-service picks up the file from SQS (S3 event notification),
  parses it, validates each row (required fields, valid categories, image URLs reachable),
  transforms to catalog format, and publishes to catalog-service.
  Python's pandas library makes file parsing natural.
- **Node type:** Spot (batch processing — spot interruption just re-queues the message)
- **Replicas:** min 1, max 10
- **Database:** S3 (input files, error reports) + SQS (job queue)
- **Interview point:** "Product import is idempotent. Each import job has a unique ID.
  If the pod is interrupted mid-processing (spot termination), the SQS message becomes
  visible again after the visibility timeout. The next pod picks it up and processes
  from scratch. We designed the import to be safe to run multiple times for the same file."

---

## Build tool quick reference

### Go
```bash
# Download dependencies
go mod download

# Build binary
CGO_ENABLED=0 GOOS=linux go build -ldflags="-w -s" -o server ./cmd/server

# Run tests
go test ./... -v -race

# Docker image size: ~20MB (distroless base)
```

### Java / Maven
```bash
# Download dependencies (CI cache layer)
mvn dependency:go-offline -B

# Build + test
mvn clean package -B --no-transfer-progress

# Run tests only
mvn test -B

# Skip tests (only for hotfix, never for main branch)
mvn package -DskipTests=true

# Docker image size: ~200MB (JRE base)
```

### Python / pip
```bash
# Install dependencies
pip install -r requirements.txt --no-cache-dir

# Run tests
pytest tests/ -v --tb=short

# Start server (FastAPI via uvicorn)
uvicorn main:app --host 0.0.0.0 --port 8080 --workers 4

# Docker image size: ~200MB (python:3.11-slim base)
```

### Node.js / npm
```bash
# Install dependencies
npm ci  # ci = clean install, uses package-lock.json exactly (reproducible)

# Build Next.js app
npm run build

# Run tests
npm test -- --watchAll=false

# Start server
npm start

# Docker image size: ~150MB (node:20-alpine base)
```

---

## Service dependency map (what calls what)

```
Internet
  └── ui
        ├── catalog-service  ──► Aurora MySQL
        │                    ──► Redis (cache)
        ├── search-service   ──► OpenSearch
        │                    ──► catalog-service (enrich results)
        ├── cart-service     ──► Redis
        │                    ──► catalog-service (validate product)
        │                    ──► pricing-service
        ├── auth-service     ──► Aurora MySQL
        │                    ──► Redis (token blacklist)
        ├── recommendations  ──► SageMaker endpoint
        │                    ──► Redis (fallback cache)
        └── user-profile     ──► Aurora MySQL

checkout-service (triggered by user clicking "Place Order")
  ├── cart-service (read cart)
  ├── inventory-service  ──► DynamoDB (reserve stock)
  ├── pricing-service    ──► Redis
  ├── order-service      ──► Aurora PostgreSQL
  ├── payment-service
  │     ├── fraud-detection  ──► SageMaker
  │     └── Razorpay API (external)
  └── SQS (publish order event)
        ├── notification-service  ──► SES / SNS / FCM
        ├── loyalty-service       ──► Aurora PostgreSQL (award points)
        └── analytics-ingestion   ──► Kinesis Firehose ──► S3

order-service (async, consumes Kafka)
  └── shipping-service
        └── Delhivery/BlueDart API (external)
              └── tracking-service (receives webhooks back)
                    └── DynamoDB + SQS

returns-service
  ├── warehouse-service  ──► Aurora PostgreSQL
  ├── inventory-service  ──► DynamoDB (restock)
  └── payment-service    (refund)

product-import-service
  └── S3 (read file)
      └── catalog-service (publish products)
```

---

## Istio mTLS — which services need AuthorizationPolicy

| Service | Who can call it | Business reason |
|---|---|---|
| payment-service | checkout-service ONLY | PCI-DSS — no other service should touch payment |
| fraud-detection-service | payment-service ONLY | Fraud score is part of payment flow |
| order-service | checkout-service, returns-service | Only these create/modify orders |
| inventory-service | checkout-service, order-service, returns-service, warehouse-service | Stock reservation is controlled |
| auth-service | ui, all services that need token validation | Identity is cross-cutting |
| warehouse-service | order-service, returns-service | Internal B2B — no customer-facing access |
| analytics-ingestion | ui, all services | Read-only write endpoint, low security risk |

---

## Node placement decision logic

**ON-DEMAND — use when:**
- Service is in the checkout/payment path (spot interruption = failed transaction)
- Service manages financial data (payment, order, returns)
- Service is a hard dependency for checkout (inventory, auth)
- Spot interruption mid-operation causes data inconsistency

**SPOT — use when:**
- Service is stateless (any request can go to any pod)
- Multiple replicas exist (losing 1 pod means other replicas continue)
- Requests are idempotent (safe to retry if pod dies)
- Not in the synchronous payment path

---

## SLO targets per service tier (what to quote in interviews)

| Tier | Services | Availability target | Latency p99 |
|---|---|---|---|
| Payment-critical | payment, checkout, auth | 99.99% | < 500ms |
| Order-critical | order, inventory, fraud-detection | 99.95% | < 200ms |
| Core user journey | ui, catalog, cart, search | 99.9% | < 300ms |
| Supporting | recommendations, reviews, pricing, offers | 99.5% | < 500ms |
| Async/batch | notification, analytics-ingestion, product-import | 99.0% | N/A (async) |
