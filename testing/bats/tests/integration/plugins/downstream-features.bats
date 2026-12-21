#!/usr/bin/env bats

load "$HELPERS_ROOT/test-helpers.bash"
ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT FLUENT_BIT_BINARY

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"
load "$HELPERS_ROOT/plugin-helpers.bash"

# bats file_tags=integration,plugins,downstream

# Downstream features that an upstream sync must not lose: branding, the
# enterprise build marker, plugins we disable although upstream enables them,
# and our own plugins. Every test here fails against a plain upstream Fluent
# Bit binary. Everything a test writes stays in its BATS_TEST_TMPDIR.
#
# Other downstream checks live elsewhere and are not repeated here:
# - the exact agent version, the Git commit and the --help build metadata:
#   tests/functional/common/simple.bats and verify-environment.bats
# - build features we disable or require (stream processor, chunk trace,
#   WASM, Go proxy, Kafka SASL, MSK IAM, libyaml):
#   tests/functional/common/verify-hardening-config.bats
# - package, install path and service naming: tests/functional/linux
# - presence of our plugins: registration.bats; dedup, sampling and
#   log_sampling processors: processors.bats; git_config:
#   tests/functional/plugins/git_config

# The registration tests bound their run with timeout, which stock macOS lacks
requireTimeout() {
    command -v timeout &>/dev/null || skip "timeout is not installed (on macOS it comes with coreutils)"
}

# Fail when the last bounded run was stopped by timeout instead of exiting
refuteTimedOut() {
    [[ "$status" -ne 124 ]] || fail "fluent-bit did not exit within 20 seconds and was stopped by timeout"
}

teardown() {
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown"
    else
        stopFluentBit
        if [[ -n "${MOCK_PID:-}" ]]; then
            kill "$MOCK_PID" 2>/dev/null || true
            wait "$MOCK_PID" 2>/dev/null || true
        fi
    fi
}

# Plugins that upstream enables by default in cmake/plugins_options.cmake
# (or CMakeLists.txt for custom calyptia) and that we switch off. Names are
# the registered plugin names, not the directories. The lists hold for the
# Linux and macOS builds. The Windows build currently ships geoip2 against
# our intent: cmake/windows-setup.cmake sets FLB_FILTER_GEOIP2 on, which
# overrides the -DFLB_FILTER_GEOIP2=Off of the Windows package workflow. No
# bats job runs on Windows today. Keep these lists and the -D...=Off list in
# .github/workflows/call-build-windows-packages.yaml in step.
DISABLED_INPUTS=(
    docker docker_events exec_wasi mqtt netif nginx_metrics serial thermal
)
DISABLED_FILTERS=(
    alter_size checklist geoip2 nightfall wasm
)
DISABLED_OUTPUTS=(
    logdna td vivo_exporter
)
DISABLED_CUSTOMS=(
    calyptia
)
# No processor is disabled by us. The in_calyptia_fleet and out_calyptia
# plugins are private, so upstream rejects them on the command line too;
# the Calyptia test below covers them instead.

