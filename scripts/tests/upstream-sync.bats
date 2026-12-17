#!/usr/bin/env bats
# Tests for scripts/upstream_sync.py. They need git, python3 and jq, and use local repositories only.

bats_require_minimum_version 1.5.0

setup() {
	SCRIPTS=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
	SYNC="$SCRIPTS/upstream_sync.py"
	UPSTREAM=$BATS_TEST_TMPDIR/upstream
	export UPSTREAM_API=file://$BATS_TEST_TMPDIR/api
}

# Create a git repository that commits without signing or hooks
new_repo() {
	git init -q -b main "$1"
	git -C "$1" config user.name Test
	git -C "$1" config user.email test@example.com
	git -C "$1" config commit.gpgsign false
	git -C "$1" config tag.gpgsign false
	git -C "$1" config core.hooksPath /dev/null
}

# Create a local upstream repository with the given tags, and a published release for each vX.Y.Z tag
new_upstream() {
	new_repo "$UPSTREAM"
	git -C "$UPSTREAM" commit -q --allow-empty -m first
	mkdir -p "$BATS_TEST_TMPDIR/api/releases/tags"
	local tag
	for tag in "$@"; do
		git -C "$UPSTREAM" tag "$tag"
		echo '{"draft": false, "prerelease": false}' >"$BATS_TEST_TMPDIR/api/releases/tags/$tag"
	done
}

# Mark the release of a tag as a prerelease
mark_prerelease() {
	echo '{"draft": false, "prerelease": true}' >"$BATS_TEST_TMPDIR/api/releases/tags/$1"
}

