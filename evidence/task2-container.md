# Task 2 evidence: application containerization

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
| No shell in runtime | distroless static: no sh, no package manager, no libc | Nothing to pivot with after RCE |
| Signal handling | **Exec-form `ENTRYPOINT`** | Drain test below |
| Build context hygiene | `.dockerignore` excludes `.env`, `*.pem`, `.git`, `.aws/`, `.kube/` | — |
| No secrets in layers | Nothing copied but the compiled binary | — |

## Tests, vet, format

```
$ gofmt -l . && go vet ./... && go test ./...
ok  github.com/BimsaraGunarathna/progress-partners-assessment/app  0.423s
```

Seven tests. Two of them encode decisions from the ADRs rather than just exercising code:

- `TestLivenessStaysHealthyDuringDrain`: liveness must **not** fail during drain, or the
  kubelet kills the pod mid-shutdown and the graceful drain never completes.
- `TestUnknownPathsDoNotCreateUnboundedSeries`: a vulnerability scanner hitting random
  URLs must not mint a new Prometheus series per path. This is
  [ADR-0006](../docs/adr/0006-observability-at-scale.md)'s cardinality budget enforced as
  a test rather than as a code-review convention.

## Graceful shutdown, measured rather than asserted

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

**Exit code 0, not 137.** 137 would mean SIGKILL: the signal was ignored and Docker gave
up waiting. The 3.23s stop time matches the configured drain exactly.

## Running under Kubernetes

Deployed to the k3s cluster that Terraform provisioned in Task 1:

```
$ kubectl -n checkout get deploy,pods,pdb
NAME                           READY   UP-TO-DATE   AVAILABLE
deployment.apps/checkout-api   3/3     3            3

NAME                                READY   STATUS    RESTARTS
pod/checkout-api-6d9cf4bffc-9s957   1/1     Running   0
pod/checkout-api-6d9cf4bffc-pgmk7   1/1     Running   0
pod/checkout-api-6d9cf4bffc-q5xhj   1/1     Running   0

NAME                                      MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS
poddisruptionbudget.policy/checkout-api   N/A             25%               1
```

Re-captured after the PDB changed from `minAvailable: 2` to `maxUnavailable: 25%`. The
allowed-disruption count is 1 either way at three replicas, which is exactly why the
original was easy to leave wrong: the two are indistinguishable at minimum scale and
diverge at the top of the HPA range, where `minAvailable: 2` would permit 18 simultaneous
evictions out of 20 pods.

Security context as actually admitted by the API server:

```json
pod:       {"fsGroup":65532,"runAsGroup":65532,"runAsNonRoot":true,
            "runAsUser":65532,"seccompProfile":{"type":"RuntimeDefault"}}
container: {"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]},
            "readOnlyRootFilesystem":true}
```

## Zero-downtime rolling update: the headline result

A load generator inside the cluster hit the Service continuously for 75 seconds while the
deployment was restarted:

```
$ kubectl -n checkout rollout restart deployment/checkout-api
deployment "checkout-api" successfully rolled out

$ kubectl -n checkout logs loadgen
RESULT ok=14680 bad=0

$ kubectl -n checkout get pods -l app.kubernetes.io/name=checkout-api
checkout-api-6d9cf4bffc-9s957   Running   70s
checkout-api-6d9cf4bffc-pgmk7   Running   64s
checkout-api-6d9cf4bffc-q5xhj   Running   67s
```

**14,680 requests across a full rolling restart, zero failures.** The pod ages are shown
because a zero-failure result is only interesting if the pods were actually replaced, and
all three are younger than the run.

The generator runs in the `checkout` namespace carrying `checkout.pp/role=smoke-test`,
which means this measurement also traverses the NetworkPolicy exception the CD smoke test
uses, and runs under the namespace's `restricted` Pod Security Standard. One test, three
controls exercised. (An earlier run put the generator in `monitoring`. That namespace is
now default-deny with egress granted only to Prometheus and Alertmanager, so the same
placement would be denied today, correctly.)

That result depends on
four things agreeing with each other, and it fails if any one is wrong:

