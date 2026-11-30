# ComputeHub

**Compute Infrastructure Management Platform** for transactional CPU, memory and disk allocation and asynchronous instance lifecycle management. The provider simulates instance effects in PostgreSQL.

**Current version:** v0.1.0 · **Project status:** Active development

[Project Website](https://vladisslav.github.io/ComputeHub-Platform/) · [Interactive Demo](https://vladisslav.github.io/ComputeHub-Platform/#getting-started) · [Architecture](docs/ARCHITECTURE.md) · [Engineering Case Study](docs/CASE-STUDY.md) · [Performance & Reliability](https://vladisslav.github.io/ComputeHub-Platform/#performance) · [API Reference](docs/openapi.yaml)

[![Quality](https://github.com/vladisslav/ComputeHub-Platform/actions/workflows/quality.yml/badge.svg?branch=main)](https://github.com/vladisslav/ComputeHub-Platform/actions/workflows/quality.yml) [![Console and Pages](https://github.com/vladisslav/ComputeHub-Platform/actions/workflows/pages.yml/badge.svg?branch=main)](https://github.com/vladisslav/ComputeHub-Platform/actions/workflows/pages.yml)

## Engineering highlights

- **Data consistency and concurrency.** PostgreSQL row locks serialize competing allocations on the same node. The allocation and its resource state change atomically.
- **Reliability and idempotency.** Lifecycle writes return an operation URL. Exact replay preserves its identity, and a transactional outbox, fenced leases and durable simulator receipts support recovery after worker interruption.
- **Performance and resource efficiency.** Bounded database admission, reusable connections and independent liveness keep PostgreSQL work from blocking the HTTP event loop.

**Stack:** Perl, Mojolicious/Hypnotoad, PostgreSQL, Minion, Docker Compose, OpenAPI and GitHub Actions. The Console uses React, TypeScript, Vite, TanStack Query and Recharts.

![ComputeHub HTTP admission, transactional storage, outbox delivery and Minion execution](docs/diagrams/architecture.svg)

## Measured verification

Recorded suites passed **445 Unit/HTTP checks**, **125 PostgreSQL integration checks**, and **220 VPS reliability checks**. The Console suite contains **16 tests**. In an isolated co-located TLS fixture, **300/300** mixed attempts met their route targets at an offered rate of **5 requests/s**. Liveness p95 was **9.923 ms** over 75 probes. PostgreSQL peaked at **7/19** tagged workload sessions and **10/24** same-role sessions.

The three ComputeHub services have combined **configured limits** of **512 MiB RAM and 1 vCPU**, excluding PostgreSQL. The workload describes the test input. Maximum throughput remains unmeasured. [Test conditions and recovery and reload limitations](docs/TESTING.md)

## Try ComputeHub

From the checkout root with Node.js 24:

```sh
cd console
npm ci
npm run dev:demo
```

Open [Project Overview](http://127.0.0.1:5173/#home) or jump to [Getting Started](http://127.0.0.1:5173/#getting-started). Use **Dashboard** to add a node, reserve and release resources, or create and manage an instance. Memory and disk use GiB in the management views. **Getting Started** also offers Quick Overview, Technical Demo and Developer Review. The browser demo uses synthetic data, with separate environments for independent management and guided scenarios. [Live Console setup](docs/CONSOLE.md#connect-live-console-locally) connects privately to a real REST backend.

[![Console Dashboard with quick actions and resource allocations](docs/screenshots/en/dashboard.png)](docs/screenshots/en/dashboard.png)

## Technical documentation

| Read | Covers |
|---|---|
| [Architecture](docs/ARCHITECTURE.md) · [ADRs](docs/adr/) | Transaction boundaries, delivery and connection budgets |
| [Case study](docs/CASE-STUDY.md) · [Testing](docs/TESTING.md) | Design tradeoffs, measured results and reproducible checks |
| [Backend demo](docs/DEMO.md) · [OpenAPI](docs/openapi.yaml) | Disposable PostgreSQL walkthrough, lifecycle replay and Swagger UI |
| [Deployment](docs/DEPLOYMENT.md) · [Roadmap](docs/ROADMAP.md) | Immutable release, operator procedures and remaining work |

The published `v0.1.0` Linux/amd64 image retains its original source provenance. [Pinned release and verification](docs/DEPLOYMENT.md#release-provenance)
