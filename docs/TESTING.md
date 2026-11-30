# Testing ComputeHub

ComputeHub tests transactional capacity, asynchronous delivery and recovery using synthetic resources and a simulated provider. The checks cover database state and externally visible API outcomes. Measured performance belongs to the fixture and workload described below.

## Verification at a Glance

| Verified workload | Observed result |
|---|---|
| Reference CI | 445 unit and HTTP checks and 125 required PostgreSQL checks |
| Reliability fixture | 220 top-level checks across process, fault, load and reload suites |
| Mixed traffic | 300 of 300 expected responses within route targets at an offered rate of 5 requests/s. Liveness p95 was 9.923 ms. |
| Contention and sessions | 20 burst attempts yielded 4 acceptances, 2 capacity conflicts and 14 explicit overload responses. Peak tagged and same-role counts were 7/19 and 10/24 of their budgets. |
| Leases | Zero expiries in 41 observations. Claim-to-finalization p99 was 35.688 ms. |
| Database fault | All 5 liveness probes completed within 14.044 ms under a four-executor stall. Readiness returned HTTP 503 in 2.016 s idle and 2.021 s occupied. |

## Engineering properties verified

| Property | Evidence |
|---|---|
| Consistency | A reservation and its node capacity change atomically. Failed and uncertain operations preserve the tested database and allocation invariants. |
| Concurrency | Competing reservations respect the node capacity bound. Simultaneous requests receive observable acceptance, conflict or bounded-admission results. |
| Durability | The committed outbox survives interruptions. Replacement workers reconcile durable simulator receipts and settle the operation once. |
| Idempotency | Replaying the same lifecycle request preserves the operation ID. Each accepted operation records one simulator receipt and one terminal outcome. |
| Bounded admission | Busy HTTP workers reject excess database work explicitly. The contention burst exercised the queue and produced 14 HTTP 503 outcomes. |
| Fault isolation | Liveness remains available during the exercised database stalls while readiness accurately signals PostgreSQL unavailability. |
| Recovery | Process and database faults exercise replacement workers, stale delivery generations and retained capacity on uncertain deletion. The measured timing exceptions are listed below. |

## Test layers

| Layer | What it verifies | Success criteria |
|---|---|---|
| Unit and HTTP | Configuration and input validation, authentication and status codes, request deadlines, bounded database admission and diagnostics | All required assertions execute and pass. Temporary listeners and child processes are released. |
| PostgreSQL integration | Migrations, constraints, competing reservations, lifecycle transactions, replay identity, outbox and Minion settlement | TLS and role preflight passes. The required files execute their assertions, invariants hold and the fixture is removed. |
| Process and database faults | Duplicate or delayed delivery, interrupted work, backend refusal, TLS stall, reply reset and active connection stalls | Recovery preserves the original operation and durable effect. Liveness and readiness meet their fault-specific criteria. |
| Load and reload | Paced mixed traffic, a contention burst, connection reuse, lease duration and Hypnotoad worker generation overlap | Attempt counts reconcile, session budgets hold and measured outcomes meet their scenario criteria. Record unsuccessful probes and unsupported comparisons. |
| Release smoke | Exact image startup, TLS, separated database roles, protected metrics and a full simulator lifecycle | The pinned image runs the API, dispatcher and worker. Steps settle with stable replay, one receipt per operation and full capacity returned on deletion. |

The regular CI pipeline has separate Unit and HTTP and PostgreSQL jobs. An observed reference run recorded **445 unit and HTTP checks** and **125 required PostgreSQL checks**. The PostgreSQL job verifies the certificate and expected database/role before running `migrations.t`, `resources.t`, `lifecycle.t` and `lifecycle_minion.t`. Coverage is advisory. Child-process coverage is reported with its instrumentation limits.

## Reproduce the checks

Run from the repository root using Perl 5.42, Carton 1.0.35, a C compiler, `make`, and PostgreSQL client headers and `pg_config`. Install the dependencies from the checked-in lock. The database fixture also requires Docker and OpenSSL.

```sh
perl -S carton install --deployment
env COMPUTEHUB_RUN_PG_TESTS=0 perl -S carton exec -- prove -lr t/unit t/http
perl -S carton exec -- perl -S perlcritic --profile .perlcriticrc --only lib/ComputeHub.pm lib/ComputeHub
script/ci_postgres_fixture perl -S carton exec -- perl -Ilib script/test_postgres_ci
```

The wrapper starts its own disposable PostgreSQL container, checks TLS and identity and removes its own container and temporary inputs. Use an isolated fixture for the opt-in process, fault, load and reload checks. The process and reload checks require working process inspection through `/bin/ps`. The reload subprocess needs access to the locked Perl modules when its environment is reduced.

```sh
COMPUTEHUB_RUN_PROCESS_TESTS=1 script/ci_postgres_fixture \
  perl -S carton exec -- prove -lv t/integration/lifecycle_process.t
COMPUTEHUB_RUN_PG_FAULT_TESTS=1 script/ci_postgres_fixture \
  perl -S carton exec -- prove -lv t/integration/postgres_faults.t
COMPUTEHUB_RUN_LOAD_TESTS=1 script/ci_postgres_fixture \
  perl -S carton exec -- prove -lv t/integration/lifecycle_load.t t/integration/lifecycle_reload.t
```

