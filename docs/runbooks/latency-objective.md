# Runbook: LatencyObjectiveBreached

**Severity:** page · **Objective:** p99 < 200 ms

## Why this pages when errors do not

Everything returns 200, so error-rate alerting sees a healthy service. Users see a page
that will not load. In a consumer subscription funnel this converts directly into
abandoned checkouts, which is why latency carries a page and not a ticket.

## Check in this order

1. **Saturation, not slowness.** Is the fleet keeping up?
   ```promql
   sum(rate(http_requests_total[5m]))                    # arrivals
   kubectl -n checkout get hpa checkout-api              # did it scale?
   ```
   If the HPA is pinned at `maxReplicas`, this is a capacity incident: raise the ceiling
   now, work out the real limit afterwards.

2. **One route or all?**
   ```promql
   histogram_quantile(0.99, sum by (le, route) (rate(http_request_duration_seconds_bucket[5m])))
   ```
   One route implicates a specific query or dependency. All routes implicates the pod,
   the node, or something shared.

3. **Cache hit ratio.** The most common cause of broad latency regression.
   A drop from 90% to 50% puts 5x the read load on the database
   ([why](../architecture.md#4-data-tier)).

4. **Connection pool wait time.** Requests queueing for a connection look exactly like a
   slow database and are fixed completely differently. See
   [ADR-0005](../adr/0005-data-ownership.md).

5. **CPU throttling.** Note the deployment sets **no CPU limit** deliberately, so this
   should be zero. If it is not, someone added a limit:
   ```promql
   rate(container_cpu_cfs_throttled_seconds_total{namespace="checkout"}[5m]) > 0
   ```

## Mitigations, roughly in order of reversibility

1. Scale out by raising HPA `maxReplicas`. Fastest, and buys time to think.
2. Roll back if a deploy correlates.
3. Shed load on the most expensive non-critical route.
4. Warm the cache before it takes traffic, if a cold cache is the cause.

## If p99 is bad but p50 is fine

That is a tail problem, not a capacity problem: a slow node, a noisy neighbour, one
unhealthy replica, or an unlucky partition. Look at latency broken down by pod before
scaling the whole fleet — scaling out does not fix one bad replica, it just dilutes it.
