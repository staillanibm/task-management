#!/bin/bash
# Same as "make postcheck", which provides the values of project.env. Creates tasks, then deletes them
cd "$(dirname "$0")" || exit 1
[ -n "${RENDER:-}" ] || exec make --no-print-directory postcheck
. ./lib.sh

tunnel=
clean() {
	[ -z "$tunnel" ] || kill "$tunnel" 2>/dev/null
	rm -rf "$dir"
}

# Takes a method, a path, then options of curl: prints the HTTP status, and leaves the answer in $dir/answer
call() {
	local method=$1 path=$2
	shift 2
	curl -s --max-time 15 -o "$dir/answer" -w '%{http_code}' -X "$method" "$@" "$url$path"
}
# The same as the administrator. The password goes through a file descriptor: it is not in the process list
admin() { call "$@" -H @<(printf 'Authorization: Basic %s\n' "$credentials") -H 'Content-Type: application/json'; }

# Takes what is checked, the expected status, and the one received
expect() {
	if [ "$3" = "$2" ]; then ok "$1"; else fail "$1: HTTP status $3, expected $2, $(head -c 200 "$dir/answer" 2>/dev/null)" "kubectl -n $TASKS_NAMESPACE logs deployment/task-management --tail=30"; fi
}

check_components() {
	local out
	section Components
	if [ "$SELFSERVICE" = true ]; then
		out=$(condition databases.selfservice.platform/tasks Ready -n "$TASKS_NAMESPACE")
		if [[ $out == True* ]]; then ok "The self-service gives the database"; else fail "The database is not ready: $out" "kubectl -n $TASKS_NAMESPACE describe databases.selfservice.platform tasks"; fi
		out=$(condition oidcclients.selfservice.platform/tasks Ready -n "$TASKS_NAMESPACE")
		if [[ $out == True* ]]; then ok "The self-service gives the OIDC client"; else fail "The OIDC client is not ready: $out" "kubectl -n $TASKS_NAMESPACE describe oidcclients.selfservice.platform tasks"; fi
		out=$(condition externalsecret.external-secrets.io/tasks-app Ready -n "$TASKS_NAMESPACE")
		if [[ $out == True* ]]; then ok "Vault gives the credentials of the API"; else fail "The credentials of the API are not read: $out" "Vault must have them, in $TASKS_NAMESPACE/app"; fi
	fi
	if [[ $(kn get deployment task-management -o jsonpath='{.status.readyReplicas}' 2>/dev/null) == [1-9]* ]]; then
		ok "The API is available, and reaches its database"
	else
		fail "The API is not available" "kubectl -n $TASKS_NAMESPACE describe pod -l app=task-management; kubectl -n $TASKS_NAMESPACE logs deployment/task-management"
		return 1
	fi
}

open_tunnel() {
	local port
	kn port-forward service/task-management :8000 >"$dir/tunnel" 2>&1 &
	tunnel=$!
	for _ in {1..40}; do
		port=$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]+) .*/\1/p' "$dir/tunnel")
		[ -z "$port" ] || break
		sleep 0.25
	done
	url=http://127.0.0.1:${port:-0}
	[ -n "$port" ] || { fail "The API cannot be reached: $(tail -n1 "$dir/tunnel")"; return 1; }
}

check_api() {
	local id
	section API
	credentials=$(kn get secret tasks-app -o json 2>/dev/null | jq -r '.data | "\(.BASIC_AUTH_USERNAME | @base64d):\(.BASIC_AUTH_PASSWORD | @base64d)" | @base64')
	expect "A call without credentials is refused" 401 "$(call GET /tasks)"
	expect "A wrong password is refused" 401 "$(call GET /tasks -u wrong:wrong)"
	expect "A task is created" 201 "$(admin POST /tasks -d '{"description": "make postcheck", "assignee": "postcheck@example.com"}')"
	id=$(jq -r '.id // empty' "$dir/answer" 2>/dev/null)
	[ -n "$id" ] || return
	expect "It is found" 200 "$(admin GET "/tasks/$id")"
	expect "It is updated" 200 "$(admin PUT "/tasks/$id" -d '{"status": "done"}')"
	expect "It is deleted" 204 "$(admin DELETE "/tasks/$id")"
}