Run failure injection only inside the dedicated fixture. Check the TLS connection and target identity before migrations, generate synthetic records, and verify cleanup after the run. The local fixture commands reproduce the scenario definitions. Their timing depends on placement, resources and platform.

## Console verification

From `console/`, install the lockfile with `npm ci` and run `npm test`. The suite covers deterministic scenarios, cancellation, capacity accounting, and admission and response handling at the local proxy. Browser scenario results are synthetic. The [Console guide](CONSOLE.md#verify-and-build) covers both local builds and a project-subpath preview.

## Measured PostgreSQL and process verification

The recorded performance fixture placed the HTTP processes and a dedicated PostgreSQL 19.0 container on the same Linux host. The database and test processes shared a private loopback namespace with no published host ports. The fixture used its own TLS CA, login and data. Optional monitoring was disabled. A separate exact-release smoke verified application behavior with the deployment's split database roles and its resource ceilings.

| Fixture file | Executed top-level TAP checks | Wall time |
|---|---:|---:|
| `lifecycle_process.t` | 8 | 262 s |
| `postgres_faults.t` | 7 | 38 s |
| `lifecycle_load.t` | 199 | 68 s |
| `lifecycle_reload.t` | 6 | 5 s |
| **Total checks** | **220** | |

All four files passed their test assertions. Some review criteria remain open, as described below.

### Transactional capacity and load

Competing requests exercise the node-level transaction lock and capacity invariants. An accepted lifecycle operation must preserve its identity on replay, persist one simulator receipt and reach one terminal outcome. A contention result can be a capacity conflict or an explicit bounded-admission response.

| Measurement | Result and criterion |
|---|---|
| Paced mixed traffic | **300 of 300** expected responses within their route targets over **60.003 s**, at five attempts per second. The client cap was 10 in flight. The observed peak was one. |
| Liveness | **75 of 75** responses within 250 ms. Client p95 **9.923 ms**. |
| Resource requests | **188 of 188** applicable attempts within 2 s. |
| Readiness | **37 of 37** attempts within 4 s. |
| Contention | Of 20 requests, 4 returned HTTP 202, 2 returned HTTP 409 and 14 returned HTTP 503 with bounded admission. The 300 mixed attempts and 20 burst attempts had zero transport failures. |
| Session budget | Peaks of **7 tagged workload sessions** and **10 same-role sessions**, against budgets of 19 and 24 respectively. |
| Worker lease | **0 expiries among 41 observations**. Claim-to-finalization p99 **35.688 ms**. The simulator lease is 30 s. |

![Client p95 latency by endpoint in the paced workload](diagrams/api-p95.svg)

![Observed PostgreSQL sessions versus their distinct budgets](diagrams/postgresql-budget.svg)

Both serving HTTP workers reused PostgreSQL connections. Warm checkout p95 was 0.840 ms for 186 samples. Cold checkout p95 was 18.815 ms for two samples, a small group for estimating tail latency. The observed workload is a fixed-rate scenario with a separate short burst. The offered rate is the test input. System throughput limits were not measured.

### Fault injection and recovery

The database drill covers connection refusal, TLS stalls, reply resets and established-link stalls. The fault-specific liveness criterion is HTTP 200 within 500 ms and the applicable idle readiness criterion is HTTP 503 within four seconds. With four occupied database executors during an established-link stall, all five liveness probes passed with a maximum of **14.044 ms**. Idle readiness returned HTTP 503 in **2.016 s**, and occupied readiness returned HTTP 503 in **2.021 s**. Replacing the worker after a background interruption recovered the operation in **5.618 s** and produced one simulator receipt.

![Liveness, readiness and recovery during the measured fault scenarios](diagrams/fault-tolerance.svg)

The process checks verify that a missing or stalled queue handoff preserves the original operation. They also cover guarded rearm, retention of capacity on an uncertain delete and release on a confirmed delete. A missing acknowledged job recovered in **66.159 s** against its 120 s bound. A still-present acknowledged job stalled before the domain claim recovered in **60.117 s**, **0.117 s** above the 60 s target. That timer includes dispatcher startup. The interval measured from both background services ready remains unverified.

### Reload and release limits

The reload check observed two old and two replacement Hypnotoad workers serving during overlap. The in-test sampler measured three tagged workload and five same-role sessions. Of 12 combined startup and reload probes, eight returned HTTP 200 and four had transport failures. The aggregate does not attribute those failures to a phase. Lossless reload and reload inside the production image's app cgroup remain unverified.

The separate release smoke used the immutable v0.1.0 image and confirmed the private API with distinct PostgreSQL roles, denied DDL and ledger writes for runtime roles, and observed dispatcher and worker progress. Provision, start, stop and delete each reached one terminal result. Replay preserved identity and deletion returned CPU, memory and storage capacity. These results apply to the simulator and the tested topology. Public HTTPS and performance of a real provider were outside the exercised scope.
