# Evidence — Task 3: CI/CD

The workflows target GitHub-hosted runners with OIDC into AWS, so the AWS-facing jobs
cannot execute here. Everything that does **not** need a cloud account was run locally —
which is most of the pipeline's actual verification value, and is exactly why `ci.yml` was
written to need no credentials.

## Gates run locally, with real results

```
$ go vet ./... && go test -race ./...
ok  github.com/BimsaraGunarathna/progress-partners-assessment/app  1.438s

$ hadolint app/Dockerfile
(no output — clean)

$ trivy image --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 checkout-api:1.0.0
checkout-api:1.0.0 (debian 12.15)
Total: 0 (HIGH: 0, CRITICAL: 0)
TRIVY EXIT: 0

$ trivy config --severity HIGH,CRITICAL --exit-code 1 terraform/
All targets clean (0 misconfigurations)
TERRAFORM SCAN EXIT: 0

$ trivy config --severity HIGH,CRITICAL --exit-code 1 k8s/
base/deployment.yaml     0
base/namespace.yaml      0
base/networkpolicy.yaml  0
base/service.yaml        0
K8S SCAN EXIT: 0
```

The image scan covers both layers, not just the OS:

```
$ trivy image --list-all-pkgs --format json checkout-api:1.0.0

checkout-api:1.0.0 (debian 12.15)  [os-pkgs/debian]     pkgs=4   vulns=0
app/checkout-api                   [lang-pkgs/gobinary] pkgs=11  vulns=0
```

Four OS packages total — that is what distroless buys. The 11 Go modules compiled into the
binary are scanned too, which is the half people forget: a clean base image says nothing
about the dependencies inside the binary.

## Two findings from running the gates rather than writing them

**1. Trivy 0.58.1 panics on this Terraform.** A nil dereference in its HCL evaluator
(`cty.Value.AsString`), not a finding in the code. Pinned to 0.73.0 in the workflows.
Worth noting because a pipeline pinned to a version nobody executed would have failed on
its first real run.

**2. The IaC scan found a genuine misconfiguration.** Dev had a public EKS endpoint
restricted to an office CIDR:

```
AWS-0040 (CRITICAL): Public cluster access is enabled.
AWS-0041 (CRITICAL): Cluster allows access from a public CIDR: 203.0.113.0/24
```

Fixed rather than added to an ignore file — dev is now private like the other
environments, reached over SSM port forwarding. Suppressing it would have been defensible
in a sentence and wrong: an office CIDR is still a public route to a Kubernetes API
server, and a control relaxed in dev is a control nobody has exercised before prod needs
it.

## Supply-chain controls, verifiable in the files

```
$ grep -rhoE "uses: [^ ]+" .github/workflows/ | grep -v "@[0-9a-f]{40}" | grep -v docker://
(empty)
```

Every third-party action is pinned to a full commit SHA. Tags are mutable — whoever
controls an action repository can repoint `v4` at new code that then runs with whatever
permissions the workflow grants. That is not hypothetical; it is how the
`tj-actions/changed-files` compromise worked in March 2025.

| Control | Implementation |
|---|---|
| No static AWS credentials | OIDC federation; nothing long-lived in repository secrets |
| Least-privilege CI identity | Separate read-only *plan* role and write *apply* role |
| Token scope | `permissions: {}` at workflow level, granted per job |
| Build integrity | Scan **before** push, so a vulnerable image is never pullable |
| Provenance | SLSA provenance + SBOM attached at push; cosign keyless signature |
| Deploy integrity | `cosign verify` immediately before the prod deploy |
| Immutability | Deploys reference `@sha256:...`, never a tag; ECR set to `IMMUTABLE` |
| Human gate | Prod apply and prod deploy behind GitHub environment approval |
| Rollback | `rollout undo` on failure, automatic, with `rollout status` as the trigger |

## Deployment safeguards

The `rollout status --timeout` after every `set image` is what makes the pipeline honest:
without it the job reports success the moment the API accepts the new spec, whether or not
a single pod ever becomes ready. With it, a failed rollout fails the job and triggers the
rollback step.

Rollback is also available without a rebuild — `workflow_dispatch` accepts a
`rollback_digest`, so recovering to a known-good image never waits on a build that might
itself be broken.

## Not demonstrated

- **No workflow run exists**, because the repository has not been pushed and there is no
  AWS account to federate into. The YAML is validated and the logic is reviewable; it has
  not produced a green check.
- **`cosign sign` was not executed** — keyless signing needs a real workflow OIDC identity.
- **The plan-comment step** is written and unexercised.
