# Task 3 evidence: CI/CD

The workflows target GitHub-hosted runners with OIDC into AWS, so the AWS-facing jobs
cannot execute here. Everything that does **not** need a cloud account was run locally.
That covers most of the pipeline's actual verification value, and it's exactly why `ci.yml`
was written to need no credentials.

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

Four OS packages total. That is what distroless buys. The 11 Go modules compiled into the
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

Fixed rather than added to an ignore file. Dev is now private like the other
environments, reached over SSM port forwarding. Suppressing it would have been defensible
in a sentence and wrong: an office CIDR is still a public route to a Kubernetes API
server, and a control relaxed in dev is a control nobody has exercised before prod needs
it.

## Supply-chain controls, verifiable in the files

Every `uses:` in every workflow is pinned by immutable reference, a full commit SHA for
actions and an image digest for the two container actions:

```
$ grep -rhoE "uses: [^ ]+" .github/workflows/ | grep -vE "@(sha256:[0-9a-f]{64}|[0-9a-f]{40})$"
(empty)
```

**This check previously did not say what it appeared to say, and the fix is worth more
than the original claim.** The earlier version was:

```
grep -rhoE "uses: [^ ]+" .github/workflows/ | grep -v "@[0-9a-f]{40}" | grep -v docker://
```

Two defects. `grep -v` without `-E` is a *basic* regular expression, where `{40}` is a
literal brace sequence rather than a repetition count, so the filter matched nothing and
every line passed through. Run as printed it emits 38 lines, not the "(empty)" that was
recorded next to it. And `grep -v docker://` excluded exactly the two lines that were not
pinned:

```
uses: docker://aquasec/trivy:0.73.0
uses: docker://hadolint/hadolint:v2.12.0
```

So the assertion was false twice over: the command could not have produced its stated
output, and the filter it used was hiding the counterexamples. Both container actions are
now pinned by digest, and the check uses `grep -vE` anchored at end of line so it fails on
a tag rather than skipping it.

The lesson is the one this whole task is about: **a verification step that cannot fail is
not a verification step.** It reads as evidence, occupies the space where evidence would
go, and is worse than nothing because it stops anyone looking. The same class of defect
appears twice more in this repository (a Prometheus alert that could never fire, and a
plan artifact that was uploaded but never consumed), and all three were found by
executing the claim rather than reading it.

Action SHAs are checked against the upstream repositories rather than assumed:

```
$ grep -rhoE "uses: [^/]+/[^@]+@[0-9a-f]{40}" .github/workflows/ | sort -u | while ...
OK    actions/checkout@fbc6f3992d24            OK    aws-actions/amazon-ecr-login@d539f0932e70
OK    actions/download-artifact@d3f86a106a0b   OK    aws-actions/configure-aws-credentials@61815dcd50bd
OK    actions/github-script@ed597411d8f9       OK    docker/build-push-action@10e90e3645ea
OK    actions/setup-go@924ae3a1cded            OK    docker/setup-buildx-action@8d2750c68a42
OK    actions/upload-artifact@ea165f8d65b6     OK    github/codeql-action/upload-sarif@c4dd10e44af8
OK    anchore/sbom-action@e22c38990414         OK    gitleaks/gitleaks-action@ff98106e4c7b
OK    aquasecurity/trivy-action@273653327810   OK    hashicorp/setup-terraform@b9cd54a3c349
                                              OK    sigstore/cosign-installer@398d4b0eeef1
```

15 of 15 resolve. A pinned SHA that does not exist is a pipeline that fails on first run,
which is the other way a copied-in pin goes wrong.

Tags are mutable. Whoever controls an action repository can repoint `v4` at new code that
then runs with whatever permissions the workflow grants. That is not hypothetical. It is
how the `tj-actions/changed-files` compromise worked in March 2025.

The same reasoning now covers the one binary the pipeline downloads: `kubeconform` is
fetched from a GitHub release and verified against a recorded `sha256` before it is
executed. Downloading an unverified binary and running it in a job that holds a repository
token undoes the pinning everywhere else.

