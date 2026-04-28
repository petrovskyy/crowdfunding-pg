# postgresql.conf tuning for the share-allocation load test

Every setting here is justified relative to the workload (750 rps reservation, 10–10k shares per
order, 100M–20B inventory). If a value matches the PG default we still list it — silence is not
documentation.

The "starting value" column is for an RDS db.r6i.2xlarge (8 vCPU, 64 GB RAM, gp3 12k IOPS) or
the equivalent local Docker container with `shm_size: 2g`. Scaling rules at the bottom show how
each value tracks instance class so the sweep matrix has a consistent baseline.

## Memory

| Setting | Starting value | Rationale |
|---|---|---|
| `shared_buffers` | `16GB` (25% of RAM) | Default. The shares heap at 100M rows is ~6 GB; the partial index is small (~1.5 GB once half-drained). Both should sit in shared_buffers cold-cache. Going above 40% of RAM hurts because PG's buffer manager scales its lookaside dirtied-page list linearly. |
| `effective_cache_size` | `48GB` (75% of RAM) | Planner hint only — no allocation. Reflects "OS page cache + shared_buffers" available. Affects index-scan cost vs seq-scan cost; for our partial-index path we want the planner to keep choosing index. |
| `work_mem` | `32MB` | Reservation queries don't sort or hash. Bumped above default 4MB only so the occasional ad-hoc analytics query during a run doesn't spill. Per-connection × per-node — 32MB × 200 connections × 1 node = 6.4GB worst case, well within budget. |
| `maintenance_work_mem` | `2GB` | Autovacuum and CREATE INDEX scale with this. Default 64MB will cap autovacuum's dead-tuple scan to ~11M tuples per pass; we want 200M+ to handle the partial-index page churn in a single pass. |
| `autovacuum_work_mem` | `2GB` | Match `maintenance_work_mem`. Without this, autovacuum stays at the lower default. |

## Connections

| Setting | Starting value | Rationale |
|---|---|---|
| `max_connections` | `200` | Dropped from typical 500-1000. Postgres 16 with default `shared_buffers` allocates per-conn LWLocks and pageserver state; >200 begins eating measurable RAM and increases lock-table contention. |
| `superuser_reserved_connections` | `5` | Default is 3; bump for our snapshot collector + pgbench + emergency console. |

**Opinion (asked-for):** Use **pgbouncer in transaction-pooling mode** in front of PG. The
load harness opens K=200 connections via pgbouncer; pgbouncer keeps a 50-connection backend
pool. Reservation transactions are short and stateless — transaction pooling is safe and
buys us 4× more apparent client concurrency for the same backend pressure. Without
pgbouncer, the load harness will *create* the bottleneck (every Spring connection = 1 PG
backend) and we'll measure pool exhaustion, not the database.

## WAL

| Setting | Starting value | Rationale |
|---|---|---|
| `wal_level` | `replica` | Default. We don't need logical replication for this study. |
| `max_wal_size` | `32GB` | Critical: at 750 rps × 10k order × ~150 bytes WAL/share = ~1.1 GB/s WAL for Design 1. Default 1GB triggers a checkpoint every ~1 second, which murders throughput. 32GB gives us ~30s between time-driven checkpoints. |
| `min_wal_size` | `8GB` | Keeps recycled segments around so we don't pay the create-zerofill cost at peak. |
| `wal_buffers` | `64MB` | Default `-1` resolves to `shared_buffers/32` ≈ 512MB which is fine, but we cap explicitly to keep behaviour predictable. WAL is written sequentially; bigger buffers reduce contention on the WAL insert lock under heavy concurrent commit. |
| `wal_compression` | `lz4` | Big win for our workload. Each UPDATE writes a full-page image after each checkpoint (FPI). With 8KB pages and ~50% compression on share rows, WAL bytes drop by 30–40%. lz4 is much cheaper than zstd at our throughput. |
| `synchronous_commit` | `on` | DO NOT TURN OFF. Setting `off` gives ~2× WAL throughput for free but the price is up to `wal_writer_delay` (200ms default) of committed-but-unpersisted transactions on crash. For a study about a financial-allocation system the durability tradeoff is the entire point — measure with on, only experiment with off as a clearly-labelled "what's the upper bound if we relax durability" run. |
| `commit_delay` | `0` | Default. Group-commit batching helps when commit IO is the bottleneck and clients are willing to add tail latency. With pgbouncer + RDS gp3 (sub-ms fsync) it's not our limiter; turning this on adds latency for no throughput gain. |
| `commit_siblings` | `5` | Irrelevant if `commit_delay=0`. Default. |
| `wal_writer_delay` | `200ms` | Default. We don't change it because synchronous_commit is on. |
| `wal_writer_flush_after` | `1MB` | Default. |

