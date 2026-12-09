#!/usr/bin/env bats

load "$HELPERS_ROOT/test-helpers.bash"
ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT FLUENT_BIT_BINARY

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"
load "$HELPERS_ROOT/plugin-helpers.bash"

# bats file_tags=integration,plugins

# Per-plugin smoke tests for input plugins: each test verifies the plugin
# fundamentally works - records/metrics flow end to end where possible,
# otherwise clean startup is verified. Plugins needing external services or
# privileges are validated via --dry-run or skipped with a reason.
#
# git_config and telemetryforge inputs have dedicated functional tests under
# tests/functional/plugins. in_lib and in_emitter are internal API plugins:
# lib is not usable from the CLI and emitter is exercised by the
# rewrite_tag filter test.

teardown() {
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown"
    else
        stopFluentBit
    fi
}

@test "input: dummy emits records" {
    runPipelineAndExpect "\[0\] smoke:" 15 \
        -i dummy -t smoke -p 'dummy={"message":"smoke"}' -o stdout -m smoke
}

@test "input: cpu emits records" {
    skipIfNotLinux
    runPipelineAndExpect "\[0\] cpu\." 15 \
        -i cpu -p interval_sec=1 -o stdout
}

@test "input: mem emits records" {
    skipIfNotLinux
    runPipelineAndExpect "\[0\] mem\." 15 \
        -i mem -p interval_sec=1 -o stdout
}

@test "input: disk emits records" {
    skipIfNotLinux
    runPipelineAndExpect "\[0\] disk\." 15 \
        -i disk -p interval_sec=1 -o stdout
}

@test "input: random emits records" {
    runPipelineAndExpect "rand_value" 15 \
        -i random -p interval_sec=1 -o stdout
}

@test "input: head reads a file" {
    echo "head-smoke-data" > "$BATS_TEST_TMPDIR/head.txt"
    runPipelineAndExpect "head-smoke-data" 15 \
        -i head -p "file=$BATS_TEST_TMPDIR/head.txt" -p interval_sec=1 -o stdout
}

@test "input: exec captures command output" {
    runPipelineAndExpect "exec-smoke-output" 20 \
        -i exec -p "command=echo exec-smoke-output" -p interval_sec=1 -o stdout
}

@test "input: proc monitors a process" {
    skipIfNotLinux
    # PID 1 always exists
    runPipelineAndExpect "\[0\] proc\." 20 \
        -i proc -p proc_name=systemd -p interval_sec=1 -p fd=false -p mem=false -o stdout
}

@test "input: tail follows a file" {
    echo "tail-smoke-line" > "$BATS_TEST_TMPDIR/tail.log"
    runPipelineAndExpect "tail-smoke-line" 20 \
        -i tail -p "path=$BATS_TEST_TMPDIR/tail.log" -p read_from_head=true -o stdout
}

@test "input: stdin ingests piped records" {
    FB_LOG=$(mktemp)
    ( printf '{"stdin_key": "stdin-smoke"}\n'; sleep 8 ) | \
        "$FLUENT_BIT_BINARY" -f 1 -i stdin -o stdout > "$FB_LOG" 2>&1 &
    # shellcheck disable=SC2034  # consumed by waitForOutput/stopFluentBit
    FB_PID=$!
    waitForOutput "stdin-smoke" 15
}

@test "input: event_type generates test events" {
    runPipelineAndExpect "\[0\] event_type\.0" 20 \
        -i event_type -p type=logs -o stdout
}

@test "input: fluentbit_metrics exposes internal metrics" {
    runPipelineAndExpect "fluentbit_uptime" 20 \
        -i fluentbit_metrics -p scrape_interval=1 -p scrape_on_start=true -o stdout
}

@test "input: node_exporter_metrics scrapes host metrics" {
    skipIfNotLinux
    runPipelineAndExpect "node_" 25 \
        -i node_exporter_metrics -p scrape_interval=2 -o stdout
}

@test "input: process_exporter_metrics scrapes process metrics" {
    skipIfNotLinux
    runPipelineAndExpect "process_" 25 \
        -i process_exporter_metrics -p scrape_interval=2 -o stdout
}

