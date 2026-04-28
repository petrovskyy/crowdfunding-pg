FROM postgres:16

# pg_wait_sampling: required for attributing LWLock:LockManager waits to
# specific queryids (see docs/db-design-spec.md §7.4). The official postgres:16
# image is Debian Bookworm with pgdg apt sources already configured.
RUN apt-get update \
 && apt-get install -y --no-install-recommends postgresql-16-pg-wait-sampling \
 && rm -rf /var/lib/apt/lists/*
