#!/usr/bin/env bats

load "$HELPERS_ROOT/test-helpers.bash"

ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT FLUENT_BIT_BINARY

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"

# bats file_tags=functional,windows

function setup() {
    if [[ "${OSTYPE:-}" != "msys" ]] && [[ "$(uname -s)" != *"NT"* ]]; then
        skip "Skipping test: not running on Windows"
    fi
    WINEVTLOG_DB="$(mktemp -u)"
}

function teardown() {
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown"
        return 0
    fi
    stopFluentBit
    rm -f "${WINEVTLOG_DB:-}"
}

@test "winevtlog rejects event_template_cache_size of zero" {
    run "$FLUENT_BIT_BINARY" \
        -i winevtlog \
        -p channels=Application \
        -p event_data_as_map=on \
        -p event_template_cache_size=0 \
        -o null -m '*'
    assert_failure
    assert_output --partial 'event_template_cache_size must be between 1 and'
}

@test "winevtlog rejects an excessive event_template_cache_size" {
    run "$FLUENT_BIT_BINARY" \
        -i winevtlog \
        -p channels=Application \
        -p event_data_as_map=on \
        -p event_template_cache_size=100000000 \
        -o null -m '*'
    assert_failure
    assert_output --partial 'event_template_cache_size must be between 1 and'
}

@test "winevtlog starts with event_data_as_map and an in-range cache size" {
    startFluentBit \
        -vv \
        -i winevtlog \
        -p channels=Application \
        -p event_data_as_map=on \
        -p event_template_cache_size=512 \
        -o null -m '*'
    waitForOutput 'EventData named maps enabled'

    # the collector must keep running
    sleep 3
    kill -0 "$FB_PID"
}

@test "winevtlog tolerates a missing channel with a database configured" {
    startFluentBit \
        -vv \
        -i winevtlog \
        -p channels=DoesNotExistChannel \
        -p ignore_missing_channels=on \
        -p "db=${WINEVTLOG_DB}" \
        -o null -m '*'
    waitForOutput "channel 'DoesNotExistChannel' does not exist"

    # the collector must keep running with the empty channel list
    sleep 3
    kill -0 "$FB_PID"
}

@test "winevtlog fails on a missing channel when not ignored" {
    run "$FLUENT_BIT_BINARY" \
        -i winevtlog \
        -p channels=DoesNotExistChannel \
        -p ignore_missing_channels=off \
        -o null -m '*'
    assert_failure
}
