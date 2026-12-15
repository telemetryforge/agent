#!/usr/bin/env bash
# Helpers for per-plugin regression tests.
# Requires test-helpers.bash to be loaded first (startFluentBit, waitForOutput, stopFluentBit).

# Asserts that a plugin is registered in the binary by querying its help.
# A missing plugin reports "invalid <type> plugin '<name>'" (exit code is still 0,
# so we must assert on output, not status).
# Usage: assert_plugin_registered <input|output|filter|processor|custom> <name>
function assert_plugin_registered() {
    local type="$1"
    local name="$2"
    local flag

    case "$type" in
        input) flag="-i" ;;
        output) flag="-o" ;;
        filter) flag="-F" ;;
        processor) flag="-r" ;;
        custom) flag="-C" ;;
        *) fail "Unknown plugin type: $type" ;;
    esac

    run "$FLUENT_BIT_BINARY" "$flag" "$name" -h
    assert_success
    refute_output --partial "invalid ${type} plugin"
}

# Starts a pipeline from CLI arguments and waits for a pattern in its output.
# The caller's teardown must call stopFluentBit.
# Usage: runPipelineAndExpect <pattern> <timeout> <fluent-bit args...>
function runPipelineAndExpect() {
    local pattern="$1"
    local timeout="$2"
    shift 2

    startFluentBit -f 1 "$@"
    waitForOutput "$pattern" "$timeout"
}

# Starts a pipeline and asserts the process starts up and stays alive.
# Used for plugins whose data path needs an external service, where we can
# still verify clean initialisation.
# Usage: runPipelineAndExpectAlive <seconds> <fluent-bit args...>
function runPipelineAndExpectAlive() {
    local wait_secs="$1"
    shift

    startFluentBit -f 1 "$@"
    # All plugins have initialised once the engine announces its grace period
    waitForOutput "\[engine\] Shutdown Grace Period" "$wait_secs"
    sleep 2
    if ! kill -0 "$FB_PID" 2>/dev/null; then
        cat "$FB_LOG"
        fail "fluent-bit exited unexpectedly after startup"
    fi
}

# Validates that a plugin configuration passes --dry-run cleanly.
# Used for plugins that require external services or credentials; this still
# exercises config-map registration and property validation.
# Usage: assertDryRunOk <fluent-bit args...>
function assertDryRunOk() {
    run "$FLUENT_BIT_BINARY" --dry-run -f 1 "$@"
    assert_success
    refute_output --partial "[error]"
    assert_output --partial "configuration test is successful"
}

# filter_stdout and some counter outputs print to the process stdout
# without flushing, so their output only appears after a graceful exit.
# Run bounded by timeout(1) and assert on the captured output afterwards.
function runPipelineBoundedAndExpect() {
    local pattern="$1"
    local timeout_secs="$2"
    shift 2

    run bash -c 'timeout --signal=TERM "$0" "$@" 2>&1' \
        "$timeout_secs" "$FLUENT_BIT_BINARY" -f 1 "$@"
    assert_output --regexp "$pattern"
}

# Picks a unique free TCP port for the current test.
# Usage: port=$(uniqueTestPort <offset>)
function uniqueTestPort() {
    local offset="${1:-0}"
    # Spread tests across a private range to avoid collisions in parallel
    # runs, salting with the test process pid so stale listeners from an
    # earlier aborted run cannot collide with a fresh run
    echo $(( 42000 + (BATS_SUITE_TEST_NUMBER * 10 + offset + $$ % 1000 * 17) % 20000 ))
}
