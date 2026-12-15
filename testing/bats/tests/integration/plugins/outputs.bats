#!/usr/bin/env bats

load "$HELPERS_ROOT/test-helpers.bash"
ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT FLUENT_BIT_BINARY

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"
load "$HELPERS_ROOT/plugin-helpers.bash"

# bats file_tags=integration,plugins

# Per-plugin smoke tests for output plugins. Local-sink plugins assert data
# flow end to end, network plugins use loopback pipelines into the matching
# input plugin within a single instance, and plugins requiring external
# services validate configuration via --dry-run (which exercises plugin
# resolution and section loading but not cb_init).
#
# out_lib is an API-only plugin covered by registration tests.

teardown() {
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown"
    else
        stopFluentBit
    fi
}

DUMMY=(-i dummy -t smoke -p 'dummy={"out_key":"out-smoke"}')

@test "output: stdout prints records" {
    runPipelineAndExpect "out-smoke" 15 "${DUMMY[@]}" -o stdout -m smoke
}

@test "output: null consumes records" {
    runPipelineAndExpectAlive 15 "${DUMMY[@]}" -o null -m smoke
}

@test "output: file writes records to disk" {
    startFluentBit -f 1 "${DUMMY[@]}" -o file -m smoke -p "path=$BATS_TEST_TMPDIR" -p file=out.log
    waitForOutput "\[engine\] Shutdown Grace Period" 15
    local elapsed=0
    while (( elapsed < 20 )); do
        if grep -q "out-smoke" "$BATS_TEST_TMPDIR/out.log" 2>/dev/null; then
            return 0
        fi
        sleep 1
        elapsed=$(( elapsed + 1 ))
    done
    fail "Record did not appear in $BATS_TEST_TMPDIR/out.log"
}

@test "output: counter counts records" {
    # out_counter does not flush its prints: bounded run, assert at exit
    runPipelineBoundedAndExpect "serialized_events" 8 "${DUMMY[@]}" -o counter -m smoke
}

@test "output: flowcounter reports rates" {
    # out_flowcounter does not flush its prints: bounded run, assert at exit
    runPipelineBoundedAndExpect '"counts":' 8 "${DUMMY[@]}" -o flowcounter -m smoke -p unit=second
}

@test "output: plot writes datapoints to a file" {
    startFluentBit -f 1 -i mem -t plotsrc -p interval_sec=1 \
        -o plot -m plotsrc -p key=Mem.total -p "file=$BATS_TEST_TMPDIR/plot.out"
    waitForOutput "\[engine\] Shutdown Grace Period" 15
    local elapsed=0
    while (( elapsed < 20 )); do
        if [[ -s "$BATS_TEST_TMPDIR/plot.out" ]]; then
            return 0
        fi
        sleep 1
        elapsed=$(( elapsed + 1 ))
    done
    fail "No datapoints written to $BATS_TEST_TMPDIR/plot.out"
}

@test "output: exit terminates after flush" {
    run timeout 30 "$FLUENT_BIT_BINARY" -f 1 \
        -i dummy -t exitsrc -o exit -m exitsrc -p flush_count=1
    assert_success
}


@test "output: tcp sends to a tcp listener" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "out-smoke" 25 \
        -i tcp -t tcpsink -p port="$port" -p format=json \
        -i dummy -t tcpsrc -p 'dummy={"out_key":"out-smoke"}' \
        -o tcp -m tcpsrc -p host=127.0.0.1 -p port="$port" -p format=json_lines \
        -o stdout -m tcpsink
}

@test "output: udp sends to a udp listener" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "out-smoke" 25 \
        -i udp -t udpsink -p port="$port" -p format=json \
        -i dummy -t udpsrc -p 'dummy={"out_key":"out-smoke"}' \
        -o udp -m udpsrc -p host=127.0.0.1 -p port="$port" -p format=json_lines \
        -o stdout -m udpsink
}

@test "output: http posts to an http listener" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "out-smoke" 25 \
        -i http -t httpsink -p port="$port" \
        -i dummy -t httpsrc -p 'dummy={"out_key":"out-smoke"}' \
        -o http -m httpsrc -p host=127.0.0.1 -p port="$port" -p format=json \
        -o stdout -m httpsink
}

@test "output: forward sends to a forward listener" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "out-smoke" 25 \
        -i forward -t fwdsink -p port="$port" \
        -i dummy -t fwdsrc -p 'dummy={"out_key":"out-smoke"}' \
        -o forward -m fwdsrc -p host=127.0.0.1 -p port="$port" \
        -o stdout -m 'fwdsink*'
}

