# ADR-0006: SLO burn-rate alerting, with a hard cardinality budget

**Status:** Accepted · **Date:** 2026-08-13 · **Deciders:** Platform

## Context

At 10,000 rps, two things break that work fine at 100 rps.

**Threshold alerts stop meaning anything.** "Error rate > 1%" fires on a 30-second blip
that consumed 0.07% of the month's error budget, and it fires at 3am. After the third
false page the team mutes the channel, and the alert that mattered arrives in a muted
channel.

**Metrics cost real money, and the cost is cardinality, not volume.** Prometheus charges
roughly 8 KB of memory per active series. One well-meaning `user_id` label on a request
counter, across millions of users, is not a large metric — it is an unbounded one, and it
takes the monitoring system down during the incident it was added to diagnose.

## Decision

### Alert on SLO burn rate, not on thresholds

| SLO | Target | Error budget |
|---|---|---|
| Availability (edge, non-5xx) | 99.9% | 43 min/month |
| Latency | p99 < 200 ms | 1% of requests may exceed |
| Checkout success | 99.5% | The one the business actually feels |

Multi-window, multi-burn-rate, which is what makes an alert *actionable*: the burn rate
tells the responder how long they have.

| Burn rate | Windows | Budget consumed | Action |
|---|---|---|---|
| 14.4x | 1 h **and** 5 min | 2% | **Page.** Budget gone in ~2 days |
| 6x | 6 h **and** 30 min | 5% | **Page** |
| 1x | 3 d **and** 6 h | 10% | **Ticket.** Nobody wakes up |

The short second window is what stops a resolved spike from paging ten minutes after it
ended. A slow burn is a real problem and it is a *working hours* problem — encoding that
distinction is most of what "actionable" means.

**Every alert carries a `runbook_url` annotation, and CI fails if it does not.** An alert
whose runbook does not exist is an alert that trains people to ignore alerts. See
[`docs/runbooks/`](../runbooks/).

### The four non-obvious SLIs that page

The golden signals are table stakes. These are the ones this architecture specifically
needs, each traceable to the decision that created the risk:

| SLI | Threshold | Why it pages | From |
|---|---|---|---|
| **Cache hit ratio** | < 80% for 10 min | Drops database read load 5x when it degrades; a cold cache is a database outage in waiting | [architecture.md §4](../architecture.md#4-data-tier) |
| **CDC replication lag** | > 10 s | Fails silently and serves stale data; an unconsumed WAL slot eventually fills the primary's disk | [ADR-0005](0005-data-ownership.md) |
| **Consumer group lag** | > 60 s of backlog | Async work quietly stops; users see entitlements that never arrive | [ADR-0002](0002-service-communication.md) |
| **KMS throttling / data-key cache miss rate** | Any throttle | Shared account quota; PII writes fail closed, which is correct and also an outage | [ADR-0003](0003-pii-encryption.md) |

Saturation alerts — CPU, memory, disk — are **tickets, not pages**, except disk, which
pages at a projected-full-in-4-hours rate rather than at a percentage. "CPU > 80%" is not an
incident; it is a capacity conversation, and paging on it is the classic way to teach a
team that pages are noise.

### Cardinality budget, enforced

**Banned as metric labels:** `user_id`, `session_id`, `request_id`, `email`, raw URL path,
full error message. These go on **traces and exemplars**, where high cardinality is the
point, not on metrics, where it is fatal.

- Route labels are the **matched route template** (`/users/:id`), never the raw path.
- **Budget: 10,000 active series per service.** Exceeding it fails the PR, via a check
  against a metrics linter in CI.
- An exemplar links a latency histogram bucket to a specific trace, so "which request was
  slow?" is answered by clicking through — without ever putting a request ID in a label.

The arithmetic behind the budget: 40 services at 10,000 series is 400,000 series, roughly
3 GB of Prometheus memory and ~2.3 billion samples/day at a 15-second scrape. One unbounded
label multiplies that by the size of the unbounded set, which is why this is a hard gate and
not a guideline.

### Traces and logs

- **OpenTelemetry** for traces, propagated through **MSK message headers** as well as HTTP.
  Without that, [ADR-0002](0002-service-communication.md)'s async paths are invisible.
- **Tail-based sampling**: keep 100% of errors and of anything over the latency budget,
  1% of successful requests. Head sampling alone throws away exactly the traces worth
  keeping, because errors are rare.
- **Structured JSON logs, no PII in log lines** — logs are replicated to more places, with
  weaker access control, than any database. This is a lint rule and a code-review item, not
  a hope. Ties directly to [ADR-0003](0003-pii-encryption.md).
- Logs are for debugging one request; metrics are for alerting. **We do not alert off log
  patterns** — it is slow, expensive, and it breaks when someone rewords a message.

## Consequences

- **SLO alerting is harder to set up** and requires the team to agree on a target, which is
  a product negotiation as much as a technical one. That negotiation is the valuable part.
- **A 99.9% availability SLO permits 43 minutes of downtime a month**, and the team must be
  genuinely willing to spend it. An error budget nobody is allowed to consume is a 100% SLO
  with extra ceremony.
- **The cardinality budget will block someone's PR** during an incident, and it will feel
  obstructive. The escape hatch is a trace or an exemplar, which is why they are mandatory.
- **Tail-based sampling needs a stateful collector tier** that buffers spans until a trace
  completes. Real infrastructure, real cost.

## Rejected alternatives

**Threshold alerting on the golden signals.** Simple, universally understood, and works at
low volume. Rejected because it cannot distinguish a blip from a sustained failure, so it
either pages constantly or is set so wide it misses real degradation. It also gives the
responder no sense of urgency — burn rate does.

**CloudWatch alone.** Fewer moving parts, no cluster to run, and it is where infrastructure
metrics already are — which is why we still send infrastructure metrics and logs there.
Rejected as the primary application-metrics system: PromQL-equivalent burn-rate queries are
awkward, custom metrics get expensive per-metric at this cardinality, and every Kubernetes
exporter in the ecosystem speaks Prometheus. We use both, deliberately, and the README says
which goes where.

**Full managed observability (Datadog, New Relic).** Genuinely better product and would
save weeks. Rejected on unit economics for a low-ARPU consumer business: per-host and
per-custom-metric pricing across a fleet that scales to 34+ nodes, with the cardinality
volumes above, becomes a top-five infrastructure line item — and the pricing scales with
exactly the thing we most want engineers to add freely. Worth re-costing at a specific
headcount and fleet size rather than dismissing permanently.

**Log everything and query it (ELK as the alerting substrate).** Rejected on cost and
latency: log-based alerting at 10,000 rps means indexing everything to ask questions a
counter answers for free, and the alert arrives after the indexing lag — which is longest
exactly when volume spikes, which is during the incident.
