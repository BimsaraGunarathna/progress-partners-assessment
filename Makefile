# Reproduction harness for the whole estate.
#
#   make all      brings up the emulator, provisions dev, builds and deploys the app,
#                 installs monitoring, and leaves a cluster you can poke at
#   make verify   runs every gate CI runs, with no cloud and no cluster needed
#   make destroy  tears everything down
#
# Requires: docker, terraform >= 1.10, kubectl, go. Nothing else, and no AWS account.

FLOCI_HOST_PORT ?= 4566
CLUSTER         ?= pp-dev
NAMESPACE       ?= checkout
IMAGE           ?= checkout-api
VERSION         ?= 1.0.0
KUBECONFIG_PATH ?= .local/kubeconfig

# Every AWS-facing target runs with these. The Terraform itself contains no
# emulator-specific configuration — pointing it at the emulator is entirely environment,
# which is what makes the identical code applicable to real AWS.
AWS_ENV = AWS_ENDPOINT_URL=http://localhost:$(FLOCI_HOST_PORT) \
          AWS_ACCESS_KEY_ID=test \
          AWS_SECRET_ACCESS_KEY=test \
          AWS_REGION=eu-west-1

.PHONY: help
help:
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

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
	@for e in dev staging prod; do \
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
observability: ## Install Prometheus, Alertmanager and the alert rules
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl apply -k k8s/observability
	KUBECONFIG=$(KUBECONFIG_PATH) kubectl -n monitoring rollout status deployment/prometheus --timeout=5m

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
	@for d in terraform/bootstrap terraform/envs/*; do \
		echo "==> $$d"; \
		terraform -chdir=$$d init -backend=false -input=false >/dev/null; \
		terraform -chdir=$$d validate; \
	done

.PHONY: scan
scan: image ## Run the same security gates CI runs
	docker run --rm -i hadolint/hadolint:v2.12.0 hadolint - < app/Dockerfile
	docker run --rm -v /var/run/docker.sock:/var/run/docker.sock aquasec/trivy:0.73.0 \
		image --quiet --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 $(IMAGE):$(VERSION)
	docker run --rm -v "$(PWD)":/w aquasec/trivy:0.73.0 \
		config --quiet --severity HIGH,CRITICAL --exit-code 1 /w/terraform
	docker run --rm -v "$(PWD)":/w aquasec/trivy:0.73.0 \
		config --quiet --severity HIGH,CRITICAL --exit-code 1 /w/k8s

.PHONY: verify
verify: fmt validate test scan ## Everything CI checks, offline

# --- lifecycle --------------------------------------------------------------------

.PHONY: all
all: up bootstrap dev kubeconfig deploy observability ## Full estate from nothing

.PHONY: destroy
destroy: ## Tear down the estate
	-$(AWS_ENV) terraform -chdir=terraform/envs/dev destroy -auto-approve
	$(MAKE) down
	rm -rf .local
