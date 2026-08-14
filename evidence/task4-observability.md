# Task 4 evidence: observability and telemetry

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

System metrics come from the kubelet, on two jobs the first version of this config did not
have at all. That version scraped annotated pods and Prometheus itself, which is
application metrics only, and the task asks for both:

```
$ curl -s localhost:9090/api/v1/targets?state=active | jq -r '.data.activeTargets[] | "\(.labels.job) \(.health)"'
cadvisor          up
kubelet           up
kubernetes-pods   up   (x3)
prometheus        up

$ curl -s --get localhost:9090/api/v1/query --data-urlencode 'query=sum(rate(container_cpu_usage_seconds_total[5m]))'
0.003744661722938841

$ curl -s --get localhost:9090/api/v1/query --data-urlencode 'query=count(kubelet_running_pods)'
1
```

cAdvisor is the largest cardinality source in a default install, so the job drops the
series nothing alerts on (per-interface TCP/UDP counters, per-device blkio, task states)
and the per-cgroup rollups that duplicate the pod-level ones. A budget that is only stated
in an ADR is not a budget.

Discovery for application pods is **opt-in** by annotation. Scraping everything by default is how a
monitoring bill quietly becomes a top-five line item, and how a database's 40,000 series
end up in a system nobody sized for them.

## Rules loaded and evaluating

```
$ curl -s localhost:9090/api/v1/rules

ReplicasDegraded          health=ok      NoScrapeTargets           health=ok
ScrapeTargetDown          health=ok      ErrorBudgetBurnFast       health=ok
ErrorBudgetBurnSlow       health=ok      LatencyObjectiveBreached  health=ok
job:http_error_ratio:rate5m   health=ok  job:http_error_ratio:rate1h   health=ok
job:http_error_ratio:rate30m  health=ok  job:http_error_ratio:rate6h   health=ok
```

**`health=ok` is worth almost nothing, and this page previously treated it as evidence.**
A rule referencing a metric that does not exist reports `ok` and never fires. So does a
rule whose expression returns an empty vector in the exact failure it was written for.
Both bugs were in this file's rules, and `health=ok` was green throughout.

The rules are now a real file: `k8s/observability/rules/slo.rules.yml`, rendered into a
ConfigMap by kustomize rather than pasted into one as a YAML string. That is what makes
them testable by tools that understand Prometheus:

```
$ promtool check rules slo.rules.yml
  SUCCESS: 10 rules found

$ promtool test rules slo.rules.test.yml
  SUCCESS
```

Both run in CI. So does `scripts/check-runbooks.sh`, which fails on an alert with no
`runbook_url` and on a `runbook_url` pointing at a file that is not in the tree. It was
verified against a deliberately broken link before being trusted:

```
$ ./scripts/check-runbooks.sh
OK: 6 alerts, 6 runbook_url annotations, all resolving to files in the tree.

$ # with one URL pointed at a nonexistent file:
::error::runbook_url resolves to a file that does not exist: docs/runbooks/does-not-exist.md
EXIT: 1
```

## Alerting design

Three signals, three different treatments. This is what "actionable" means in practice:

| Alert | Severity | Routes to | Why |
|---|---|---|---|
| `ErrorBudgetBurnFast` (14.4x) | page | pager | Budget exhausted in ~2 days |
| `ErrorBudgetBurnSlow` (6x) | page | pager | Slower, still needs a human |
| `LatencyObjectiveBreached` | page | pager | Returns 200s, so error alerting is blind to it |
| `ScrapeTargetDown` | page | pager | A target exists but cannot be scraped, so alerting is blind for it |
| `NoScrapeTargets` | page | pager | No targets exist at all, so the service may be gone |
| `ReplicasDegraded` | ticket | tickets | Headroom reduced, PDB floor intact; nobody wakes up |

`ScrapeTargetDown` and `NoScrapeTargets` look redundant and are not. `up == 0` requires an
`up` series to be zero, which needs a target that still exists. When pods are deleted or
evicted they leave service discovery, the series stops existing, and every expression over
it, `up == 0` included, evaluates to nothing. The second alert uses `absent()` because
that is the only construct that fires on a series *not being there*.

Burn-rate alerts require **two windows**, a long one and a short one, so a spike that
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
96.9% against a 0.1% error budget, a burn rate far past the 14.4x threshold.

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
[`docs/runbooks/`](../docs/runbooks/) that actually exists, and `scripts/check-runbooks.sh`
fails CI if one does not. An alert whose runbook is a 404 trains people to ignore alerts.

