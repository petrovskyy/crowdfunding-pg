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
gp3's 500 MB/s ceiling). It's **contention on Postgres's 16 fixed lock-table
partitions during the per-tuple lock acquires that `heap_lock_tuple` issues
on the rows the SELECT actually keeps**, not the rows it skips. Confirmed via
`pg_wait_sampling_profile` (Phase 0) and Performance Insights (Phase 1):

> 99.97% of `LWLock:LockManager` waits attribute to a single SQL —
> `SELECT id FROM shares WHERE state=$1 ORDER BY id FOR UPDATE SKIP LOCKED LIMIT $K`.

The mechanism is two-sided and easy to misread:

- **The SKIP path is lock-manager-free.** When `heap_lock_tuple` finds a
  tuple's xmax already set by another in-progress xact, it returns
  immediately under `LockWaitSkip`. That decision uses a `BUFFER_LOCK_SHARE`
  on the heap page plus a brief `ProcArrayLock` to test xact liveness —
  it does **not** touch the LockManager partitions. So the 1.42M-tuple scan
  trace is overwhelmingly CPU + buffer-cache work and shows up as wall time,
  not as a wait event.
- **The ACQUIRE path is what lights up the lock manager.** For each of the K
  rows the scan keeps, `heap_lock_tuple` registers a heavyweight
  `LOCKTAG_TUPLE` through one of the 16 partition LWLocks. Under our
  K=5000, 50-backend, 500-rps load, that's ~2.5M LockManager acquisitions
  per second hashed into 16 slots — collisions are guaranteed, partition
  LWLocks queue, and `pg_wait_sampling` records exclusively those waits
  because they're the only thing the backend is *waiting* on.

So scan-amplification (`O(concurrency × K)` per query) and lock-manager
contention (`O(K × concurrency_on_same_partition)` per query) compound,
but they show up in different observability signals: the scan cost is wall
time, the LockManager cost is the wait profile.

This refines the spec's original prediction (which had attributed the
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

### 3. Design 3 (single counter) — measured DB ceiling 445 tps (2026-04-29)

Implemented in-tree and benchmarked with `pgbench` direct to RDS (in-cluster
pod, bypassing the entire app stack and pgbouncer). Each transaction is one
`UPDATE offerings SET available = available - $k WHERE id=1 AND available >= $k`
plus one `INSERT INTO orders`.

| concurrency | tps | avg latency |
|---|---|---|
| 1 | 264 | 3.8 ms |
| **2** | **445** | **4.5 ms** |
| 4 | 414 | 9.7 ms |
| 8+ | declining | row-lock contention dominates |

Ceiling: **~445 tps at concurrency=2**. Beyond that, contention on the single
row's heap-tuple lock plus serial WAL fsync actively *reduces* throughput
(the ~3.6 ms commit cycle multiplied by queueing depth). This is the
structural ceiling of any "one-row counter" pattern on commodity RDS gp3
storage — no tuning recovers it. The prediction in earlier drafts of the
spec (2,000–5,000 tps) was wrong; the measured number is the binding
constraint.

App-stack overhead: a Gatling sweep through the full Java/Tomcat/Hikari/
pgbouncer/network path saw ~275 orders/sec — i.e. the full app loses ~38%
of the raw DB ceiling to idempotency, JSON, connection-pool, and round-trip
overhead.

### 4. Design 2 multi-partition — measured DB ceiling ≥19,006 tps (2026-04-29)

Earlier "Design 2 absorbed 100M shares in 135s" was inventory-bound, not
DB-bound. To find the actual ceiling we ran `pgbench` against a stored proc
that implements the full Design 2 multi-partition algorithm — ring-walk
from a random start, `SELECT … FOR UPDATE SKIP LOCKED` per partition, take
`min(remaining, available)`, INSERT allocations row, continue. Setup:
N=128 partitions, K=5000, per-partition capacity sized so each order
straddles ~1.54 partitions on average.

| concurrency | tps | avg latency | partitions/order |
|---|---|---|---|
| 1 | 613 | 1.6 ms | 1.54 |
| 2 | 1,055 | 1.9 ms | 1.54 |
| 4 | 2,081 | 1.9 ms | 1.54 |
| 8 | 4,064 | 2.0 ms | 1.54 |
| 16 | 7,589 | 2.1 ms | 1.54 |
| 32 | 12,837 | 2.5 ms | 1.54 |
| **64** | **19,006** | **3.4 ms** | **1.55** |

