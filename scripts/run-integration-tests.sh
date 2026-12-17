#!/bin/bash
# Run the integration tests that CI runs, normally and then with strict Valgrind.
#
# Usage: ./scripts/run-integration-tests.sh [http-inputs|plugins]...
# Runs every suite if none is given.
set -euo pipefail

SCRIPT_DIR=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
SOURCE_DIR=${SOURCE_DIR:-$SCRIPT_DIR/../source}
SOURCE_DIR=$(cd "$SOURCE_DIR" && pwd)
TEST_DIR=$SOURCE_DIR/tests/integration

BUILD_DIR=${BUILD_DIR:-$SOURCE_DIR/build}
BUILD_JOBS=${BUILD_JOBS:-$(nproc)}
# Set this to test an existing binary rather than building one
FLUENT_BIT_BINARY=${FLUENT_BIT_BINARY:-}
# Only used for the suites that can run in parallel
TEST_JOBS=${TEST_JOBS:-4}
# Set to anything non-empty to skip the second run
SKIP_VALGRIND=${SKIP_VALGRIND:-}

# The same selection as input-http-pause-tests.yaml upstream.
# These tests depend on timing so they must not run in parallel.
HTTP_INPUTS=(
	scenarios/in_http/tests/test_in_http_001.py
	scenarios/in_http_max_connections/tests/test_in_http_max_connections_001.py
	scenarios/in_elasticsearch/tests/test_in_elasticsearch_001.py
	scenarios/in_opentelemetry/tests/test_in_opentelemetry_001.py
	scenarios/in_prometheus_remote_write/tests/test_in_prometheus_remote_write_001.py
	scenarios/in_splunk/tests/test_in_splunk_001.py
	-k "pause_resume or shutdown_while or async_tls_accept_timeout or max_connections or idle_timeout"
)

# The test harness, Kubernetes as in config-nginx-regressions.yaml upstream, and what we
# changed ourselves. The NGINX tests are left out: we do not build that plugin.
PLUGINS=(
	-n "$TEST_JOBS"
	tests/test_fluent_bit_manager.py
	scenarios/filter_kubernetes
	scenarios/filter_llm_tag
	scenarios/hot_reload_watch/tests/test_hot_reload_watch_001.py::test_hot_reload_sighup_aborted_when_new_config_cannot_start
	scenarios/in_git_config
	scenarios/output_shutdown
	scenarios/processor_dedup
	scenarios/processor_log_sampling
	scenarios/processor_sampling
	scenarios/structured_options
	scenarios/telemetryforge
)

function run_suite() {
	local name=$1
	local failed=0
	shift

	echo "INFO: Running $name"
	.venv/bin/python -m pytest -q --junitxml="results/$name.xml" "$@" || failed=1

	if [[ -z "$SKIP_VALGRIND" ]]; then
		echo "INFO: Running $name with strict Valgrind"
		VALGRIND=1 VALGRIND_STRICT=1 \
			.venv/bin/python -m pytest -q --junitxml="results/$name-valgrind.xml" "$@" || failed=1
	fi
	return "$failed"
}

SUITES=("$@")
if [[ ${#SUITES[@]} -eq 0 ]]; then
	SUITES=(http-inputs plugins)
fi

for suite in "${SUITES[@]}"; do
	case "$suite" in
	http-inputs | plugins) ;;
	*)
		echo "ERROR: unknown suite '$suite', expected http-inputs or plugins" >&2
		exit 1
		;;
	esac
done

if [[ -z "$FLUENT_BIT_BINARY" ]]; then
	cmake -S "$SOURCE_DIR" -B "$BUILD_DIR" \
		-DCMAKE_BUILD_TYPE=Debug \
		-DFLB_BACKTRACE=Off \
		-DFLB_SHARED_LIB=Off \
		-DTELEMETRY_FORGE_AGENT_DISTRO=ubuntu/latest \
		-DTELEMETRY_FORGE_AGENT_PACKAGE_TYPE=PACKAGE
	cmake --build "$BUILD_DIR" --target fluent-bit-bin -j "$BUILD_JOBS"
	FLUENT_BIT_BINARY=$BUILD_DIR/bin/fluent-bit
fi
if [[ ! -x "$FLUENT_BIT_BINARY" ]]; then
	echo "ERROR: no executable at FLUENT_BIT_BINARY=$FLUENT_BIT_BINARY" >&2
	exit 1
fi
FLUENT_BIT_BINARY=$(realpath "$FLUENT_BIT_BINARY")
export FLUENT_BIT_BINARY

cd "$TEST_DIR"
if [[ ! -x .venv/bin/pytest ]]; then
	./setup-venv.sh
fi

FAILED=()
for suite in "${SUITES[@]}"; do
	if [[ "$suite" == http-inputs ]]; then
		run_suite "$suite" "${HTTP_INPUTS[@]}" || FAILED+=("$suite")
	else
		run_suite "$suite" "${PLUGINS[@]}" || FAILED+=("$suite")
	fi
done

if [[ ${#FAILED[@]} -gt 0 ]]; then
	echo "ERROR: failed: ${FAILED[*]}, see $TEST_DIR/results" >&2
	exit 1
fi
echo "INFO: All tests passed: ${SUITES[*]}"
