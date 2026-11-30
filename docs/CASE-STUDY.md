# ComputeHub engineering case study

ComputeHub models compute capacity and asynchronous instance lifecycle in Perl and PostgreSQL. It uses a simulator to make concurrency, failure, and recovery reproducible with isolated data. The engineering goal was to preserve capacity and operation state across competing requests and worker failures while keeping the HTTP service responsive.

## Capacity under concurrent requests

The application serializes capacity decisions on the target node in PostgreSQL. Resource state and allocation changes share that transaction. A simple preflight read followed by an independent write would leave a race between callers. The row lock makes the rule easier to reason about at the cost of contention on the same node.

An earlier 20-request contention burst returned four accepted operations, one capacity conflict and 15 bounded `db_busy` responses. Every attempt received a response. The accepted operations kept their original identities and settled with one receipt and one terminal transition each. For a demo deployment, bounded admission keeps excess work visible to the caller and leaves the connection pool predictable.

## Durable work and recovery

![Fault and recovery observations from isolated test fixtures](diagrams/fault-tolerance.svg)

A lifecycle request commits its operation and outbox intent in one transaction. A dispatcher delivers the intent to Minion. Delivery generations prevent stale jobs from acquiring a new claim. The worker uses a fenced lease, and the simulator persists a receipt alongside its effect. Recovery can consume a committed receipt after a lost acknowledgement. A retry without that record could repeat work or leave capacity reserved indefinitely.

This design adds a dispatcher and explicit recovery state. It keeps the HTTP request short, makes blocked delivery diagnosable, and allows recovery after process termination without relying on an in-memory queue. The simulator participates in PostgreSQL transactions. A real external provider would require its own idempotency and reconciliation contract before these guarantees could be extended to it.

## Separating PostgreSQL privileges

The release uses four PostgreSQL identities. An explicit migrator owns domain and Minion schema changes. The HTTP service reads and writes the resource and lifecycle records it needs, and reads queue state for diagnostics. The dispatcher owns the delivery path and can enqueue and check Minion jobs. The worker manages job state and heartbeats, applies simulator effects and records receipts. The background roles have a column-scoped `UPDATE` grant on node availability because PostgreSQL requires update permission on at least one column for the row lock, even when those paths do not change node data.

Minion enables its migration check when opening the queue connection. When the ledger is current, Mojo::Pg can verify that version with read access and return before DDL. This keeps the deployment order significant. The migrator must bring both ledgers to the approved versions before the runtime services start. A mismatched ledger is a rollout stop because the services cannot repair it with their restricted grants.

The local PostgreSQL 19 rehearsal migrated the domain to version 2 and Minion to version 25. All 18 DDL and ledger-write checks against the three runtime roles were denied. The roles still supported enqueue, visibility, worker heartbeat and provision/delete with idempotent replay before and after a clean service restart. The observed worker heartbeat advanced after 300.7 seconds. This evidence applies to the tested release and grants. Deployment must verify the actual roles and schema versions separately. [Deployment runbook](DEPLOYMENT.md)

## Responsiveness with a slow database

During the initial connection-stall experiment, both HTTP workers could wait on PostgreSQL and zero of ten concurrent liveness probes met the 500 ms target. The revised design has two DB executors per HTTP worker, one bounded FIFO position per worker, and a separate diagnostic slot shared by readiness and metrics. It trades more child processes and explicit admission control for connection reuse and a responsive event loop during database faults.

| Experiment | Observed result |
|---|---|
| Mixed 60-second workload at five requests per second | All 75 liveness calls met 250 ms, with p95 20.1 ms. Of 188 resource attempts, 186 returned the expected response within two seconds and two returned `db_busy`. |
| Connection reuse | All four executor processes reused their PostgreSQL sessions. Cold checkout p95 was 770.5 ms across four observations. Warm checkout p95 was 82.2 ms across 182 observations. |
| Session footprint | 117 samples observed a peak of ten tagged workload sessions and 14 sessions for the role. The planning ceiling includes 19 workload sessions and five reserved for operations. |
| Established connection fault under full occupancy | Five liveness probes completed within 24.673 ms. Readiness returned 503 after 2.042 s. The background operation recovered in 18.818 s. |
| Worker lease | No expiries in 41 samples. Claim-to-finalization took at most 2.595 s, supporting the chosen 30-second simulator lease. |

These measurements used an isolated PostgreSQL target reached over SSH forwarding. The topology and workload are part of the result. The figures establish a reproducible baseline for the simulator and do not represent production scale. See the connection model and the workload commands. [0003-postgresql-connection-budget.md](adr/0003-postgresql-connection-budget.md) · [Testing](TESTING.md)

## Co-located VPS verification

