#!/usr/bin/env bats
load "$HELPERS_ROOT/test-helpers.bash"

ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"

# bats file_tags=integration,linux

# Which package directory the install script picks on SUSE, against a local
# package tree so that it does not depend on what is published.

FAKE_VERSION=1.2.3

setup_file() {
    skipIfNotLinux
    command -v python3 > /dev/null || skip 'Skipping test: python3 not available'
}

setup() {
    REPO_ROOT="${BATS_TEST_DIRNAME:?}/../../../../.."
    SERVE_DIR="${BATS_TEST_TMPDIR:?}/serve"
    mkdir -p "$SERVE_DIR"
    # Version listing, in the format of the bucket listing
    echo "<ListBucketResult><CommonPrefixes><Prefix>${FAKE_VERSION}/</Prefix></CommonPrefixes></ListBucketResult>" > "$SERVE_DIR/index.html"

    local port_file="${BATS_TEST_TMPDIR}/port"
    python3 -c '
import http.server, socketserver, sys, os
os.chdir(sys.argv[1])
class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass
with socketserver.TCPServer(("127.0.0.1", 0), Quiet) as httpd:
    with open(sys.argv[2], "w") as f:
        f.write(str(httpd.server_address[1]))
    httpd.serve_forever()
' "$SERVE_DIR" "$port_file" 3>&- &
    SERVER_PID=$!
    for _ in $(seq 1 50); do
        [ -s "$port_file" ] && break
        sleep 0.1
    done
    assert_file_not_empty "$port_file"
    export TELEMETRY_FORGE_AGENT_URL="http://127.0.0.1:$(cat "$port_file")"
    export TELEMETRY_FORGE_AGENT_VERSION="$FAKE_VERSION"
    export DOWNLOAD_DIR="${BATS_TEST_TMPDIR}/download"
    mkdir -p "$DOWNLOAD_DIR"
}

teardown() {
    if [ -n "${SERVER_PID:-}" ]; then
        kill "$SERVER_PID" 2> /dev/null || true
    fi
}

# Publish an amd64 RPM in the given package directory
function publish_rpm() {
    local package_dir=${1:?Missing package directory}
    mkdir -p "$SERVE_DIR/$FAKE_VERSION/output/$package_dir"
    echo "fake" > "$SERVE_DIR/$FAKE_VERSION/output/$package_dir/telemetryforge-agent-${FAKE_VERSION}-1.x86_64.rpm"
}

# Run the install script in download-only mode as the given distribution
function download_as() {
    export DISTRO_ID=${1:?Missing distribution}
    export DISTRO_VERSION=${2:?Missing version}
    # Report amd64 whatever the host is, as only amd64 packages are published here
    run env PATH="${BATS_TEST_TMPDIR}/bin:$PATH" "$REPO_ROOT/install.sh" -d --debug -l "${BATS_TEST_TMPDIR}/install.log"
}

function fake_amd64_uname() {
    mkdir -p "${BATS_TEST_TMPDIR}/bin"
    cat > "${BATS_TEST_TMPDIR}/bin/uname" << 'EOF'
#!/bin/sh
case "$1" in
    -m) echo x86_64 ;;
    *) exec /bin/uname "$@" ;;
esac
EOF
    chmod +x "${BATS_TEST_TMPDIR}/bin/uname"
}

@test "integration: install script uses the SLES 15.7 package on SLES 15.7" {
    fake_amd64_uname
    publish_rpm package-sles-15.7
    publish_rpm package-suse-15
    download_as sles 15.7
    assert_success
    assert_output --partial "Found package at: ${TELEMETRY_FORGE_AGENT_URL}/${FAKE_VERSION}/output/package-sles-15.7/"
    refute_output --partial '[ERROR]'
}

@test "integration: install script uses the suse/15 package on SLES 15.7 for older releases" {
    fake_amd64_uname
    publish_rpm package-suse-15
    download_as sles 15.7
    assert_success
    assert_output --partial "Found package at: ${TELEMETRY_FORGE_AGENT_URL}/${FAKE_VERSION}/output/package-suse-15/"
    refute_output --partial '[ERROR]'
}

# The SLES 15.7 package needs OpenSSL 3.4 or later, which 15.6 does not have
@test "integration: install script does not use the SLES 15.7 package on SLES 15.6" {
    fake_amd64_uname
    publish_rpm package-sles-15.7
    publish_rpm package-suse-15
    download_as sles 15.6
    assert_success
    assert_output --partial "Found package at: ${TELEMETRY_FORGE_AGENT_URL}/${FAKE_VERSION}/output/package-suse-15/"
    refute_output --partial "output/package-sles-15.7/"
}

@test "integration: install script does not use the SLES 15.7 package on openSUSE Leap 15.6" {
    fake_amd64_uname
    publish_rpm package-sles-15.7
    publish_rpm package-suse-15
    download_as opensuse-leap 15.6
    assert_success
    assert_output --partial "Found package at: ${TELEMETRY_FORGE_AGENT_URL}/${FAKE_VERSION}/output/package-suse-15/"
}

@test "integration: install script finds no package on SLES 15.6 once suse/15 is gone" {
    fake_amd64_uname
    publish_rpm package-sles-15.7
    download_as sles 15.6
    assert_failure
    assert_output --partial 'No package file found'
}
