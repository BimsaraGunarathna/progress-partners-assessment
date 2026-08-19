# ADR-0001: Strangler-fig migration via a modular monolith

**Status:** Accepted · **Date:** 2026-08-13 · **Deciders:** Platform

## Context

A legacy monolith moves to microservices while carrying traffic heading for 10,000 rps, so every
step has to be reversible. The failure I care about is not a slow migration — it is the
**distributed monolith**: services split by org chart or by table, still sharing a schema, still
deploying together, now with network latency added and nothing gained.

## Decision

Four stages, an explicit gate between each. **Earn the module boundaries in-process, where a wrong
boundary costs a refactor, before paying for them over the network, where it costs an outage.**

| Stage | What changes | Gate to the next stage |
|---|---|---|
| 1. Legacy monolith | Add request tracing, per-endpoint CPU and call-graph data | We can name the seams from data, not opinion |
| 2. **Modular monolith** | Boundaries enforced in-process: one package per bounded context, no cross-module table access, calls through a module's public interface | A module is callable only through its interface, verified by a build-time check. Its tables are touched by nothing else |
| 3. Extract, one at a time | Move one module out behind the API gateway. Traffic shifted 1% → 100% | The service holds its SLO for two weeks at 100%, and the monolith no longer reads its tables |
| 4. Microservices | Repeat. The monolith shrinks to whatever nobody has justified extracting | Never "done". The monolith survives if extraction has no payoff |

**Order is by risk-adjusted value, not ease.** First out: high deploy frequency, few dependencies.
Identity/PII goes early *despite being harder*, because [ADR-0003](0003-pii-encryption.md) is far
cheaper in one service that owns the data than across a monolith that reads it everywhere.

### Rollback at each stage

| Stage | Rollback | Time |
|---|---|---|
| 2 | Revert the commit. Boundaries are compile-time only | One deploy |
| 3, at 1–50% | Gateway route weight → 0%. The monolith path is still live and CI-tested | Seconds, no deploy |
| 3, at 100% | Same route flip, but the monolith code is now stale, so it stays deployed and CI-tested for two weeks after cutover, as dead-but-warm code | Seconds, within the window |
| 3, after the window | Monolith path deleted. Forward-only: fix the service | Not a rollback. This is why the window exists |
| 4 | Per-service deploy rollback | Minutes |

The two-week dead-but-warm window is the expensive part, and the part most teams skip.

## Consequences

- **Slower than a rewrite, deliberately.** Stage 2 ships no visible product change, so it is both the
  stage most likely to be cut under pressure and the one that prevents the distributed monolith.
- **Two code paths during stage 3**: double CI cost and real drift risk. Mitigated by replaying
  production reads against the new service and diffing responses before shifting real traffic.
- **The team learns distributed failure while the migration is live.** Timeouts, jittered retries,
  idempotency and circuit breakers become mandatory at stage 3, not stage 4.

## Rejected alternatives

**Big-bang rewrite.** Needs a feature freeze, and subscription revenue depends on continuous funnel
and pricing experiments. The freeze costs more than the migration saves. One rollback point.

**Extract straight from the legacy monolith, skipping stage 2.** The fastest path to a distributed
monolith: the first extraction discovers mid-flight that four other modules read its tables and ships
with a shared database. Skipping stage 2 defers that work to where it costs most.

**Branch by abstraction, no gateway.** Cheaper and a good technique, but traffic shifting then lives
in application config rather than the routing layer, so rollback needs a deploy (minutes of errors
instead of seconds at 10,000 rps).

**Keep the monolith, scale vertically.** The honest baseline, and cheapest. Rejected only where the
brief bites: least-privilege segmentation of PII is very hard inside one process where every code path
reaches every table. A module with no PII and no scaling pressure stays put, and stage 4 says so.
