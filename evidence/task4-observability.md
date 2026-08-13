# Evidence — Task 4: observability and telemetry

Metrics, alerts and routing, running on the cluster Terraform provisioned. The point of
this page is the last section: an alert that was **made to fire on purpose** and followed
end to end, rather than a screenshot of a green dashboard.

## Scrape targets

```
$ curl -s localhost:9090/api/v1/targets?state=active

kubernetes-pods  checkout-api-f7f9f89dc-h9czb  health=up
kubernetes-pods  checkout-api-f7f9f89dc-lqjwk  health=up
kubernetes-pods  checkout-api-f7f9f89dc-ssgp4  health=up
prometheus       -                              health=up
```

Discovery is **opt-in** by pod annotation. Scraping everything by default is how a
monitoring bill quietly becomes a top-five line item — and how a database's 40,000 series
end up in a system nobody sized for them.

## Rules loaded and evaluating

```
$ curl -s localhost:9090/api/v1/rules

ReplicasDegraded          health=ok
ScrapeTargetDown          health=ok
ErrorBudgetBurnFast       health=ok
ErrorBudgetBurnSlow       health=ok
LatencyObjectiveBreached  health=ok
job:http_error_ratio:rate5m   health=ok
job:http_error_ratio:rate30m  health=ok
job:http_error_ratio:rate1h   health=ok
job:http_error_ratio:rate6h   health=ok
```

`health=ok` on every rule matters more than it looks. A rule referencing a metric that
does not exist reports `ok` **and never fires** — it sits in the config looking like
coverage. One rule in this set was originally written against
`kube_pod_status_ready`, which comes from kube-state-metrics; that is not deployed here,
so the alert could never have fired. It was rewritten over `up` rather than left in place.
That class of bug is invisible until the incident it was meant to catch.

## Alerting design

Three signals, three different treatments — this is what "actionable" means in practice:

| Alert | Severity | Routes to | Why |
|---|---|---|---|
| `ErrorBudgetBurnFast` (14.4x) | page | pager | Budget exhausted in ~2 days |
| `ErrorBudgetBurnSlow` (6x) | page | pager | Slower, still needs a human |
| `LatencyObjectiveBreached` | page | pager | Returns 200s; error alerting is blind to it |
| `ScrapeTargetDown` | page | pager | Alerting has gone blind — silence, not noise |
| `ReplicasDegraded` | ticket | tickets | PDB floor not breached; nobody wakes up |

Burn-rate alerts require **two windows** — a long one and a short one — so a spike that
already ended does not page ten minutes later. And `clamp_min` guards the ratio's
denominator: without it, a service with no traffic divides by zero, and the resulting NaN
comparison silently never fires. That is an alert broken in the one way you cannot see.

## Forcing an alert to fire

Error traffic was driven against `/api/checkout?fail=true` for four minutes.

**1. The error ratio moves:**
```
$ curl -s 'localhost:9090/api/v1/query?query=job:http_error_ratio:rate5m'
0.9691216197213646
```
96.9% against a 0.1% error budget — a burn rate far past the 14.4x threshold.

**2. The alert goes pending, then fires:**
```
ErrorBudgetBurnFast  state=pending  severity=page
...
ErrorBudgetBurnFast  state=firing   severity=page
```
The `pending → firing` transition is the `for: 2m` clause doing its job: the condition had
to hold for two minutes before anyone was told.

**3. It reaches Alertmanager, with its runbook attached:**
```
$ curl -s localhost:9093/api/v2/alerts

ErrorBudgetBurnFast severity=page status=active
  runbook: .../docs/runbooks/error-budget-burn.md
```

**4. And it routes to the right receiver:**
```
$ curl -s localhost:9093/api/v2/alerts/groups

receiver=pager  alerts=1
```

The whole chain, verified: **application 5xx → scrape → recording rule → burn-rate alert →
`for` window → Alertmanager → severity-based route → pager, carrying a runbook URL.**

Every alert carries a `runbook_url` pointing at a file in
[`docs/runbooks/`](../docs/runbooks/) that actually exists. An alert whose runbook is a
404 trains people to ignore alerts.

## What is deliberately not here

- **Grafana.** Dashboards are for exploring an incident; alerts are what start one. With a
  fixed time budget, a demonstrably firing alert chain is worth more than a dashboard
  screenshot. In production this is `kube-prometheus-stack`, which brings Grafana and
  kube-state-metrics with it.
- **Logs to CloudWatch.** The design is Fluent Bit as a DaemonSet shipping structured JSON
  to CloudWatch Logs, which the emulator does support. The application already logs
  structured JSON with no PII, per
  [ADR-0006](../docs/adr/0006-observability-at-scale.md); the shipping tier was cut for
  time and is the first thing I would add back.
- **Traces.** OpenTelemetry with tail-based sampling is designed in ADR-0006 and not built.
  It needs a stateful collector tier to buffer spans until a trace completes, which is more
  than this scope justified.
- **Long-term storage.** Prometheus here uses an `emptyDir` with 24h retention. Production
  is remote write to a long-term store with the local TSDB as a buffer.