@test "output: syslog sends to a syslog listener" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "out-smoke" 25 \
        -R "$BATS_TEST_DIRNAME/resources/parsers.conf" \
        -i syslog -t syssink -p mode=udp -p port="$port" -p parser=smoke_syslog \
        -i dummy -t syssrc -p 'dummy={"message":"out-smoke"}' \
        -o syslog -m syssrc -p host=127.0.0.1 -p port="$port" -p mode=udp \
           -p syslog_message_key=message \
        -o stdout -m syssink
}

@test "output: gelf starts with a udp target" {
    local port
    port=$(uniqueTestPort)
    # GELF UDP payloads are zlib compressed and not newline-framed, so a
    # loopback into in_udp cannot assert on content: verify clean startup
    runPipelineAndExpectAlive 15 \
        -i dummy -t gelfsrc -p 'dummy={"short_message":"out-smoke","host":"smokehost"}' \
        -o gelf -m gelfsrc -p host=127.0.0.1 -p port="$port" -p mode=udp \
           -p gelf_short_message_key=short_message
}

@test "output: es sends bulk writes to an elasticsearch listener" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "out-smoke" 25 \
        -i elasticsearch -t essink -p port="$port" \
        -i dummy -t essrc -p 'dummy={"out_key":"out-smoke"}' \
        -o es -m essrc -p host=127.0.0.1 -p port="$port" -p suppress_type_name=on \
        -o stdout -m essink
}

@test "output: opensearch sends bulk writes to an elasticsearch listener" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "out-smoke" 25 \
        -i elasticsearch -t ossink -p port="$port" \
        -i dummy -t ossrc -p 'dummy={"out_key":"out-smoke"}' \
        -o opensearch -m ossrc -p host=127.0.0.1 -p port="$port" -p suppress_type_name=on \
        -o stdout -m ossink
}

@test "output: splunk sends HEC events to a splunk listener" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "out-smoke" 25 \
        -i splunk -t splunksink -p port="$port" \
        -i dummy -t splunksrc -p 'dummy={"out_key":"out-smoke"}' \
        -o splunk -m splunksrc -p host=127.0.0.1 -p port="$port" -p tls=off \
           -p splunk_token=smoke-token \
        -o stdout -m splunksink
}

@test "output: opentelemetry sends OTLP to an opentelemetry listener" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "out-smoke" 25 \
        -i opentelemetry -t otelsink -p port="$port" \
        -i dummy -t otelsrc -p 'dummy={"out_key":"out-smoke"}' \
        -o opentelemetry -m otelsrc -p host=127.0.0.1 -p port="$port" -p tls=off \
        -o stdout -m otelsink
}

@test "output: prometheus_exporter serves metrics over http" {
    local port
    port=$(uniqueTestPort)
    startFluentBit -f 1 \
        -i fluentbit_metrics -t fbm -p scrape_interval=1 -p scrape_on_start=true \
        -o prometheus_exporter -m fbm -p port="$port"
    waitForOutput "\[engine\] Shutdown Grace Period" 15
    local elapsed=0
    while (( elapsed < 20 )); do
        if curl -s "http://127.0.0.1:$port/metrics" | grep -q "fluentbit_uptime"; then
            return 0
        fi
        sleep 1
        elapsed=$(( elapsed + 1 ))
    done
    fail "Exporter endpoint did not serve fluentbit_uptime"
}

@test "output: prometheus_remote_write sends to a remote-write listener" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "fluentbit_uptime" 30 \
        -i prometheus_remote_write -t prwsink -p port="$port" \
        -i fluentbit_metrics -t fbm -p scrape_interval=1 -p scrape_on_start=true \
        -o prometheus_remote_write -m fbm -p host=127.0.0.1 -p port="$port" -p tls=off \
        -o stdout -m prwsink
}

@test "output: websocket starts with a loopback target" {
    local port
    port=$(uniqueTestPort)
    # No local websocket server available: verify clean startup only
    runPipelineAndExpectAlive 15 \
        -i dummy -t wssrc -p 'dummy={"out_key":"out-smoke"}' \
        -o websocket -m wssrc -p host=127.0.0.1 -p port="$port"
}

@test "output: loki starts with a loopback target" {
    local port
    port=$(uniqueTestPort)
    # No local Loki available: verify clean startup only
    runPipelineAndExpectAlive 15 \
        -i dummy -t lokisrc -p 'dummy={"out_key":"out-smoke"}' \
        -o loki -m lokisrc -p host=127.0.0.1 -p port="$port"
}

