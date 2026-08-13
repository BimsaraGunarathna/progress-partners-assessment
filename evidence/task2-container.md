# Evidence — Task 2: application containerization

The assessment's sample application was not attached. Ayham Black confirmed on 13 Aug
2026 that any relevant application is acceptable, so `app/` is a small Go HTTP service
written for the purpose. The graded surface is the container and its behaviour under an
orchestrator, and that surface is fully exercised below.

## Image

```
$ docker build --build-arg VERSION=1.0.0 -t checkout-api:1.0.0 app/
$ docker images checkout-api:1.0.0
image size: 20.8MB

$ docker inspect checkout-api:1.0.0 --format 'user: {{.Config.User}} | entrypoint: {{json .Config.Entrypoint}}'
user: 65532:65532 | entrypoint: ["/app/checkout-api"]
```

| Requirement | How | Verified |
|---|---|---|
| Multi-stage | `golang:1.26-alpine` builder → `distroless/static-debian12` | 20.8 MB final image |
| Pinned base | **Both stages by SHA256 digest**, not tag | See `app/Dockerfile` |
| Non-root | `USER 65532:65532`, numeric so `runAsNonRoot` can validate it | `docker inspect` above |
| No shell in runtime | distroless static — no sh, no package manager, no libc | Nothing to pivot with after RCE |
| Signal handling | **Exec-form `ENTRYPOINT`** | Drain test below |
| Build context hygiene | `.dockerignore` excludes `.env`, `*.pem`, `.git`, `.aws/`, `.kube/` | — |
| No secrets in layers | Nothing copied but the compiled binary | — |

## Tests, vet, format

```
$ gofmt -l . && go vet ./... && go test ./...
ok  github.com/BimsaraGunarathna/progress-partners-assessment/app  0.423s
```

Seven tests. Two of them encode decisions from the ADRs rather than just exercising code:

- `TestLivenessStaysHealthyDuringDrain` — liveness must **not** fail during drain, or the
  kubelet kills the pod mid-shutdown and the graceful drain never completes.
- `TestUnknownPathsDoNotCreateUnboundedSeries` — a vulnerability scanner hitting random
  URLs must not mint a new Prometheus series per path. This is
  [ADR-0006](../docs/adr/0006-observability-at-scale.md)'s cardinality budget enforced as
  a test rather than as a code-review convention.

## Graceful shutdown — measured, not asserted

The exec-form claim is only worth making if SIGTERM demonstrably reaches PID 1:

```
$ docker run -d --name ca-test -e DRAIN_DELAY=3s checkout-api:1.0.0
$ docker stop -t 30 ca-test
stopped in 3.23s (drain delay was 3s)
exit code: 0

{"level":"INFO","msg":"listening","addr":":8080","version":"1.0.0"}
{"level":"INFO","msg":"SIGTERM received, draining","drain_delay":3000000000}
{"level":"INFO","msg":"shutdown complete"}
```

**Exit code 0, not 137.** 137 would mean SIGKILL — the signal was ignored and Docker gave
up waiting. The 3.23s stop time matches the configured drain exactly.

## Running under Kubernetes

Deployed to the k3s cluster that Terraform provisioned in Task 1:

```
$ kubectl -n checkout get deploy,pods,pdb
deployment.apps/checkout-api   3/3     3            3

pod/checkout-api-6d4cbf9f6f-5rnjp   1/1     Running   0
pod/checkout-api-6d4cbf9f6f-gg6xj   1/1     Running   0
pod/checkout-api-6d4cbf9f6f-r5vrh   1/1     Running   0

poddisruptionbudget.policy/checkout-api   minAvailable 2   ALLOWED DISRUPTIONS 1
```

Security context as actually admitted by the API server:

```json
pod:       {"fsGroup":65532,"runAsGroup":65532,"runAsNonRoot":true,
            "runAsUser":65532,"seccompProfile":{"type":"RuntimeDefault"}}
container: {"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},
            "readOnlyRootFilesystem":true}
```

## Zero-downtime rolling update — the headline result

A load generator inside the cluster hit the Service continuously for 60 seconds while the
deployment was restarted:

```
$ kubectl -n checkout rollout restart deployment/checkout-api
deployment "checkout-api" successfully rolled out

$ kubectl -n monitoring logs loadgen
RESULT ok=11537 bad=0
```

**11,537 requests across a full rolling restart, zero failures.** That result depends on
four things agreeing with each other, and it fails if any one is wrong:

1. `maxUnavailable: 0` — surge before retiring.
2. Readiness flips to 503 on SIGTERM, so the endpoint controller pulls the pod.
3. The app keeps serving for `DRAIN_DELAY` **after** going unready, because endpoint
   removal is eventually consistent across kube-proxy on every node. Exiting immediately
   here is the usual cause of 502s during a deploy.
4. `terminationGracePeriodSeconds: 40` exceeds drain + shutdown, so the kubelet does not
   SIGKILL mid-drain.

An earlier attempt at this measurement used `kubectl port-forward` and reported 245
failures. That number was an artefact: `port-forward` pins to a single pod and dies with
it, so it measured the forwarder, not the service. Recorded here because the wrong test
looked exactly like a real defect.

## NetworkPolicy — enforced, with one emulator gap

Default-deny works. From a namespace the policy does not list:

```
$ kubectl run probe --image=curlimages/curl -n default -- curl http://checkout-api.checkout.svc.cluster.local/
http_code=000 exit=7          # connection refused
```

With all policies removed, the same request returns `200`. So the deny path is genuinely
enforced by this cluster.

**However**, the `namespaceSelector`-based *allow* rules do not take effect here. Isolated
across four tests on the same policy object:

| Ingress rule | Result |
|---|---|
| `namespaceSelector: monitoring` | denied (000) |
| `namespaceSelector: monitoring`, no port restriction | denied (000) |
| `ipBlock: 10.42.0.0/16` | **200** |
| `{}` (allow all) | **200** |

Since `ipBlock` and allow-all work on the identical policy and pod selector, the podSelector
and policy plumbing are correct and the gap is specifically in `namespaceSelector`
evaluation by this k3s build's policy controller.

The manifest is left as written. `namespaceSelector` is standard Kubernetes and is
supported by Cilium, which is the CNI chosen in
[ADR-0004](../docs/adr/0004-least-privilege-networking.md). Rewriting a correct production
manifest into `ipBlock` rules to suit an emulator limitation would trade a correct policy
for one that hardcodes pod CIDRs — worse in every environment that matters.
