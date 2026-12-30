#!/bin/bash
# Same as "make precheck", which provides the values of project.env. Changes nothing
cd "$(dirname "$0")" || exit 1
[ -n "${RENDER:-}" ] || exec make --no-print-directory precheck
. ./lib.sh

check_tools() {
	local tool missing=
	section Tools
	for tool in kubectl flux jq curl; do command -v "$tool" >/dev/null || missing+=" $tool"; done
	if [ -z "$missing" ]; then ok "The tools are installed"; else fail "Not installed:$missing"; fi
}

check_values() {
	section project.env
	if [[ $SELFSERVICE =~ ^(true|false)$ ]]; then ok "The self-service is $([ "$SELFSERVICE" = true ] && echo on || echo off)"; else fail "SELFSERVICE must be true or false: $SELFSERVICE"; fi
	if [ -n "$(find project.env -perm /077 2>/dev/null)" ]; then warn "Other users of this machine can read project.env, which holds secrets" "chmod 600 project.env"; fi
	if [ "$SELFSERVICE" = true ]; then
		ok "Vault keeps the password of the API, in $TASKS_NAMESPACE/app"
	elif [ -n "${BASIC_AUTH_PASSWORD:-}" ]; then
		ok "The API has an administrator"
	else
		fail "BASIC_AUTH_PASSWORD is empty" "openssl rand -hex 24 gives a password"
	fi
	case "${JWT_ISSUER:+x}${JWT_AUDIENCE:+x}${JWT_JWK_URL:+x}" in
	"") ok "The JWTs are off" ;;
	xxx) ok "The JWTs of $JWT_ISSUER are accepted" ;;
	*) fail "JWT_ISSUER, JWT_AUDIENCE and JWT_JWK_URL go together: set all of them, or none" ;;
	esac
	[ "$SELFSERVICE" = true ] || [ -n "${POSTGRES_PASSWORD:-}" ] || fail "POSTGRES_PASSWORD is empty"
}

# The cluster has the image, or can pull it from a registry
check_image() {
	local name=$TASKS_IMAGE first=${TASKS_IMAGE%%/*} registry=true
	section Image
	# The full name, as the nodes report it
	if [[ $name != */* ]]; then
		name=docker.io/library/$name registry=false
	elif [[ $first != *[.:]* && $first != localhost ]]; then
		name=docker.io/$name
	fi
	if k get nodes -o json 2>/dev/null | jq -e --arg name "$name" 'any(.items[].status.images[]?.names[]?; . == $name)' >/dev/null; then
		ok "The cluster has the image $TASKS_IMAGE"
	elif [ "$registry" = false ]; then
		fail "The cluster does not have the image $TASKS_IMAGE" "make image, then make import for k3s on this machine; or name it after a registry, then make push"
	elif command -v docker >/dev/null && docker manifest inspect "$TASKS_IMAGE" >/dev/null 2>&1; then
		ok "The registry has the image $TASKS_IMAGE"
	else
		warn "The image $TASKS_IMAGE was found neither in the cluster nor in the registry" "make image, then make push"
	fi
}

check_selfservice() {
	section "Needs of the self-service"
	if ! k get --raw /apis/selfservice.platform/v1alpha1 2>/dev/null | jq -e '[.resources[].name] | contains(["databases", "oidcclients"])' >/dev/null; then
		fail "The cluster has no self-service with databases and OIDC clients" "Set SELFSERVICE=false to use another PostgreSQL"
		return
	fi
	if ! k explain oidcclients.selfservice.platform.spec.roles >/dev/null 2>&1; then
		fail "The OIDC clients of this self-service have no scopes or no roles" "Update the self-service"
		return
	fi
	ok "The cluster has a self-service"
	if [ "$(k auth can-i create databases.selfservice.platform -n "$TASKS_NAMESPACE" 2>/dev/null)" = yes ] && k -n "$TASKS_NAMESPACE" get serviceaccount default >/dev/null 2>&1; then
		if k -n "$TASKS_NAMESPACE" get serviceaccount vault >/dev/null 2>&1; then
			ok "The project $TASKS_NAMESPACE exists, with its service account for Vault"
		else
			fail "The project $TASKS_NAMESPACE has no service account for Vault" "Update the self-service"
		fi
	elif [ "$(k auth can-i create projects.selfservice.platform 2>/dev/null)" = yes ]; then
		if [ -n "$(k get namespace "$TASKS_NAMESPACE" --ignore-not-found -o name)" ]; then
			fail "The namespace $TASKS_NAMESPACE exists, but is not a project" "Delete it, or choose another TASKS_NAMESPACE"
		else
			ok "make deploy will create the project $TASKS_NAMESPACE"
		fi
	else
		fail "You cannot work in the project $TASKS_NAMESPACE" "Ask an administrator for it"
	fi
}

check_route() {
	local out
	[ -n "${TASKS_HOSTNAME:-}" ] || return 0
	section Address
	out=$(condition "gateway.gateway.networking.k8s.io/$GATEWAY_NAME" Programmed -n "$GATEWAY_NAMESPACE")
	if [[ $out == True* ]]; then
		ok "The Gateway $GATEWAY_NAMESPACE/$GATEWAY_NAME is ready"
	elif [[ $out == *Forbidden* || $out == *forbidden* ]]; then
		skip "The Gateway is ready" "You cannot read it"
	else
		fail "The Gateway $GATEWAY_NAMESPACE/$GATEWAY_NAME is not ready: $out" "Fix GATEWAY_NAME, or empty TASKS_HOSTNAME"
	fi
}

check_tools
check_values
if check_cluster; then
	check_image
	[ "$SELFSERVICE" != true ] || check_selfservice
	check_route
fi
summary READY "NOT READY"
