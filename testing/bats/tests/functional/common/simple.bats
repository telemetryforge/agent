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

@test "verify FLUENTDO_AGENT_VERSION is set and valid" {
    [ -n "${FLUENTDO_AGENT_VERSION:-}" ]
    [[ "$FLUENTDO_AGENT_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

@test "verify version" {
    run "$FLUENT_BIT_BINARY" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ FluentDo\ Agent\ v$FLUENTDO_AGENT_VERSION ]]
}

@test "verify reporting the Git commit of the build" {
    run "$FLUENT_BIT_BINARY" --version
    [ "$status" -eq 0 ]
    [[ "$output" =~ Git\ commit:\ [0-9a-f]{40} ]]
}

@test "verify help" {
    run "$FLUENT_BIT_BINARY" --help
    [ "$status" -eq 0 ]
}

