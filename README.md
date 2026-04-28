# pg-skip — a Postgres load-test study of share-allocation designs

This repository is a structured experiment that tests, on real hardware, whether a
common Postgres allocation pattern can hold up at high crowdfunding-style scale —
and what to use instead when it can't.

## The question

> A crowdfunding platform is selling shares of an offering. Each share is a row
> in a `shares` table. When an order arrives, the backend runs:
>
> ```sql
> SELECT id FROM shares
>  WHERE state = 'issued'
>  ORDER BY id
>  FOR UPDATE SKIP LOCKED LIMIT $K;
> -- then UPDATE those rows to 'reserved'
> ```
>
> If we get 750 orders/sec at K = 10,000 shares/order, that's 7.5 million row
> updates per second. Will Postgres survive? At what point does it break, and
> why? What design works instead?

## What we built to answer it

A self-contained load-test rig with three implementations of the same API:

| Design | Schema shape | Lock pattern | Reservation cost |
|---|---|---|---|
| **1 — single-table** | one row per share (100M+) | `SELECT ... FOR UPDATE SKIP LOCKED LIMIT K` | O(K) row locks + O(K) UPDATEs per order |
| **2 — partitioned counter** | N counter rows (e.g. 128 partitions) | `UPDATE share_partitions SET available = available - take WHERE …` over 1–2 partitions | O(1) row UPDATEs per order, plus 1 allocations row |
| **3 — single counter** | one `offerings` row, separate `orders` ledger | `UPDATE offerings SET available = available - $k WHERE id=1 AND available >= $k` | exactly 1 row UPDATE + 1 row INSERT per order |

All three are exposed by the same Spring Boot service at `POST /orders`,
selectable via the `X-Design` header. Idempotency, reconciliation, and the
observability path are shared.

There are two test environments:

- **Phase 0** — local Docker (Postgres 16, pgbouncer 1.23, Spring Boot 3.3
  app, Gatling 3.13 load generator, Python observability collector). Used for
  fast iteration and to attribute Postgres internals via `pg_wait_sampling`.
- **Phase 1** — AWS (Terraform-managed VPC + EKS + RDS Postgres 17.9 +
  optional Aurora, pushed via ECR, Helm-deployed). Used for real-scale numbers
  on real hardware. RDS doesn't whitelist `pg_wait_sampling`, so wait-event
  attribution comes from Performance Insights (`aws pi get-resource-metrics`).

## Headline findings so far

### 1. Design 1 fails at K ≥ ~750 well below target rps — and not for the reason most people guess

| run | platform | rps target | K | achieved | blocking wait |
|---|---|---|---|---|---|
| Phase 0 | laptop Docker | 100 | 10 | 100 rps (target met) | none |
| Phase 0 | laptop Docker | 500 | 5,000 | ~12 orders/sec | `LWLock:LockManager` |
| Phase 1 | RDS db.r6i.2xl | 500 | 5,000 | ~46 orders/sec | `LWLock:LockManager` |
| Phase 1 | RDS db.r6i.2xl | 300 | 750 | ~41 orders/sec | `LWLock:LockManager` |

The bottleneck is **not** WAL bandwidth (we measured 39.5 MB/s, well under
gp3's 500 MB/s ceiling). It's **`heap_lock_tuple` per-tuple coordination
through Postgres's 16 fixed lock-table partitions** under high concurrency.
This was confirmed with both `pg_wait_sampling_profile` (Phase 0) and
Performance Insights (Phase 1):

> 99.97% of `LWLock:LockManager` waits attribute to a single SQL —
> `SELECT id FROM shares WHERE state=$1 ORDER BY id FOR UPDATE SKIP LOCKED LIMIT $K`.

This finding refines the spec's original prediction (which had attributed the
failure to WAL write-amplification). Both bottlenecks are real, but on
commodity gp3 storage the lock-manager bites first.

### 2. Design 2 (partitioned counter) doesn't break at the same workload

Same RDS instance, same K=5000, same 500 rps:

- **Design 1**: 99.4% CPU, 70 avg active sessions on `LWLock:LockManager`,
  ~31M shares reserved before timeouts dominated.
- **Design 2**: 30% CPU, **0** sessions on `LWLock:LockManager`,
  **all 100M shares reserved** in 135s — bounded only by inventory exhaustion,
  not by the database.

Two orders of magnitude difference in DB load on the same hardware.

### 3. Design 3 (single counter) — added 2026-04-28

