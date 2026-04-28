# Phase 0 contract

This is the single source of truth for ports, credentials, and the order API contract. The Spring Boot app, the Docker Compose harness, the load generator, and the observability collector all read from this document.

## Network & credentials (Docker Compose internal)

| Service | Host (in compose) | Port | Notes |
|---|---|---|---|
| Postgres | `postgres` | 5432 | image `postgres:16`, tuning conf mounted, postgresql_conf override |
| pgbouncer | `pgbouncer` | 6432 | transaction pooling mode, talks to `postgres:5432` |
| app | `app` | 8080 | Spring Boot, connects via `jdbc:postgresql://pgbouncer:6432/pgskip` |
| loadgen | `loadgen` | — | Gatling, runs as one-shot container against `http://app:8080` |
| collector | `collector` | — | snapshot script, talks directly to `postgres:5432` (bypasses pgbouncer) |

**From host machine (laptop)**:
- Postgres exposed on `localhost:5432`
- pgbouncer exposed on `localhost:6432`
- app exposed on `localhost:8080`

**Credentials** (Phase 0 only — not secret, no security boundary):
- DB name: `pgskip`
- DB user: `pgskip`
- DB password: `pgskip`
- pgbouncer admin user: `pgbouncer` / password: `pgbouncer`

## API contract

### `POST /orders`

**Request**:
```
POST /orders HTTP/1.1
Content-Type: application/json
Idempotency-Key: <uuid>            ; required, client-supplied, unique per logical order
X-Design: single | partitioned     ; optional, selects design at runtime; default = "single"

{
  "user_id": "<uuid>",
  "share_count": 10000             ; integer, > 0
}
```

**Response 201 Created** (first time the idempotency key is seen, allocation succeeded):
```
{
  "order_id": "<uuid>",
  "user_id": "<uuid>",
  "share_count_requested": 10000,
  "share_count_reserved": 10000,   ; always equals requested on success
  "design": "single",
  "elapsed_ms": 47
}
```

**Response 200 OK** (idempotent replay — same key, same body, returns the original response payload).

**Response 409 Conflict** (idempotency key reused with a different request body):
```
{ "error": "idempotency_conflict", "message": "key already used with different payload" }
```

**Response 422 Unprocessable Entity** (insufficient inventory; transactional, no partial reserve):
```
{ "error": "insufficient_inventory", "available": 142 }
```

**Response 400** (validation: missing key, share_count <= 0, malformed UUID, etc).
**Response 503** (DB unavailable / connection pool exhausted).

### Semantics

- **Atomic, all-or-nothing.** Either `share_count_reserved == share_count_requested` on 201, or 422. No partial fills.
- **Idempotency**: same key + same body → replay original 201/422 response. Same key + different body → 409.
- **Strong consistency on inventory**: total reserved across all successful orders ≤ initial inventory, always. Verified by post-run reconciliation.

### `GET /healthz`
Liveness — returns 200 if the app is up. Does not touch the DB.

### `GET /readyz`
Readiness — returns 200 if a `SELECT 1` round-trip via pgbouncer succeeds.

### `GET /actuator/prometheus`
Micrometer metrics (Spring Boot Actuator), even though we won't run Prometheus — useful for ad-hoc debugging.

## Configuration knobs (env vars, common to all components)

| Var | Purpose | Default |
|---|---|---|
| `PGSKIP_DESIGN` | `single` or `partitioned` — chooses code path & target tables | `single` |
| `PGSKIP_PARTITION_COUNT` | Design 2 partition count (must match seed) | `128` |
| `PGSKIP_DB_HOST` | DB host (pgbouncer in compose) | `pgbouncer` |
| `PGSKIP_DB_PORT` | DB port | `6432` |
| `PGSKIP_DB_NAME` | DB name | `pgskip` |
| `PGSKIP_DB_USER` | DB user | `pgskip` |
| `PGSKIP_DB_PASS` | DB password | `pgskip` |
| `PGSKIP_HIKARI_MAX` | App connection pool size | `30` |

## Run script CLI (target shape)

```
./scripts/run-test.sh \
  --design single|partitioned \
  --inventory 100000000 \
  --partition-count 128 \
  --rps 750 \
  --avg-k 10000 \
  --k-distribution constant|exponential \
  --duration 30m \
  --warmup 1m \
  --sample-interval 5s \
  --output runs/2026-04-27T19-00-design1-K10000/
```

The script:
1. Tears down any existing compose stack, brings up Postgres + pgbouncer fresh
2. Applies migrations + seeds inventory at the requested size
3. Boots the app
4. Starts the observability collector
5. Runs Gatling for `duration` at `rps` with order-size distribution
6. Stops collector, dumps Gatling reports + collector CSVs to `output/`
7. Runs reconciliation query (sum of allocations ≤ inventory)
8. Tears down

## pgbouncer + pgjdbc gotcha

pgbouncer in **transaction pooling** mode is incompatible with server-side prepared statements unless:
- pgjdbc is configured with `prepareThreshold=0` (disables server-side prepared statements), **or**
- pgbouncer ≥ 1.21 with `max_prepared_statements > 0` is used (preferred — preserves server-side prepare benefits).

Phase 0 default: pgbouncer 1.22+ with `max_prepared_statements=200`. App leaves pgjdbc defaults.