Near-linear scaling through c=64 and **still climbing** when the c=128 step
hit a connection-limit edge case. At c=64 Design 2 multi-partition delivers
**~43× Design 3's ceiling** on identical hardware, despite each Design 2
transaction doing strictly *more* work per order (2 partition UPDATEs +
INSERT vs Design 3's 1 UPDATE + INSERT). The reason: work is spread across
128 hot rows, so the row-lock + WAL-fsync serialization that bounds Design 3
doesn't bind Design 2 until much higher rps.

### 5. Side-by-side DB ceiling on db.r6i.2xlarge

| design | DB ceiling (orders/sec) | binding constraint |
|---|---|---|
| Design 1 (per-share rows, K=5000) | ~46 | `LWLock:LockManager` from `heap_lock_tuple` over SKIP LOCKED scan |
| Design 3 (single counter) | 445 | single-row tuple lock + serial WAL fsync |
| Design 2 (N=128 partitions, multi-partition path) | ≥19,006 | not yet plateaued; expect to hit WAL or shared-buffer pressure next |

**Design 2 is ~400× Design 1 and ~43× Design 3 at the measured ceilings.**

The decision logic across designs:

```
need < ~400 rps                    → Design 3 (simplest, one row)
need 400–~20,000 rps               → Design 2 (partitioned counter, N≈128)
need 20k+ rps                      → Design 2 with larger N + read replicas
need per-share user attribution    → Design 1 with K capped (≤100), OR materialise lazily from Design 2/3
```

Design 1 with high K is structurally broken on Postgres. No tuning recovers
it; the fix is the schema.

### 6. End-to-end app-stack ceiling (2026-04-30)

The pgbench numbers measure DB ceilings with the app stack bypassed. The next
question: how much of that DB headroom can the **real app** (Spring Boot +
HikariCP + pgbouncer + ALB + idempotency layer) actually deliver to clients?

Setup: 4 app pods × 1.8 vCPU on 3 × m6i.xlarge nodes, pgbouncer 2 replicas
× pool_size=120 to RDS (`max_connections=600`), Gatling open-injection,
Design 2 (`partitioned`).

| target rps | achieved (OK rps) | KO % | mean latency | p99 latency | notes |
|---|---|---|---|---|---|
| 200   | 200    | 0.00% | 15 ms   | 174 ms  | clean, baseline |
| 500   | 464    | 7.23% | 12 ms   | 36 ms   | first KOs (client-side connection churn) |
| 1,000 | 465    | 47.7% | 2,490 ms | 14,299 ms | **broken** (the famous "1k crash-loop") |
| **after B1–B9 fixes** (virtual threads, probes, pgbouncer pool, Gatling shareConnections + maxConn): | | | | | |
| 1,000 | 1,000  | 0.00% | 13 ms   | 150 ms  | clean |
| 2,000 | 2,000  | 0.00% | 40 ms   | 1,072 ms | clean, long tail starting |
| **3,000** | **2,975**  | **0.00%** | **144 ms**  | **2,665 ms** | **clean — best validated end-to-end ceiling** |
| 4,000 | 3,934  | 0.00% | 1,432 ms | 7,184 ms | queueing on hot pgbouncer pod (B10) |
| 4,000 (4× pgbouncer) | 3,428 | 0.00% | 1,526 ms | 13,888 ms | replicas didn't redistribute (kube-proxy stickiness) |
| 4,000 (Hikari 80) | 3,404 | 0.00% | 2,046 ms | 14,506 ms | more clients into one hot pod = slower (B11) |

**Summary**: a series of stack tunings lifted end-to-end throughput from a
broken **~250 orders/sec** baseline (with ~50% errors and pod crash-loops)
to **3,000 orders/sec sustained cleanly** on the same infra — a **12× lift**
on identical hardware. At 4,000 rps the system still serves 100% of
requests successfully, but with a multi-second latency tail; the bind point
is one pgbouncer process pinned to one CPU (B10), not the database.

The DB itself remains far from saturated: pgbench Design 2 multi-partition
ceiling on the same RDS instance is **≥19,006 tps** (§ B-tier on storage
math, end of this section). The 3k–4k end-to-end ceiling is purely a
property of the *app stack* under the 12-vCPU EKS budget; Aurora or io2
storage wouldn't move it, but a quota-increase + bigger nodes (option A
in this README) plus a non-stickying L7 pooler would.