# Create a downstream repository with a remote origin. Each argument is "branch:series:baseline".
new_downstream() {
	local origin=$BATS_TEST_TMPDIR/origin down=$BATS_TEST_TMPDIR/down spec branch rest series baseline
	new_repo "$origin"
	git -C "$origin" commit -q --allow-empty -m first
	echo '{"branches": {}}' >"$BATS_TEST_TMPDIR/tracking.json"
	for spec in "$@"; do
		branch=${spec%%:*}
		rest=${spec#*:}
		series=${rest%%:*}
		baseline=${rest#*:}
		mkdir -p "$BATS_TEST_TMPDIR/api/releases/tags"
		[ -e "$BATS_TEST_TMPDIR/api/releases/tags/$baseline" ] ||
			echo '{"draft": false, "prerelease": false}' >"$BATS_TEST_TMPDIR/api/releases/tags/$baseline"
		git -C "$origin" checkout -q -B "$branch" main
		mkdir -p "$origin/source"
		echo "$baseline" >"$origin/source/oss_version.txt"
		git -C "$origin" add .
		git -C "$origin" commit -q -m "baseline $branch"
		jq --arg b "$branch" --arg s "$series" '.branches[$b] = {series: $s}' \
			"$BATS_TEST_TMPDIR/tracking.json" >"$BATS_TEST_TMPDIR/tracking.new"
		mv "$BATS_TEST_TMPDIR/tracking.new" "$BATS_TEST_TMPDIR/tracking.json"
	done
	git clone -q "$origin" "$down"
	cp "$BATS_TEST_TMPDIR/tracking.json" "$down/upstream-tracking.json"
	DOWN=$down
}

teardown() {
	[ -z "${SERVER_PID:-}" ] || kill "$SERVER_PID" 2>/dev/null || true
}

# Start a local HTTP API that logs each Authorization header to $BATS_TEST_TMPDIR/auth.log.
# MODE is "ok" (every release is published) or an HTTP status to answer with. Sets UPSTREAM_API.
start_api() {
	cat >"$BATS_TEST_TMPDIR/server.py" <<'PY'
import http.server, sys
mode, log, portfile = sys.argv[1:4]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(log, "a") as f:
            f.write(str(self.headers.get("Authorization")) + "\n")
        if mode == "ok":
            body = b'{"draft": false, "prerelease": false}'
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(int(mode))
            self.send_header("Content-Length", "0")
            self.end_headers()
    def log_message(self, *a):
        pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(portfile, "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
	python3 "$BATS_TEST_TMPDIR/server.py" "$1" "$BATS_TEST_TMPDIR/auth.log" "$BATS_TEST_TMPDIR/port" &
	SERVER_PID=$!
	local i
	for i in $(seq 1 50); do
		[ -s "$BATS_TEST_TMPDIR/port" ] && break
		sleep 0.1
	done
	export UPSTREAM_API=http://127.0.0.1:$(cat "$BATS_TEST_TMPDIR/port")
}

# Run check against the local repositories, keeping stdout and stderr apart
run_check() {
	run --separate-stderr python3 "$SYNC" check --repo "$DOWN" --upstream "$UPSTREAM" "$@"
}

@test "picks the newest patch numerically" {
	new_upstream v5.0.9 v5.0.10
	new_downstream main:5.0:v5.0.8
	run_check
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$(jq -r '.[0].target' <<<"$output")" = v5.0.10 ]
	[ "$(jq -r '.[0].branch' <<<"$output")" = main ]
	[ "$(jq -r '.[0].baseline' <<<"$output")" = v5.0.8 ]
}

@test "ignores other tags" {
	new_upstream v5.0.8 v5.0.9-rc1 v5.0.8.1 wasm-browser-abc
	new_downstream main:5.0:v5.0.8
	run_check
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$(jq -r '.[0].target' <<<"$output")" = null ]
	[ "$(jq -c '.[0].newer_series' <<<"$output")" = '[]' ]
}

@test "reports later series without a target" {
	new_upstream v5.1.5 v5.2.0 v5.2.2 v6.0.0
	new_downstream main:5.1:v5.1.5
	run_check
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$(jq -r '.[0].target' <<<"$output")" = null ]
	[ "$(jq -c '.[0].newer_series' <<<"$output")" = '["v5.2.2","v6.0.0"]' ]
	[ "$(jq -r '.[0].series_change' <<<"$output")" = false ]
}

@test "skips a prerelease" {
	new_upstream v5.1.5 v5.1.6
	mark_prerelease v5.1.6
	new_downstream main:5.1:v5.1.5
	run_check
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$(jq -r '.[0].target' <<<"$output")" = null ]
}

@test "falls back to a lower tag when the newest is a draft or has no release" {
	new_upstream v5.1.5 v5.1.6 v5.1.7 v5.1.8
	echo '{"draft": true, "prerelease": false}' >"$BATS_TEST_TMPDIR/api/releases/tags/v5.1.8"
	rm "$BATS_TEST_TMPDIR/api/releases/tags/v5.1.7"
	new_downstream main:5.1:v5.1.5
	run_check
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$(jq -r '.[0].target' <<<"$output")" = v5.1.6 ]
}

@test "accepts a manual version on main in a later series" {
	new_upstream v5.1.5 v5.2.0 v5.2.2
	new_downstream main:5.1:v5.1.5
	run_check --version v5.2.2
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$(jq -r '.[0].target' <<<"$output")" = v5.2.2 ]
	[ "$(jq -r '.[0].series_change' <<<"$output")" = true ]
}

@test "rejects a manual version on an LTS branch in a later series" {
	new_upstream v4.1.0 v4.2.8
	new_downstream release/26.4-lts:4.1:v4.1.0
	run_check --branch release/26.4-lts --version v4.2.8
	echo "$stderr"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
	[[ "$stderr" == *"ERROR:"*"4.1"* ]]
}

@test "rejects a manual version not newer than the baseline" {
	new_upstream v5.1.4 v5.1.5
	new_downstream main:5.1:v5.1.5
	run_check --version v5.1.4
	echo "$stderr"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "rejects a manual version that is not a published release" {
	new_upstream v5.1.5 v5.1.6
	mark_prerelease v5.1.6
	new_downstream main:5.1:v5.1.5
	run_check --version v5.1.6
	[ "$status" -eq 1 ]
	run_check --version v5.1.9
	echo "$stderr"
	[ "$status" -eq 1 ]
}

@test "rejects a baseline outside the series" {
	new_upstream v4.2.8 v5.1.5
	new_downstream main:5.1:v4.2.8
	run_check
	echo "$stderr"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
	[[ "$stderr" == *"v4.2.8"*"5.1"* ]]
}

@test "checks every tracked branch, each against its own baseline" {
	new_upstream v4.0.14 v4.1.2 v5.1.5 v5.2.2
	new_downstream main:5.1:v5.1.5 release/26.4-lts:4.1:v4.1.0 release/25.10-lts:4.0:v4.0.13
	run_check
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$(jq -r 'map(.branch) | join(",")' <<<"$output")" = main,release/26.4-lts,release/25.10-lts ]
	[ "$(jq -r '.[] | select(.branch == "release/25.10-lts") | .target' <<<"$output")" = v4.0.14 ]
	[ "$(jq -r '.[] | select(.branch == "release/26.4-lts") | .target' <<<"$output")" = v4.1.2 ]
	[ "$(jq -r '.[] | select(.branch == "main") | .target' <<<"$output")" = null ]
	[ "$(jq -c '.[] | select(.branch == "release/26.4-lts") | .newer_series' <<<"$output")" = '["v5.1.5","v5.2.2"]' ]
}

@test "fails naming a branch missing from the remote" {
	new_upstream v5.1.5
	new_downstream main:5.1:v5.1.5
	run_check --branch release/missing
	[ "$status" -eq 1 ]
	jq '.branches["release/missing"] = {series: "4.0"}' "$DOWN/upstream-tracking.json" >"$DOWN/t.json"
	mv "$DOWN/t.json" "$DOWN/upstream-tracking.json"
	run_check --branch release/missing
	echo "$stderr"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"origin/release/missing"* ]]
}

@test "fails when upstream is unreachable" {
	new_upstream v5.1.6
	new_downstream main:5.1:v5.1.5
	run --separate-stderr python3 "$SYNC" check --repo "$DOWN" --upstream "$BATS_TEST_TMPDIR/nowhere"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "fails when upstream has no release tags" {
	new_upstream v5.1.5
	new_downstream main:5.1:v5.1.5
	git -C "$UPSTREAM" tag -d v5.1.5
	run_check
	echo "$stderr"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "fails when the release API errors" {
	new_upstream v5.1.5 v5.1.6
	echo 'not json' >"$BATS_TEST_TMPDIR/api/releases/tags/v5.1.6"
	new_downstream main:5.1:v5.1.5
	run_check
	echo "$stderr"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "fails when the release API cannot be found" {
	new_upstream v5.1.5 v5.1.6
	new_downstream main:5.1:v5.1.5
	rm -rf "$BATS_TEST_TMPDIR/api"
	run_check
	echo "$stderr"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
	[[ "$stderr" == *"ERROR:"*"v5.1.5"*"$UPSTREAM_API"* ]]
}

@test "fails when the baseline is not a published release" {
	new_upstream v5.1.5 v5.1.6
	new_downstream main:5.1:v5.1.5
	mark_prerelease v5.1.5
	run_check
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}

@test "reports a malformed tracking file as an error" {
	new_upstream v5.1.5
	new_downstream main:5.1:v5.1.5
	local body
	for body in '[]' '{"branches": []}' '{"branches": {"main": {}}}' '{"branches": {"main": {"series": "5"}}}' '{"branches": {"main": {"series": 5.1}}}' 'not json'; do
		echo "$body" >"$DOWN/upstream-tracking.json"
		run_check
		echo "$body: $stderr"
		[ "$status" -eq 1 ]
		[ -z "$output" ]
		[[ "$stderr" == "ERROR: "* ]]
		[[ "$stderr" != *Traceback* ]]
	done
}

@test "reports a non-object release API body as an error" {
	new_upstream v5.1.5 v5.1.6
	new_downstream main:5.1:v5.1.5
	echo '[1, 2]' >"$BATS_TEST_TMPDIR/api/releases/tags/v5.1.6"
	run_check
	echo "$stderr"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
	[[ "$stderr" == "ERROR: "* ]]
}

@test "does not send GH_TOKEN to an API that is not api.github.com over https" {
	new_upstream v5.1.5 v5.1.6
	new_downstream main:5.1:v5.1.5
	start_api ok
	GH_TOKEN=secret run_check
	echo "$stderr"
	[ "$status" -eq 0 ]
	[ -s "$BATS_TEST_TMPDIR/auth.log" ]
	! grep -qv '^None$' "$BATS_TEST_TMPDIR/auth.log"
}

@test "fails when the release API answers 403 or 500" {
	new_upstream v5.1.5 v5.1.6
	new_downstream main:5.1:v5.1.5
	start_api 403
	run_check
	echo "$stderr"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
	kill "$SERVER_PID"
	rm -f "$BATS_TEST_TMPDIR/port"
	start_api 500
	run_check
	echo "$stderr"
	[ "$status" -eq 1 ]
	[ -z "$output" ]
}
