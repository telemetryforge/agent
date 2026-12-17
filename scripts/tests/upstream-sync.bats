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

# Merge tests use upstream v1.0.0 with a few files, and a downstream main whose source/ is that release.

# Commit the upstream working tree and tag it as a published release
upstream_release() {
	git -C "$UPSTREAM" add -A -f
	git -C "$UPSTREAM" commit -q --allow-empty -m "$1"
	git -C "$UPSTREAM" tag "$1"
	echo '{"draft": false, "prerelease": false}' >"$BATS_TEST_TMPDIR/api/releases/tags/$1"
}

# Commit our working tree in origin and fetch it into the downstream clone
commit_ours() {
	git -C "$ORIGIN" add -A -f
	git -C "$ORIGIN" commit -q --allow-empty -m "$1"
	git -C "$DOWN" fetch -q
}

merge_fixture() {
	new_upstream
	mkdir -p "$UPSTREAM/src" "$UPSTREAM/plugins/in_x"
	printf 'project(fluent-bit)\nset(FLB_VERSION_MAJOR  1)\nset(FLB_VERSION_MINOR\t0)\nset( FLB_VERSION_PATCH 0 )\nadd_subdirectory(src)\n' >"$UPSTREAM/CMakeLists.txt"
	printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n' >"$UPSTREAM/src/core.c"
	printf 'in_x\n' >"$UPSTREAM/plugins/in_x/in_x.c"
	printf 'readme\n' >"$UPSTREAM/README.md"
	printf '*.log\n' >"$UPSTREAM/.gitignore"
	upstream_release v1.0.0
	new_downstream main:1.0:v1.0.0
	ORIGIN=$BATS_TEST_TMPDIR/origin
	git -C "$UPSTREAM" archive v1.0.0 | tar -x -C "$ORIGIN/source"
	commit_ours "import v1.0.0"
	git -C "$DOWN" config user.name Test
	git -C "$DOWN" config user.email test@example.com
	git -C "$DOWN" config commit.gpgsign false
	OUT=$BATS_TEST_TMPDIR/out
}

run_merge() {
	run --separate-stderr python3 "$SYNC" merge --repo "$DOWN" --upstream "$UPSTREAM" --branch main --output "$OUT" "$@"
	echo "$output"
	echo "$stderr"
	if [ "$status" -eq 0 ]; then
		COMMIT=$(jq -r .commit "$OUT/merge.json")
	fi
}

# Print a file of the merge commit
merged() {
	git -C "$DOWN" cat-file -p "$COMMIT:$1"
}

has_path() {
	git -C "$DOWN" cat-file -e "$COMMIT:$1" 2>/dev/null
}

@test "merge: clean change" {
	merge_fixture
	printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n' >"$UPSTREAM/src/core.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged source/src/core.c | tail -1)" = 10 ]
	[ "$(merged source/oss_version.txt)" = v1.0.1 ]
	! has_path upstream-sync-todo.txt
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[]' ]
	[ "$(jq -r .from "$OUT/merge.json")" = v1.0.0 ]
	[ "$(jq -r .to "$OUT/merge.json")" = v1.0.1 ]
	[ "$(jq -r .parent "$OUT/merge.json")" = "$(git -C "$DOWN" rev-parse origin/main)" ]
}

@test "merge: keeps the agent version against the upstream version" {
	merge_fixture
	sed -i.bak -e 's/MAJOR  1/MAJOR 26/' -e 's/MINOR\t0/MINOR 4/' -e 's/PATCH 0 /PATCH 3/' "$ORIGIN/source/CMakeLists.txt"
	rm "$ORIGIN/source/CMakeLists.txt.bak"
	commit_ours "agent version"
	sed -i.bak -e 's/PATCH 0 /PATCH 1 /' -e 's/add_subdirectory(src)/add_subdirectory(src)\nadd_subdirectory(plugins)/' "$UPSTREAM/CMakeLists.txt"
	rm "$UPSTREAM/CMakeLists.txt.bak"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	merged source/CMakeLists.txt
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[]' ]
	merged source/CMakeLists.txt | grep -qx 'set(FLB_VERSION_MAJOR 26)'
	merged source/CMakeLists.txt | grep -qx 'set(FLB_VERSION_MINOR 4)'
	merged source/CMakeLists.txt | grep -qx 'set( FLB_VERSION_PATCH 3)'
	merged source/CMakeLists.txt | grep -qx 'add_subdirectory(plugins)'
}

@test "merge: a file we deleted and upstream changed stays deleted" {
	merge_fixture
	rm "$ORIGIN/source/README.md"
	commit_ours "drop readme"
	echo more >>"$UPSTREAM/README.md"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	! has_path source/README.md
	[ "$(jq -c .kept_deleted "$OUT/merge.json")" = '["source/README.md"]' ]
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[]' ]
}

