# task-management: make image, make import or make push, make deploy, then make postcheck. Values come from project.env.
# On a workstation: make up. On OpenShift, with its own registry: openshift/

SHELL       := /bin/bash
.SHELLFLAGS := -eo pipefail -c
.ONESHELL:
.SILENT:
.DEFAULT_GOAL := help

# Every value of project.env is a make variable, also exported to the commands
-include project.env
export

VARS := TASKS_NAMESPACE TASKS_IMAGE TASKS_REPLICAS ADMIN_ROLE SELFSERVICE BASIC_AUTH_USERNAME \
	$(if $(TASKS_HOSTNAME),GATEWAY_NAME GATEWAY_NAMESPACE) \
	$(if $(filter true,$(SELFSERVICE)),JWT_ISSUER JWT_AUDIENCE JWT_JWK_URL OIDC_REDIRECT_URIS,POSTGRES_HOST POSTGRES_PORT POSTGRES_DB POSTGRES_USER)
ifeq ($(SELFSERVICE),true)
JWT_SCOPE_PREFIX := $(TASKS_NAMESPACE).
endif
RENDER       := kubectl kustomize k8s | flux envsubst --strict
RENDER_ROUTE := flux envsubst --strict < k8s/httproute.yaml
RENDER_NEEDS := kubectl kustomize k8s/selfservice | flux envsubst --strict
APPLY        := kubectl apply --server-side --force-conflicts

help: ## Show this help
	grep -E '^[a-z-]+:.*## ' Makefile | awk -F':.*## ' '{printf "  %-10s %s\n", $$1, $$2}'

# Fails before anything is changed if a value is missing
env:
	test -f project.env || { echo "project.env is missing: cp project.env.example project.env"; exit 1; }
	for v in $(VARS); do [ -n "$${!v}" ] || { echo "$$v is not set in project.env"; exit 1; }; done

image: env ## Build the image
	docker build --provenance=false --build-arg VERSION="$${TASKS_IMAGE##*:}" -t "$$TASKS_IMAGE" .

import: env ## Copy the image to k3s on this machine, without a registry (sudo)
	docker save "$$TASKS_IMAGE" | sudo k3s ctr images import -
	echo "Waiting until the node reports the image, for make precheck"
	for _ in {1..60}; do
		if kubectl get nodes -o json | jq -e 'any(.items[].status.images[]?.names[]?; . == ("", "docker.io/", "docker.io/library/") + env.TASKS_IMAGE)' >/dev/null; then exit 0; fi
		sleep 5
	done
	echo "The node does not report it: is kubectl on this machine's cluster?"
	exit 1

push: env ## Push the image to its registry
	docker push "$$TASKS_IMAGE"

precheck: env ## Check that everything is ready for make deploy
	./precheck.sh

deploy: precheck ## Deploy the API, with its database if SELFSERVICE=true
	./deploy.sh

postcheck: env ## Check the API: creates tasks, then deletes them
	./postcheck.sh

build: env ## Print the manifests rendered with this cluster's values, without the secrets
	export CONFIG_HASH=none
	$(RENDER)
	[ -z "$$TASKS_HOSTNAME" ] || { echo ---; $(RENDER_ROUTE); }
	[ "$$SELFSERVICE" != true ] || { echo ---; $(RENDER_NEEDS); }

destroy: env ## Delete the API, keep its data and its namespace (CONFIRM=yes)
	[ "$(CONFIRM)" = yes ] || { echo "Deletes the API, not its data: make destroy CONFIRM=yes"; exit 1; }
	$(MAKE) --no-print-directory -s build | kubectl delete --ignore-not-found -f -
	[ "$$SELFSERVICE" = true ] || kubectl -n $$TASKS_NAMESPACE delete secret tasks-db tasks-app --ignore-not-found

up: ## Run the API and PostgreSQL on this machine, with docker compose and .env
	docker compose up -d --build

down: ## Stop them
	docker compose down

.PHONY: help env image import push precheck deploy postcheck build destroy up down
