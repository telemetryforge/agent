#!/usr/bin/env bats

load "$HELPERS_ROOT/test-helpers.bash"
ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT FLUENT_BIT_BINARY

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"
load "$HELPERS_ROOT/plugin-helpers.bash"

# bats file_tags=integration,plugins

# Per-plugin smoke tests for processors. Processors can only be attached via
# YAML configuration, so each test runs a dedicated YAML pipeline from
# resources/ and asserts the processed records/metrics on stdout.

teardown() {
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown"
    else
        stopFluentBit
        if [[ -n "${DEDUP_DIR:-}" ]]; then
            rm -rf "$DEDUP_DIR"
        fi
    fi
}

runProcessorConfig() {
    local config="$1"
    local pattern="$2"
    startFluentBit -c "$BATS_TEST_DIRNAME/resources/$config"
    waitForOutput "$pattern" 30
}

@test "processor: content_modifier inserts a key" {
    runProcessorConfig processor-content-modifier.yaml "cm_added"
}

@test "processor: sql selects fields from the stream" {
    runProcessorConfig processor-sql.yaml "proc-smoke"
}

@test "processor: sampling passes records at 100 percent" {
    runProcessorConfig processor-sampling.yaml "proc-smoke"
}

@test "processor: log_sampling passes records within the window" {
    runProcessorConfig processor-log-sampling.yaml "proc-smoke"
}

@test "processor: dedup passes first-seen records" {
    runProcessorConfig processor-dedup.yaml "proc-smoke"
}

@test "processor: dedup drops duplicates and remembers them after a restart" {
    local config="$BATS_TEST_DIRNAME/resources/processor-dedup-ignore.yaml"
    DEDUP_DIR=$(mktemp -d)
    export DEDUP_INPUT_FILE="$DEDUP_DIR/input.log"
    export DEDUP_STORAGE_PATH="$DEDUP_DIR/storage"

    # The records only differ in ignored fields, until the last one
    cat > "$DEDUP_INPUT_FILE" <<'EOF'
{"msg":"same","seq":1,"trace_id":"a","kubernetes":{"pod_id":"x"}}
{"msg":"same","seq":2,"trace_id":"b","kubernetes":{"pod_id":"y"}}
{"msg":"same","seq":3,"trace_id":"c","kubernetes":{"pod_id":"z"}}
{"msg":"first-run-done"}
EOF
    startFluentBit -c "$config"
    waitForOutput "first-run-done" 30
    run grep -c '"msg":"same"' "$FB_LOG"
    assert_output "1"
    stopFluentBit

    echo '{"msg":"second-run-done"}' >> "$DEDUP_INPUT_FILE"
    startFluentBit -c "$config"
    waitForOutput "second-run-done" 30
    run grep -cE '"msg":"(same|first-run-done)"' "$FB_LOG"
    assert_output "0"
}

@test "processor: opentelemetry_envelope wraps log records" {
    runProcessorConfig processor-opentelemetry-envelope.yaml "proc-smoke"
}

@test "processor: labels adds a metric label" {
    runProcessorConfig processor-labels.yaml "smoke_label"
}

@test "processor: metrics_selector filters metrics by name" {
    runProcessorConfig processor-metrics-selector.yaml "fluentbit_uptime"
}
