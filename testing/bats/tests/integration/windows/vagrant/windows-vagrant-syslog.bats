#!/usr/bin/env bats

# bats file_tags=integration,windows,vagrant

# End-to-end Windows Server 2022 test driven from a Linux host:
# 1. Boot a Windows Server 2022 VM with Vagrant + VirtualBox.
# 2. Install the released Windows MSI silently and verify the service.
# 3. Configure syslog input (plaintext TCP) -> syslog output (TLS).
# 4. Verify delivery to a TLS syslog receiver container on the host.
#
# These tests are expensive (multi-GB box/package downloads, VM boot) so they
# only run when explicitly enabled:
#   TELEMETRY_FORGE_AGENT_VAGRANT_TESTS=true ./run-bats.sh --filter-tags vagrant --recursive ./tests
#
# Optional configuration:
#   TELEMETRY_FORGE_AGENT_WINDOWS_VERSION  MSI version to test (default: latest GitHub release)
#   TELEMETRY_FORGE_AGENT_RELEASE_URL      Release artifact base URL
#                                          (default: https://storage.googleapis.com/fluentdo-agent-release)
#   TELEMETRY_FORGE_AGENT_IMAGE            Receiver image (default: ghcr.io/telemetryforge/agent/debian)
#   TELEMETRY_FORGE_AGENT_TAG              Receiver image tag (default: the MSI version)
#   TELEMETRY_FORGE_AGENT_SYSLOG_TLS_PORT  Host port for the TLS receiver (default: 6514)
#   SKIP_TEARDOWN                          Keep the VM and receiver running for debugging

load "$HELPERS_ROOT/test-helpers.bash"

ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"

RECEIVER_CONTAINER=tfagent-bats-syslog-receiver

function skipUnlessVagrantTestsEnabled() {
    if [[ "${TELEMETRY_FORGE_AGENT_VAGRANT_TESTS:-}" != "true" ]]; then
        skip 'Skipping test: set TELEMETRY_FORGE_AGENT_VAGRANT_TESTS=true to enable Vagrant-based Windows tests'
    fi
    local tool
    for tool in vagrant VBoxManage "${CONTAINER_RUNTIME:-docker}" curl openssl; do
        if ! command -v "$tool" &>/dev/null; then
            skip "Skipping test: required tool '$tool' not found"
        fi
    done
}

function vm_winrm() {
    VAGRANT_CWD="$VAGRANT_DIR" vagrant winrm -c "$1"
}

function vm_upload() {
    VAGRANT_CWD="$VAGRANT_DIR" vagrant upload "$1" "$2"
}

function receiver_logs() {
    "${CONTAINER_RUNTIME:-docker}" logs "$RECEIVER_CONTAINER" 2>&1
}

# Poll the receiver logs until the pattern appears or the timeout expires.
function wait_for_receiver_log() {
    local pattern=$1
    local timeout=${2:-30}
    local waited=0
    while (( waited < timeout )); do
        if receiver_logs | grep -q "$pattern"; then
            return 0
        fi
        sleep 2
        waited=$(( waited + 2 ))
    done
    echo "Timed out waiting for receiver log pattern: $pattern" >&2
    receiver_logs | tail -20 >&2
    return 1
}