## Checkpoints

| Setting | Starting value | Rationale |
|---|---|---|
| `checkpoint_timeout` | `15min` | Default 5min causes 4× more FPI WAL than necessary at this update rate. Longer checkpoint window = fewer first-page-after-checkpoint full-page images. The cost is recovery time on crash; at 15min and 1.1 GB/s WAL, recovery would replay ~1TB — acceptable for a test study, NOT for prod. |
| `checkpoint_completion_target` | `0.9` | Default. Spreads checkpoint IO across 90% of `checkpoint_timeout` so we don't see IO spikes. |
| `checkpoint_flush_after` | `1MB` | Default. Lets PG hint kernel writeback; helps gp3 latency stability. |
| `max_wal_size` | (above) | Note: a checkpoint also triggers when WAL exceeds `max_wal_size × 0.5` regardless of timeout. With our values, WAL-driven checkpoints happen at ~16GB which is ~14s at peak. Not great but not a disaster — the alternative (smaller max_wal_size) is worse. |

## Background writer

| Setting | Starting value | Rationale |
|---|---|---|
| `bgwriter_delay` | `50ms` | Default 200ms is too lazy for our buffer churn rate. At 750 rps × 10k rows, we dirty ~7.5M buffers/s in the worst case (most are HOT-page rewrites of the same blocks, but the working set still moves). Faster bgwriter cycle = fewer client backends doing their own writes. |
| `bgwriter_lru_maxpages` | `1000` | Up from 100. Cap on pages cleaned per cycle. With 50ms delay this is 20k pages/s = 160MB/s — proportional to our dirtying rate. |
| `bgwriter_lru_multiplier` | `5.0` | Up from 2.0. Aggressively pre-clean ahead of demand. |
| `backend_flush_after` | `512kB` | Up from 0 (off). With this set, every backend that dirties >512kB triggers a kernel writeback hint. Smooths the IO profile and stops checkpoint storms from saturating gp3 IOPS. |

## Autovacuum (global — per-table overrides in the migration files)

| Setting | Starting value | Rationale |
|---|---|---|
| `autovacuum` | `on` | Default. Off is not an option at 750 rps. |
| `autovacuum_max_workers` | `8` | Up from 3. We have 4 hot tables (shares, share_partitions, allocations, idempotency_keys) and want each to be able to vacuum independently without queueing. |
| `autovacuum_naptime` | `5s` | Down from 60s. Faster wake-up so dead tuples don't pile up between launches. Cheap — naptime is just a sleep interval, not work. |
| `autovacuum_vacuum_cost_delay` | `2ms` | Down from 2ms (PG16 default — was 20ms in PG12). Confirming we keep it. |
| `autovacuum_vacuum_cost_limit` | `4000` | Up from 200. This is the global default; per-table overrides in migrations push specific tables higher (10000). At our throughput, default 200 caps autovacuum at ~3 MB/s — it cannot keep up. |
| `vacuum_cost_page_dirty` | `10` | Default. The ratio of miss/hit/dirty drives autovacuum's IO budget; defaults are fine. |