# Asserts that every named plugin of a type is rejected by the binary with
# "invalid <type> plugin '<name>'", the text printed for a plugin that is not
# built in. Exit status is not checked: it differs between plugin types.
assertPluginsRejected() {
    local type="$1"
    shift
    local flag
    case "$type" in
        input) flag="-i" ;;
        output) flag="-o" ;;
        filter) flag="-F" ;;
        custom) flag="-C" ;;
        *) fail "Unknown plugin type: $type" ;;
    esac

    local present=()
    local name out
    for name in "$@"; do
        out=$("$FLUENT_BIT_BINARY" "$flag" "$name" -h 2>&1) || true
        if [[ "$out" != *"invalid ${type} plugin '${name}'"* ]]; then
            present+=("$name")
        fi
    done
    if (( ${#present[@]} > 0 )); then
        fail "$type plugins that we disable are built in: ${present[*]}"
    fi
}

# The version is read from the binary, so these tests do not depend on
# TELEMETRY_FORGE_AGENT_VERSION.
agentVersion() {
    "$FLUENT_BIT_BINARY" --version 2>/dev/null |
        sed -n 's/^Telemetry Forge Agent v\([0-9][0-9.]*\).*/\1/p'
}

# Starts a second instance with an HTTP input that prints every request it
# receives, standing in for the Telemetry Forge API. Sets RECV_PORT.
startApiReceiver() {
    RECV_PORT=$(uniqueTestPort)
    startFluentBit -f 1 -i http -p listen=127.0.0.1 -p port="$RECV_PORT" \
        -o stdout -m '*'
    waitForOutput "\[engine\] Shutdown Grace Period" 15
}

@test "downstream: --version names the agent, not upstream Fluent Bit" {
    run "$FLUENT_BIT_BINARY" --version
    assert_success
    assert_line --regexp '^Telemetry Forge Agent v[0-9]+\.[0-9]+\.[0-9]+'
    refute_output --partial 'Fluent Bit v'
}

@test "downstream: startup banner and log name the agent, not upstream Fluent Bit" {
    # out_exit stops the instance after the first flush
    run "$FLUENT_BIT_BINARY" -f 1 -i dummy -p samples=1 -o exit -m '*'
    assert_success
    assert_output --partial 'Telemetry Forge Agent v'
    assert_output --partial 'https://docs.telemetryforge.io'
    assert_output --partial '[telemetryforge agent] version='
    refute_output --partial 'Fluent Bit v'
    refute_output --partial 'CNCF'
    refute_output --partial 'https://fluentbit.io'
    refute_output --partial '[fluent bit] version='
}

@test "downstream: the build is marked as an enterprise build" {
    # cmake/enterprise.cmake defines FLB_ENTERPRISE; --help lists build flags
    run "$FLUENT_BIT_BINARY" --help
    assert_success
    assert_line --regexp '^ *Build Flags = (.* )?FLB_ENTERPRISE( |$)'
}

@test "downstream: input plugins we disable are rejected" {
    assertPluginsRejected input "${DISABLED_INPUTS[@]}"
}

@test "downstream: filter plugins we disable are rejected" {
    assertPluginsRejected filter "${DISABLED_FILTERS[@]}"
}

@test "downstream: output plugins we disable are rejected" {
    assertPluginsRejected output "${DISABLED_OUTPUTS[@]}"
}

@test "downstream: custom plugins we disable are rejected" {
    assertPluginsRejected custom "${DISABLED_CUSTOMS[@]}"
}

@test "downstream: no Calyptia plugin is built in" {
    # Upstream builds custom_calyptia, in_calyptia_fleet and out_calyptia.
    # The last two are private and cannot be probed with -h, but their
    # registered names are string literals that remain in a stripped binary:
    # look for them as whole NUL-terminated strings.
    # The dummy input's name, present in every build, is the positive
    # control, so an unreadable or truncated binary cannot pass.
    [[ -f "$FLUENT_BIT_BINARY" && -r "$FLUENT_BIT_BINARY" ]] ||
        fail "cannot read $FLUENT_BIT_BINARY"
    local counts calyptia control
    counts=$(LC_ALL=C tr '\0' '\n' < "$FLUENT_BIT_BINARY" |
        LC_ALL=C awk '/^(calyptia|calyptia_fleet)$/ { c++ } /^dummy$/ { t++ }
                      END { print c + 0, t + 0 }')
    read -r calyptia control <<< "$counts"
    (( control > 0 )) || fail "control string dummy not found in the binary"
    (( calyptia == 0 )) || fail "found $calyptia Calyptia plugin names in the binary"
}

@test "downstream: telemetryforge input registers the agent with its API" {
    requireTimeout
    startApiReceiver

    # The receiver answers 201 instead of a GraphQL result, so registration
    # fails and the agent exits after sending its request. The run is bounded
    # so that a retry loop cannot hold the test until BATS_TEST_TIMEOUT. The
    # input has no session store by default; one in the temporary directory
    # covers the store without reading host state.
    run timeout 20 "$FLUENT_BIT_BINARY" -f 1 \
        -i telemetryforge -p api_url="http://127.0.0.1:$RECV_PORT" \
           -p api_token=downstream-smoke-token \
           -p agent_name=downstream-smoke-input \
           -p store_path="$BATS_TEST_TMPDIR/session" \
        -o null -m '*'
    refuteTimedOut
    assert_output --partial 'registering agent: name=downstream-smoke-input'
    refute_output --partial 'cannot initialize root path'
    refute_output --partial 'could not initialize store_path'

    waitForOutput 'mutation CreateAgent' 20
    run grep -F '"name"=>"downstream-smoke-input"' "$FB_LOG"
    assert_success
    local version
    version=$(agentVersion)
    [[ -n "$version" ]] || fail "could not read the agent version from --version"
    run grep -F "\"version\"=>\"v$version\"" "$FB_LOG"
    assert_success
}

@test "downstream: telemetryforge custom plugin registers the agent and forwards labels" {
    requireTimeout
    startApiReceiver
    local config="$BATS_TEST_TMPDIR/custom-telemetryforge.yaml"
    cat > "$config" <<EOF
customs:
  - name: telemetryforge
    api_url: http://127.0.0.1:$RECV_PORT
    api_token: downstream-smoke-token
    agent_name: downstream-smoke-custom
    label: env=downstream-smoke
    session_store_path: $BATS_TEST_TMPDIR/session
pipeline:
  inputs:
    - name: dummy
  outputs:
    - name: "null"
      match: "*"
EOF

    # As above, the agent exits once the receiver rejects the registration.
    # The session store defaults to /var/lib/fluentbit/telemetryforge, where
    # an installed agent's session would stop the registration: the config
    # keeps it in the temporary directory.
    run timeout 20 "$FLUENT_BIT_BINARY" -c "$config"
    refuteTimedOut
    refute_output --partial 'cannot initialize root path'
    refute_output --partial 'could not initialize store_path'
    assert_output --partial 'forwarded 1 labels to input plugin'
    assert_output --partial 'registering agent: name=downstream-smoke-custom'

    waitForOutput 'mutation CreateAgent' 20
    run grep -F '"name"=>"downstream-smoke-custom"' "$FB_LOG"
    assert_success
    run grep -F '"labels"=>{"env"=>"downstream-smoke"}' "$FB_LOG"
    assert_success
}

@test "downstream: llm_tag retags records from the model's answer" {
    if ! command -v python3 &>/dev/null; then
        skip "Skipping test: python3 is needed for the mock model API"
    fi

    # A minimal OpenAI-compatible chat completions API that answers yes to
    # the first rule and no to the second, and records each request
    local mock="$BATS_TEST_TMPDIR/mock-model.py"
    local port_file="$BATS_TEST_TMPDIR/mock-port"
    local request_file="$BATS_TEST_TMPDIR/mock-requests"
    cat > "$mock" <<'EOF'
import http.server
import json
import os
import sys

port_file, request_file = sys.argv[1], sys.argv[2]
reply = json.dumps({"choices": [{"message": {"role": "assistant",
                                             "content": "1: yes\n2: no"}}]}).encode()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(request_file, "ab") as f:
            f.write(self.path.encode() + b" " + body + b"\n")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(reply)))
        self.end_headers()
        self.wfile.write(reply)

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(port_file + ".tmp", "w") as f:
    f.write(str(server.server_address[1]))
os.replace(port_file + ".tmp", port_file)
server.serve_forever()
EOF
    python3 -I "$mock" "$port_file" "$request_file" &
    MOCK_PID=$!
    local waited=0
    while [[ ! -s "$port_file" ]] && (( waited < 10 )); do
        sleep 1
        waited=$(( waited + 1 ))
    done
    [[ -s "$port_file" ]] || fail "mock model API did not start"

    local config="$BATS_TEST_TMPDIR/llm-tag.yaml"
    cat > "$config" <<EOF
pipeline:
  inputs:
    - name: dummy
      tag: llmsrc
      dummy: '{"log":"downstream-smoke disk failure"}'
      samples: 1
  filters:
    - name: llm_tag
      match: llmsrc
      model_endpoint: http://127.0.0.1:$(cat "$port_file")
      model_id: downstream-smoke-model
      model_timeout: 5000
      tags_match_mode: all
      tags:
        - tag: llm.matched
          prompt: Is this a hardware failure?
        - tag: llm.unmatched
          prompt: Is this a login event?
  outputs:
    - name: stdout
      match: "*"
EOF
    # Runs in the background; waitForOutput bounds the wait to 30 seconds
    startFluentBit -c "$config"
    waitForOutput '\] llm\.matched: .*downstream-smoke disk failure' 30

    # The model saw the record and both rules
    run grep -F 'downstream-smoke disk failure' "$request_file"
    assert_success
    assert_output --partial '/v1/chat/completions'
    assert_output --partial 'Is this a login event?'
    # Only the rule answered yes emits, and the original record is dropped
    run grep -cE '\] (llm\.unmatched|llmsrc): ' "$FB_LOG"
    assert_output '0'
}
