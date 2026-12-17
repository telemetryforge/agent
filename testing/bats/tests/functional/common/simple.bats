#!/usr/bin/env bats

# bats file_tags=functional

function teardown() {
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown"
    fi
}

# Simple tests to verify BATS and binaries with no supporting libraries
@test "verify BATS with simple test that always passes" {
    run true
    [ "$status" -eq 0 ]
}

@test "verify FLUENT_BIT_BINARY is set and points to an executable file" {
    [ -n "${FLUENT_BIT_BINARY:-}" ]
    [ -x "$FLUENT_BIT_BINARY" ]
}

@test "verify TELEMETRY_FORGE_AGENT_VERSION is set and valid" {
    [ -n "${TELEMETRY_FORGE_AGENT_VERSION:-}" ]
    [[ "$TELEMETRY_FORGE_AGENT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

@test "verify reporting $TELEMETRY_FORGE_AGENT_VERSION version" {
    run "$FLUENT_BIT_BINARY" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ Telemetry\ Forge\ Agent\ v$TELEMETRY_FORGE_AGENT_VERSION ]]
}

@test "verify reporting the Git commit of the build" {
    run "$FLUENT_BIT_BINARY" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ Git\ commit:\ [0-9a-f]{40} ]]
}

@test "verify help works for $FLUENT_BIT_BINARY" {
    run "$FLUENT_BIT_BINARY" --help
    [ "$status" -eq 0 ]
}