function setup_file() {
    if [[ "${TELEMETRY_FORGE_AGENT_VAGRANT_TESTS:-}" != "true" ]]; then
        return 0
    fi

    export WORK_DIR="$BATS_FILE_TMPDIR/work"
    export VAGRANT_DIR="$WORK_DIR/vm"
    mkdir -p "$VAGRANT_DIR" "$WORK_DIR/certs"
    cp "$BATS_TEST_DIRNAME/resources/Vagrantfile" "$VAGRANT_DIR/Vagrantfile"

    export RELEASE_URL="${TELEMETRY_FORGE_AGENT_RELEASE_URL:-https://storage.googleapis.com/fluentdo-agent-release}"
    export RECEIVER_PORT="${TELEMETRY_FORGE_AGENT_SYSLOG_TLS_PORT:-6514}"

    # Resolve the MSI version: explicit override or latest GitHub release.
    local version="${TELEMETRY_FORGE_AGENT_WINDOWS_VERSION:-}"
    if [[ -z "$version" ]]; then
        version=$(curl -sSfL https://api.github.com/repos/telemetryforge/agent/releases/latest |
            sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"v\{0,1\}\([^"]*\)".*/\1/p' | head -1)
    fi
    if [[ -z "$version" ]]; then
        echo "ERROR: could not resolve agent version to test" >&2
        return 1
    fi
    export AGENT_VERSION="$version"
    export RECEIVER_IMAGE="${TELEMETRY_FORGE_AGENT_IMAGE:-ghcr.io/telemetryforge/agent/debian}:${TELEMETRY_FORGE_AGENT_TAG:-$AGENT_VERSION}"

    # Template the agent configuration with the receiver port.
    sed "s/@RECEIVER_PORT@/$RECEIVER_PORT/" \
        "$BATS_TEST_DIRNAME/resources/agent-syslog.yaml" > "$WORK_DIR/agent-syslog.yaml"

    # Unique marker so repeated runs never match stale receiver output.
    export TEST_MSGID="BATS$RANDOM$RANDOM"

    echo "INFO: Testing Windows MSI version $AGENT_VERSION" >&3
}

function teardown_file() {
    if [[ "${TELEMETRY_FORGE_AGENT_VAGRANT_TESTS:-}" != "true" ]]; then
        return 0
    fi
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown: VM '$VAGRANT_DIR' and container '$RECEIVER_CONTAINER' left running" >&3
        return 0
    fi
    if [[ -d "$VAGRANT_DIR/.vagrant" ]]; then
        VAGRANT_CWD="$VAGRANT_DIR" vagrant destroy -f || true
    fi
    "${CONTAINER_RUNTIME:-docker}" rm -f "$RECEIVER_CONTAINER" &>/dev/null || true
}

function setup() {
    # VM boot and box/package downloads can far exceed the default timeout.
    export BATS_TEST_TIMEOUT=3600
    skipUnlessVagrantTestsEnabled
}

@test "vagrant: download Windows MSI and verify checksum" {
    local base="$RELEASE_URL/$AGENT_VERSION/output/package-windows-x64/telemetryforge-agent-$AGENT_VERSION-win64.msi"
    run curl -sSfLo "$WORK_DIR/agent.msi" "$base"
    assert_success
    run curl -sSfLo "$WORK_DIR/agent.msi.sha256" "$base.sha256"
    assert_success

    local expected actual
    expected=$(awk '{print $1}' "$WORK_DIR/agent.msi.sha256")
    actual=$(sha256sum "$WORK_DIR/agent.msi" | awk '{print $1}')
    assert_equal "$actual" "$expected"
}

@test "vagrant: start TLS syslog receiver container on the host" {
    openssl req -x509 -newkey rsa:2048 -nodes -days 7 \
        -keyout "$WORK_DIR/certs/server.key" -out "$WORK_DIR/certs/server.crt" \
        -subj '/CN=syslog-receiver' \
        -addext 'subjectAltName=IP:10.0.2.2,DNS:localhost'
    assert_file_exists "$WORK_DIR/certs/server.crt"

    "${CONTAINER_RUNTIME:-docker}" rm -f "$RECEIVER_CONTAINER" &>/dev/null || true
    run "${CONTAINER_RUNTIME:-docker}" run -d --name "$RECEIVER_CONTAINER" \
        -p "$RECEIVER_PORT:6514" \
        -v "$WORK_DIR/certs:/certs:ro" \
        -v "$BATS_TEST_DIRNAME/resources/receiver.yaml:/fluent-bit/etc/receiver.yaml:ro" \
        "$RECEIVER_IMAGE" -c /fluent-bit/etc/receiver.yaml
    assert_success

    wait_for_receiver_log 'TCP server binding'
}

