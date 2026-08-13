# syntax=docker/dockerfile:1
#
# Multi-stage build for checkout-api.
#
# Both stages are pinned by digest, not by tag. `golang:1.26-alpine` is a moving target —
# the same Dockerfile would produce different images on different days, which defeats
# reproducible builds and means an image scan result has no defined shelf life. Renovate
# or Dependabot raises a PR when the digest moves, so the update is reviewed rather than
# absorbed silently.

FROM golang:1.26-alpine@sha256:0178a641fbb4858c5f1b48e34bdaabe0350a330a1b1149aabd498d0699ff5fb2 AS build

WORKDIR /src

# Dependencies are copied and downloaded before the source, so a source-only change hits
# the layer cache instead of re-downloading the module graph.
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download

COPY . .

ARG VERSION=dev

# CGO_ENABLED=0 produces a static binary, which is what allows the final stage to be a
# distroless image with no libc at all.
#   -trimpath   strips local filesystem paths, so the binary does not leak build-host
#               directory structure and the build is reproducible
#   -s -w       drops the symbol table and DWARF data — smaller image, and less for an
#               attacker with RCE to work with
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=linux go build \
      -trimpath \
      -ldflags="-s -w" \
      -o /out/checkout-api .

# Tests run in CI as a separate gated step rather than here. A RUN go test in the image
# build couples "can we build this" to "do the tests pass", which sounds appealing until
# a flaky test blocks an emergency rollback build.

# --- runtime ----------------------------------------------------------------------
#
# distroless/static: no shell, no package manager, no libc, ~2MB base. There is nothing
# in this image for an attacker who achieves RCE to pivot with — no sh, no curl, no wget.
# That is worth more than any runtime scanning.
FROM gcr.io/distroless/static-debian12@sha256:1b7b9f0f0e0a1d2155f531db587cc48ec26aaf97ab64364225f5bf18a054e66a

COPY --from=build /out/checkout-api /app/checkout-api

# nonroot is uid 65532, baked into the base image. Declared numerically as well as by
# name because Kubernetes `runAsNonRoot` validates the numeric uid — with only a
# username, the kubelet cannot verify it is not root and refuses to start the pod.
USER 65532:65532

EXPOSE 8080

ARG VERSION=dev
ENV VERSION=${VERSION}

# No HEALTHCHECK instruction: it needs a shell or a binary like curl, neither of which
# exists here, and Kubernetes ignores it in favour of the probes in k8s/base/deployment.yaml.
# Adding a shell purely to satisfy a directive the orchestrator ignores would be a real
# security regression for no gain.

# Exec form, so the binary is PID 1 and receives SIGTERM directly. Under shell form
# (ENTRYPOINT /app/checkout-api) PID 1 would be /bin/sh, which does not forward signals —
# every pod would ignore SIGTERM and be SIGKILLed at the 30s grace deadline, dropping
# in-flight requests on every deploy. This one bracket is the difference between a
# graceful rollout and a rollout that 502s.
ENTRYPOINT ["/app/checkout-api"]
