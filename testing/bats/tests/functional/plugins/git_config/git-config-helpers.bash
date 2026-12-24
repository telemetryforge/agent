#!/usr/bin/env bash
# Helpers shared by the git_config plugin tests.
# Requires test-helpers.bash and bats-support to be loaded first.

# Creates a local git repository at the given path with the files in resources/.
function setupRepo() {
    local repoDir=${1:-"$BATS_TEST_TMPDIR/repo"}
    rm -rf "${repoDir:?}"/
    mkdir -p "$repoDir"
    pushd "$repoDir" || return 1
        git init

        git config user.name "Test User"
        git config user.email "ignore@telemetryforge.io"
        # Test commits must not need a signing key
        git config commit.gpgsign false

        cp "$BATS_TEST_DIRNAME/resources/"*.yaml .
        git add .
        git commit -m "Initial commit"

        # We do this here so it does not fail on older git versions after initialising the repo
        git branch -M main

        echo "Made initial commit with SHA '$(git rev-parse HEAD)'"
    popd || return 1
}

# Commits a new fluent-bit-no-exit.yaml that writes the given message to stdout.
# An optional second argument is added to the pipeline as a filter, as YAML.
# Usage: commitConfig <message> [filter]
function commitConfig() {
    local message="$1"
    local filter="${2:-}"

    pushd "$GIT_REPO_PATH" || return 1
        {
            printf 'service:\n  flush: 1\n  grace: 1\n  log_level: info\n\n'
            printf 'pipeline:\n  inputs:\n    - name: dummy\n'
            printf '      dummy: '"'"'{"message": "%s"}'"'"'\n' "$message"
            if [[ -n "$filter" ]]; then
                printf '  filters:\n    - %s\n' "$filter"
            fi
            printf '  outputs:\n    - name: stdout\n      match: "*"\n'
        } > fluent-bit-no-exit.yaml
        cat fluent-bit-no-exit.yaml
        git add .
        git commit -m "Update configuration: $message"
        echo "Made new commit with SHA '$(git rev-parse HEAD)'"
    popd || return 1
}

# Waits for the running agent to exit by itself.
# Usage: waitForExit [timeout in seconds]
function waitForExit() {
    local timeout="${1:-30}"
    local elapsed=0

    while kill -0 "$FB_PID" 2>/dev/null; do
        if (( elapsed >= timeout )); then
            cat "$FB_LOG"
            fail "Timed out after ${timeout}s waiting for $FLUENT_BIT_BINARY to exit"
        fi
        sleep 1
        elapsed=$(( elapsed + 1 ))
    done
}
