# ADR-0001: Strangler-fig migration via a modular monolith

**Status:** Accepted · **Date:** 2026-08-13 · **Deciders:** Platform

## Context

We are moving a legacy monolith to microservices while it carries production traffic
heading for 10,000 rps. The migration has to be reversible at every step, because a
migration that can only go forwards is a migration that takes the business down when it
goes wrong.

The failure mode I care most about is not "the migration is slow". It is arriving at a
**distributed monolith**: services split by org chart or by database table, still sharing a
schema, still deploying together, now with network latency and partial failure added and
nothing gained. That outcome is worse than the monolith we started with, and it is the
common outcome.

## Decision

Four stages, with an explicit gate between each. **The order is deliberate: we earn the
module boundaries inside the process, where a wrong boundary costs a refactor, before we
pay for them over the network, where a wrong boundary costs an outage.**

| Stage | What changes | Gate to the next stage |
|---|---|---|
| 1. Legacy monolith | Nothing yet. Add request tracing, per-endpoint CPU and call-graph data | We can name the seams from data, not from opinion |
| 2. **Modular monolith** | Enforce module boundaries in-process. One package per bounded context, no cross-module table access, calls go through a module's public interface | A module can be called only through its interface, verified by a build-time check. Its tables are touched by nothing else |
| 3. Extract, one at a time | Move one module out behind the API gateway. Traffic shifted 1% → 100% | The extracted service holds its SLO for two weeks at 100%, and the monolith no longer reads its tables |
| 4. Microservices | Repeat. The monolith shrinks to whatever nobody has justified extracting | Never "done" — the monolith is allowed to survive if extraction has no payoff |

**Extraction order is by risk-adjusted value, not by ease.** First out: modules with high
deploy frequency and few dependencies. Identity/PII is extracted *early despite being
harder*, because the compliance requirement in
[ADR-0003](0003-pii-encryption.md) is far cheaper to satisfy in one service that owns the
data than across a monolith that reads it everywhere.

### Rollback at each stage

This is the part that makes the plan real:

| Stage | Rollback | Time to execute |
|---|---|---|
| 2 | Revert the commit. Boundaries are compile-time only, no runtime change | One deploy |
| 3, at 1–50% | Gateway route weight → 0%. The monolith path is still live and still tested in CI | Seconds, no deploy |
| 3, at 100% | Same route flip, but the monolith code is now stale — so it stays deployed and CI-tested for two weeks after cutover, as dead-but-warm code | Seconds, within the 2-week window |
| 3, after the window | The monolith path is deleted. Rollback is now forward-only: fix the service | Not a rollback — this is why the window exists |
| 4 | Per-service, standard deploy rollback | Minutes |

The two-week dead-but-warm window is the expensive part of this plan and the part most
teams skip. It is what converts "we think we can roll back" into "we rolled back last
Tuesday."

## Consequences

- **Slower than a rewrite, and deliberately so.** Stage 2 produces no visible product
  change, which makes it the stage most likely to be cut under pressure. It is also the
  stage that prevents the distributed monolith. Cutting it is the decision to accept that
  risk, and should be recorded as such.
- **Two code paths during stage 3**, so double the CI cost and a real risk of behavioural
  drift between them. Mitigated by shadow traffic: replay production reads against the new
  service and diff the responses before shifting any real traffic.
- **The team has to learn distributed failure while the migration is live.** Timeouts,
  retries with jitter, idempotency and circuit breakers become mandatory at stage 3, not
  stage 4.

## Rejected alternatives

**Big-bang rewrite.** Rejected on evidence, not taste: it requires a feature freeze on the
monolith for the rewrite's duration, and consumer-subscription revenue depends on
continuous funnel and pricing experiments. The freeze costs more than the migration saves.
It also has exactly one rollback point — the cutover — which is the worst possible risk
profile.

**Extract services directly from the legacy monolith, skipping stage 2.** This is the
fastest path to a distributed monolith. Without enforced in-process boundaries, the first
extraction discovers mid-flight that four other modules read its tables, and the "service"
ships with a shared database. Skipping stage 2 does not remove that work — it defers it to
the point where it is most expensive.

**Branch by abstraction inside the monolith, no gateway.** Cheaper, and genuinely a good
technique. Rejected as the primary mechanism because traffic shifting then lives in
application config rather than at the routing layer, so rollback needs a deploy. At 10,000
rps a deploy-shaped rollback is minutes of errors instead of seconds.

**Keep the monolith, scale it vertically.** Not rejected outright — this is the honest
baseline and it is cheaper than everything above. It is rejected only where the brief's
constraints bite: least-privilege network segmentation of PII is very hard to achieve
inside one process where every code path can reach every table. Where a module has no PII
and no independent scaling need, leaving it in the monolith remains the correct answer, and
stage 4 says so explicitly.
