#!/usr/bin/env bats

load "$HELPERS_ROOT/test-helpers.bash"
ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT FLUENT_BIT_BINARY

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"
load "$HELPERS_ROOT/plugin-helpers.bash"

# bats file_tags=integration,plugins,upgrade

# Targeted regression tests for functionality touched by the upstream
# Fluent Bit v4.2.8 -> v5.1.5 sync. Each test references the upstream change
# it guards.

teardown() {
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown"
    else
        stopFluentBit
    fi
}

# Upstream fluent/fluent-bit#12596: router must bind routes to the correct
# input when multiple inputs and outputs exist.
@test "upgrade: router keeps routes bound to the right input" {
    startFluentBit -f 1 \
        -i dummy -t route_a -p 'dummy={"route":"from-a"}' \
        -i dummy -t route_b -p 'dummy={"route":"from-b"}' \
        -o stdout -m route_a \
        -o file -m route_b -p "path=$BATS_TEST_TMPDIR" -p file=route_b.log
    # stdout must only ever receive route_a records
    waitForOutput "from-a" 20
    run grep -c "from-b" "$FB_LOG"
    assert_output "0"
    # and the file output must receive route_b records
    local elapsed=0
    while (( elapsed < 20 )); do
        if grep -q "from-b" "$BATS_TEST_TMPDIR/route_b.log" 2>/dev/null; then
            break
        fi
        sleep 1
        elapsed=$(( elapsed + 1 ))
    done
    grep -q "from-b" "$BATS_TEST_TMPDIR/route_b.log"
    run grep -c "from-a" "$BATS_TEST_TMPDIR/route_b.log"
    assert_output "0"
}

# Upstream fluent/fluent-bit#12596: explicit YAML routes with a single input
# and output must still bind correctly.
@test "upgrade: explicit yaml routes bind correctly" {
    startFluentBit -c "$BATS_TEST_DIRNAME/resources/router-routes.yaml"
    waitForOutput "routed-smoke" 20
}

# Upstream fluent/fluent-bit#12618: in_tail must notice copytruncate rotation
# after its cached size was refreshed.
@test "upgrade: in_tail survives copytruncate rotation" {
    local log="$BATS_TEST_TMPDIR/rotate.log"
    printf 'before-rotate\n' > "$log"
    startFluentBit -f 1 -i tail -t tailrot -p "path=$log" -p read_from_head=true \
        -o stdout -m tailrot
    waitForOutput "before-rotate" 20

    # Emulate logrotate copytruncate: copy aside then truncate in place
    cp "$log" "$log.1"
    : > "$log"
    sleep 2
    printf 'after-rotate\n' >> "$log"
    waitForOutput "after-rotate" 30
}

# Upstream fluent/fluent-bit#12615 and the secure-forward changes in the
# range: forward handshake with shared_key must still interoperate.
@test "upgrade: forward shared-key handshake works" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpect "sharedkey-smoke" 30 \
        -i forward -t fwdauth -p port="$port" -p shared_key=smoke-shared-key \
           -p self_hostname=sink \
        -i dummy -t fwdsrc -p 'dummy={"fwd":"sharedkey-smoke"}' \
        -o forward -m fwdsrc -p host=127.0.0.1 -p port="$port" \
           -p shared_key=smoke-shared-key -p self_hostname=src \
        -o stdout -m 'fwdauth*'
}

# Upstream fluent/fluent-bit#12597: Lua MessagePack reads must be bounded;
# deeply nested records must survive the Lua round-trip.
@test "upgrade: lua round-trips nested records" {
    runPipelineAndExpect "deep_value" 20 \
        -i dummy -t luadeep \
        -p 'dummy={"l1":{"l2":{"l3":{"l4":{"l5":{"deep_key":"deep_value"}}}}},"arr":[1,[2,[3,[4]]]]}' \
        -F lua -m luadeep -p call=cb \
        -p "code=function cb(tag, ts, record) return 1, ts, record end" \
        -o stdout -m luadeep
}

