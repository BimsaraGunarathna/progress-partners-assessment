# Reproduction harness for the whole estate.
#
#   make all      brings up the emulator, provisions dev, builds and deploys the app,
#                 installs monitoring, and leaves a cluster you can poke at
#   make verify   runs every gate CI runs, with no cloud and no cluster needed
#   make destroy  tears everything down
#
# Requires: docker, terraform >= 1.10, kubectl, go. Nothing else, and no AWS account.

# bash, not the default /bin/sh: plan-all relies on pipefail, which dash lacks.
SHELL := /bin/bash

FLOCI_HOST_PORT ?= 4566
CLUSTER         ?= pp-dev
NAMESPACE       ?= checkout
IMAGE           ?= checkout-api
VERSION         ?= 1.0.0
KUBECONFIG_PATH ?= .local/kubeconfig

# Every AWS-facing target runs with these. The Terraform itself contains no
# emulator-specific configuration. Pointing it at the emulator is entirely environment,
# which is what makes the identical code applicable to real AWS.
AWS_ENV = AWS_ENDPOINT_URL=http://localhost:$(FLOCI_HOST_PORT) \
          AWS_ACCESS_KEY_ID=test \
          AWS_SECRET_ACCESS_KEY=test \
          AWS_REGION=eu-west-1

.PHONY: help
help:
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2}'

# --- emulator ---------------------------------------------------------------------

.PHONY: up
up: ## Start the local AWS emulator
	FLOCI_HOST_PORT=$(FLOCI_HOST_PORT) docker compose up -d --wait
	@echo "emulator ready on :$(FLOCI_HOST_PORT)"

.PHONY: down
down: ## Stop the emulator
	docker compose down

# --- infrastructure ---------------------------------------------------------------

.PHONY: bootstrap
bootstrap: ## Create the Terraform state backend (run once)
	$(AWS_ENV) terraform -chdir=terraform/bootstrap init -input=false
	$(AWS_ENV) terraform -chdir=terraform/bootstrap apply -auto-approve \
		-var state_bucket_name=progress-partners-tfstate

.PHONY: dev
dev: ## Provision the dev environment
	$(AWS_ENV) terraform -chdir=terraform/envs/dev init -input=false
	$(AWS_ENV) terraform -chdir=terraform/envs/dev apply -auto-approve

.PHONY: plan-all
plan-all: ## Plan every environment (dev applied, staging and prod plan-validated)
	# pipefail so a failed plan fails the target rather than being reduced to grep
	# finding no summary line, which hides the actual error text.
	@set -o pipefail; for e in dev staging prod; do \
		echo "==> $$e"; \
		$(AWS_ENV) terraform -chdir=terraform/envs/$$e init -input=false >/dev/null; \
		$(AWS_ENV) terraform -chdir=terraform/envs/$$e plan -no-color | grep -E '^Plan:|^No changes'; \
	done

.PHONY: kubeconfig
kubeconfig: ## Write a kubeconfig for the provisioned cluster
	@mkdir -p $(dir $(KUBECONFIG_PATH))
	@port=$$(docker port floci-eks-$(CLUSTER) 6443/tcp | head -1 | cut -d: -f2); \
	docker exec floci-eks-$(CLUSTER) cat /etc/rancher/k3s/k3s.yaml \
		| sed "s|:6443|:$$port|" > $(KUBECONFIG_PATH)
	@echo "export KUBECONFIG=$(PWD)/$(KUBECONFIG_PATH)"

# --- application ------------------------------------------------------------------

.PHONY: image
image: ## Build the container image
	docker build --build-arg VERSION=$(VERSION) -t $(IMAGE):$(VERSION) app/

.PHONY: deploy
deploy: image ## Load the image into the cluster and apply the manifests
	docker save $(IMAGE):$(VERSION) | docker exec -i floci-eks-$(CLUSTER) ctr -n k8s.io images import -
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl apply -k k8s/base
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl -n $(NAMESPACE) rollout status deployment/checkout-api --timeout=3m

.PHONY: observability
observability: ## Install Prometheus, Alertmanager, the alert rules and the Grafana dashboard
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl apply -k k8s/observability
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl -n monitoring rollout status deployment/prometheus --timeout=5m
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl -n monitoring rollout status deployment/grafana --timeout=5m

