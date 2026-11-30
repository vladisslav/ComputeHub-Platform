# ComputeHub roadmap

**Current version:** v0.1.0 · **Project status:** Active development

## Delivered capabilities

| Area | Delivered |
|---|---|
| Resource API | Compute node capacity, transaction-safe reservations and protected resource endpoints |
| Asynchronous lifecycle | PostgreSQL-backed simulator, durable outbox and Minion delivery, fenced leases, operation status and operator recovery |
| Concurrency and resilience | Bounded database admission, explicit connection budgets, protected metrics, process recovery and database fault drills |
| Quality and CI | Locked Perl dependencies, separate unit/HTTP and disposable PostgreSQL jobs, advisory coverage and source quality checks |
| Website and Console | Bilingual project overview with three self-guided routes, six browser scenarios hosted on GitHub Pages and a local Live REST adapter |
| Release and walkthrough | Published v0.1.0 image, private deployment smoke, reproducible loopback demo and local OpenAPI viewer |

[Case study](CASE-STUDY.md) · [Test matrix](TESTING.md)

## Open work

- Measure pre-claim recovery with both background services already ready. The original measurement included dispatcher startup.
- Attribute transport failures to startup and reload phases and test lossless Hypnotoad reload in the release application's cgroup.
- Validate public HTTPS ingress and an external smoke separately from the completed private deployment.

[Deployment](DEPLOYMENT.md) · [Case study](CASE-STUDY.md#co-located-vps-verification)

The current lifecycle uses a PostgreSQL-backed simulator. Integration with a real provider depends on renewable worker leases and reconciliation of provider state after interrupted requests. [Architecture](ARCHITECTURE.md)