@test "merge: a file we deleted and upstream renamed stays deleted" {
	merge_fixture
	rm "$ORIGIN/source/src/core.c"
	commit_ours "drop core"
	git -C "$UPSTREAM" mv src/core.c src/core2.c
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	! has_path source/src/core.c
	! has_path source/src/core2.c
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[]' ]
}

@test "merge: a new file in a directory we deleted stays deleted" {
	merge_fixture
	rm -r "$ORIGIN/source/plugins/in_x"
	commit_ours "drop in_x"
	echo new >"$UPSTREAM/plugins/in_x/new.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	! has_path source/plugins/in_x/new.c
	[ "$(jq -c .kept_deleted "$OUT/merge.json")" = '["source/plugins/in_x/new.c"]' ]
}

@test "merge: adds new files elsewhere, including ignored ones" {
	merge_fixture
	mkdir -p "$UPSTREAM/plugins/in_y"
	echo y >"$UPSTREAM/plugins/in_y/in_y.c"
	echo log >"$UPSTREAM/src/keep.log"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged source/plugins/in_y/in_y.c)" = y ]
	[ "$(merged source/src/keep.log)" = log ]
}

@test "merge: keeps our symlink against an upstream file" {
	merge_fixture
	ln -sf ../README.md "$ORIGIN/source/README.md"
	commit_ours "readme link"
	echo more >>"$UPSTREAM/README.md"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(git -C "$DOWN" ls-tree "$COMMIT" source/README.md | cut -c1-6)" = 120000 ]
	[ "$(merged source/README.md)" = ../README.md ]
	[ "$(jq -c .kept_type "$OUT/merge.json")" = '["source/README.md"]' ]
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[]' ]
}

@test "merge: leaves markers in a text conflict" {
	merge_fixture
	sed -i.bak 's/^5$/ours/' "$ORIGIN/source/src/core.c"
	rm "$ORIGIN/source/src/core.c.bak"
	commit_ours "ours"
	sed -i.bak 's/^5$/theirs/' "$UPSTREAM/src/core.c"
	rm "$UPSTREAM/src/core.c.bak"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	merged source/src/core.c | grep -qx '<<<<<<< main'
	merged source/src/core.c | grep -qx '>>>>>>> v1.0.1'
	merged source/src/core.c | grep -qx ours
	merged source/src/core.c | grep -qx theirs
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[{"path":"source/src/core.c","kind":"contents","markers":true}]' ]
	[ "$(merged upstream-sync-todo.txt)" = 'conflict: source/src/core.c (contents)' ]
}

@test "merge: keeps our file when we changed it and upstream deleted it" {
	merge_fixture
	echo ours >>"$ORIGIN/source/README.md"
	commit_ours "ours"
	git -C "$UPSTREAM" rm -q README.md
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged source/README.md | tail -1)" = ours ]
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[{"path":"source/README.md","kind":"modify/delete","markers":false}]' ]
	[ "$(merged upstream-sync-todo.txt)" = 'conflict: source/README.md (modify/delete)' ]
}

@test "merge: keeps our bytes in a binary conflict" {
	merge_fixture
	printf 'base\0' >"$UPSTREAM/logo.bin"
	git -C "$UPSTREAM" tag -d v1.0.0 >/dev/null
	upstream_release v1.0.0
	cp "$UPSTREAM/logo.bin" "$ORIGIN/source/logo.bin"
	commit_ours "base logo"
	printf 'ours\0' >"$ORIGIN/source/logo.bin"
	commit_ours "our logo"
	printf 'theirs\0' >"$UPSTREAM/logo.bin"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	cmp <(merged source/logo.bin) <(printf 'ours\0')
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[{"path":"source/logo.bin","kind":"binary","markers":false}]' ]
	[ "$(merged upstream-sync-todo.txt)" = 'conflict: source/logo.bin (binary)' ]
}

@test "merge: keeps our file when upstream adds a directory in its place" {
	merge_fixture
	echo ours >"$ORIGIN/source/extra"
	commit_ours "ours"
	mkdir -p "$UPSTREAM/extra"
	echo theirs >"$UPSTREAM/extra/file.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged source/extra)" = ours ]
	[ -z "$(git -C "$DOWN" ls-tree -r --name-only "$COMMIT" source | grep '~')" ]
	[ "$(jq -r '.conflicts[0].path' "$OUT/merge.json")" = source/extra ]
	[ "$(jq -r '.conflicts[0].markers' "$OUT/merge.json")" = false ]
}

