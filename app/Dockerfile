# syntax=docker/dockerfile:1.6
# Multi-stage build for pgskip-app.
# Stage 1: Gradle 8.10 + JDK 21 builds the bootJar.
# Stage 2: Temurin 21 JRE runtime, non-root user, G1 tuned for low pause.

FROM gradle:8.10-jdk21 AS build
WORKDIR /work
# Cache dependencies in a dedicated layer.
COPY settings.gradle.kts build.gradle.kts gradle.properties ./
RUN gradle --no-daemon --console=plain dependencies > /dev/null 2>&1 || true

COPY src ./src
RUN gradle --no-daemon --console=plain bootJar -x test

FROM eclipse-temurin:21-jre-jammy AS runtime
RUN groupadd --system --gid 1001 pgskip && \
    useradd  --system --uid 1001 --gid pgskip --home /app --shell /usr/sbin/nologin pgskip
WORKDIR /app
COPY --from=build /work/build/libs/app.jar /app/app.jar

# JVM tuning. G1 is default on 21; explicit pause target + sane heap. The harness controls
# absolute memory limits via container resources; JAVA_OPTS lets the run script override
# without rebuilding. MaxRAMPercentage is the canonical container-aware sizing pattern.
ENV JAVA_OPTS="-XX:+UseG1GC \
               -XX:MaxGCPauseMillis=50 \
               -XX:+ParallelRefProcEnabled \
               -XX:+AlwaysPreTouch \
               -XX:InitialRAMPercentage=60 \
               -XX:MaxRAMPercentage=75 \
               -XX:+ExitOnOutOfMemoryError \
               -Djava.security.egd=file:/dev/./urandom"

USER pgskip:pgskip
EXPOSE 8080

# JAVA_OPTS is read at exec-time so callers can override per test run. Env vars
# (PGSKIP_DB_HOST etc.) are passed through unchanged.
ENTRYPOINT ["sh", "-c", "exec java $JAVA_OPTS -jar /app/app.jar"]