One caveat if you are reading this from an archive rather than a clone: those annotations
are absolute `https://github.com/BimsaraGunarathna/progress-partners-assessment/...` URLs,
and that repository is not published, so they will 404 in a browser today. The check
deliberately resolves them against the working tree instead of fetching them (CI should
not need GitHub to be up to validate its own repository), so the files are all there under
`docs/runbooks/`. On a published repository the annotation is correct as written. Until
then it names the destination rather than a live page.

## The alert that could never fire, and the proof it can now

`ReplicasDegraded` was written as:

```promql
count(up{job="kubernetes-pods", namespace="checkout"} == 1) < 3
```

That is silent in a total outage. When every pod is gone the selector matches nothing,
`count()` over an empty vector returns **empty rather than 0**, the comparison has no
operand, and the alert whose entire job is noticing missing replicas notices nothing at
the moment all of them are missing. Prometheus reported `health=ok` the whole time.

Verified against the running instance rather than reasoned about:

```
$ # a namespace with pods
count(up{job="kubernetes-pods", namespace="checkout"} == 1)   →  3

$ # a namespace with none — the total-outage case
count(up{job="kubernetes-pods", namespace="gone"} == 1)       →  (empty)
count(up{job="kubernetes-pods", namespace="gone"} == 1) < 3   →  (empty)
```

The fix is `or on() vector(0)` for the fallback, `absent()` for a separate page, and a
static `namespace` label because `vector(0)` carries no labels. Without it the alert
arrives unlabelled precisely in the outage case, and Alertmanager can neither group nor
inhibit it.

### Killing the service to prove it

`kubectl scale deployment/checkout-api --replicas=0`, then left alone:

```
11:14:59  scaled to 0
11:18:48  ReplicasDegraded  pending      NoScrapeTargets  pending
11:22:03  NoScrapeTargets   FIRING   → alertmanager, receiver=pager
11:35:01  ReplicasDegraded  FIRING   → alertmanager, receiver=tickets
```

```
$ curl -s localhost:9093/api/v2/alerts/groups

receiver=pager    group={'alertname': 'NoScrapeTargets',  'namespace': 'checkout'}
receiver=tickets  group={'alertname': 'ReplicasDegraded', 'namespace': 'checkout'}
```

Three things this shows that the earlier single-alert test could not:

1. **A total outage now pages.** Before the fix this scenario produced zero alerts.
2. **Both alerts carry `namespace`.** The Alertmanager config groups on
   `[alertname, namespace]` and inhibits on `equal: [namespace]`. The recording rules used
   a bare `sum()`, which drops every label, so the routing logic was matching on a label
   no alert had. It had never been exercised because only one alert had ever been fired.
3. **Severity routing splits them.** The page and the ticket land in different receivers
   in the same incident. That is the actual claim being made about the alert design, and
   it takes two alerts of different severities to demonstrate.

The timings are also honest about latency: ~5 minutes of scrape staleness before the
series is considered gone, then each alert's `for` window on top. `NoScrapeTargets` pages
at ~7 minutes, `ReplicasDegraded` tickets at ~20. That is a deliberate trade against
flapping, not an accident, and it is the sort of number worth knowing before an incident
rather than during one.

## Which cluster an alert came from

`external_labels` used to be two literals (`cluster: pp-dev`, `environment: dev`) in the
one config file every environment shares, so the same stack deployed to prod would have
labelled every alert, every grouping key and every remote-write sample `dev`. The config
now reads `${CLUSTER}` / `${ENVIRONMENT}`, expanded from the pod's environment by
`--enable-feature=expand-external-labels`, and `k8s/observability-prod` patches the two
variables and nothing else.

Verified against the running pod rather than the file. The point of the mechanism is that
the expansion happens at startup, so reading the ConfigMap proves nothing:

```
$ kubectl -n monitoring exec deploy/prometheus -- \
    wget -qO- localhost:9090/api/v1/status/config
global:
  scrape_interval: 15s
  ...
  external_labels:
    cluster: pp-dev
    environment: dev

$ kubectl kustomize k8s/observability-prod | grep -A4 'env:'
        env:
        - name: CLUSTER
          value: pp-prod
        - name: ENVIRONMENT
          value: prod
```

The failure this prevents is specific: an alert that reaches the right people carrying the
wrong cluster name sends them to the wrong dashboard, and they trust it because it came
from the alerting system.

