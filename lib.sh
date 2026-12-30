# Shared by the scripts: the values of project.env, and the display of the results
set -uo pipefail

# Started directly: go through make, to get these values
for v in TASKS_NAMESPACE TASKS_IMAGE SELFSERVICE RENDER APPLY; do
	[ -n "${!v:-}" ] || { echo "Use make: make help" >&2; exit 1; }
done
passed=0 warned=0 failed=0 skipped=0

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
	green=$'\e[32m' yellow=$'\e[33m' red=$'\e[31m' grey=$'\e[90m' bold=$'\e[1m' reset=$'\e[0m'
else
	green='' yellow='' red='' grey='' bold='' reset=''
fi

section() { printf '\n%s%s%s\n' "$bold" "$1" "$reset"; }
line() { printf '  %s%-4s%s  %s\n' "$1" "$2" "$reset" "$3"; }
hint() { [ -z "$1" ] || printf '        %s-> %s%s\n' "$grey" "$1" "$reset"; }

# Each takes what was checked, then what to do about it
ok() { line "$green" OK "$1"; passed=$((passed + 1)); }
warn() { line "$yellow" WARN "$1"; hint "${2:-}"; warned=$((warned + 1)); }
fail() { line "$red" FAIL "$1"; hint "${2:-}"; failed=$((failed + 1)); }
skip() { line "$grey" SKIP "$1"; hint "${2:-}"; skipped=$((skipped + 1)); }

# Takes the status to show without and with failures, and exits with 1 if there are any
summary() {
	local color=$green status=$1
	if [ "$warned" -gt 0 ] || [ "$skipped" -gt 0 ]; then color=$yellow status="$1, WITH RESERVATIONS"; fi
	if [ "$failed" -gt 0 ]; then color=$red status=$2; fi
	printf '\n%s%s%s: %d ok, %d warning(s), %d failed, %d skipped\n' \
		"$bold$color" "$status" "$reset" "$passed" "$warned" "$failed" "$skipped"
	[ "$failed" -eq 0 ]
	exit
}

# Temporary files, deleted on exit
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT

k() { kubectl --request-timeout=10s "$@"; }

# Returns 1 if the cluster cannot be queried: the checks that follow depend on it
check_cluster() {
	local context server out
	section Cluster
	context=$(kubectl config current-context 2>/dev/null)
	server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)
	if out=$(k get --raw /version 2>&1); then
		ok "The cluster answers: ${context:-no context}, ${server:-unknown address}"
	else
		fail "The cluster ${context:-of kubectl} does not answer: $(tail -n1 <<<"$out")" "Choose the cluster with kubectl config use-context"
		return 1
	fi
}

# Takes a resource, a condition, then the options of kubectl: prints the status of the condition, and its message
condition() {
	local resource=$1 type=$2
	shift 2
	k get "$resource" "$@" -o jsonpath="{.status.conditions[?(@.type==\"$type\")].status} {.status.conditions[?(@.type==\"$type\")].message}" 2>&1 | tail -n1 | sed 's/ *$//'
}

kn() { kubectl -n "$TASKS_NAMESPACE" "$@"; }
