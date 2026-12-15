#!/usr/bin/env bats

load "$HELPERS_ROOT/test-helpers.bash"
ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT FLUENT_BIT_BINARY

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"
load "$HELPERS_ROOT/plugin-helpers.bash"

# bats file_tags=integration,plugins

# Regression check that every plugin enabled by default in
# source/cmake/plugins_options.cmake is registered in the binary.
# This catches plugins accidentally dropped or broken by an upstream sync.
#
# Windows-only plugins (winlog, winevtlog, winstat, windows_exporter_metrics)
# are covered by the Windows package workflows, not here.

# emitter and storage_backlog are internal plugins that cannot be
# instantiated from configuration, so they cannot be probed here.
EXPECTED_INPUTS=(
    blob collectd cpu disk dummy elasticsearch event_type exec
    fluentbit_metrics forward git_config gpu_metrics head health http kafka
    kmsg kubernetes_events lib mem node_exporter_metrics opentelemetry
    podman_metrics process_exporter_metrics proc prometheus_remote_write
    prometheus_scrape prometheus_textfile random splunk statsd stdin
    syslog systemd tail tcp telemetryforge udp
)

EXPECTED_OUTPUTS=(
    azure azure_blob azure_kusto azure_logs_ingestion bigquery chronicle
    cloudwatch_logs counter datadog es exit file flowcounter forward gelf
    http influxdb kafka kafka-rest kinesis_firehose kinesis_streams lib loki
    nats nrlogs null opensearch opentelemetry oracle_log_analytics plot
    prometheus_exporter prometheus_remote_write s3 skywalking slack splunk
    stackdriver stdout syslog tcp udp websocket
)

EXPECTED_FILTERS=(
    aws ecs expect grep kubernetes llm_tag log_to_metrics lua modify
    multiline nest parser record_modifier rewrite_tag stdout sysinfo
    throttle type_converter
)

EXPECTED_PROCESSORS=(
    content_modifier dedup labels log_sampling metrics_selector
    opentelemetry_envelope sampling sql
)

EXPECTED_CUSTOMS=(
    git_config telemetryforge
)

checkPlugins() {
    local type="$1"
    shift
    local flag
    case "$type" in
        input) flag="-i" ;;
        output) flag="-o" ;;
        filter) flag="-F" ;;
        processor) flag="-r" ;;
        custom) flag="-C" ;;
        *) fail "Unknown plugin type: $type" ;;
    esac

    local missing=()
    local name out
    for name in "$@"; do
        out=$("$FLUENT_BIT_BINARY" "$flag" "$name" -h 2>&1) || missing+=("$name (exit $?)")
        if [[ "$out" == *"invalid ${type} plugin"* ]]; then
            missing+=("$name")
        fi
    done
    if (( ${#missing[@]} > 0 )); then
        fail "Missing or broken $type plugins: ${missing[*]}"
    fi
}

@test "registration: detection works for unknown plugins" {
    # Guard the mechanism itself: a bogus name must be reported as invalid
    run "$FLUENT_BIT_BINARY" -i definitely_not_a_plugin -h
    assert_output --partial "invalid input plugin"
}

@test "registration: all expected input plugins are registered" {
    checkPlugins input "${EXPECTED_INPUTS[@]}"
}

@test "registration: all expected output plugins are registered" {
    checkPlugins output "${EXPECTED_OUTPUTS[@]}"
}

@test "registration: all expected filter plugins are registered" {
    checkPlugins filter "${EXPECTED_FILTERS[@]}"
}

@test "registration: all expected processor plugins are registered" {
    checkPlugins processor "${EXPECTED_PROCESSORS[@]}"
}

@test "registration: all expected custom plugins are registered" {
    checkPlugins custom "${EXPECTED_CUSTOMS[@]}"
}