Implemented in this repo, not yet measured at scale. Predicted to give
~2,000–5,000 orders/sec on db.r6i.2xlarge on any K, bounded by single-row
commit rate. Better than Design 1 by ~50× at K=5000. Worse than Design 2
beyond ~5k rps because everything queues through one row lock.

The decision logic across designs:

```
need < 1k rps                      → Design 3 (simpler)
need 1k–10k rps                    → Design 2 (partitioned)
need 10k+ rps                      → Design 2 with N tuned to load
need per-share user attribution    → Design 1 with K capped, OR materialise lazily from Design 2/3
```

Design 1 with high K is structurally broken on Postgres. No tuning recovers
it; the fix is the schema.

## Repository layout

```
.
├── README.md                       you are here
├── docs/
│   ├── db-design-spec.md           the principal-DBE study spec (~5k words)
│   ├── contract.md                 API + connection contract
│   └── ...
│
├── app/                            Spring Boot 3.3 / Java 21 order API
│   └── src/main/java/dev/pgskip/
│       ├── api/OrderController.java          POST /orders, /healthz, /readyz
│       ├── service/SingleTableOrderService.java       Design 1
│       ├── service/PartitionedOrderService.java       Design 2
│       ├── service/SingleCounterOrderService.java     Design 3
│       └── service/IdempotencyService.java   shared across designs
│
├── db/
│   ├── migrations/                 V1=Design 1, V2=Design 2, V3=idempotency, V4=Design 3
│   ├── seed/                       seed_design{1,2,3}.sql + parallel large-seed shell
│   ├── observability/snapshot.sql  named queries the collector samples
│   └── postgresql.conf.tuning.md   per-engine tuning rationale
│
├── docker-compose.yml              Phase 0 stack (postgres + pgbouncer + app)
├── docker/                         Phase 0 postgres + pgbouncer config
├── loadgen/                        Phase 0 + Phase 1 Gatling simulation
├── observability/collector/        Python snapshot collector for Phase 0
├── scripts/                        Phase 0 orchestration: run-test.sh, preflight.sh
│
├── aws/                            Phase 1 — AWS deployment
│   ├── terraform/                  VPC, EKS, RDS, ECR, S3, IAM, Secrets Manager
│   ├── pgbouncer/                  AWS-specific pgbouncer image + config (md5 + auth_query)
│   ├── sql/                        00_create_authuser.sql (RDS-compatible bootstrap)
│   ├── k8s/charts/                 Helm charts: pgskip-app, pgskip-pgbouncer,
│   │                               pgskip-collector (Job), pgskip-loadgen (Job)
│   ├── k8s/values/                 baseline + prod-load values
│   ├── scripts/
│   │   ├── build-and-push.sh             local docker build + ECR push
│   │   ├── ec2-build-push.sh             EC2 escape hatch when laptop upload is slow
│   │   ├── seed-rds-incluster.sh         seed via in-cluster pod (RDS is private)
│   │   ├── run-test-aws.sh               full per-run orchestrator
│   │   ├── pi-attribute.sh               PI attribution for `LWLock:LockManager × SQL`
│   │   └── sweep.sh                      parameter sweep driver
│   ├── RUNBOOK.md                  copy-paste runbook for Phase 1
│   └── README.md                   AWS-specific overview
│
└── runs/                           per-run output directory (gitignored)
```

## Phase 0 — local

Prereqs: Docker Desktop (≥6 GB allocated), `jq`, `make`. Optional `psql` only
for `make psql`.

```bash
./scripts/preflight.sh                                  # PASS/FAIL on env
make test-smoke                                         # 60s × 100 rps × K=10
./scripts/run-test.sh --design single --inventory 100000000 \
                      --rps 500 --avg-k 5000 --k-distribution constant \
                      --duration 2m --warmup 15s
```

Output goes under `runs/<design>_K<avg_k>_rps<rps>_<timestamp>/`, including
Gatling HTML, observability CSVs, `pg_stat_statements_final.csv`,
`reconciliation.txt`, and (if you ran with `pg_wait_sampling` enabled — it is
in the Phase 0 Postgres image)
`runs/.../analysis/flame.svg` from `scripts/wait-flamegraph.py`.

## Phase 1 — AWS

The full step-by-step is in `aws/RUNBOOK.md`. High-level:

```bash
cd aws/terraform
terraform init
cp terraform.tfvars.example terraform.tfvars      # then edit your /32
terraform apply

cd ../../
bash aws/scripts/build-and-push.sh                # local push (slow on home internet)
# OR if your laptop upload is slow / proxied:
bash aws/scripts/ec2-build-push.sh                # spins up t3.medium, builds + pushes from inside AWS

aws eks update-kubeconfig --region eu-west-2 --name pgskip
kubectl apply -f aws/k8s/storageclass-gp3.yaml

bash aws/scripts/seed-rds-incluster.sh \
    --design all --inventory 100000000 --partition-count 128

bash aws/scripts/run-test-aws.sh \
    --design single --inventory 100000000 \
    --rps 500 --avg-k 5000 --k-distribution constant \
    --duration 2m --warmup 15s
```