@test "input: prometheus_textfile reads metric files" {
    printf 'smoke_textfile_metric 42\n' > "$BATS_TEST_TMPDIR/smoke.prom"
    runPipelineAndExpect "smoke_textfile_metric" 20 \
        -i prometheus_textfile -p "path=$BATS_TEST_TMPDIR/smoke.prom" -p scrape_interval=1 -o stdout
}

@test "input: http accepts posted records" {
    local port
    port=$(uniqueTestPort)
    startFluentBit -f 1 -i http -t httpin -p port="$port" -o stdout -m httpin
    waitForOutput "\[engine\] Shutdown Grace Period" 15
    local code
    # in_http uses the request path as the record tag: post to / so the
    # instance tag applies and the match below routes the record
    code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 -X POST \
        -H 'Content-Type: application/json' \
        -d '{"http_key":"http-smoke"}' "http://127.0.0.1:$port/")
    echo "HTTP ingestion response code: $code (port $port)"
    waitForOutput "http-smoke" 15
}

@test "input: elasticsearch accepts bulk API writes" {
    local port
    port=$(uniqueTestPort)
    startFluentBit -f 1 -i elasticsearch -t esin -p port="$port" -o stdout -m esin
    waitForOutput "\[engine\] Shutdown Grace Period" 15
    curl -s -X POST -H 'Content-Type: application/x-ndjson' \
        -d $'{"index":{}}\n{"es_key":"es-smoke"}\n' \
        "http://127.0.0.1:$port/_bulk"
    waitForOutput "es-smoke" 15
}

@test "input: splunk accepts HEC events" {
    local port
    port=$(uniqueTestPort)
    startFluentBit -f 1 -i splunk -t splunkin -p port="$port" -o stdout -m splunkin
    waitForOutput "\[engine\] Shutdown Grace Period" 15
    curl -s -X POST -H 'Authorization: Splunk dummy' \
        -d '{"event": {"splunk_key": "splunk-smoke"}}' \
        "http://127.0.0.1:$port/services/collector/event"
    waitForOutput "splunk-smoke" 15
}

@test "input: opentelemetry accepts OTLP JSON logs" {
    local port
    port=$(uniqueTestPort)
    startFluentBit -f 1 -i opentelemetry -t otelin -p port="$port" -o stdout -m otelin
    waitForOutput "\[engine\] Shutdown Grace Period" 15
    curl -s -X POST -H 'Content-Type: application/json' \
        -d '{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"body":{"stringValue":"otel-smoke"}}]}]}]}' \
        "http://127.0.0.1:$port/v1/logs"
    waitForOutput "otel-smoke" 15
}

@test "input: tcp accepts json payloads" {
    local port
    port=$(uniqueTestPort)
    startFluentBit -f 1 -i tcp -t tcpin -p port="$port" -p format=json -o stdout -m tcpin
    waitForOutput "\[engine\] Shutdown Grace Period" 15
    printf '{"tcp_key": "tcp-smoke"}\n' > "/dev/tcp/127.0.0.1/$port"
    waitForOutput "tcp-smoke" 15
}

@test "input: udp accepts json payloads" {
    local port
    port=$(uniqueTestPort)
    startFluentBit -f 1 -i udp -t udpin -p port="$port" -p format=json -o stdout -m udpin
    waitForOutput "\[engine\] Shutdown Grace Period" 15
    printf '{"udp_key": "udp-smoke"}\n' > "/dev/udp/127.0.0.1/$port"
    waitForOutput "udp-smoke" 15
}

@test "input: statsd accepts metrics datagrams" {
    local port
    port=$(uniqueTestPort)
    startFluentBit -f 1 -i statsd -t statsdin -p port="$port" -o stdout -m statsdin
    waitForOutput "\[engine\] Shutdown Grace Period" 15
    printf 'smoke.counter:1|c' > "/dev/udp/127.0.0.1/$port"
    waitForOutput "smoke" 15
}

@test "input: syslog accepts syslog messages over udp" {
    local port
    port=$(uniqueTestPort)
    startFluentBit -f 1 -R "$BATS_TEST_DIRNAME/resources/parsers.conf" \
        -i syslog -t sysin -p mode=udp -p port="$port" -p parser=smoke_syslog \
        -o stdout -m sysin
    waitForOutput "\[engine\] Shutdown Grace Period" 15
    printf '<14>Dec  8 12:00:00 smokehost syslog-smoke: hello\n' > "/dev/udp/127.0.0.1/$port"
    waitForOutput "syslog-smoke" 15
}