@test "merge: applies an upstream change to a file we renamed" {
	merge_fixture
	git -C "$ORIGIN" mv source/src/core.c source/src/agent_core.c
	commit_ours "rename"
	printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n' >"$UPSTREAM/src/core.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged source/src/agent_core.c | tail -1)" = 10 ]
	! has_path source/src/core.c
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[]' ]
	[ "$(jq -c .kept_deleted "$OUT/merge.json")" = '[]' ]
}

@test "merge: keeps a path with spaces and non-ASCII characters intact" {
	merge_fixture
	mkdir -p "$UPSTREAM/dir with space"
	echo old >"$UPSTREAM/dir with space/naïve.c"
	git -C "$UPSTREAM" tag -d v1.0.0 >/dev/null
	upstream_release v1.0.0
	mkdir -p "$ORIGIN/source/dir with space"
	cp "$UPSTREAM/dir with space/naïve.c" "$ORIGIN/source/dir with space/naïve.c"
	commit_ours "import"
	echo new >"$UPSTREAM/dir with space/naïve.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged 'source/dir with space/naïve.c')" = new ]
	[ "$(git -C "$DOWN" -c core.quotePath=false ls-tree -r --name-only "$COMMIT" 'source/dir with space')" = 'source/dir with space/naïve.c' ]
}

@test "merge: keeps our executable bit and the upstream content" {
	merge_fixture
	chmod +x "$ORIGIN/source/src/core.c"
	commit_ours "exec"
	printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n' >"$UPSTREAM/src/core.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(git -C "$DOWN" ls-tree "$COMMIT" source/src/core.c | cut -c1-6)" = 100755 ]
	[ "$(merged source/src/core.c | tail -1)" = 10 ]
}

# Upstream moves src/core.c into plugins/in_x, a directory we deleted, and edits it
move_into_deleted_dir() {
	rm -r "$ORIGIN/source/plugins/in_x"
	commit_ours "drop in_x"
	git -C "$UPSTREAM" mv src/core.c plugins/in_x/core.c
	echo 10 >>"$UPSTREAM/plugins/in_x/core.c"
	upstream_release v1.0.1
}

@test "merge: keeps our unchanged file that upstream moves into a directory we deleted" {
	merge_fixture
	move_into_deleted_dir
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged source/src/core.c | tail -1)" = 9 ]
	! has_path source/plugins/in_x/core.c
	[ "$(jq -c .kept_deleted "$OUT/merge.json")" = '["source/plugins/in_x/core.c"]' ]
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[{"path":"source/src/core.c","kind":"moved into deleted directory","markers":false}]' ]
	[ "$(merged upstream-sync-todo.txt)" = 'conflict: source/src/core.c (moved into deleted directory)' ]
}

@test "merge: keeps our changed file that upstream moves into a directory we deleted" {
	merge_fixture
	sed -i.bak 's/^1$/ours/' "$ORIGIN/source/src/core.c"
	rm "$ORIGIN/source/src/core.c.bak"
	commit_ours "ours"
	move_into_deleted_dir
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged source/src/core.c | head -1)" = ours ]
	[ "$(merged source/src/core.c | tail -1)" = 9 ]
	! has_path source/plugins/in_x/core.c
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[{"path":"source/src/core.c","kind":"moved into deleted directory","markers":false}]' ]
}

@test "merge: keeps our renamed file that upstream moves into a directory we deleted" {
	merge_fixture
	git -C "$ORIGIN" mv source/src/core.c source/src/agent_core.c
	commit_ours "rename"
	move_into_deleted_dir
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged source/src/agent_core.c | tail -1)" = 9 ]
	! has_path source/src/core.c
	! has_path source/plugins/in_x/core.c
	[ "$(jq -c .kept_deleted "$OUT/merge.json")" = '["source/plugins/in_x/core.c"]' ]
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[{"path":"source/src/agent_core.c","kind":"moved into deleted directory","markers":false}]' ]
}

@test "merge: marker-like lines in a file we kept are not reported as markers" {
	merge_fixture
	printf 'readme\n<<<<<<< example\nx\n=======\ny\n>>>>>>> example\n' >"$ORIGIN/source/README.md"
	commit_ours "ours"
	git -C "$UPSTREAM" rm -q README.md
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged source/README.md | tail -1)" = '>>>>>>> example' ]
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[{"path":"source/README.md","kind":"modify/delete","markers":false}]' ]
}

@test "merge: fails when the tracking file in the branch is not a file" {
	merge_fixture
	mkdir "$ORIGIN/upstream-tracking.json"
	echo x >"$ORIGIN/upstream-tracking.json/x"
	commit_ours "odd tracking"
	echo more >>"$UPSTREAM/README.md"
	upstream_release v1.1.0
	run_merge --version v1.1.0 --series-change
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: "*upstream-tracking.json* ]]
	[ ! -e "$OUT/merge.json" ]
}

