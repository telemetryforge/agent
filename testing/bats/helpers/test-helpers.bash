#!/usr/bin/env bash
set -eo pipefail

# Verifies if all the given variables are set, and exits otherwise
function ensure_variables_set() {
    missing=""
    for var in "$@"; do
        if [ -z "${!var}" ]; then
            missing+="$var "
        fi
    done
    if [ -n "$missing" ]; then
        if [[ $(type -t fail) == function ]]; then
            fail "ERROR: Missing required variables: $missing"
        else
            echo "ERROR: Missing required variables: $missing" >&2
            exit 1
        fi
    fi
}

function skipIfNotLinux() {
	if [[ "$(uname -s)" != "Linux" ]]; then
		skip 'Skipping test: not running on Linux'
	fi
}

function skipIfPackageNotInstalled() {
	if [[ "${TELEMETRY_FORGE_AGENT_PACKAGE_INSTALLED:-}" != "true" ]]; then
		skip 'Skipping test: package not installed'
	fi
}

function skipIfCentos6() {
	if [[ -f /etc/redhat-release ]] && grep -qi "centos.*6" /etc/redhat-release; then
		skip 'Skipping test: detected CentOS 6'
	elif [[ -f /etc/centos-release ]] && grep -qi "centos.*6" /etc/centos-release; then
		skip 'Skipping test: detected CentOS 6'
	fi
}

function skipIfNotCentos6() {
	if [[ -f /etc/redhat-release ]] && grep -qi "centos.*6" /etc/redhat-release; then
		echo "CentOS 6 detected"
	elif [[ -f /etc/centos-release ]] && grep -qi "centos.*6" /etc/centos-release; then
		echo "CentOS 6 detected"
	else
		skip 'Skipping test: not CentOS 6'
	fi
}

function skipIfNotWindows() {
    if [[ "${OSTYPE:-}" != "msys" ]]; then
        skip "Skipping test: not running on Windows"
    fi
    if [[ "$(uname -s)" != *"NT"* ]]; then
        skip "Skipping test: not running on Windows"
    fi
}

function skipIfNotMacOS() {
	if [[ "$(uname -s)" != "Darwin" ]]; then
        skip "Skipping test: not running on macOS"
    fi
}

function skipIfNotContainer() {
	if [ -z "${TELEMETRY_FORGE_AGENT_IMAGE}" ]; then
        skip "Skipping test: TELEMETRY_FORGE_AGENT_IMAGE not set"
    fi
    if [ -z "${TELEMETRY_FORGE_AGENT_TAG}" ]; then
        fail "TELEMETRY_FORGE_AGENT_TAG not set"
    fi
	CONTAINER_RUNTIME=${CONTAINER_RUNTIME:-docker}
	# All container tests assume Docker is available and can run containers
    if ! command -v "$CONTAINER_RUNTIME" &>/dev/null; then
        skip "Skipping test: no $CONTAINER_RUNTIME"
    fi
}

function skipIfNotK8S() {
	if ! command -v kubectl &>/dev/null; then
		skip "Skipping test: no kubectl command"
	fi
	if ! command -v kind &>/dev/null; then
		skip "Skipping test: no kind command"
	fi
	if ! kubectl get nodes >/dev/null 2>&1; then
		skip "Skipping test: K8S cluster not accessible"
	fi
}

function skipIfNotHostedOpensearch() {
    if [[ -z "${HOSTED_OPENSEARCH_HOST:-}" ]]; then
        skip "Skipping as no hosted OpenSearch"
    fi
    if [[ -z "${HOSTED_OPENSEARCH_USERNAME:-}" || -z "${HOSTED_OPENSEARCH_PASSWORD:-}" ]]; then
        fail "Missing hosted OpenSearch credentials"
    fi
}

function setupHelmRepo() {
	helm repo add fluent https://fluent.github.io/helm-charts --force-update
	helm repo update --fail-on-repo-update-fail
}

function cleanupHelmNamespace() {
	local namespace=${1:?Namespace argument required}
	local helm_release_name=${2:?Helm release name argument required}
	if [[ -n "${namespace}" ]]; then
		helm uninstall --namespace "$namespace" "$helm_release_name" 2>/dev/null || true
		kubectl delete namespace "$namespace" 2>/dev/null || true
	fi
}