The Java app processes individual requests in **44 ms p50 / 1,680 ms p99**
at 4k rps; the wall-time tail beyond p50 is dominated by Hikari acquisition
wait against the saturated pgbouncer process. See
[§ Lessons learned](#lessons-learned-bottlenecks-and-fixes-on-the-road-from-250--3000-orderssec-end-to-end)
for the per-bottleneck RCA, including B10 (pgbouncer kube-proxy stickiness)
and B11 (Hikari sizing made things *worse*).

### 7. Storage class projections for Design 3 (single-row counter)

Design 3's measured ceiling on RDS gp3 is **445 tps**, set by the
WAL-fsync-per-commit cycle. The same code on different storage tells a
predictable story:

| storage class | sync-write latency | est. commit cycle | est. serial ceiling | with group-commit (c=2..4) |
|---|---|---|---|---|
| **RDS gp3** (this study) | ~1–3 ms (variable) | ~3.5–4 ms | ~250–300 tps | **~445 tps measured** |
| **RDS io2 Block Express** | ~250–500 µs (provisioned) | ~1.0–1.5 ms | ~700–1,000 tps | ~1,500–2,500 tps |
| **Local NVMe** (db.r6id instance store) | ~50–100 µs | ~300–500 µs | ~2,000–3,300 tps | ~3,000–5,000 tps |
| **Aurora Postgres** (quorum commit, no local fsync) | ~500 µs–1 ms | ~1–1.5 ms | ~700–1,000 tps | ~1,500–3,000 tps |

So storage alone could lift Design 3's ceiling 3–10×. But the **shape
doesn't change** — it's always serial-commit-bound on a single hot row.
Design 2 sidesteps this entirely: 128 hot rows → 128 fsyncs in flight in
parallel, which is why pgbench measured **≥19,006 tps** for Design 2 on
the same gp3.

## Lessons learned: bottlenecks and fixes on the road from 250 → 3,000 orders/sec end-to-end

The first end-to-end run targeting 500 rps achieved ~250 orders/sec end-to-end
with ~50% error rate. App pods crash-looped repeatedly. Pushing to 1,000 rps
made it worse: 92% errors. The DB itself was idling at ~5% CPU.

Each bottleneck below was found, diagnosed, and fixed in turn. Listed in the
order they were encountered.

### B1 — Liveness probe killed busy pods (the crash-loop)

**Symptom**: at sustained 500+ rps, app pods entered `CrashLoopBackOff`. New
pods came up, took load, crashed within ~30 s.

**Diagnosis path**: `kubectl describe pod` on a crashed replica showed
`Liveness probe failed: timeout`. The probe was `GET /healthz` with
`timeoutSeconds: 3, failureThreshold: 3` — i.e. kill the pod after 9 s of
unanswered probes. Looking at the chart, the original config also baked
`/readyz` (which hits the DB via Hikari) into liveness. Under load the
Tomcat thread pool was saturated waiting on Hikari; readiness flapped first,
then liveness probes timed out, kubelet sent SIGKILL, the pod restarted with
a cold cache and immediately hit the same wall.

**Fix**: split liveness from readiness. Liveness is now `/healthz` (static,
no DB) with `timeoutSeconds: 10, failureThreshold: 6`. Readiness is `/readyz`
(touches DB) — its flapping just removes the pod from Service endpoints
without killing the container.
[`aws/k8s/charts/pgskip-app/templates/deployment.yaml`](aws/k8s/charts/pgskip-app/templates/deployment.yaml)

### B2 — Tomcat thread pool starved by blocking JDBC

**Symptom**: even with relaxed probes, throughput plateaued around 250 rps
with mean response time of ~9 s — the same plateau regardless of target rps.

**Diagnosis**: Tomcat default thread pool is 200 platform threads. Each
incoming request blocks the dispatching thread on `dataSource.getConnection()`.
With 200 threads × 50 Hikari conns/pod × 4 pods, only the first 200 threads
could service requests; everything else queued in `accept-count` for 30+ s
until eventually the load generator timed out.

**Fix**: enable Java 21 virtual threads.
[`app/src/main/resources/application.yml`](app/src/main/resources/application.yml)

```yaml
spring:
  threads:
    virtual:
      enabled: true
```

Now each request runs on a virtual thread (~1 KB stack, scheduler-managed),
so the platform thread pool never bounds concurrency. With 4 pods we can have
tens of thousands of in-flight requests pending an actual JDBC call without
exhausting OS threads. The Tomcat connector limits (`max-connections=16000`,
`accept-count=2000`) become admission knobs rather than concurrency caps.

Hikari 5 still uses `synchronized` internally so virtual threads can pin
their carriers briefly, but the pin window is microseconds — net effect is
far higher throughput under DB-bound workloads than a 200-thread pool can
deliver.

### B3 — pgbouncer backend pool too small + RDS `max_connections` too low

**Symptom**: with virtual threads on, throughput climbed but plateaued
around 1,500 rps. Hikari `getConnection()` waits started showing up in
JFR captures.

**Diagnosis**: pgbouncer was at `default_pool_size=50` × 2 replicas =
**100 backend connections to RDS** total. RDS `max_connections=200` (set
during initial deploy — too tight for the 10k-rps target). With each
order needing 2 transactions (idempotency claim + reserve) ×
~5 ms each, 100 backends caps throughput at 100 / 0.010 = 10k tps
theoretical, but real wall-clock contention pushed the practical ceiling
much lower.

**Fix**:
- pgbouncer `default_pool_size: 50 → 200`, `max_client_conn: 2000 → 5000`
  ([configmap.yaml](aws/k8s/charts/pgskip-pgbouncer/templates/configmap.yaml)).
- RDS parameter group `max_connections: 200 → 600`
  ([modules/rds/main.tf](aws/terraform/modules/rds/main.tf)) followed by an
  RDS reboot. The 64-GiB instance comfortably supports 600 backends; RDS
  default formula would allow ~7,000.

For the 12-vCPU option-B run we stayed at `default_pool_size=120 × 2 = 240`
backends, well under the 600-conn ceiling.

### B4 — vCPU service quota blocked the original 10k-rps node sizing

**Symptom**: `terraform apply` to bump nodes from 3 × m6i.xlarge (12 vCPU)
to 3 × m6i.4xlarge (48 vCPU) failed with:

```
VcpuLimitExceeded — You have requested more vCPU capacity than your current
vCPU limit of 16 allows for the instance bucket
```

**Diagnosis**: AWS's "Running On-Demand Standard (A,C,D,H,I,M,R,T,Z)
instances" quota was capped at 16 vCPU on this account. The bigger nodes
needed 48 vCPU during the EKS managed node group's create-before-destroy
replacement. Quota increase requests can take hours to days.

**Fix**: dropped the 10k target to a 3–5k target on the existing 12-vCPU
cluster (option B), and right-sized pods to fit:
[`aws/k8s/values/values-prod-load-3k.yaml`](aws/k8s/values/values-prod-load-3k.yaml)

The full 10k tuning is preserved in
[`values-prod-load-10k.yaml`](aws/k8s/values/values-prod-load-10k.yaml)
gated on the quota increase being granted.

### B5 — Loadgen pod stuck `Pending` for 12 minutes (silent failure)

**Symptom**: First post-fix run reported zero orders generated, despite the
test "completing". The harness logged `loadgen sentinel observed (.done)`
right at the 720-second activeDeadlineSeconds — i.e. the Job timeout, not
real completion.

**Diagnosis**: `kubectl describe pod` on the stuck loadgen:

```
Events:
  Warning  FailedScheduling  47s  default-scheduler  0/3 nodes are available:
                                  3 Insufficient cpu.
```

The loadgen pod requested 3 vCPU but no node had that much free after 6 app
pods × 1 vCPU + 2 pgbouncer × 0.5 vCPU + kube-system. The pod was `Pending`
the entire time; the .done sentinel was touched by the entrypoint's
unconditional fallback after Gatling never ran.

**Fix**: right-sized everything to fit on m6i.xlarge nodes. Loadgen request
went to 2 vCPU, app to 0.8 vCPU × 4 replicas, pgbouncer to 0.4 vCPU × 2.
Bin-packing now leaves enough free CPU on at least one node for the loadgen
pod to schedule. [`values-prod-load-3k.yaml`](aws/k8s/values/values-prod-load-3k.yaml)

### B6 — Gatling crashed at startup on Java 21 (custom `jvmArgs`)

**Symptom**: rebuilt loadgen ran for 14 seconds (sentinel after 14 s, vs the
expected ~150 s for warmup + duration), produced no Gatling reports.

**Diagnosis**: live `kubectl logs -f` on the loadgen pod during a re-run
caught:

```
java.lang.IllegalAccessException: module java.base does not open java.lang
to unnamed module @702657cc
> Task :gatlingRun FAILED
```

Gatling reflects into `java.lang` internals (via Netty + Pebble template
engine) and on Java 17+ this requires `--add-opens` flags. The Gatling
Gradle plugin sets these by default — but I had **replaced** `jvmArgs`
entirely (to bump heap), wiping out the defaults.

**Fix**: removed the custom `gatling { jvmArgs = ... }` block from
[`loadgen/build.gradle.kts`](loadgen/build.gradle.kts). Plugin defaults
include `--add-opens=java.base/java.lang=ALL-UNNAMED` and friends;
Gatling's default 1 GiB heap turned out to be plenty for our rps levels.

### B7 — Loadgen image cached `IfNotPresent`, silent re-runs of broken build

**Symptom**: even after rebuilding the loadgen image with the B6 fix and
pushing to ECR, the next run still failed in 14 seconds.

**Diagnosis**: the loadgen Helm chart had `imagePullPolicy: IfNotPresent`.
Since we ship `:latest`, nodes that already had the broken image cached
just kept reusing it.

**Fix**: changed loadgen's `imagePullPolicy` to `Always`, matching the app
chart. [`aws/k8s/charts/pgskip-loadgen/templates/job.yaml`](aws/k8s/charts/pgskip-loadgen/templates/job.yaml)

### B8 — Hard ceiling at 465 rps despite app being idle

**Symptom**: post-B6/B7 fixes, every run, regardless of target rps,
plateaued at exactly 463-465 OK rps with the rest reported as KO. App pods
showed minimal load; DB was idling.

**Diagnosis**: looked at the KO breakdown — almost all were
`j.i.IOException: Connection reset` or socket-timeout class errors at
Gatling's HTTP client. Gatling's default HTTP protocol uses one connection
per virtual user with the connection closed at end of VU's lifetime. With
open injection at 500+ rps, that's 500+ TCP setup/teardown cycles per
second on the loadgen pod, exhausting ephemeral port budget and
overwhelming TIME_WAIT recycling.

**Fix**: enabled connection sharing across virtual users:

```java
HttpDsl.http
    .baseUrl(BASE_URL)
    .shareConnections();
```

[`loadgen/src/gatling/java/dev/pgskip/loadgen/OrderSimulation.java`](loadgen/src/gatling/java/dev/pgskip/loadgen/OrderSimulation.java)

Result: 1k rps clean, 100% success, 13 ms mean.

### B9 — Shared connection pool defaulted to 6, becoming the new bottleneck

**Symptom**: 4k rps run reported 100% success but **mean wall time 1,432 ms,
p99 7,184 ms**. App-side request log showed `latency_ms` p50=30, p99=454 —
i.e. the app is fast; ~1.4 s of every request was spent *somewhere outside
the app*.

**Diagnosis**: instrumented both ends:

| view | mean | p50 | p99 |
|---|---|---|---|
| Gatling wall time | 1,432 ms | 1,183 ms | 7,184 ms |
| App `latency_ms` log | 62 ms | 30 ms | 454 ms |

Gap was ~1.4 s per request. Reading the Gatling docs more carefully:
`shareConnections()` flips Gatling from per-VU pools to a **shared** pool
with default cap **6 connections per host** (HTTP/1.1 RFC recommendation).
At 4k rps × 30 ms server time = ~120 in-flight requests; queued through 6
connections, average wait per request = 120/6 × 30 ms ≈ **600 ms** (in the
queue alone), with the long tail at multi-second.

**Fix**: explicitly cap at a usable size:

```java
.shareConnections()
.maxConnectionsPerHost(500);
```

500 is plenty for 10k+ rps with sub-100 ms server-side latency. **But the
fix only moved the latency mean from 1,432 ms → 1,307 ms at 4k rps** — much
less than the theory predicted. That meant Gatling's pool wasn't the actual
binding constraint; we'd just *named* it the bottleneck because the math
looked right. The real choke was downstream — see B10.

### B10 — pgbouncer single-thread bind (one hot pod, three idle)

**Symptom**: even with `maxConnectionsPerHost=500`, 4k rps still produced a
mean wall time of ~1.3 s with p99 around 7 s. Adding more pgbouncer
replicas (2 → 4) made it slightly *worse*, not better.

**Diagnosis**: sampled `/proc/loadavg` directly inside each pgbouncer pod
during the test:

```
pod ...-2qm7t   loadavg 0.61 1.81 1.75   ← warm
pod ...-8v8k4   loadavg 1.71 3.67 2.15   ← saturated single core
pod ...-b55sr   loadavg 0.35 0.87 0.84   ← idle
pod ...-bckfr   loadavg 0.35 0.87 0.84   ← idle
```

One pod was at load average **3.67** (well over its single-CPU capacity);
the other three sat near 0.35–0.87. pgbouncer 1.x is **single-threaded by
design** (libevent + epoll), so each pod can saturate exactly one vCPU
regardless of the cgroup limit. The expected fix — more replicas — failed
because of **kube-proxy iptables connection stickiness**: Hikari's
long-lived TCP connections each pick a backend pod at handshake time and
stick to it for the connection's lifetime. With 4 app pods × 80 Hikari
connections established right after the rolling restart, the iptables RNG
happened to land most of them on `8v8k4`.

**Why this is structural**: Hikari `minimumIdle = max` (we set this so the
pool never shrinks during load) means once those long-lived connections are
established, they persist for `maxLifetime=30 min`. There's no
re-balancing. `kube-proxy` (in iptables mode, the EKS default) does
per-flow random selection, but for a fixed set of long-lived flows it's
just a one-time roll of the dice.

**Mitigations** (not yet applied — would take this above 4k):

1. Front pgbouncer with a real L7 LB that re-hashes per query (HAProxy in
   TCP mode with `balance leastconn` plus periodic connection refresh).
2. Bypass pgbouncer entirely for high-rps runs — app→RDS direct. With the
   bumped `max_connections=600`, 4 pods × 80 Hikari = 320 fits comfortably.
3. Use a multi-process pool router like
   [PgCat](https://github.com/postgresml/pgcat) or pgbouncer-rr fork that
   distributes work across worker threads.
4. Move to Aurora Postgres, which has its own pooling path that doesn't
   bottleneck on one client-side process.

### B11 — Hikari pool tightening when raised, not lowered

**Symptom**: bumping Hikari pool max from 50 → 80 (to give more
acquisition headroom) made the 4k rps mean latency *worse* (1,307 → 2,046
ms), not better.

**Diagnosis**: more Hikari connections meant more long-lived TCP flows
multiplexed onto the same hot pgbouncer pod (B10). The hot pod's
single-core process was already pegged; giving it 60% more flows to
multiplex over made it slower, not faster — context-switch overhead grew,
keep-alive pings competed with real traffic. App-side `latency_ms` p50
went from 33 ms → 44 ms accordingly.

**Lesson**: Hikari pool sizing isn't independent of the downstream layer.
When the proxy is the bind, more clients hurts. Counter-intuitive but real;
sizing pools without seeing where the queue actually forms is guesswork.

### Net stack improvements (so far)

| change | source of fix | which bottleneck |
|---|---|---|
| split liveness from readiness probe, relax timing | Helm chart | B1 |
| Java 21 virtual threads in Tomcat | application.yml | B2 |
| Hikari `connectionTimeout` 5 s → 30 s | DataSourceConfig.java | B2 |
| pgbouncer `default_pool_size` 50 → 120/200 | configmap.yaml | B3 |
| RDS `max_connections` 200 → 600 + reboot | RDS param group | B3 |
| right-sized pod CPU requests for the node budget | values-prod-load-3k.yaml | B5 |
| Gatling Gradle plugin: kept default `jvmArgs` (don't replace `--add-opens`) | build.gradle.kts | B6 |
| `imagePullPolicy: Always` on loadgen | Helm chart | B7 |
| Gatling `shareConnections()` | OrderSimulation.java | B8 |
| Gatling `maxConnectionsPerHost(500)` | OrderSimulation.java | B9 |
| **Open** — pgbouncer kube-proxy stickiness needs L7 LB or app-side balancer | (TBD) | **B10** |
| **Open** — Hikari pool sizing is downstream-coupled; need to size after fixing B10 | (TBD) | **B11** |

### Things the loadgen *shouldn't* have hidden — methodology lessons

- **Always tail the loadgen pod live during the first run** with new image
  or config. Three of the bugs above (B5–B7) silently produced "successful"
  runs with zero requests because the harness only checked for the .done
  sentinel. The harness now treats sentinel-too-fast as a failure (TBD).
- **Compare app-side `latency_ms` to client-side wall time at every rps
  step.** A widening gap is a clean signal that the bottleneck is not in
  the app. If we'd done that earlier, we'd have caught B9 in 30 seconds
  instead of pushing through 4 confusing test results.
- **Don't replace plugin-supplied JVM args; append.** B6 was a self-inflicted
  wound from "I'll just bump the heap" thinking. Plugin defaults often carry
  load-bearing flags (`--add-opens` here).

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
│   │   ├── sweep-design3.sh              Gatling rps sweep for Design 3
│   │   ├── pgbench-design2.sh            pgbench DB ceiling (Design 2 single-partition path)
│   │   ├── pgbench-design2-multi.sh      pgbench DB ceiling (Design 2 multi-partition path, stored proc)
│   │   ├── pgbench-design3.sh            pgbench DB ceiling (Design 3)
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

- **Find Design 2's actual plateau** — the c=64 step was still scaling
  near-linearly. Need to push c=128 and c=256 (with `|| true` guard so a
  single failed pgbench step doesn't kill the sweep) and watch where WAL
  bandwidth or shared-buffer pressure starts to bind.
- **K-sweep** at low values (K = 10, 100, 1000) to plot Design 1's
  "works → marginal → broken" curve precisely.
- **Instance-class sweep** (db.r6i.{2,4,8,16}xl) — lock-partitioning
  doesn't change with instance size, so Design 1's curve should be flat in
  rps regardless of cores; Design 2 should scale roughly with WAL fsync
  IOPS; Design 3 will barely move (it's bound by single-row commit, not
  CPU).
- **Aurora Postgres comparison** at the same workload (Aurora cluster is
  opt-in via `enable_aurora=true` in `terraform.tfvars`). Aurora's
  log-based commit avoids local fsync; expect Design 3's 445 ceiling to
  rise materially while Design 1's lock-manager pathology stays put.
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

## Status as of 2026-04-30

- Phase 0 harness: working, with `pg_wait_sampling` instrumentation and
  flame-graph generation.
- Phase 1 infrastructure: deployed, four images in ECR, RDS seeded
  (`max_connections=600`).
- All three designs measured at the DB ceiling on RDS:
  - Design 1: ~46 orders/sec at K=5000 (lock-manager bound).
  - Design 3: 445 tps DB ceiling via `pgbench` (single-row + WAL bound).
  - Design 2 multi-partition: ≥19,006 tps via `pgbench`, still scaling at c=64.
- Phase 1 end-to-end through the full Java app stack (Design 2):
  - 200 / 1k / 2k / **3k** rps: 100% success, p50=9–144 ms — **3k validated as the clean ceiling on 12-vCPU EKS**.
  - 4k rps: still 100% success, but multi-second tail. Bind point is one
    pgbouncer process pegged on its single CPU (B10), worsened by Hikari
    sizing that increases concentration on the same hot pod (B11).
  - To go higher requires either bypassing pgbouncer for the high-rps run
    (`PGSKIP_DB_HOST` direct to RDS), an L7 pooler that re-hashes per query,
    or option-A scale-up (vCPU quota raise + m6i.4xlarge nodes).
- Spec doc §7.4 records Phase 0 lock-manager attribution; §7.5 records the
  Phase 1 RDS pgbench ceilings for Designs 2 and 3.
- pgbench scripts in `aws/scripts/`:
  - `pgbench-design2.sh` — single-partition path (raw counter UPDATE).
  - `pgbench-design2-multi.sh` — full multi-partition algorithm via stored
    proc with auto-replenish, used to produce the Design 2 ceiling above.
  - `pgbench-design3.sh` — single-row UPDATE + ledger INSERT.

See `docs/db-design-spec.md` §7.4 for `LWLock:LockManager` attribution,
§7.5 for the pgbench ceilings, and `aws/RUNBOOK.md` for the full
phase-1 deployment recipe. The bottleneck-by-bottleneck story of the
Phase 1 end-to-end work is in
[Lessons learned](#lessons-learned-bottlenecks-and-fixes-on-the-road-from-250--3000-orderssec-end-to-end).