## Logs: Fluent Bit to CloudWatch Logs

A DaemonSet in its own `logging` namespace tails every container on the node, enriches
each record with pod metadata from the API server, and ships to CloudWatch Logs.

```
$ kubectl -n logging get ds fluent-bit
NAME         DESIRED   CURRENT   READY   UP-TO-DATE   AVAILABLE
fluent-bit   1         1         1       1            1

$ kubectl -n logging logs ds/fluent-bit | grep '"kubernetes"' | head -1
{"date":1786689340.383895,"time":"2026-08-14T06:35:40.383895388Z","stream":"stdout",
 "log":"[WARNING] No files matching import glob pattern: /etc/coredns/custom/*.override",
 "kubernetes":{"pod_name":"coredns-7896679cc-4lv7p","namespace_name":"kube-system",
 "pod_id":"81f2283e-...","labels":{"k8s-app":"kube-dns",...},"host":"9c694fa640c8",...}}
```

The record above is the whole pipeline in one line: tailed from
`/var/log/containers`, CRI-parsed into `time`/`stream`/`log`, then labelled with the
namespace, pod and workload labels it came from. Grepping logs by service is what that
enrichment buys, and it is the reason the DaemonSet holds a read-only ClusterRole on pods
and namespaces and nothing else.

### Its own namespace, and why that is not laziness

`monitoring` enforces the `restricted` Pod Security Standard, and a node log agent cannot
satisfy it: reading `/var/log/pods` needs hostPath mounts and uid 0. The first version of
this DaemonSet lived in `monitoring` and PodSecurity refused every pod it created:

```
Error creating: pods "fluent-bit-zb5sw" is forbidden: violates PodSecurity
"restricted:latest": restricted volume types (volumes "varlog", "pods" use restricted
volume type "hostPath"), runAsNonRoot != true
```

The cheap fix is to relax `monitoring` to `privileged`, which would also un-constrain
Prometheus and Alertmanager, the two components holding cluster-wide read. Instead the
exception is the size of the thing that needs it: one namespace, one workload,
`privileged` enforced there and nowhere else, `audit` and `warn` left at `restricted` so
the namespace keeps reporting what it violates. The container is still
`allowPrivilegeEscalation: false`, read-only rootfs, all capabilities dropped, and uid 0
is written down rather than inherited, because trivy's KSV-0118 flagged the implicit
version and `make scan` failed until it was explicit.

Two details that are only obvious after they bite. One is `exclude_path` on the agent's
own logs, without which one shipped record produces a log line that is tailed and shipped
again, an unbounded bill that starts exactly when the agent is already logging errors. The
other is a position database on a hostPath, so a restart resumes instead of re-shipping
every file.

### Where this stops against the emulator, and it does stop

**The CloudWatch leg does not complete locally.** Fluent Bit's AWS output plugins always
speak TLS. `tls off` is accepted and ignored. The emulator serves plaintext on 4566 and
no TLS listener, so the flush fails:

```
[error] [tls] error: unexpected EOF
[error] [output:cloudwatch_logs] Failed to create log stream
```

So `/pp/dev/containers` does not appear in `aws logs describe-log-groups`, and I am not
going to claim it does. What is verified here is everything up to the wire (tail, CRI
parse, metadata enrichment, the retry and buffering behaviour) via a stdout output whose
match tag is a variable. `k8s/logging-prod` points that variable at a tag nothing emits,
which switches the echo off, sets `tls on` against `logs.eu-west-1.amazonaws.com:443`,
and drops the emulator's placeholder credentials entirely, because on EKS those come from
Pod Identity:

```
$ kubectl kustomize k8s/logging-prod | grep -c AWS_ACCESS_KEY_ID
0
```

## What is deliberately not here

- **Grafana.** Dashboards are for exploring an incident. Alerts are what start one. With a
  fixed time budget, a demonstrably firing alert chain is worth more than a dashboard
  screenshot. In production this is `kube-prometheus-stack`, which brings Grafana and
  kube-state-metrics with it.
- **Traces.** OpenTelemetry with tail-based sampling is designed in ADR-0006 and not built.
  It needs a stateful collector tier to buffer spans until a trace completes, which is more
  than this scope justified.
- **Long-term storage.** Prometheus here uses an `emptyDir` with 24h retention. Production
  is remote write to a long-term store with the local TSDB as a buffer.