function createConfigMapFromFile() {
	local namespace=${1:?Namespace argument required}
	local file_path=${2:?File path argument required}
	local configmap_name=${3:-fluent-bit-config}

	kubectl create configmap "$configmap_name" \
		--namespace "$namespace" \
		--from-file="$file_path" \
		-o yaml --dry-run=client | kubectl apply -f -
}

function deleteConfigMap() {
	local namespace=${1:?Namespace argument required}
	local configmap_name=${2:?ConfigMap name argument required}

	kubectl delete configmap "$configmap_name" --namespace "$namespace" 2>/dev/null || true
}

function failOnMetricsZero() {
	local metrics_output=${1:?Metrics output argument required}
	local metric_name=${2:?Metric name argument required}
	local output_message=${3:-"Metric $metric_name has zero value"}

	local metric_value
	metric_value=$(echo "$metrics_output" | grep "^$metric_name " | awk '{print $2}')
	if [[ -z "$metric_value" ]]; then
		# For debugging purposes
		echo "DEBUG: $metrics_output"
		fail "Metric $metric_name not found in output"
	fi
	if [[ "$metric_value" -eq 0 ]]; then
		# For debugging purposes
		echo "DEBUG: $metrics_output"
		fail "$output_message"
	fi
}

# https://stackoverflow.com/a/3352015
function trimWhitespace() {
	local var="$*"
	# remove leading whitespace characters
    var="${var#"${var%%[![:space:]]*}"}"
    # remove trailing whitespace characters
    var="${var%"${var##*[![:space:]]}"}"
    printf '%s' "$var"
}

function getNamespaceFromTestName() {
	# We use the BATS_TEST_NAME variable but remove special characters
	# and restrict it to <64 characters too, remove the word "test" as
	# well to try to be more unique.
	NAMESPACE=${BATS_TEST_NAME//_/}
	NAMESPACE=${NAMESPACE//:/}
	NAMESPACE=${NAMESPACE//-/}
	NAMESPACE=${NAMESPACE//test/}
	NAMESPACE=${NAMESPACE//integration/}
	NAMESPACE=${NAMESPACE//upstream/}
	NAMESPACE=${NAMESPACE:0:63}
	# lowercase
	NAMESPACE=${NAMESPACE,,}
	trimWhitespace "$NAMESPACE"
}

function getHelmReleaseNameFromTestName() {
	HELM_RELEASE_NAME=${BATS_TEST_NAME//_/}
	HELM_RELEASE_NAME=${HELM_RELEASE_NAME//:/}
	HELM_RELEASE_NAME=${HELM_RELEASE_NAME//-/}
	HELM_RELEASE_NAME=${HELM_RELEASE_NAME//test/}
	HELM_RELEASE_NAME=${HELM_RELEASE_NAME//integration/}
	HELM_RELEASE_NAME=${HELM_RELEASE_NAME//upstream/}
	# Remove numeric characters
	HELM_RELEASE_NAME=${HELM_RELEASE_NAME//[[:digit:]]/}
	# Helm release names are limited to 53 characters
	# https://helm.sh/docs/chart_template_guide/getting_started/#adding-a-simple-template-call
	HELM_RELEASE_NAME=${HELM_RELEASE_NAME:0:50}
	# Lowercase required
	HELM_RELEASE_NAME=${HELM_RELEASE_NAME,,}
	trimWhitespace "$HELM_RELEASE_NAME"
}

function setHelmVariables() {
    NAMESPACE="$(getNamespaceFromTestName)"
    export NAMESPACE
	echo "Using namespace: $NAMESPACE"

    # We need a per-test unique helm release name for cluster roles
    HELM_RELEASE_NAME="$(getHelmReleaseNameFromTestName)"
    export HELM_RELEASE_NAME
	echo "Using release name: $HELM_RELEASE_NAME"

	# shellcheck disable=SC2034
	DETIK_CLIENT_NAMESPACE="${NAMESPACE}"
	export DETIK_CLIENT_NAMESPACE
}

function helmSetup() {
    skipIfNotK8S
    setupHelmRepo
	setHelmVariables

    # Always clean up first
    cleanupHelmNamespace "$NAMESPACE" "$HELM_RELEASE_NAME"

	# Create our namespace
    kubectl create namespace "$NAMESPACE"
}

function helmTeardown() {
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown"
    else
        cleanupHelmNamespace "$NAMESPACE" "$HELM_RELEASE_NAME"
    fi
	export DETIK_CLIENT_NAMESPACE=''
}

# Starts fluent-bit in the background, redirecting output to a temp file
# Sets FB_PID and FB_LOG as global variables
function startFluentBit() {
    if [[ -z "${FLUENT_BIT_BINARY:-}" ]]; then
        if [[ $(type -t fail) == function ]]; then
            fail "FLUENT_BIT_BINARY not set, cannot start Fluent Bit"
        else
            echo "ERROR: FLUENT_BIT_BINARY not set, cannot start Fluent Bit" >&2
        fi
        return 1
    fi
    FB_LOG=$(mktemp "${TMPDIR:-/tmp}/fluent-bit-log.XXXXXX")
    "$FLUENT_BIT_BINARY" "$@" > "$FB_LOG" 2>&1 &
    FB_PID=$!
	echo "Started $FLUENT_BIT_BINARY with PID $FB_PID and log file $FB_LOG: $*"
}

# After a successful match, call this to record the current log position.
# Future calls to waitForNewOutput can then only check for new output since this point
function markLogPosition() {
	if [[ -z "${FB_LOG:-}" ]]; then
		fail "FB_LOG not set, cannot mark log position"
	fi
	FB_LOG_OFFSET=$(wc -c < "$FB_LOG")
}

function resetLogPosition() {
	unset FB_LOG_OFFSET
}

# Waits for a specific pattern to appear in the log
# Usage: waitForOutput "pattern" [timeout_seconds]
# Default timeout is 30 seconds
function waitForOutputFromOffset() {
    local pattern="$1"
    local timeout="${2:-30}"
    local offset="${3:-0}"
    local elapsed=0
    local interval=1

	if [[ -z "${FB_LOG:-}" ]]; then
		fail "FB_LOG not set, cannot wait for output"
	fi

	if [[ -z "${FB_PID:-}" ]]; then
		fail "FB_PID not set, cannot wait for output"
	fi

    while (( elapsed < timeout )); do
        # Not a pipe: with pipefail, tail fails with SIGPIPE when grep -q stops reading at the first match
        if grep -qE "$pattern" < <(tail -c +"$((offset + 1))" "$FB_LOG" 2>/dev/null); then
            return 0
        fi

        if ! kill -0 "$FB_PID" 2>/dev/null; then
            cat "$FB_LOG"
            fail "$FLUENT_BIT_BINARY exited unexpectedly."
            return 1
        fi

        sleep "$interval"
        elapsed=$(( elapsed + interval ))
    done

    echo "Log contents (from offset ${offset}):"
    tail -c +"$((offset + 1))" "$FB_LOG"
    fail "Timed out after ${timeout}s waiting for new pattern: $pattern"
	return 1
}

# Wait for a specific pattern to appear in the log since the start of the log (i.e. not just new output since the last marked position)
function waitForOutput() {
	waitForOutputFromOffset "$1" "$2" 0
}

# Wait for a specific pattern to appear in the log since the last marked position
function waitForNewOutput() {
	waitForOutputFromOffset "$1" "$2" "${FB_LOG_OFFSET:-0}"
}

# Cleanup function to kill fluent-bit and remove temp files
function stopFluentBit() {
    if [[ -n "${FB_PID:-}" ]] && kill -0 "$FB_PID" 2>/dev/null; then
        # The process can end between the check and the kill
        kill -9 "$FB_PID" 2>/dev/null || true
        wait "$FB_PID" 2>/dev/null || true
    fi
    if [[ -n "${FB_LOG:-}" ]]; then
        rm -f "$FB_LOG"
    fi
    unset FB_PID FB_LOG
	resetLogPosition
}