# Takes the scopes to ask for: leaves the token in $token
get_token() {
	token=$(curl -s --max-time 15 ${ca:+--cacert "$ca"} -H @<(printf 'Authorization: Basic %s\n' "$client") \
		-d grant_type=client_credentials --data-urlencode "scope=$1" "$issuer/protocol/openid-connect/token" | jq -r '.access_token // empty')
}
bearer() { call "$@" -H @<(printf 'Authorization: Bearer %s\n' "$token") -H 'Content-Type: application/json'; }

# With a token of the OIDC client of the self-service
check_tokens() {
	local out ca= client issuer token id read=${JWT_SCOPE_PREFIX}tasks:read write=${JWT_SCOPE_PREFIX}tasks:write
	section "Tokens of the identity provider"
	# What the API really uses
	if out=$(kn exec deployment/task-management -- sh -c '[ -n "$JWT_ISSUER" ] && [ -n "$JWT_AUDIENCE" ] && [ -n "$JWT_JWK_URL" ] && printf "%s\n" "JWT_ISSUER=$JWT_ISSUER" "JWT_AUDIENCE=$JWT_AUDIENCE" "JWT_JWK_URL=$JWT_JWK_URL"' 2>/dev/null); then
		ok "The API is configured for the tokens"
		sed 's/^/        /' <<<"$out"
	else
		fail "JWT_ISSUER, JWT_AUDIENCE or JWT_JWK_URL is empty in the API" "kubectl -n $TASKS_NAMESPACE describe configmap task-management"
	fi
	kn get secret tasks-oidc -o json >"$dir/oidc" 2>/dev/null
	issuer=$(jq -r '.data.issuer | @base64d' "$dir/oidc")
	client=$(jq -r '.data | "\(."client-id" | @base64d):\(."client-secret" | @base64d)" | @base64' "$dir/oidc")
	if jq -e '.data["ca.crt"]' "$dir/oidc" >/dev/null; then
		ca=$dir/ca.crt
		jq -r '.data["ca.crt"] | @base64d' "$dir/oidc" >"$ca"
	fi
	get_token "$read $write"
	[ -n "$token" ] || { fail "$issuer gives no token" "kubectl -n $TASKS_NAMESPACE describe oidcclients.selfservice.platform tasks"; return; }
	expect "A token with both scopes creates a task" 201 "$(bearer POST /tasks -d '{"description": "make postcheck", "assignee": "postcheck@example.com"}')"
	id=$(jq -r '.id // empty' "$dir/answer" 2>/dev/null)
	if [ -n "$id" ]; then
		expect "It cannot delete it without the role $ADMIN_ROLE" 403 "$(bearer DELETE "/tasks/$id")"
		expect "The administrator deletes it" 204 "$(admin DELETE "/tasks/$id")"
	fi
	get_token "$read"
	expect "A token with the scope tasks:read reads the tasks" 200 "$(bearer GET /tasks)"
	expect "It cannot create one" 403 "$(bearer POST /tasks -d '{"description": "make postcheck"}')"
	get_token openid
	expect "A token without these scopes is refused" 401 "$(bearer GET /tasks)"
	token+=x
	expect "A forged token is refused" 401 "$(bearer GET /tasks)"
}

check_route() {
	local status code
	[ -n "${TASKS_HOSTNAME:-}" ] || return 0
	section "Access through the Gateway"
	# Without credentials: 401 comes from the API
	status=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://$TASKS_HOSTNAME/tasks")
	code=$?
	case $code in
	6) warn "This machine does not know the address of $TASKS_HOSTNAME" "Add it to your DNS server, or to /etc/hosts"; return ;;
	60)
		warn "This machine does not trust the certificate of $TASKS_HOSTNAME" "Trust the CA of the Gateway's certificate"
		status=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 15 "https://$TASKS_HOSTNAME/tasks")
		;;
	esac
	if [ "$status" = 401 ]; then ok "https://$TASKS_HOSTNAME answers"; else warn "https://$TASKS_HOSTNAME does not reach the API: HTTP status $status, curl error $code" "kubectl -n $TASKS_NAMESPACE describe httproute task-management"; fi
}

if ! check_cluster; then
	section "Components, API"
	skip "They cannot be checked without the cluster"
	summary HEALTHY UNHEALTHY
fi
trap clean EXIT
if check_components && open_tunnel; then
	check_api
	[ "$SELFSERVICE" != true ] || check_tokens
	check_route
fi
summary HEALTHY UNHEALTHY