@test "output: influxdb starts with a loopback target" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpectAlive 15 \
        -i dummy -t influxsrc -p 'dummy={"out_key":"out-smoke"}' \
        -o influxdb -m influxsrc -p host=127.0.0.1 -p port="$port"
}

@test "output: nats starts with a loopback target" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpectAlive 15 \
        -i dummy -t natssrc -p 'dummy={"out_key":"out-smoke"}' \
        -o nats -m natssrc -p host=127.0.0.1 -p port="$port"
}

@test "output: skywalking starts with a loopback target" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpectAlive 15 \
        -i dummy -t swsrc -p 'dummy={"out_key":"out-smoke"}' \
        -o skywalking -m swsrc -p host=127.0.0.1 -p port="$port"
}

# External-service plugins: validate plugin resolution and configuration
# loading only (no credentials are real).

@test "output: azure validates configuration" {
    assertDryRunOk -i dummy -o azure -m '*' \
        -p customer_id=smoke -p shared_key=c21va2U=
}

@test "output: azure_blob validates configuration" {
    assertDryRunOk -i dummy -o azure_blob -m '*' \
        -p account_name=smoke -p container_name=smoke -p shared_key=c21va2U=
}

@test "output: azure_kusto validates configuration" {
    assertDryRunOk -i dummy -o azure_kusto -m '*' \
        -p tenant_id=smoke -p client_id=smoke -p client_secret=smoke \
        -p ingestion_endpoint=https://smoke.kusto.windows.net \
        -p database_name=smoke -p table_name=smoke
}

@test "output: azure_logs_ingestion validates configuration" {
    assertDryRunOk -i dummy -o azure_logs_ingestion -m '*' \
        -p tenant_id=smoke -p client_id=smoke -p client_secret=smoke \
        -p dce_url=https://smoke.ingest.monitor.azure.com \
        -p dcr_id=dcr-smoke -p table_name=smoke
}

@test "output: bigquery validates configuration" {
    assertDryRunOk -i dummy -o bigquery -m '*' \
        -p project_id=smoke -p dataset_id=smoke -p table_id=smoke
}

@test "output: chronicle validates configuration" {
    assertDryRunOk -i dummy -o chronicle -m '*' \
        -p project_id=smoke -p customer_id=smoke -p log_type=smoke
}

@test "output: stackdriver validates configuration" {
    assertDryRunOk -i dummy -o stackdriver -m '*' \
        -p export_to_project_id=smoke
}

@test "output: cloudwatch_logs validates configuration" {
    assertDryRunOk -i dummy -o cloudwatch_logs -m '*' \
        -p region=us-east-1 -p log_group_name=smoke -p log_stream_name=smoke
}

@test "output: kinesis_firehose validates configuration" {
    assertDryRunOk -i dummy -o kinesis_firehose -m '*' \
        -p region=us-east-1 -p delivery_stream=smoke
}

@test "output: kinesis_streams validates configuration" {
    assertDryRunOk -i dummy -o kinesis_streams -m '*' \
        -p region=us-east-1 -p stream=smoke
}

@test "output: s3 validates configuration" {
    assertDryRunOk -i dummy -o s3 -m '*' \
        -p region=us-east-1 -p bucket=smoke
}

@test "output: datadog validates configuration" {
    assertDryRunOk -i dummy -o datadog -m '*' \
        -p apikey=smoke
}

@test "output: slack validates configuration" {
    assertDryRunOk -i dummy -o slack -m '*' \
        -p webhook=https://hooks.slack.com/services/T0/B0/smoke
}

@test "output: nrlogs validates configuration" {
    assertDryRunOk -i dummy -o nrlogs -m '*' \
        -p api_key=smoke
}

@test "output: kafka validates configuration" {
    assertDryRunOk -i dummy -o kafka -m '*' \
        -p brokers=127.0.0.1:9092 -p topics=smoke
}

@test "output: kafka-rest validates configuration" {
    assertDryRunOk -i dummy -o kafka-rest -m '*' \
        -p host=127.0.0.1 -p port=8082 -p topic=smoke
}

@test "output: oracle_log_analytics validates configuration" {
    assertDryRunOk -i dummy -o oracle_log_analytics -m '*' \
        -p namespace=smoke -p config_file_location=/dev/null -p profile_name=DEFAULT
}
