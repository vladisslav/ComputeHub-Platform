# ADR 0003 — PostgreSQL connection budgeting

**Status** Accepted on 2026-11-26 and amended on 2026-11-27.

## Context

An isolated PostgreSQL 19 measurement target had `max_connections = 100`, three superuser-reserved slots, no extra reserved slots and no per-role connection limit for the measured login. That leaves 97 ordinary slots across the server under the observed settings. Other clients and databases can consume those slots.

The PostgreSQL driver's `max_connections` setting limits cached idle handles. The number of application processes and executors bounds their in-flight connections. The one-request FIFO position holds no PostgreSQL connection. [Mojo::Pg documentation](https://metacpan.org/release/SRI/Mojo-Pg-5.01/view/lib/Mojo/Pg.pm)

## Decision

Budget for two Hypnotoad workers per generation and two overlapping generations during reload. Give each HTTP worker two application executor connections and one shared readiness and metrics connection. Run one Minion worker and one dispatcher.

| Consumer | Planning assumption | Sessions |
|---|---|---:|
| HTTP resource and lifecycle calls | Four workers during reload, two DBI children each | 8 |
| HTTP readiness and metrics | One diagnostic child for each of the four workers | 4 |
| Minion domain work | One worker with two job slots, one domain session per job | 2 |
| Minion backend | One worker control session and one backend session per job | 3 |
| Outbox dispatcher | One domain session and one enqueue session | 2 |
| Operations | Migration, observation and administrative headroom | 5 |
| **Total** | **19 workload sessions and five operational slots** | **24** |

Count same-role sessions across databases when a login is shared. Compare the ceiling and sampled peaks with the estimate. Recalculate before adding HTTP or Minion workers, deployment replicas, independent pools or more overlapping processes.

## Consequences

Collect samples during mixed load, contention, database faults and overlapping Hypnotoad generations. Report client and server latency, the FIFO wait, new connection checkout and warm checkout, and operation execution separately. The current comparative runs include SSH forwarding and the network path between the local application and VPS PostgreSQL. A separate co-located fixture repeated the workload with ComputeHub and PostgreSQL on the same VPS. [Case study](../CASE-STUDY.md#co-located-vps-verification)