@test "merge: commit details" {
	merge_fixture
	echo more >>"$UPSTREAM/README.md"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	local parents body
	parents=$(git -C "$DOWN" rev-list --parents -n1 "$COMMIT" | cut -d' ' -f2-)
	[ "$parents" = "$(git -C "$DOWN" rev-parse origin/main)" ]
	body=$(git -C "$DOWN" log -1 --format=%B "$COMMIT")
	[ "$(head -1 <<<"$body")" = 'feat: update to upstream v1.0.1' ]
	[ "$(git -C "$DOWN" log -1 --format='%(trailers:key=Upstream-From,valueonly)' "$COMMIT")" = v1.0.0 ]
	[ "$(git -C "$DOWN" log -1 --format='%(trailers:key=Upstream-To,valueonly)' "$COMMIT")" = v1.0.1 ]
	[ "$(git -C "$DOWN" log -1 --format='%(trailers:key=Signed-off-by,valueonly)' "$COMMIT")" = 'Test <test@example.com>' ]
	[ "$(git -C "$DOWN" log -1 --format='%an <%ae>' "$COMMIT")" = 'Test <test@example.com>' ]
	! git -C "$DOWN" cat-file commit "$COMMIT" | grep -q '^gpgsig'

	ssh-keygen -q -t ed25519 -N '' -f "$BATS_TEST_TMPDIR/key"
	git -C "$DOWN" config gpg.format ssh
	git -C "$DOWN" config user.signingkey "$BATS_TEST_TMPDIR/key.pub"
	git -C "$DOWN" config commit.gpgsign true
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	git -C "$DOWN" cat-file commit "$COMMIT" | grep -q '^gpgsig'
}

@test "merge: a series change updates the tracking file" {
	merge_fixture
	cp "$DOWN/upstream-tracking.json" "$ORIGIN/upstream-tracking.json"
	commit_ours "tracking"
	echo more >>"$UPSTREAM/README.md"
	upstream_release v1.1.0
	run_merge --version v1.1.0
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"--series-change"* ]]
	run_merge --version v1.1.0 --series-change
	[ "$status" -eq 0 ]
	[ "$(merged upstream-tracking.json | jq -r '.branches.main.series')" = 1.1 ]
}

@test "merge: a series change adds the tracking file when the branch has none" {
	merge_fixture
	echo more >>"$UPSTREAM/README.md"
	upstream_release v1.1.0
	run_merge --version v1.1.0 --series-change
	[ "$status" -eq 0 ]
	[ "$(merged upstream-tracking.json | jq -r '.branches.main.series')" = 1.1 ]
}

@test "merge: rejects --series-change within the series" {
	merge_fixture
	echo more >>"$UPSTREAM/README.md"
	upstream_release v1.0.1
	run_merge --version v1.0.1 --series-change
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: "* ]]
	[ ! -e "$OUT/merge.json" ]
}

@test "merge: fails clearly when the baseline tag is missing upstream" {
	merge_fixture
	echo more >>"$UPSTREAM/README.md"
	upstream_release v1.0.1
	git -C "$UPSTREAM" tag -d v1.0.0 >/dev/null
	run_merge --version v1.0.1
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: "*v1.0.0* ]]
	[[ "$stderr" != *Traceback* ]]
}

@test "merge: leaves the caller's refs, index, working tree and HEAD alone" {
	merge_fixture
	sed -i.bak 's/^5$/ours/' "$ORIGIN/source/src/core.c"
	rm "$ORIGIN/source/src/core.c.bak"
	commit_ours "ours"
	sed -i.bak 's/^5$/theirs/' "$UPSTREAM/src/core.c"
	rm "$UPSTREAM/src/core.c.bak"
	upstream_release v1.0.1
	echo dirty >"$DOWN/dirty.txt"
	local before after
	before=$(git -C "$DOWN" status --porcelain; git -C "$DOWN" for-each-ref; git -C "$DOWN" rev-parse HEAD; ls "$(git -C "$DOWN" rev-parse --git-dir)")
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	after=$(git -C "$DOWN" status --porcelain; git -C "$DOWN" for-each-ref; git -C "$DOWN" rev-parse HEAD; ls "$(git -C "$DOWN" rev-parse --git-dir)")
	[ "$before" = "$after" ]
	# Every object of the commit is in the caller's object store
	git -C "$DOWN" rev-list --objects "$COMMIT" >/dev/null
	git -C "$DOWN" fsck --connectivity-only --no-dangling "$COMMIT"
}