.PHONY: logging
logging: ## Install Fluent Bit, shipping container logs to CloudWatch Logs
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl apply -k k8s/logging
	# The emulator's bridge IP is not stable across docker restarts, so the manifest's
	# default is corrected here from a live inspect, the one deploy-time value the
	# manifests cannot know. On real AWS this step disappears with the variable itself.
	# k8s/logging-prod sets the real endpoint and drops the placeholder credentials.
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl -n logging set env daemonset/fluent-bit \
		AWS_LOGS_HOST=$$(docker inspect pp-floci --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl -n logging rollout status daemonset/fluent-bit --timeout=5m

# Pinned by version, applied straight from the release rather than vendored: see
# k8s/admission/kustomization.yaml for why 5.7MB of CRD is not in this repository.
KYVERNO_VERSION ?= v1.18.2

.PHONY: admission
admission: ## Install Kyverno and the image-signature admission policy
	# --server-side because the CRDs carry annotations larger than the 256KB limit on
	# client-side apply's last-applied-configuration, so a plain `kubectl apply` of this
	# file fails with "metadata.annotations: Too long" on the first CRD.
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl apply --server-side -f \
		https://github.com/kyverno/kyverno/releases/download/$(KYVERNO_VERSION)/install.yaml
	# Only the admission controller matters for verifyImages. The other three exist for
	# policy reports, generated resources and TTL cleanup, none of which this policy uses,
	# so they are scaled away rather than left running and idle.
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl -n kyverno scale deploy \
		kyverno-background-controller kyverno-cleanup-controller kyverno-reports-controller --replicas=0
	# Narrows the generated webhooks to the checkout namespace, so failing closed does not
	# mean the whole cluster fails closed. A merge patch, not an apply, because replacing
	# this ConfigMap would drop upstream's resourceFilters.
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl -n kyverno patch cm kyverno --type merge \
		--patch-file k8s/admission/kyverno-config-patch.yaml
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl -n kyverno rollout status deploy/kyverno-admission-controller --timeout=5m
	# The policy is applied only after the webhook is answering. Applying it first leaves a
	# ClusterPolicy the API server does not yet know the kind of.
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl apply -k k8s/admission

# Override to render without applying: make deploy-logging-prod APPLY_FLAGS=--dry-run=server
APPLY_FLAGS ?=

.PHONY: deploy-logging-prod
deploy-logging-prod: ## Apply k8s/logging-prod with the real Fluent Bit role ARN from Terraform
	# The AWS account id is the one value the manifests cannot contain, so the placeholder
	# ARN stays in k8s/logging-prod and the real one is substituted here from prod state.
	# Deliberately without $(AWS_ENV) and without KUBECONFIG_PATH: those point at the local
	# emulator and its dev cluster. This target talks to real AWS and a real cluster, so
	# credentials and kubeconfig come from the caller's environment.
	@set -o pipefail; \
	arn=$$(terraform -chdir=terraform/envs/prod output -raw fluent_bit_role_arn) || exit 1; \
	case "$$arn" in \
		arn:aws:iam::[0-9]*:role/*) ;; \
		*) echo "not a role ARN, refusing to apply: $$arn" >&2; exit 1 ;; \
	esac; \
	echo "==> fluent-bit role $$arn"; \
	kubectl kustomize k8s/logging-prod \
		| sed "s|arn:aws:iam::<ACCOUNT_ID>:role/pp-prod-fluent-bit|$$arn|" \
		| kubectl apply $(APPLY_FLAGS) -f -

# --- verification -----------------------------------------------------------------

.PHONY: test
test: ## Run unit tests with the race detector
	cd app && go vet ./... && go test -race ./...

.PHONY: fmt
fmt: ## Check formatting of Go and Terraform
	terraform fmt -check -recursive -diff
	@cd app && test -z "$$(gofmt -l .)" || { echo "not gofmt-clean"; gofmt -l app; exit 1; }

.PHONY: validate
validate: ## terraform validate every root module, no credentials needed
	# TF_DATA_DIR into a scratch directory so this never reuses a .terraform left behind
	# by an earlier `apply`. Without it, `init -backend=false` still finds the previously
	# initialised S3 backend and prints a wall of NoSuchBucket errors before succeeding.
	# That's alarming, unrelated to the validation, and invisible in CI, which always runs
	# on a fresh checkout. A local gate that looks broken is a local gate nobody runs.
	@for d in terraform/bootstrap terraform/envs/*; do \
		echo "==> $$d"; \
		tmp=$$(mktemp -d); \
		TF_DATA_DIR=$$tmp terraform -chdir=$$d init -backend=false -input=false >/dev/null || exit 1; \
		TF_DATA_DIR=$$tmp terraform -chdir=$$d validate || exit 1; \
		rm -rf $$tmp; \
	done

# Digests, matching the workflows exactly. A local gate running a different version of the
# scanner from the one in CI is a gate that disagrees with CI, which is worse than not
# having it, because the failure shows up only after the push.
HADOLINT := hadolint/hadolint@sha256:30a8fd2e785ab6176eed53f74769e04f125afb2f74a6c52aef7d463583b6d45e
TRIVY    := aquasec/trivy@sha256:7cced7cae583819fc7806d4cbc0dbbc7cad18b99f7d3e235192e6da8c091045c
PROMTOOL := prom/prometheus@sha256:6559acbd5d770b15bb3c954629ce190ac3cbbdb2b7f1c30f0385c4e05104e218
GITLEAKS := zricethezav/gitleaks@sha256:2bcceac45179b3a91bff11a824d0fb952585b429e54fc928728b1d4d5c3e5176 # v8.24.0

.PHONY: scan
scan: image ## Run the same security gates CI runs
	docker run --rm -i $(HADOLINT) hadolint - < app/Dockerfile
	# --db-repository pins the vulnerability database to ghcr.io. Trivy's default first
	# choice is mirror.gcr.io, which was returning 404 on the DB layer while this was
	# written. A scanner that cannot fetch its database exits non-zero and looks exactly
	# like a finding. The named volume keeps the DB between runs so a repeat `make verify`
	# does not re-download ~500MB, and does not fail when the registry has a bad day.
	docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v pp-trivy-cache:/root/.cache/trivy $(TRIVY) \
		image --quiet --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 \
		--db-repository ghcr.io/aquasecurity/trivy-db:2 $(IMAGE):$(VERSION)
	docker run --rm -v "$(PWD)":/w $(TRIVY) \
		config --quiet --severity HIGH,CRITICAL --exit-code 1 /w/terraform
	docker run --rm -v "$(PWD)":/w $(TRIVY) \
		config --quiet --severity HIGH,CRITICAL --exit-code 1 /w/k8s

.PHONY: rules
rules: ## Check and unit-test the Prometheus alert rules
	docker run --rm --entrypoint /bin/promtool -v "$(PWD)/k8s/observability/rules":/r -w /r \
		$(PROMTOOL) check rules slo.rules.yml
	docker run --rm --entrypoint /bin/promtool -v "$(PWD)/k8s/observability/rules":/r -w /r \
		$(PROMTOOL) test rules slo.rules.test.yml
	./scripts/check-runbooks.sh

.PHONY: manifests
manifests: ## Render every kustomization, so a broken overlay fails here and not in CI
	kubectl kustomize k8s/base >/dev/null
	kubectl kustomize k8s/observability >/dev/null
	kubectl kustomize k8s/observability-prod >/dev/null
	kubectl kustomize k8s/logging >/dev/null
	kubectl kustomize k8s/logging-prod >/dev/null
	kubectl kustomize k8s/admission >/dev/null
	@echo "manifests render"

.PHONY: tidy
tidy: ## Fail if go.mod/go.sum are not tidy, the same check CI runs
	cd app && go mod verify && go mod tidy && git diff --exit-code go.mod go.sum

.PHONY: secrets
secrets: ## Scan the full history for secrets, as CI does
	# --log-opts=--all so this covers every commit, not the working tree. A secret that
	# was committed and then removed is still in the history and still compromised.
	docker run --rm -v "$(PWD)":/repo $(GITLEAKS) detect --source=/repo --redact -v --log-opts=--all

.PHONY: verify
# Deliberately the full CI set rather than a convenient subset. An earlier version of this
# target ran fmt/validate/test/scan and the README still called it "every gate CI runs",
# which meant a green `make verify` and a red pipeline were entirely compatible.
#
# Still not literally everything: the SBOM and SARIF upload steps need GitHub, and the
# apply/deploy jobs need an account. Those are named in the README rather than implied to
# be covered here.
verify: fmt validate tidy test rules manifests secrets scan ## Every offline gate CI runs

# --- lifecycle --------------------------------------------------------------------

.PHONY: all
all: up bootstrap dev kubeconfig deploy observability logging ## Full estate from nothing

.PHONY: destroy
destroy: ## Tear down the estate
	-$(AWS_ENV) terraform -chdir=terraform/envs/dev destroy -auto-approve
	$(MAKE) down
	rm -rf .local