1. `maxUnavailable: 0`, so it surges before retiring.
2. Readiness flips to 503 on SIGTERM, so the endpoint controller pulls the pod.
3. The app keeps serving for `DRAIN_DELAY` **after** going unready, because endpoint
   removal is eventually consistent across kube-proxy on every node. Exiting immediately
   here is the usual cause of 502s during a deploy.
4. `terminationGracePeriodSeconds: 45` exceeds drain + shutdown (15s + 25s), so the
   kubelet does not SIGKILL mid-drain.

An earlier attempt at this measurement used `kubectl port-forward` and reported 245
failures. That number was an artefact: `port-forward` pins to a single pod and dies with
it, so it measured the forwarder, not the service. Recorded here because the wrong test
looked exactly like a real defect.

## NetworkPolicy: enforced, and my first test of it was wrong

Every rule below was probed from a **named source namespace**, because that turns out to
be the whole question. Target is a `checkout-api` pod on :8080.

| Source namespace | Source pod labels | Expected | Result |
|---|---|---|---|
| `default` | none | denied, not a listed source | **HTTP 000** |
| `checkout` | none | denied, default-deny covers same-namespace traffic | **HTTP 000** |
| `checkout` | `checkout.pp/role=smoke-test` | allowed, explicit policy exception | **HTTP 200** |
| `monitoring` | `app.kubernetes.io/name=prometheus` | allowed by the `namespaceSelector` rule | **HTTP 200** |

The harness was validated before any of this was believed: an identical probe against a
pod in `default`, where no NetworkPolicy exists at all, returns **HTTP 200**. So a 000 is
a policy decision and not a broken test.

Two rows are worth more than the others. Same-namespace traffic being denied is the
protection people assume they have and usually do not: `default-deny` with
`podSelector: {}` covers pods *inside* the namespace, so a compromised sidecar cannot
reach the application beside it. And the `monitoring` row is what makes the design work:
Prometheus scrapes through a `namespaceSelector` rule while everything else is refused.

### What the smoke-test exception rests on

The `checkout.pp/role=smoke-test` row above is a hole in default-deny, and it is only as
strong as the control over who can set that label. That control is `k8s/base/rbac.yaml`,
and it is checkable:

```
$ kubectl -n checkout auth can-i create pods       --as=deploy-role --as-group=pp:deploy
yes
$ kubectl -n checkout auth can-i patch deployments --as=deploy-role --as-group=pp:deploy
yes
$ kubectl -n checkout auth can-i get secrets       --as=deploy-role --as-group=pp:deploy
no
$ kubectl -n checkout auth can-i create pods       --as=random-user
no
```

The fourth line is the one that matters: an identity outside `pp:deploy` cannot create a
pod in this namespace at all, so it cannot create one carrying the label the policy admits.
Until this file existed the comment in `networkpolicy.yaml` asserted that property and
nothing enforced it. The exception was resting on an RBAC rule I had described but never
written. In a real cluster `pp:deploy` is reached through the `aws_eks_access_entry` in
`terraform/modules/cluster/main.tf`, and the `--as-group` flag above is how you test the
same binding without IAM.

### Correcting an earlier claim on this page

A previous version of this file reported that this k3s build **does not evaluate
`namespaceSelector`**, based on four tests against the same policy in which `ipBlock` and
allow-all returned 200 while both `namespaceSelector` variants returned 000. A
`local-emulator` overlay existed solely to work around it.

That conclusion was wrong, and the table above is the disproof. Those probes ran from the
`default` namespace, visible in the very first command on the old version of this page,
against a rule admitting only `monitoring`. Denying them is correct Kubernetes behaviour.
The two rules that appeared to "work" were `ipBlock: 10.42.0.0/16` and allow-all, both of
which admit *any* pod, including one in `default`. All four results were consistent with a
policy engine behaving exactly as specified, and I read them as an emulator defect because
I never recorded where the probe was running from.

The overlay has been deleted, because there was nothing to work around. The failure mode
is worth more than the finding. **A negative result about someone else's software is the
one that most needs a control**: it is hard to falsify from the outside, and it
conveniently excuses your own configuration. Comparing two rules is not a controlled
experiment if the client moved as well.
