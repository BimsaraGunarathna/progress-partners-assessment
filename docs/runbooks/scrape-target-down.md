# Runbook: ScrapeTargetDown / NoScrapeTargets

**Severity:** page (both)

## Why a monitoring failure is a page

Every other alert in this repository is computed from scraped metrics. When a target stops
being scraped, its alerts do not fire. They go **silent**, which looks identical to
"everything is fine". The team believes it is covered while it is not.

## What this alert does and does not silence

The Alertmanager inhibitions are deliberately asymmetric, and it matters when you are
reading a group of alerts and deciding what is real.

`NoScrapeTargets` suppresses the SLO alerts for its namespace, along with
`ReplicasDegraded`. With no targets at all, every one of those expressions is arithmetic
over missing series, so the one useful page is that the service may be gone.

`ScrapeTargetDown` suppresses only `ReplicasDegraded`, because that alert counts the same
`up` series and cannot tell a pod that is down from a pod Prometheus merely cannot reach.
It does **not** suppress the burn-rate or latency alerts. One unscrapeable pod out of
twenty leaves nineteen still reporting, so a burn-rate page raised alongside this one is
measured on real traffic and is a real breach. Treat it as such. This rule used to
suppress every page in the namespace, which meant a genuine outage could hide behind a
single sick pod.

So if you are holding this page and a burn-rate page together, the burn is not an artefact
of the scrape failure. Work it as an incident in its own right.

## Check

1. **Is the target actually gone, or just unscrapable?**
   ```
   kubectl -n checkout get pods -o wide
   ```
   Pod gone, so this is a workload incident. See [ReplicasDegraded](pods-not-ready.md).
   Pod running but not scraped → continue.

2. **Can Prometheus reach it?**
   ```
   kubectl -n monitoring exec deploy/prometheus -- \
     wget -qO- http://<pod-ip>:8080/metrics | head
   ```

3. **NetworkPolicy.** The most likely cause after a change. The application namespace is
   default-deny, and monitoring is allowed in by an explicit rule
   ([ADR-0004](../adr/0004-least-privilege-networking.md)). A policy edit that drops that
   rule blinds monitoring without affecting user traffic at all, so nothing else alerts.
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
   Prometheus OOM at scale is almost always a cardinality event. Someone shipped a label
   with an unbounded value. See the cardinality budget in
   [ADR-0006](../adr/0006-observability-at-scale.md), and check what deployed recently.

## While it is broken

State plainly in the incident channel that alerting is degraded and which services are
uncovered. The failure mode to avoid is a second, real incident during the window,
unnoticed because everyone assumed the alerts were working.