| Control | Implementation |
|---|---|
| No static AWS credentials | OIDC federation, nothing long-lived in repository secrets |
| Least-privilege CI identity | Separate read-only *plan* role and write *apply* role |
| Token scope | `permissions: {}` at workflow level, granted per job |
| Build integrity | One build, one digest. The image scanned is the image signed and deployed |
| Provenance | SLSA provenance + SBOM attached at push, cosign keyless signature after the scan passes |
| Deploy integrity | `cosign verify` immediately before the prod deploy |
| Admission integrity | Kyverno re-verifies the signature in-cluster, so kubectl cannot bypass the pipeline |
| Immutability | Deploys reference `@sha256:...`, never a tag; ECR set to `IMMUTABLE` |
| Human gate | Prod apply approves a **plan**, prod deploy approves a **digest** |
| Rollback | `rollout undo` on failure, automatic, with `rollout status` as the trigger |

### Build once, and what it costs

The first version of `cd.yml` built the image twice: once with `load: true` to scan it,
then again with `push: true, provenance: true, sbom: true` to publish it. Different
exporters produce different manifests, so those are two different digests. The artefact
that was scanned was not the artefact that was signed and deployed, while the comment at
the top of the file claimed they were bit-for-bit identical.

There is now one build, and the scan runs against the pushed digest. That inverts a
property the file used to advertise, so it is stated as a trade rather than a win:

| | Scan before push | **Scan the pushed digest** |
|---|---|---|
| Registry exposure | Nothing vulnerable ever lands | Vulnerable image sits in a private repo for one job |
| Scan fidelity | Describes a *different build* to the one shipped | Describes the exact bytes that run |
| Signing | Signs whatever was pushed | Signature means "passed the gate" |

The second column is worth more. "Briefly pullable by an identity that already holds push
rights" is a far smaller hole than "the scan result does not describe the running image".

## Signature verification at admission

`cosign verify` in `cd.yml` protects the pipeline's path to the cluster. It does not
protect the cluster. Anyone with `kubectl` and write access to the `checkout` namespace
could set any image on the Deployment and the signature check would never run, which makes
the signing step a convention rather than a control.

`k8s/admission/` closes that. A Kyverno `verifyImages` ClusterPolicy requires the same
keyless signature the pipeline produces, checked by the API server on every Pod, whoever
created it. Kyverno rather than sigstore's policy-controller for one reason: it scopes per
image glob, so the rule can demand a signature on the ECR repository and stay silent about
`curlimages/curl` and anything else in the namespace. policy-controller opts in a whole
namespace and denies every image without a matching policy, which would mean a second
policy for the smoke-test image.

Run against the local k3s cluster, Kyverno 1.18.2, admission controller only:

```
$ kubectl apply -f <unsigned image matching the ECR glob, in checkout>
admission webhook "mutate.kyverno.svc-fail" denied the request
  verify-cosign-keyless-signature: failed to verify image docker.io/library/busybox@sha256:9db7b599...
    .attestors[0].entries[0].keyless: no signatures found

$ kubectl apply -f <image signed by a DIFFERENT keyless identity, in checkout>
admission webhook "mutate.kyverno.svc-fail" denied the request
  verify-cosign-keyless-signature: subject mismatch:
    expected ^https://github\.com/BimsaraGunarathna/progress-partners-assessment/,
    received keyless@projectsigstore.iam.gserviceaccount.com

$ kubectl apply -f <same unsigned image, monitoring namespace>
pod/probe-other-ns created

$ kubectl -n checkout rollout restart deployment/checkout-api
deployment "checkout-api" successfully rolled out
```

The second case is the one that matters most. It is a real Sigstore signature, valid,
recorded in Rekor, and rejected because it was not produced by this repository's workflow.
That is the attack the policy exists for, and it is the check a "was this image signed at
all" policy would pass.

The unsigned-image deny used a public image so that the failure is unambiguously "no
signature" rather than "cannot reach the registry". Verifying the real ECR image is not
possible here: there is no ECR and no workflow OIDC identity, so the allow path needs the
real registry. Denials of the committed policy's own glob do reproduce, as a 30s webhook
timeout that fails closed, because the fake registry never answers.

