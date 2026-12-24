# ==============================================================================
# MULTI-STAGE DOCKERFILE — Java / Maven services (Spring Boot)
# Used by: search-service, payment-service, pricing-service,
#          loyalty-service, warehouse-service
#
# WHY ECLIPSE TEMURIN (not openjdk):
#   Eclipse Temurin is the production-grade OpenJDK distribution from Adoptium.
#   It has LTS support, security patches, and is what AWS Corretto is based on.
#   openjdk Docker images are deprecated and no longer updated.
#
# JRE NOT JDK IN RUNTIME:
#   JDK (600MB+) contains compiler, debugger, profiler tools.
#   JRE (200MB) contains only what's needed to RUN Java.
#   Production containers ship JRE. Never JDK.
#
# SPRING BOOT LAYERED JAR:
#   Spring Boot 2.3+ supports layered JARs. We extract layers so Docker
#   can cache the dependencies layer separately from the app code layer.
#   On a typical code-only change (no dependency change), 90% of the image
#   layers are served from cache. Build goes from 4 minutes to 30 seconds.
# ==============================================================================

# ── STAGE 1: DEPENDENCY DOWNLOAD ──────────────────────────────────────────────
FROM eclipse-temurin:17-jdk-alpine AS deps

WORKDIR /build

# Copy only pom.xml first — download dependencies without source code
# If source code changes but pom.xml does not, this layer is cached
COPY pom.xml .
RUN mvn dependency:go-offline -B --no-transfer-progress

# ── STAGE 2: BUILD + TEST ──────────────────────────────────────────────────────
FROM eclipse-temurin:17-jdk-alpine AS builder

WORKDIR /build

# Reuse the downloaded dependencies from stage 1
COPY --from=deps /root/.m2 /root/.m2
COPY . .

# -DskipTests=false → run unit tests during build (fail fast on broken code)
# -B → batch mode (no interactive prompts, clean output for CI logs)
# --no-transfer-progress → suppress download progress spam in CI logs
RUN mvn clean package -B --no-transfer-progress \
    -DskipTests=false

# Extract Spring Boot layered JAR into separate Docker layers
# Layers: dependencies → spring-boot-loader → snapshot-dependencies → application
# This means application code changes only rebuild the last (smallest) layer
RUN java -Djarmode=layertools -jar target/*.jar extract --destination /build/extracted

# ── STAGE 3: RUNTIME ──────────────────────────────────────────────────────────
FROM eclipse-temurin:17-jre-alpine AS runtime

# Create non-root user — Spring Boot does not need root
RUN addgroup -S appgroup && adduser -S appuser -G appgroup

WORKDIR /app

# Copy layers in order of least-to-most likely to change
# Docker caches each COPY as a separate layer
COPY --from=builder /build/extracted/dependencies/          ./
COPY --from=builder /build/extracted/spring-boot-loader/    ./
COPY --from=builder /build/extracted/snapshot-dependencies/ ./
COPY --from=builder /build/extracted/application/           ./

USER appuser:appgroup

EXPOSE 8080

# JVM flags:
# -XX:+UseContainerSupport  → JVM reads cgroup limits (K8s resource limits) correctly
# -XX:MaxRAMPercentage=75.0 → use 75% of container memory limit for heap
# -XX:+UseG1GC              → G1 garbage collector — best for low-latency services
# -Djava.security.egd      → faster entropy source (avoids startup delays in containers)
ENV JAVA_OPTS="-XX:+UseContainerSupport \
               -XX:MaxRAMPercentage=75.0 \
               -XX:+UseG1GC \
               -Djava.security.egd=file:/dev/./urandom"

ENTRYPOINT ["sh", "-c", "java $JAVA_OPTS org.springframework.boot.loader.JarLauncher"]