# Upstream fluent/fluent-bit#12603: repeated OTLP attributes must not blow up
# encoding; the instance must stay healthy and deliver the record.
@test "upgrade: otel ingestion handles repeated attributes" {
    local port
    port=$(uniqueTestPort)
    startFluentBit -f 1 -i opentelemetry -t otelattr -p port="$port" -o stdout -m otelattr
    waitForOutput "\[engine\] Shutdown Grace Period" 15

    # 50 copies of the same attribute key
    local attrs=""
    for _ in $(seq 1 50); do
        attrs+='{"key":"dup_attr","value":{"stringValue":"x"}},'
    done
    attrs=${attrs%,}
    curl -s -X POST -H 'Content-Type: application/json' \
        -d '{"resourceLogs":[{"scopeLogs":[{"logRecords":[{"attributes":['"$attrs"'],"body":{"stringValue":"attr-flood-smoke"}}]}]}]}' \
        "http://127.0.0.1:$port/v1/logs"
    waitForOutput "attr-flood-smoke" 20

    if ! kill -0 "$FB_PID" 2>/dev/null; then
        fail "fluent-bit crashed handling repeated attributes"
    fi
}

# Issue #421 downstream-shutdown follow-up and upstream
# fluent/fluent-bit#12146 (coroutine-based downstream event dispatch):
# shutdown must complete cleanly while client connections are open.
@test "upgrade: clean shutdown with open downstream connections" {
    local port
    port=$(uniqueTestPort)
    local log
    log=$(mktemp)
    "$FLUENT_BIT_BINARY" -f 1 -i forward -p port="$port" -o null > "$log" 2>&1 &
    local pid=$!

    # Wait for the listener to come up
    local elapsed=0
    local up=0
    while (( elapsed < 15 )); do
        if grep -qE "\[engine\] Shutdown Grace Period" "$log"; then
            up=1
            break
        fi
        sleep 1
        elapsed=$(( elapsed + 1 ))
    done
    if (( up == 0 )); then
        kill -9 "$pid" 2>/dev/null || true
        cat "$log"
        rm -f "$log"
        fail "fluent-bit did not start its forward listener"
    fi

    # Hold open idle client connections during shutdown
    exec 8<>"/dev/tcp/127.0.0.1/$port" || fail "could not connect"
    exec 9<>"/dev/tcp/127.0.0.1/$port" || fail "could not connect"

    kill -TERM "$pid"
    local rc=0
    # The process must exit promptly (within the default grace) and not hang
    for _ in $(seq 1 20); do
        if ! kill -0 "$pid" 2>/dev/null; then
            break
        fi
        sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -9 "$pid"
        exec 8<&- 9<&-
        cat "$log"
        rm -f "$log"
        fail "fluent-bit hung during shutdown with open connections"
    fi
    wait "$pid" || rc=$?
    exec 8<&- 9<&-
    rm -f "$log"
    # SIGTERM shutdown exits 0
    [[ "$rc" -eq 0 ]]
}

# Upstream fluent/fluent-bit#11656 (5.1.0): plugin aliases must be honoured
# for inputs and outputs.
@test "upgrade: plugin aliases are honoured" {
    startFluentBit -f 1 \
        -i dummy -t aliastest -p alias=smoke_alias -p 'dummy={"alias_key":"alias-smoke"}' \
        -o stdout -m aliastest
    waitForOutput "smoke_alias" 20
    waitForOutput "alias-smoke" 20
}

# Upstream fluent/fluent-bit#12552: out_http must accept PATCH. An unknown
# enum value aborts startup, so staying alive proves acceptance.
@test "upgrade: out_http accepts the PATCH method" {
    local port
    port=$(uniqueTestPort)
    runPipelineAndExpectAlive 15 \
        -i dummy -t patchsrc -p 'dummy={"patch":"yes"}' \
        -o http -m patchsrc -p host=127.0.0.1 -p port="$port" -p http_method=patch
}