Artefacts land under `runs/aws/<run_id>/` (Gatling reports + PI attribution
CSVs). RDS endpoint and credentials live in AWS Secrets Manager (`pgskip/db/master`).

## Cost expectations (eu-west-2, 2026-04 prices)

| state | $ / day |
|---|---|
| Idle (cluster up, no test running) | ~$36 |
| Per 30-min test on default config | ~$1 |
| Per 30-min test on db.r6i.16xlarge | ~$5 |
| Full sweep (32 combos × ~45 min) | ~$80 wall-clock + idle |
| `terraform destroy` everything | $0 |

The biggest fixed costs are the EKS control plane ($2.40/d), 3× m6i.xlarge
nodes ($14.50/d), the RDS db.r6i.2xlarge ($13.40/d), the NAT gateway
($1.50/d), and a few VPC interface endpoints (~$1/d). Tearing down between
sessions is recommended; `terraform destroy` is fast (~10 min).

## Tooling decisions

- **Postgres 17.9** on RDS, Postgres 16 in local Docker (16 has
  `pg_wait_sampling`; RDS doesn't whitelist it on either version).
- **pgbouncer 1.23** in transaction-pool mode with `max_prepared_statements=200`.
  AWS variant uses SCRAM auth_query against an in-DB SECURITY DEFINER wrapper.
- **Spring Boot 3.3 / Java 21**, HikariCP, pgjdbc, no Flyway at runtime
  (migrations applied by the seed script, not by the app — the seed is
  long-running and a separate concern).
- **Gatling 3.13** with the open-injection model (constant rps regardless of
  app latency) — closed-model would mask DB slowdowns under back-pressure.
- **Terraform** with the `terraform-aws-modules/vpc/aws` and `eks/aws`
  community modules. Module versions pinned in `aws/terraform/versions.tf`.
- **CloudWatch + Performance Insights** for AWS observability, no
  Prometheus/Grafana stack. Local Phase 0 uses a Python snapshot collector
  that emits CSVs.

## Open questions / next steps

- Run **Design 3 at scale** (the implementation is in-tree; not yet
  measured against RDS).
- **K-sweep** at low values (K = 10, 100, 1000) to plot Design 1's
  "works → marginal → broken" curve precisely.
- **rps-sweep** for Design 2 to find its actual ceiling (the K=5000
  run was inventory-bound, not DB-bound).
- **Instance-class sweep** (db.r6i.{2,4,8,16}xl) — lock-partitioning
  doesn't change with instance size, so Design 1's curve should be flat in
  rps regardless of cores; Design 2 should scale.
- **Aurora Postgres comparison** at the same workload (Aurora cluster is
  opt-in via `enable_aurora=true` in `terraform.tfvars`).
- **MariaDB / InnoDB comparison** — InnoDB has 1024 lock-table partitions
  vs Postgres's 16, so the LockManager-equivalent contention should shift
  much higher. Hypothesis: ~3–5× higher throughput before saturation, but
  the structural design issue remains.

## Conventions

- Comments in code explain *why*, not *what*. Names should explain *what*.
- Bash scripts use `set -euo pipefail` and quote paths.
- Schema migrations are append-only and named `Vn__description.sql`.
- Each test run gets a fresh, timestamped output directory and run-id.
- No secrets in this repo. All credentials live in AWS Secrets Manager
  (or local Docker hardcoded `pgskip` / `pgskip` for Phase 0 dev only).
- `runs/`, `terraform.tfstate*`, `terraform.tfvars`, and any conversation
  transcripts are gitignored — do not commit them.

## Status as of 2026-04-28

- Phase 0 harness: working, with `pg_wait_sampling` instrumentation and
  flame-graph generation
- Phase 1 infrastructure: deployed, four images in ECR, RDS seeded
- Designs 1 & 2 measured at scale on RDS; Design 3 implemented but not yet
  measured
- Spec doc §7.4 updated with empirical Phase 0 attribution; Phase 1 PI
  results confirm the same shape

See `docs/db-design-spec.md` §7.4 for the closed-with-evidence section
on `LWLock:LockManager` attribution and `aws/RUNBOOK.md` for the full
phase-1 deployment recipe.
