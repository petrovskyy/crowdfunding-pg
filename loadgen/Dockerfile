# Multi-stage Gatling image. Builds the simulation, then runs it.
# Configuration is via env vars read by OrderSimulation.java at runtime.

FROM eclipse-temurin:21-jdk AS build

WORKDIR /loadgen

# Pull the wrapper / project skeleton in. We don't ship a wrapper — instead use
# an installed gradle in the build stage to avoid shipping a binary tree.
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl unzip ca-certificates \
 && rm -rf /var/lib/apt/lists/*

ARG GRADLE_VERSION=8.10.2
RUN curl -fsSL "https://services.gradle.org/distributions/gradle-${GRADLE_VERSION}-bin.zip" -o /tmp/gradle.zip \
 && unzip -q /tmp/gradle.zip -d /opt \
 && rm /tmp/gradle.zip
ENV PATH="/opt/gradle-${GRADLE_VERSION}/bin:${PATH}"

COPY settings.gradle.kts build.gradle.kts ./
COPY src ./src

# Resolve dependencies up front so iterative rebuilds of the simulation source
# don't re-download Gatling.
RUN gradle --no-daemon dependencies > /dev/null 2>&1 || true
RUN gradle --no-daemon compileGatlingJava

# ---------------------------------------------------------------------------
# Runtime stage
# ---------------------------------------------------------------------------
# JDK (not JRE) — Gradle's toolchain check at `gatlingRun` time rejects a JRE.
FROM eclipse-temurin:21-jdk

WORKDIR /loadgen

# Ship the entire build tree (gradle home + project) so we can invoke the
# gatlingRun task at container start with the configured env. Simpler than
# extracting the staged sim jar.
COPY --from=build /opt/gradle-8.10.2 /opt/gradle-8.10.2
COPY --from=build /root/.gradle /root/.gradle
COPY --from=build /loadgen /loadgen
ENV PATH="/opt/gradle-8.10.2/bin:${PATH}"

# Where Gatling drops its HTML report.
ENV GATLING_RESULTS_FOLDER=/results

VOLUME ["/results"]

ENTRYPOINT ["/bin/sh", "-c", "\
  set -e; \
  mkdir -p \"$GATLING_RESULTS_FOLDER\"; \
  gradle --no-daemon gatlingRun --simulation=dev.pgskip.loadgen.OrderSimulation; \
  rc=$?; \
  if [ -d /loadgen/build/reports/gatling ]; then \
    cp -r /loadgen/build/reports/gatling/. \"$GATLING_RESULTS_FOLDER\"/; \
  fi; \
  exit $rc \
"]