@test "vagrant: receiver accepts syslog over TLS from the host" {
    local msg="<14>1 $(date -u +%Y-%m-%dT%H:%M:%S.000Z) bats-host smoketest 1 SMOKE$TEST_MSGID - local TLS smoke test"
    printf '%s\n' "$msg" | timeout 10 openssl s_client -connect "127.0.0.1:$RECEIVER_PORT" -quiet -no_ign_eof || true
    wait_for_receiver_log "SMOKE$TEST_MSGID"
}

@test "vagrant: boot Windows Server 2022 VM" {
    run env VAGRANT_CWD="$VAGRANT_DIR" vagrant up
    assert_success
    run vm_winrm 'Write-Host WINRM_OK'
    assert_success
    assert_output --partial 'WINRM_OK'
}

@test "vagrant: MSI installs silently and registers a running service" {
    vm_winrm 'New-Item -ItemType Directory -Path C:\tfagent -Force | Out-Null'
    vm_upload "$WORK_DIR/agent.msi" C:/tfagent/agent.msi
    vm_upload "$BATS_TEST_DIRNAME/resources/install-agent.ps1" C:/tfagent/install-agent.ps1

    run vm_winrm 'powershell -ExecutionPolicy Bypass -File C:\tfagent\install-agent.ps1'
    assert_success
    assert_output --partial 'MSIEXEC_EXIT_CODE=0'
    assert_output --partial 'SERVICE_STATUS=Running'
    assert_output --partial 'INSTALL_OK'
}

@test "vagrant: installed agent reports the expected version" {
    run vm_winrm '& "C:\Program Files\telemetryforge-agent\bin\fluent-bit.exe" --version'
    assert_success
    assert_output --partial "Telemetry Forge Agent v$AGENT_VERSION"
}

@test "vagrant: configure syslog input (plaintext) to syslog output (TLS)" {
    vm_upload "$WORK_DIR/agent-syslog.yaml" C:/tfagent/agent-syslog.yaml
    vm_upload "$BATS_TEST_DIRNAME/resources/configure-service.ps1" C:/tfagent/configure-service.ps1

    run vm_winrm 'powershell -ExecutionPolicy Bypass -File C:\tfagent\configure-service.ps1'
    assert_success
    assert_output --partial 'SERVICE_STATUS=Running'
    assert_output --partial 'LISTENING_5140'
}

@test "vagrant: syslog message is delivered end-to-end over TLS" {
    vm_upload "$BATS_TEST_DIRNAME/resources/send-syslog.ps1" C:/tfagent/send-syslog.ps1

    run vm_winrm "powershell -ExecutionPolicy Bypass -File C:\\tfagent\\send-syslog.ps1 -MsgId $TEST_MSGID"
    assert_success
    assert_output --partial "SENT="

    wait_for_receiver_log "$TEST_MSGID"

    # All syslog fields must survive the round trip.
    run bash -c "\"${CONTAINER_RUNTIME:-docker}\" logs $RECEIVER_CONTAINER 2>&1 | grep \"\\\"msgid\\\":\\\"$TEST_MSGID\\\"\""
    assert_success
    assert_output --partial '"host":"win2022-vm"'
    assert_output --partial '"ident":"tfagent-bats"'
    assert_output --partial '"pid":"100"'
    assert_output --partial 'hello from windows server 2022 via syslog tcp input'
}

@test "vagrant: plaintext connection to the TLS receiver port is rejected" {
    # A non-TLS client must fail the handshake rather than deliver data.
    timeout 5 bash -c "printf 'PLAINTEXT$TEST_MSGID\n' > /dev/tcp/127.0.0.1/$RECEIVER_PORT" || true
    wait_for_receiver_log '\[tls\] error'
    run receiver_logs
    refute_output --partial "PLAINTEXT$TEST_MSGID"
}