@test "input: forward accepts forward protocol messages" {
    # Loopback within one instance: dummy -> out_forward -> in_forward -> stdout
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "forward-smoke" 25 \
        -i forward -t fwdin -p port="$port" \
        -i dummy -t fwdsrc -p 'dummy={"fwd_key":"forward-smoke"}' \
        -o forward -m fwdsrc -p host=127.0.0.1 -p port="$port" \
        -o stdout -m 'fwdin*'
}

@test "input: prometheus_scrape scrapes an exporter endpoint" {
    # Loopback: fluentbit_metrics -> prometheus_exporter; scraped by prometheus_scrape
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "fluentbit_uptime" 30 \
        -i fluentbit_metrics -t fbm -p scrape_interval=1 -p scrape_on_start=true \
        -o prometheus_exporter -m fbm -p port="$port" \
        -i prometheus_scrape -t promscrape -p host=127.0.0.1 -p port="$port" -p scrape_interval=2 \
        -o stdout -m promscrape
}

@test "input: prometheus_remote_write receives remote-write payloads" {
    # Loopback: fluentbit_metrics -> out prometheus_remote_write -> in prometheus_remote_write
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "fluentbit_uptime" 30 \
        -i prometheus_remote_write -t prwin -p port="$port" \
        -i fluentbit_metrics -t fbm2 -p scrape_interval=1 -p scrape_on_start=true \
        -o prometheus_remote_write -m fbm2 -p host=127.0.0.1 -p port="$port" -p tls=off \
        -o stdout -m prwin
}

@test "input: health checks a local tcp endpoint" {
    # Check against our own HTTP monitoring-less listener: use another in_tcp port
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "\[0\] hc:" 25 \
        -i tcp -t tcpsink -p port="$port" \
        -i health -t hc -p host=127.0.0.1 -p port="$port" -p interval_sec=1 \
        -o stdout -m hc
}

@test "input: collectd starts with a minimal types.db" {
    printf 'gauge\t\tvalue:GAUGE:U:U\n' > "$BATS_TEST_TMPDIR/types.db"
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpectAlive 15 \
        -i collectd -p port="$port" -p "typesdb=$BATS_TEST_TMPDIR/types.db" -o null
}

@test "input: blob starts watching a directory" {
    mkdir -p "$BATS_TEST_TMPDIR/blob"
    runPipelineAndExpectAlive 15 \
        -i blob -p "path=$BATS_TEST_TMPDIR/blob/*.bin" -o null
}

@test "input: kmsg reads the kernel log buffer" {
    skipIfNotLinux
    if [[ "$EUID" -ne 0 || ! -r /dev/kmsg ]]; then
        skip "Skipping test: reading /dev/kmsg requires root"
    fi
    runPipelineAndExpectAlive 15 -i kmsg -o null
}

@test "input: systemd reads the journal" {
    skipIfNotLinux
    if [[ ! -d /run/systemd/journal ]]; then
        skip "Skipping test: no systemd journal"
    fi
    runPipelineAndExpectAlive 15 -i systemd -o null
}

@test "input: podman_metrics starts when podman data is present" {
    skipIfNotLinux
    if [[ ! -f /var/lib/containers/storage/overlay-containers/containers.json ]]; then
        skip "Skipping test: no podman container storage"
    fi
    runPipelineAndExpectAlive 15 -i podman_metrics -o null
}

@test "input: gpu_metrics starts when NVML is present" {
    skipIfNotLinux
    if ! ldconfig -p 2>/dev/null | grep -q libnvidia-ml; then
        skip "Skipping test: NVML library not available"
    fi
    runPipelineAndExpectAlive 15 -i gpu_metrics -o null
}

@test "input: kafka validates configuration" {
    # Needs a broker for data flow; validate config-map handling only
    assertDryRunOk -i kafka -p brokers=127.0.0.1:9092 -p topics=smoke -o null
}

@test "input: kubernetes_events validates configuration" {
    # Needs an API server for data flow; validate config-map handling only
    assertDryRunOk -i kubernetes_events -p kube_url=https://127.0.0.1:6443 -o null
}

