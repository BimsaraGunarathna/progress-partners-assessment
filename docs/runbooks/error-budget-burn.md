# Runbook: ErrorBudgetBurnFast / ErrorBudgetBurnSlow

**Severity:** `Fast` pages, `Slow` tickets · **SLO:** 99.9% availability, 0.1% error budget

## What fired, and how urgent it is

| Alert | Burn rate | Budget gone in | Response |
|---|---|---|---|
| `ErrorBudgetBurnFast` | 14.4x | ~2 days | Now. Mitigate before diagnosing |
| `ErrorBudgetBurnSlow` | 6x | ~5 days | This shift, not this minute |

Both require **two** windows to be burning, a long one and a short one. If you are
reading this, the problem is still happening. A spike that already ended does not fire
these.

## First 5 minutes: stop the bleeding

Do not diagnose first. Mitigate, then diagnose.

1. **Was there a deploy?**
   ```
   kubectl -n checkout rollout history deployment/checkout-api
   ```
   If the error onset lines up with a rollout, roll back immediately. It is reversible and
   costs nothing if you are wrong:
   ```
   kubectl -n checkout rollout undo deployment/checkout-api
   kubectl -n checkout rollout status deployment/checkout-api
   ```

2. **Which route is failing?**
   ```promql
   sum by (route) (rate(http_requests_total{status="5xx"}[5m]))
   ```
   One route means application logic. All routes means a shared dependency.

3. **Is it all pods or one?**
   ```promql
   sum by (pod) (rate(http_requests_total{status="5xx"}[5m]))
   ```
   One pod: delete it, let the ReplicaSet replace it, then investigate the corpse.
   All pods: it is a dependency or the deploy.

## Then diagnose

- **Cache hit ratio.** Check it early. A drop from 90% to 50% multiplies database read
  load 5x and presents as generalised 5xx.
  [Why](../architecture.md#4-data-tier).
- **Connection pool exhaustion.** The failure that looks like a slow database but is
  actually the pool. See [ADR-0005](../adr/0005-data-ownership.md).
- **Downstream saturation.** Check `ScrapeTargetDown` for dependencies too. A dependency
  whose metrics vanished at the same moment is the dependency that broke.
- **Logs for the failing route:**
  ```
  kubectl -n checkout logs -l app.kubernetes.io/name=checkout-api --tail=200 | grep -i error
  ```

## If it is not a real problem

Then the alert is wrong, and that is a bug to fix with the same seriousness. Either the
SLO is set at a level the service was never built to hold, or the metric counts something
that is not user-visible failure. Client 4xx miscounted as 5xx is the usual culprit.
**Do not silence it and move on.** An alert nobody trusts is worse than no alert, because
it teaches the team to ignore the channel that the real page will arrive in.

## Aftermath

Record the budget spent. Two fast-burn incidents in a month exhaust a 99.9% budget, and
the correct response to that is a reliability freeze, not a stricter alert threshold.