The isolated VPS fixture ran application processes and PostgreSQL on the same host with a verified TLS database route. It used the release source at `0cf2f651c99c03c983a6dfb82287cf583c9f699c` and a verification-only image derivative with process inspection tooling. Process, fault, load and reload suites passed with 8, 7, 199 and 6 top-level assertions respectively. These measurements describe the fixture and workload. The Compose smoke and background heartbeat checks provide separate deployment evidence. [Release provenance](DEPLOYMENT.md#release-provenance)

| Experiment | Observed result |
|---|---|
| Mixed workload | All 300 responses met their route targets, with zero transport failures. All 75 liveness probes met 250 ms, with p95 9.923 ms. All 188 applicable resource requests met two seconds. |
| Same-node provision burst | All 20 requests reached the server and completed. Four returned HTTP 202, two returned 409, and 14 returned 503. |
| PostgreSQL sessions and leases | Peak sessions were 7 tagged and 10 for the same role against budgets of 19 and 24. Of 41 worker leases sampled, zero expired. The p99 and maximum claim-to-finalization time were both 35.688 ms. |
| Database fault with full executor occupancy | All five liveness probes completed, with a maximum of 14.044 ms. Readiness returned 503 after 2.0155 s while idle and 2.0205 s under occupancy. An interrupted operation recovered in 5.618 s with a replacement worker. |
| Hypnotoad reload | Two workers from each generation overlapped and served requests. Overlap was observed in 3.416 s, and peak sessions were 3 tagged and 5 for the same role. Twelve probes spanning startup and reload produced eight HTTP 200 responses and four transport errors. The data cannot attribute the transport errors to individual phases. |

![API request latency relative to the tested route targets](diagrams/api-p95.svg)

![Observed PostgreSQL sessions and the planned connection budget](diagrams/postgresql-budget.svg)

Bounded admission makes overload visible through HTTP 503. Recovery of a missing acknowledged job took 66.159 s against a 120-second bound. An acknowledged job still active before the domain claim recovered in 60.117 s, 0.117 s above its 60-second target. The timer includes dispatcher startup. The interval from both background services ready remains unmeasured. The test's broader observation window verified the eventual single terminal result. The simulator keeps its 30-second worker lease. Startup/reload transport attribution, lossless reload and reload in the release app cgroup remain follow-up checks.

The private VPS deployment passed a separate end-to-end simulator smoke with the published image. Provision, start, stop and delete reached terminal success, each with a single receipt and stable replay identity. All three allocation dimensions returned to their original capacity. The same documented sequence also ran locally against a fresh TLS PostgreSQL fixture, and Swagger UI rendered the release contract. Public HTTPS smoke remains pending. [Simulator walkthrough](DEMO.md)

## Recovering data separately from containers

The application and queue share an operational consistency boundary. The local rehearsal backed up both on a quiescent PostgreSQL 19 source with a dedicated read-only role. A different identity restored to a separate database in one transaction and the runtime grants were applied to that target. All 310 schema, row and sequence fingerprint records matched. On the restored target, authenticated provision, delete and exact replays passed. The source fingerprint stayed unchanged throughout.

| Local rehearsal operation | Measured result |
|---|---|
| Consistent `pg_dump` | 0.36 s for the command and a 36,048-byte archive |
| Single-transaction `pg_restore` | 0.38 s for the command, excluding grant reapplication and validation |
| Offline switch to a compatible staged build | 2.42 s from container creation through readiness, an authenticated read of the original operation and Minion registration |
| First-release safe stop | 0.20 s from HTTP `QUIT` to exit after the background services had drained |

Container rollback preserves the database. Applying an older image after a schema change requires compatibility evidence for that specific pair. The offline switch here used two compatible builds of the same release, with no image pull or schema migration. The small synthetic fixture timings establish recovery mechanics and provide no production recovery objective.

The diagnostic rehearsal detected blocked delivery without changing stored state. The guarded command rejected a nonblocked operation, rearmed the blocked one, and preserved its original ID and single terminal outcome. During a separate local PostgreSQL pause, protected metrics returned 503 in 2.056 s and readiness returned 503 in 2.032 s. Readiness recovered after unpause. [Deployment runbook](DEPLOYMENT.md)

## What the verification proves

The two required CI jobs isolate unit/HTTP checks from a disposable PostgreSQL fixture with verified TLS. The recorded CI baseline passed 445 unit/HTTP checks and 125 PostgreSQL checks. The integration runner rejects skipped required files and names its three lifecycle regressions explicitly. The advisory Devel::Cover reports list unloaded modules and unobserved child processes. [Test matrix](TESTING.md)

The reviewer demo uses synthetic data and the same resource and lifecycle contract as the verification suites. The deployment runbook records image provenance, rollout requirements and activation status. [Deployment runbook](DEPLOYMENT.md)