## Statistics + monitoring

| Setting | Starting value | Rationale |
|---|---|---|
| `track_io_timing` | `on` | Required for pg_stat_statements IO column meaning. ~1% overhead worst case on Linux clocks; on gp3-backed RDS we observe <0.5%. Mandatory for the predictions in the spec. |
| `track_wal_io_timing` | `on` | Same justification, for WAL-side IO. PG16. |
| `track_functions` | `none` | Default. We don't have user functions worth tracking. |
| `track_activity_query_size` | `4096` | Up from 1024. Our reservation query plus comments is comfortably under 1k, but explicit is good. |
| `pg_stat_statements.max` | `10000` | Default. Plenty of room. |
| `pg_stat_statements.track` | `top` | Top-level only (don't track nested calls). Reservation has no nested function calls, so 'top' loses nothing. |
| `pg_stat_statements.track_utility` | `off` | We don't care about timing of CREATE/ALTER. |
| `compute_query_id` | `on` | Default in PG16. Required for queryid stability across sessions. |
| `log_min_duration_statement` | `200ms` | Anything slower than this is interesting at 750 rps. Don't go to 0 — log volume kills the disk. |
| `log_lock_waits` | `on` | Mandatory for diagnosing Design 1 contention. |
| `deadlock_timeout` | `1s` | Default. We engineer Design 2 to be deadlock-free; if we see a deadlock it's a bug, not a tuning issue. Don't raise it. |
| `log_autovacuum_min_duration` | `0` | Log every autovacuum. We need to see them all to compare to dead-tuple production. |

## Per-design-specific settings

### Design 1 only

* `default_statistics_target = 1000` for `shares.state`. Already set per-column in V1.

### Design 2 only

* No design-2-specific globals — the per-table overrides on `share_partitions` do the work.

## RDS-specific

* `rds.force_ssl = 0` for the test (one less variable). Re-enable for prod.
* Parameter group: must be a custom group, not `default.postgres16`, because RDS prevents
  changes to the default group.
* `rds.logical_replication = 0` (default). We don't need it.
* Performance Insights: enable with `Performance_Insights_Retention_Period = 7 days`. The 7-day
  free tier is sufficient for our 30-min runs.
* CloudWatch: enable enhanced monitoring at 1-second granularity for the duration of the test.

## Scaling rules (apply when changing instance class)

| Instance | RAM | shared_buffers | maint_work_mem | max_wal_size | autovacuum_max_workers |
|---|---|---|---|---|---|
| db.r6i.large (16GB) | 16 | 4GB | 512MB | 8GB | 4 |
| db.r6i.xlarge (32GB) | 32 | 8GB | 1GB | 16GB | 6 |
| **db.r6i.2xlarge (64GB)** | **64** | **16GB** | **2GB** | **32GB** | **8** |
| db.r6i.4xlarge (128GB) | 128 | 32GB | 4GB | 64GB | 12 |
| db.r6i.8xlarge (256GB) | 256 | 64GB | 8GB | 128GB | 16 |

`work_mem` does NOT scale with RAM in this workload because we have no sorting/hashing in the
hot path. Don't touch it.

## Local Docker baseline

For phase-0 Docker testing, `shm_size: 2g` is required (PG default `dynamic_shared_memory_type=posix`
needs it on Linux, and macOS Docker enforces it strictly). All other values from the table above
work in Docker provided the container has the resources. For laptop testing, a "scaled-down"
config:

```
shared_buffers = 2GB
effective_cache_size = 4GB
maintenance_work_mem = 256MB
max_wal_size = 4GB
checkpoint_timeout = 5min
autovacuum_max_workers = 4
```

This won't reproduce RDS throughput but will reproduce the *qualitative* behaviour (HOT ratio,
dead-tuple bloom, lock-wait patterns) which is what phase-0 cares about.
