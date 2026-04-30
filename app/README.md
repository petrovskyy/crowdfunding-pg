# pgskip-app

Spring Boot 3.3 / Java 21 reservation API for the pg-skip load-test study. Implements
all three reservation paths behind one HTTP contract:

* `single` — Design 1, per-share rows + `SELECT … FOR UPDATE SKIP LOCKED LIMIT K`.
* `partitioned` — Design 2, N partition counters + multi-partition ring-walk.
* `single-counter` — Design 3, one offerings row + orders ledger.

Switch at runtime per request via `X-Design`, or set the default with `PGSKIP_DESIGN`.

See `/docs/contract.md` for the API contract and `/docs/db-design-spec.md` for schema
and protocol details.

## Build and run

The Gradle wrapper jar (`gradle/wrapper/gradle-wrapper.jar`) is intentionally not
checked in. Materialise it once with a system Gradle, then use `./gradlew`:

```bash
gradle wrapper --gradle-version 8.10.2     # one-time
./gradlew bootJar                          # produces build/libs/app.jar
./gradlew test                             # Testcontainers-driven IT, < 90s
```

The Docker build does **not** need the wrapper jar; it uses the `gradle:8.10-jdk21`
image as a build stage:

```bash
docker build -t pgskip-app:dev .
```

Run against a local DB:

```bash
PGSKIP_DB_HOST=localhost PGSKIP_DB_PORT=6432 PGSKIP_DESIGN=single \
  java -jar build/libs/app.jar
```

## Configuration

Environment variables (defaults in `application.yml`, all per `/docs/contract.md`):

| Var | Default |
|---|---|
| `PGSKIP_DESIGN` | `single` |
| `PGSKIP_PARTITION_COUNT` | `128` |
| `PGSKIP_DB_HOST` | `pgbouncer` |
| `PGSKIP_DB_PORT` | `6432` |
| `PGSKIP_DB_NAME` | `pgskip` |
| `PGSKIP_DB_USER` | `pgskip` |
| `PGSKIP_DB_PASS` | `pgskip` |
| `PGSKIP_HIKARI_MAX` | `30` |
| `PGSKIP_FLYWAY_LOCATIONS` | `filesystem:/app/db/migrations` |
| `PGSKIP_LOG_LEVEL` | `INFO` |

## Endpoints

- `POST /orders` — create or replay a reservation (see contract)
- `GET /healthz` — liveness, no DB
- `GET /readyz` — readiness, runs `SELECT 1`
- `GET /actuator/prometheus` — Micrometer metrics

## Notes

- Flyway is pointed at the repo's `db/migrations` directory by default; SQL is single-
  source-of-truth and never duplicated into `src/main/resources`.
- `prepareThreshold` is left at the pgjdbc default; the harness runs pgbouncer 1.22+
  with `max_prepared_statements>0`, which preserves server-side prepares.
- Virtual threads are explicitly disabled (`spring.threads.virtual.enabled=false`)
  for measurement consistency.