### The version of this policy that looked correct and was not

The first draft scoped the webhook with `spec.webhookConfiguration.matchConditions:
request.namespace == 'checkout'`, which is the obvious way to keep a fail-closed webhook
from covering namespaces it has no business in. On Kyverno 1.18.2 that field switches
Kyverno to a fine-grained mutating webhook that never runs the imageVerify handler. No
signature is checked, the `kyverno.io/verify-images` annotation is never written, and the
pod is denied only by `required: true` in the validate phase.

The unsigned-image test still failed, so the policy looked like it worked. What it actually
did was deny every matching image, correctly signed ones included, and the first symptom
would have been a production deploy that could not start a pod.

```
without matchConditions   5.5s   "no signatures found"        cosign ran
with matchConditions      0.1s   "image is not verified"      cosign never ran
```

The webhook is narrowed through the Kyverno install's own `namespaceSelector` instead
(`k8s/admission/kyverno-config-patch.yaml`), which leaves verification intact. Confirmed on
the cluster: the generated webhook selects `kubernetes.io/metadata.name In [checkout]`, and
the same unsigned image is admitted in `monitoring` and denied in `checkout`.

Two things this needs on EKS that it does not need locally: an IRSA role on the Kyverno
ServiceAccount with `ecr:GetAuthorizationToken` and `ecr:BatchGetImage`, since Kyverno
fetches the signature from ECR itself, and egress to `rekor.sigstore.dev` and
`fulcio.sigstore.dev` through NAT. Missing either one fails closed and stops deploys, which
is why they are written down next to the policy rather than discovered.

## Deployment safeguards

The `rollout status --timeout` after every `set image` is what makes the pipeline honest:
without it the job reports success the moment the API accepts the new spec, whether or not
a single pod ever becomes ready. With it, a failed rollout fails the job and triggers the
rollback step.

The smoke test is what `rollout status` cannot cover. It proves the **Service** routes to
the new pods, where readiness only proves the pods answer. It also has to satisfy the
namespace's own controls, and originally did not: a bare `kubectl run` in a `restricted`
namespace is rejected by admission for want of a `seccompProfile`, and would then have
been denied by the default-deny NetworkPolicy anyway. The deploy would have failed on its
own hardening. It now carries an explicit security context and a label matching a narrow
policy exception.

### Rollback

`workflow_dispatch` accepts a `rollback_digest`, so recovering to a known-good image never
waits on a build that might itself be broken. Two things had to be fixed for that to be
true rather than merely intended:

- `deploy-prod` had `needs: [build, deploy-dev]` and no `if:` condition. A rollback skips
  `build`, and a skipped dependency skips the dependent job, so the rollback path reached
  dev and stopped, leaving production on exactly the version it was invoked to escape.
- The registry hostname came from `needs.build.outputs.registry`. A skipped job's outputs
  are empty strings, so the command became
  `kubectl set image checkout-api=/pp/checkout-api@sha256:...`. Each deploy job now
  resolves the registry itself.

Both defects were only reachable during an incident, which is the worst place to find
them and the reason the rollback path deserves the same scrutiny as the happy path.

## Not demonstrated

- **No workflow run exists**, because the repository has not been pushed and there is no
  AWS account to federate into. The YAML is validated and the logic is reviewable, but it
  has not produced a green check. Every job that does not need a cloud account was run
  locally, which is what the section at the top of this page is.
- **`cosign sign` was not executed**, because keyless signing needs a real workflow OIDC
  identity. The admission policy's deny paths were exercised against real Sigstore data,
  but its allow path cannot be, for the same reason: there is no image signed by this
  repository's workflow to admit.
- **The plan-comment step** is written and unexercised.
- **The deploy jobs cannot run on a GitHub-hosted runner**, because every environment's
  Kubernetes API endpoint is private. They are labelled for a self-hosted runner inside
  the VPC, and no such runner exists. See README.md, known weaknesses.
