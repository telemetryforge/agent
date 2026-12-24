#!/usr/bin/env bats

load "$HELPERS_ROOT/test-helpers.bash"
ensure_variables_set BATS_SUPPORT_ROOT BATS_ASSERT_ROOT BATS_FILE_ROOT FLUENT_BIT_BINARY

load "$BATS_SUPPORT_ROOT/load.bash"
load "$BATS_ASSERT_ROOT/load.bash"
load "$BATS_FILE_ROOT/load.bash"
load "$BATS_TEST_DIRNAME/git-config-helpers.bash"

# The fetch_on_startup option of the git_config plugins. The startup config polls
# every 600 seconds, longer than any test waits, so a config from the repository
# can only be loaded by the fetch at startup or from the saved config.

# bats file_tags=functional

STARTUP_CONFIG="$BATS_TEST_DIRNAME/resources/startup-fetch-fluent-bit.yaml"
FIRST_MESSAGE="First configuration"
SECOND_MESSAGE="Second configuration"
# Passes --dry-run, but the agent cannot start with it
CANNOT_START_FILTER='{"name": "parser", "match": "*", "key_name": "message", "parser": "not_defined"}'

setup() {
    stopFluentBit

    GIT_REPO_PATH="$BATS_TEST_TMPDIR/repo"
    export GIT_REPO_PATH
    setupRepo "$GIT_REPO_PATH"
    commitConfig "$FIRST_MESSAGE"
}

teardown() {
    if [[ -n "${SKIP_TEARDOWN:-}" ]]; then
        echo "Skipping teardown"
    else
        stopFluentBit
    fi
}

# Runs the agent until the first config from the repository is loaded, which
# leaves it saved in the config directory for the next run.
saveFirstConfig() {
    startFluentBit -c "$STARTUP_CONFIG"
    waitForOutput "$FIRST_MESSAGE" 30
    # It is only saved once committed after the reload
    waitForOutput "committed reloaded configuration" 30
    stopFluentBit
}

@test "fetch_on_startup is a git_config option" {
    run "$FLUENT_BIT_BINARY" -C git_config -h
    assert_success
    assert_output --partial "fetch_on_startup"

    run "$FLUENT_BIT_BINARY" -i git_config -h
    assert_success
    assert_output --partial "fetch_on_startup"

    run "$FLUENT_BIT_BINARY" -c "$STARTUP_CONFIG" --dry-run
    assert_success
    refute_output --partial "[error]"
}

@test "fetch_on_startup loads the latest config before the first poll" {
    startFluentBit -c "$STARTUP_CONFIG"
    waitForOutput "$FIRST_MESSAGE" 30

    run cat "$FB_LOG"
    assert_output --partial "fetching the latest config at startup"
    assert_output --partial "new commit detected"
    refute_output --partial "[error]"
}

@test "fetch_on_startup skips a saved config that is out of date" {
    saveFirstConfig
    commitConfig "$SECOND_MESSAGE"

    startFluentBit -c "$STARTUP_CONFIG"
    waitForOutput "$SECOND_MESSAGE" 30

    run cat "$FB_LOG"
    assert_output --partial "new commit detected"
    # The saved config must not be loaded before the latest one
    refute_output --partial "triggering startup reload with existing config"
    refute_output --partial "$FIRST_MESSAGE"
}

@test "fetch_on_startup loads a saved config that is up to date" {
    saveFirstConfig

    startFluentBit -c "$STARTUP_CONFIG"
    waitForOutput "$FIRST_MESSAGE" 30

    run cat "$FB_LOG"
    assert_output --partial "triggering startup reload with existing config"
    refute_output --partial "new commit detected"
}

@test "fetch_on_startup uses the saved config while the repository is unavailable" {
    saveFirstConfig
    mv "$GIT_REPO_PATH" "$BATS_TEST_TMPDIR/moved"

    startFluentBit -c "$STARTUP_CONFIG"
    waitForOutput "could not fetch the latest config at startup, using the saved config" 30
    markLogPosition
    waitForNewOutput "$FIRST_MESSAGE" 30

    run cat "$FB_LOG"
    assert_output --partial "failed to get remote SHA"
}

@test "fetch_on_startup keeps the startup config without a repository or saved config" {
    export GIT_REPO_PATH="$BATS_TEST_TMPDIR/missing"

    startFluentBit -c "$STARTUP_CONFIG"
    waitForOutput "failed to get remote SHA" 30
    # Still running and writing the startup config, with nothing to reload
    sleep 3
    markLogPosition
    waitForNewOutput "Startup configuration" 10

    run cat "$FB_LOG"
    refute_output --partial "triggering hot reload"
}

@test "fetch_on_startup does not stop the agent twice for a commit that cannot start" {
    saveFirstConfig
    commitConfig "Cannot start" "$CANNOT_START_FILTER"

    # The new commit stops the agent once
    startFluentBit -c "$STARTUP_CONFIG"
    waitForExit 30
    stopFluentBit

    # The commit is fetched again at the next start, but is skipped this time
    startFluentBit -c "$STARTUP_CONFIG"
    waitForOutput "$FIRST_MESSAGE" 30
    sleep 3
    markLogPosition
    waitForNewOutput "$FIRST_MESSAGE" 10

    run cat "$FB_LOG"
    refute_output --partial "new commit detected"
}
