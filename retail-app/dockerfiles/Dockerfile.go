# ==============================================================================
# MULTI-STAGE DOCKERFILE — Go services
# Used by: catalog-service, cart-service, checkout-service, order-service,
#          inventory-service, auth-service, user-profile-service, reviews-service,
#          offers-service, wishlist-service, notification-service, shipping-service,
#          tracking-service, returns-service, analytics-ingestion-service
#
# WHY MULTI-STAGE:
#   Stage 1 (builder): has Go compiler, all build tools, source code — ~800MB
#   Stage 2 (runtime): has only the compiled binary — ~20MB final image
#   The final image has NO compiler, NO source code, NO build tools.
#   An attacker who gets into the container cannot recompile or modify code.
#
# DISTROLESS BASE:
#   gcr.io/distroless/static-debian12 has NO shell, NO package manager, NO utilities.
#   Cannot exec into it. Cannot run bash. Massively reduces attack surface.
#   Trivy finds near-zero CVEs on distroless images.
# ==============================================================================

# ── STAGE 1: BUILD ────────────────────────────────────────────────────────────
FROM golang:1.22-alpine AS builder

# Install ca-certificates — needed for HTTPS calls to AWS APIs inside the binary
RUN apk add --no-cache ca-certificates git

WORKDIR /app

# Copy dependency files first — Docker layer cache means this only re-runs
# when go.mod/go.sum change, not on every code change. Faster builds.
COPY go.mod go.sum ./
RUN go mod download

# Copy source code and build
COPY . .

# CGO_ENABLED=0  → pure Go binary, no C lib dependencies (required for distroless)
# GOOS=linux     → compile for Linux even if building on Mac/Windows
# -ldflags="-w -s" → strip debug symbols → smaller binary
RUN CGO_ENABLED=0 GOOS=linux go build \
    -ldflags="-w -s" \
    -o /app/server \
    ./cmd/server

# ── STAGE 2: RUNTIME ──────────────────────────────────────────────────────────
FROM gcr.io/distroless/static-debian12:nonroot

# Copy only the binary from the builder stage
COPY --from=builder /app/server /server

# Copy CA certificates so the binary can make HTTPS calls
COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/

# nonroot user (UID 65532) — never run as root in production
USER nonroot:nonroot

# Document the port — does NOT publish it (Kubernetes does that)
EXPOSE 8080

# Health check — Kubernetes liveness/readiness probes handle this,
# but Docker health check is useful for local testing
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
    CMD ["/server", "-healthcheck"] || exit 1

ENTRYPOINT ["/server"]
