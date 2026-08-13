# Runbook: ScrapeTargetDown

**Severity:** page

## Why a monitoring failure is a page

Every other alert in this repository is computed from scraped metrics. When a target stops
being scraped, its alerts do not fire — they go **silent**, which looks identical to
"everything is fine". The team believes it is covered while it is not.

This is also why the Alertmanager config inhibits SLO alerts for a namespace whose target
is down: without that, one scrape failure produces a page for the scrape plus derived
pages for every SLO that just went blind.

## Check

1. **Is the target actually gone, or just unscrapable?**
   ```
   kubectl -n checkout get pods -o wide
   ```
   Pod gone → this is a workload incident; see [PodsNotReady](pods-not-ready.md).
   Pod running but not scraped → continue.

2. **Can Prometheus reach it?**
   ```
   kubectl -n monitoring exec deploy/prometheus -- \
     wget -qO- http://<pod-ip>:8080/metrics | head
   ```

3. **NetworkPolicy.** The most likely cause after a change. The application namespace is
   default-deny, and monitoring is allowed in by an explicit rule
   ([ADR-0004](../adr/0004-least-privilege-networking.md)). A policy edit that drops that
   rule blinds monitoring without affecting user traffic at all — so nothing else alerts.
   ```
   kubectl -n checkout get networkpolicy -o yaml
   ```

4. **Annotations.** Discovery is opt-in via `prometheus.io/scrape`. A deployment that
   loses that annotation disappears from monitoring silently.

5. **Prometheus itself.** If many unrelated targets went down together, suspect Prometheus,
   not the targets:
   ```
   kubectl -n monitoring logs deploy/prometheus --tail=100
   kubectl -n monitoring top pod                     # OOM is the usual cause
   ```
   Prometheus OOM at scale is almost always a cardinality event — someone shipped a label
   with an unbounded value. See the cardinality budget in
   [ADR-0006](../adr/0006-observability-at-scale.md), and check what deployed recently.

## While it is broken

State plainly in the incident channel that alerting is degraded and which services are
uncovered. The failure mode to avoid is a second, real incident during the window,
unnoticed because everyone assumed the alerts were working.
