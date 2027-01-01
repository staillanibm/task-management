#!/bin/bash
# Run by make deploy. Displays names, never the values of the secrets
. "$(dirname "$0")/lib.sh"
set -e

if [ "$SELFSERVICE" = true ]; then
	if [ -z "$(kubectl get projects.selfservice.platform "$TASKS_NAMESPACE" --ignore-not-found -o name 2>/dev/null)" ] \
		&& kubectl auth can-i create projects.selfservice.platform >/dev/null 2>&1; then
		flux envsubst --strict <k8s/selfservice/project.yaml | kubectl create -f -
		kubectl wait --for=condition=Ready "projects.selfservice.platform/$TASKS_NAMESPACE" --timeout=120s
	fi
	bash -o pipefail -c "$RENDER_NEEDS" | $APPLY -f -
	# The password is generated in Vault the first time, then read
	kn wait --for=condition=Ready pushsecret.external-secrets.io/tasks-app --timeout=60s
	kn annotate externalsecret.external-secrets.io tasks-app "force-sync=$(date +%s%N)" --overwrite >/dev/null
	kn wait --for=condition=Ready externalsecret.external-secrets.io/tasks-app --timeout=60s
	kn wait --for=condition=Ready databases.selfservice.platform/tasks oidcclients.selfservice.platform/tasks --timeout=180s
	kn wait --for=create secret/tasks-db secret/tasks-oidc --timeout=30s >/dev/null
else
	flux envsubst --strict <k8s/namespace.yaml | $APPLY -f -
	jq -n '(env | {BASIC_AUTH_USERNAME, BASIC_AUTH_PASSWORD}) as $app
		| (env | {host: .POSTGRES_HOST, port: .POSTGRES_PORT, database: .POSTGRES_DB, username: .POSTGRES_USER, password: .POSTGRES_PASSWORD}) as $db
		| {"tasks-app": $app, "tasks-db": $db} | to_entries[]
		| {apiVersion: "v1", kind: "Secret", metadata: {name: .key, namespace: env.TASKS_NAMESPACE, labels: {"app.kubernetes.io/part-of": "task-management"}}, stringData: .value}' | $APPLY -f -
fi

CONFIG_HASH=$({ kn get secret tasks-app -o jsonpath='{.data}'; kn get secret tasks-oidc --ignore-not-found -o jsonpath='{.data}'; echo "${JWT_SCOPE_PREFIX:-} ${JWT_ISSUER:-} ${JWT_AUDIENCE:-} ${JWT_JWK_URL:-} ${JWT_SCOPE_CLAIMS:-} ${JWT_ROLE_CLAIMS:-} ${JWT_SUBJECT_CLAIM:-} ${JWT_NAME_CLAIMS:-} $ADMIN_ROLE"; } | sha256sum | cut -c1-16)
export CONFIG_HASH
bash -o pipefail -c "$RENDER" | $APPLY -f -
if [ -n "${TASKS_HOSTNAME:-}" ]; then
	bash -o pipefail -c "$RENDER_ROUTE" | $APPLY -f -
else
	kn delete httproute.gateway.networking.k8s.io task-management --ignore-not-found 2>/dev/null || true
fi
kn rollout status deployment/task-management --timeout=120s || { kn logs deployment/task-management --tail=20 >&2; exit 1; }
