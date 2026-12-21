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

# Upstream builds in_tail, in_forward, out_forward and out_http, and not out_off, in_x, in_y or in_tail_db.
# Our agent test covers src/core.c.
merge_fixture() {
	new_upstream
	mkdir -p "$UPSTREAM/src" "$UPSTREAM/plugins/in_x" "$UPSTREAM/plugins/in_tail" "$UPSTREAM/plugins/out_off" \
		"$UPSTREAM/plugins/in_forward" "$UPSTREAM/plugins/out_forward" "$UPSTREAM/plugins/out_http" \
		"$UPSTREAM/cmake" "$UPSTREAM/examples"
	printf 'project(fluent-bit)\nset(FLB_VERSION_MAJOR  1)\nset(FLB_VERSION_MINOR\t0)\nset( FLB_VERSION_PATCH 0 )\nadd_subdirectory(src)\n' >"$UPSTREAM/CMakeLists.txt"
	printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n' >"$UPSTREAM/src/core.c"
	printf 'in_x\n' >"$UPSTREAM/plugins/in_x/in_x.c"
	printf 'in_tail\n    FLB_CONFIG_MAP_INT, "old_opt", 0,\n' >"$UPSTREAM/plugins/in_tail/in_tail.c"
	printf 'out_off\n' >"$UPSTREAM/plugins/out_off/out_off.c"
	local p
	for p in in_forward out_forward out_http; do
		printf '%s\n' "$p" >"$UPSTREAM/plugins/$p/$p.c"
	done
	cat >"$UPSTREAM/cmake/plugins_options.cmake" <<-'CMAKE'
		DEFINE_OPTION(FLB_IN_TAIL "Enable Tail input plugin" ON)
		DEFINE_OPTION(FLB_IN_FORWARD "Enable Forward input plugin" ON)
		DEFINE_OPTION(FLB_OUT_FORWARD "Enable Forward output plugin" ON)
		DEFINE_OPTION(FLB_OUT_HTTP "Enable HTTP output plugin" ON)
		DEFINE_OPTION(FLB_OUT_OFF   "Enable Off output plugin"   OFF)
		DEFINE_OPTION(FLB_IN_X "Enable X input plugin" OFF)
		DEFINE_OPTION(FLB_IN_Y "Enable Y input plugin" OFF)
		DEFINE_OPTION(FLB_IN_TAIL_DB "Enable Tail DB input plugin" OFF)
		DEFINE_OPTION(FLB_IN_VAR "Enable Var input plugin" ${FLB_VAR_DEFAULT})
	CMAKE
	printf 'old\n' >"$UPSTREAM/examples/old.conf"
	printf 'readme\n' >"$UPSTREAM/README.md"
	printf '*.log\n' >"$UPSTREAM/.gitignore"
	upstream_release v1.0.0
	new_downstream main:1.0:v1.0.0
	ORIGIN=$BATS_TEST_TMPDIR/origin
	git -C "$UPSTREAM" archive v1.0.0 | tar -x -C "$ORIGIN/source"
	mkdir -p "$ORIGIN/testing/bats/tests"
	printf '@test "core starts" {\n}\n' >"$ORIGIN/testing/bats/tests/core.bats"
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

# Fail unless the merge commit lacks the path. A bare "! has_path" would not fail a bats test.
lacks_path() {
	! git -C "$DOWN" cat-file -e "$COMMIT:$1" 2>/dev/null
}

@test "merge: clean change" {
	merge_fixture
	printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n' >"$UPSTREAM/src/core.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged source/src/core.c | tail -1)" = 10 ]
	[ "$(merged source/oss_version.txt)" = v1.0.1 ]
	lacks_path upstream-sync-todo.txt
	[ "$(jq -c .conflicts "$OUT/merge.json")" = '[]' ]
	[ "$(jq -c .untested "$OUT/merge.json")" = '[]' ]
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
	lacks_path source/README.md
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
	lacks_path source/src/core.c
	lacks_path source/src/core2.c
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
	lacks_path source/plugins/in_x/new.c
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
	# A file at the top level is an area of its own
	[ "$(merged upstream-sync-todo.txt)" = $'conflict: source/logo.bin (binary)\nuntested: logo.bin (1 upstream commits)' ]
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
	lacks_path source/src/core.c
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
	[ "$(merged upstream-sync-todo.txt)" = 'untested: dir with space (1 upstream commits)' ]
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
	lacks_path source/plugins/in_x/core.c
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
	lacks_path source/plugins/in_x/core.c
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
	lacks_path source/src/core.c
	lacks_path source/plugins/in_x/core.c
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
	[ -z "$(git -C "$DOWN" cat-file commit "$COMMIT" | grep '^gpgsig')" ]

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
	run_areas
	[ "$status" -eq 0 ]
	after=$(git -C "$DOWN" status --porcelain; git -C "$DOWN" for-each-ref; git -C "$DOWN" rev-parse HEAD; ls "$(git -C "$DOWN" rev-parse --git-dir)")
	[ "$before" = "$after" ]
	# Every object of the commit is in the caller's object store
	git -C "$DOWN" rev-list --objects "$COMMIT" >/dev/null
	git -C "$DOWN" fsck --connectivity-only --no-dangling "$COMMIT"
}

# Verify tests: merge a release into main, then work on a branch "sync" in the downstream clone.

# Upstream v1.0.1 changes src/core.c and README.md, adds plugins/in_y/in_y.c and deletes examples/old.conf.
# None of these needs a new test, so the merge leaves no todo file.
upstream_clean_release() {
	printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n' >"$UPSTREAM/src/core.c"
	echo more >>"$UPSTREAM/README.md"
	mkdir -p "$UPSTREAM/plugins/in_y"
	echo y >"$UPSTREAM/plugins/in_y/in_y.c"
	git -C "$UPSTREAM" rm -q examples/old.conf
	upstream_release v1.0.1
}

# Our src/core.c and upstream's both change line 5: a text conflict with markers
text_conflict() {
	sed -i.bak 's/^5$/ours/' "$ORIGIN/source/src/core.c"
	rm "$ORIGIN/source/src/core.c.bak"
	commit_ours "ours"
	sed -i.bak 's/^5$/theirs/' "$UPSTREAM/src/core.c"
	rm "$UPSTREAM/src/core.c.bak"
}

# Merge v1.0.1 and check out the sync commit as branch "sync"
sync_branch() {
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	git -C "$DOWN" config core.hooksPath /dev/null
	git -C "$DOWN" checkout -q -B sync "$COMMIT"
}

# Commit everything in the downstream clone on the current branch
commit_down() {
	git -C "$DOWN" add -A -f
	git -C "$DOWN" commit -q --allow-empty -m "$1"
}

run_verify() {
	run --separate-stderr python3 "$SYNC" verify --repo "$DOWN" --upstream "$UPSTREAM" "$@"
	echo "status: $status"
	echo "stdout: $output"
	echo "stderr: $stderr"
}

@test "verify: a clean sync passes without output and changes nothing" {
	merge_fixture
	upstream_clean_release
	sync_branch
	lacks_path upstream-sync-todo.txt
	local before after
	before=$(git -C "$DOWN" status --porcelain; git -C "$DOWN" for-each-ref; git -C "$DOWN" rev-parse HEAD; ls "$(git -C "$DOWN" rev-parse --git-dir)")
	run_verify --head "$COMMIT"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[ -z "$stderr" ]
	after=$(git -C "$DOWN" status --porcelain; git -C "$DOWN" for-each-ref; git -C "$DOWN" rev-parse HEAD; ls "$(git -C "$DOWN" rev-parse --git-dir)")
	[ "$before" = "$after" ]
	# HEAD is the default
	run_verify
	[ "$status" -eq 0 ]
	[ -z "$stderr" ]
}

@test "verify: fails while the todo file exists" {
	merge_fixture
	echo ours >>"$ORIGIN/source/README.md"
	commit_ours "ours"
	git -C "$UPSTREAM" rm -q README.md
	upstream_release v1.0.1
	sync_branch
	run_verify
	[ "$status" -eq 1 ]
	[ -z "$output" ]
	[[ "$stderr" == *"ERROR: "*"upstream-sync-todo.txt"* ]]
}

@test "verify: fails naming a conflicted file that still has markers" {
	merge_fixture
	text_conflict
	upstream_release v1.0.1
	sync_branch
	git -C "$DOWN" rm -q upstream-sync-todo.txt
	commit_down "drop todo"
	run_verify
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR: "*"source/src/core.c"* ]]
	[[ "$stderr" != *"upstream-sync-todo.txt"* ]]
}

@test "verify: marker-like lines in a file that did not conflict pass" {
	merge_fixture
	printf 'readme\n<<<<<<< example\nx\n=======\ny\n>>>>>>> example\n' >"$ORIGIN/source/doc.md"
	printf 'a\n=======\nb\n' >"$ORIGIN/source/table.rst"
	commit_ours "docs"
	text_conflict
	upstream_release v1.0.1
	sync_branch
	printf '1\n2\n3\n4\nours and theirs\n6\n7\n8\n9\n' >"$DOWN/source/src/core.c"
	git -C "$DOWN" rm -q upstream-sync-todo.txt
	commit_down "resolve"
	run_verify
	[ "$status" -eq 0 ]
	[ -z "$stderr" ]
}

@test "verify: fails when oss_version.txt does not name the target" {
	merge_fixture
	upstream_clean_release
	sync_branch
	echo v1.0.0 >"$DOWN/source/oss_version.txt"
	commit_down "wrong version"
	run_verify
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR: "*"source/oss_version.txt"*"v1.0.1"* ]]
}

@test "verify: fails when an unmodified file is put back to its old content" {
	merge_fixture
	upstream_clean_release
	sync_branch
	printf 'readme\n' >"$DOWN/source/README.md"
	commit_down "revert readme"
	run_verify
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR: "*"source/README.md"* ]]
	[ "$(grep -c 'source/README.md' <<<"$stderr")" -eq 1 ]
}

@test "verify: fails when a file deleted upstream is back" {
	merge_fixture
	upstream_clean_release
	sync_branch
	mkdir -p "$DOWN/source/examples"
	printf 'old\n' >"$DOWN/source/examples/old.conf"
	commit_down "restore example"
	run_verify
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR: "*"source/examples/old.conf"* ]]
}

@test "verify: fails when a new upstream file is removed" {
	merge_fixture
	upstream_clean_release
	sync_branch
	git -C "$DOWN" rm -q source/plugins/in_y/in_y.c
	commit_down "drop in_y"
	run_verify
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR: "*"source/plugins/in_y/in_y.c"* ]]
	[ "$(grep -c 'source/plugins/in_y/in_y.c' <<<"$stderr")" -eq 1 ]
}

@test "verify: lists every error before failing" {
	merge_fixture
	text_conflict
	upstream_release v1.0.1
	sync_branch
	echo v1.0.0 >"$DOWN/source/oss_version.txt"
	commit_down "wrong version"
	run_verify
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"upstream-sync-todo.txt"* ]]
	[[ "$stderr" == *"source/src/core.c"* ]]
	[[ "$stderr" == *"source/oss_version.txt"* ]]
	[ "$(grep -c '^ERROR: ' <<<"$stderr")" -eq 3 ]
}

@test "verify: warns about a clean file edited after the merge" {
	merge_fixture
	upstream_clean_release
	sync_branch
	echo local >>"$DOWN/source/src/core.c"
	commit_down "edit core"
	run_verify
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[[ "$stderr" == "WARNING: "*"source/src/core.c"* ]]
	[[ "$stderr" != *ERROR* ]]
}

@test "verify: warns about a conflicted file identical to ours before the sync" {
	merge_fixture
	text_conflict
	upstream_release v1.0.1
	sync_branch
	git -C "$DOWN" show origin/main:source/src/core.c >"$DOWN/source/src/core.c"
	git -C "$DOWN" rm -q upstream-sync-todo.txt
	commit_down "take ours"
	run_verify
	[ "$status" -eq 0 ]
	[[ "$stderr" == "WARNING: "*"source/src/core.c"* ]]
	[[ "$stderr" != *ERROR* ]]
}

@test "verify: passes once conflicts with and without markers are resolved" {
	merge_fixture
	echo ours >>"$ORIGIN/source/README.md"
	text_conflict
	git -C "$UPSTREAM" rm -q README.md
	upstream_release v1.0.1
	sync_branch
	[ "$(jq -c '[.conflicts[] | [.path, .markers]]' "$OUT/merge.json")" = '[["source/README.md",false],["source/src/core.c",true]]' ]
	printf '1\n2\n3\n4\nours and theirs\n6\n7\n8\n9\n' >"$DOWN/source/src/core.c"
	git -C "$DOWN" rm -q upstream-sync-todo.txt
	commit_down "resolve"
	run_verify
	[ "$status" -eq 0 ]
	[[ "$stderr" != *ERROR* ]]
	# A conflicted file renamed while resolving it is not an error
	git -C "$DOWN" mv source/src/core.c source/src/core_renamed.c
	commit_down "rename"
	run_verify
	[ "$status" -eq 0 ]
	[[ "$stderr" != *ERROR* ]]
}

@test "verify: changes from the base branch merged into the sync branch afterwards pass" {
	merge_fixture
	upstream_clean_release
	sync_branch
	# The base branch edits a file upstream changed, deletes one upstream changed and adds one
	sed -i.bak 's/^1$/base/' "$ORIGIN/source/src/core.c"
	rm "$ORIGIN/source/src/core.c.bak"
	git -C "$ORIGIN" rm -q source/README.md
	echo base >"$ORIGIN/source/src/base.c"
	commit_ours "base work"
	git -C "$DOWN" merge -q --no-edit origin/main || true
	# The delete/modify conflict is resolved by taking the deletion
	git -C "$DOWN" rm -q source/README.md
	git -C "$DOWN" commit -q --no-edit
	[ "$(git -C "$DOWN" show HEAD:source/src/core.c | head -1)" = base ]
	[ "$(git -C "$DOWN" show HEAD:source/src/core.c | tail -1)" = 10 ]
	run_verify
	[ "$status" -eq 0 ]
	[ -z "$stderr" ]
	# A later edit of our own on the sync branch is still reported
	echo local >>"$DOWN/source/plugins/in_y/in_y.c"
	commit_down "edit in_y"
	run_verify
	[ "$status" -eq 0 ]
	[[ "$stderr" == "WARNING: "*"source/plugins/in_y/in_y.c"* ]]
}

@test "verify: fails when the history has no sync commit" {
	merge_fixture
	git -C "$DOWN" checkout -q -B other origin/main
	run_verify
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: "*"no sync commit"* ]]
	# A commit with the trailer but another title is not a sync commit
	git -C "$DOWN" commit -q --allow-empty -m "chore: note" -m "Upstream-To: v1.0.1"
	run_verify
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: "*"no sync commit"* ]]
}

@test "verify: a shallow clone without the parent says to fetch the full history" {
	merge_fixture
	upstream_clean_release
	sync_branch
	local shallow=$BATS_TEST_TMPDIR/shallow
	git clone -q --depth=1 --branch sync "file://$DOWN" "$shallow"
	run --separate-stderr python3 "$SYNC" verify --repo "$shallow" --upstream "$UPSTREAM"
	echo "$stderr"
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: "*"full history"* ]]
	[[ "$stderr" != *Traceback* ]]
}

# Areas tests: merge v1.0.1, then read the todo file, and areas.json and report.md written by areas.

run_areas() {
	run --separate-stderr python3 "$SYNC" areas --repo "$DOWN" --upstream "$UPSTREAM" --commit "$COMMIT" --output "$OUT/areas" "$@"
	echo "$output"
	echo "$stderr"
}

# Print the entry of an area in areas.json
area() {
	jq -c --arg n "$1" '.areas[] | select(.name == $n)' "$OUT/areas/areas.json"
}

# Commit our working tree with an agent test containing the given text
agent_test() {
	mkdir -p "$ORIGIN/testing/bats/tests"
	printf '%s\n' "$1" >"$ORIGIN/testing/bats/tests/plugin.bats"
	commit_ours "agent test"
}

@test "areas: a plugin with an upstream test is covered" {
	merge_fixture
	echo change >>"$UPSTREAM/plugins/in_tail/in_tail.c"
	mkdir -p "$UPSTREAM/tests/runtime"
	echo test >"$UPSTREAM/tests/runtime/in_tail.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	lacks_path upstream-sync-todo.txt
	[ "$(jq -c .untested "$OUT/merge.json")" = '[]' ]
	run_areas
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[ "$(area in_tail | jq -c .upstream_tests)" = '["source/tests/runtime/in_tail.c"]' ]
	[ "$(area in_tail | jq -c .agent_tests)" = '[]' ]
	[ "$(area in_tail | jq -r .untested)" = false ]
	[ "$(area in_tail | jq -r .commits)" = 1 ]
	grep -q 'source/tests/runtime/in_tail.c' "$OUT/areas/report.md"
	[ "$(grep -c '^## Removed by upstream' "$OUT/areas/report.md")" -eq 0 ]
}

@test "areas: a plugin with an agent test using -i tail is covered" {
	merge_fixture
	agent_test 'run fluent-bit -i tail -p path=/tmp/x -o stdout'
	echo change >>"$UPSTREAM/plugins/in_tail/in_tail.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	lacks_path upstream-sync-todo.txt
	run_areas
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[ "$(area in_tail | jq -c .agent_tests)" = '["testing/bats/tests/plugin.bats"]' ]
	[ "$(area in_tail | jq -r .untested)" = false ]
}

@test "areas: a plugin with neither kind of test is untested" {
	merge_fixture
	echo change >>"$UPSTREAM/plugins/in_tail/in_tail.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = 'untested: in_tail (1 upstream commits)' ]
	[ "$(jq -c .untested "$OUT/merge.json")" = '["in_tail"]' ]
	run_areas
	[ "$status" -eq 0 ]
	[ "$output" = 'untested: in_tail (1 upstream commits)' ]
	[ "$(area in_tail | jq -r .untested)" = true ]
	[ "$(area in_tail | jq -c .files)" = '["source/plugins/in_tail/in_tail.c"]' ]
	[ "$(jq -c .untested "$OUT/areas/areas.json")" = '["in_tail"]' ]
	local section
	for section in Summary Conflicts 'Kept deleted' Areas 'No test needed'; do
		grep -qx "## $section" "$OUT/areas/report.md"
	done
	grep -q 'in_tail' "$OUT/areas/report.md"
}

@test "areas: only a plugin explicitly set to OFF needs no test" {
	merge_fixture
	echo change >>"$UPSTREAM/plugins/out_off/out_off.c"
	echo change >>"$UPSTREAM/plugins/in_x/in_x.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	lacks_path upstream-sync-todo.txt
	run_areas
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[ "$(jq -c .areas "$OUT/areas/areas.json")" = '[]' ]
	[ "$(jq -r '.no_test_needed[] | select(.name == "out_off") | .reason' "$OUT/areas/areas.json")" = 'plugin not built: FLB_OUT_OFF is OFF' ]
	[ "$(jq -r '.no_test_needed[] | select(.name == "in_x") | .reason' "$OUT/areas/areas.json")" = 'plugin not built: FLB_IN_X is OFF' ]
	grep -q 'out_off' "$OUT/areas/report.md"
	# A default that is not a literal, or no option at all, may well be built
	mkdir -p "$UPSTREAM/plugins/in_var" "$UPSTREAM/plugins/in_stream_processor"
	echo var >"$UPSTREAM/plugins/in_var/in_var.c"
	echo sp >"$UPSTREAM/plugins/in_stream_processor/sp.c"
	upstream_release v1.0.2
	run_merge --version v1.0.2
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = $'untested: in_stream_processor (1 upstream commits)\nuntested: in_var (1 upstream commits)' ]
}

@test "areas: a change to a file we deleted needs no test" {
	merge_fixture
	git -C "$ORIGIN" rm -q source/plugins/in_tail/in_tail.c source/CMakeLists.txt
	git -C "$ORIGIN" mv source/src/core.c source/src/agent_core.c
	commit_ours "drop in_tail and CMakeLists.txt, rename core"
	echo change >>"$UPSTREAM/plugins/in_tail/in_tail.c"
	echo new >"$UPSTREAM/plugins/in_tail/new.c"
	echo 10 >>"$UPSTREAM/src/core.c"
	git -C "$UPSTREAM" rm -q CMakeLists.txt
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	lacks_path upstream-sync-todo.txt
	run_areas
	[ "$status" -eq 0 ]
	[ "$(jq -c '[.areas[].name]' "$OUT/areas/areas.json")" = '["core"]' ]
	[ "$(jq -c '.no_test_needed[] | select(.name == "not in our tree") | .files' "$OUT/areas/areas.json")" = '["source/CMakeLists.txt","source/plugins/in_tail/in_tail.c","source/plugins/in_tail/new.c"]' ]
	# A renamed file of ours still has the upstream change, so the area needs a test
	git -C "$ORIGIN" rm -q testing/bats/tests/core.bats
	commit_ours "drop core test"
	run_merge --version v1.0.1
	[ "$(merged upstream-sync-todo.txt)" = 'untested: core (1 upstream commits)' ]
}

@test "areas: a plugin that a platform setup turns on needs a test" {
	merge_fixture
	printf 'if(FLB_WINDOWS_DEFAULTS)\n  set(FLB_OUT_OFF   Yes)\n  set(FLB_IN_X No)\nendif()\n' >"$ORIGIN/source/cmake/windows-setup.cmake"
	commit_ours "windows setup"
	echo change >>"$UPSTREAM/plugins/out_off/out_off.c"
	echo change >>"$UPSTREAM/plugins/in_x/in_x.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = 'untested: out_off (1 upstream commits)' ]
}

@test "areas: a short name inside another word does not cover the plugin" {
	merge_fixture
	agent_test $'run fluent-bit -i tailor -o stdout\n  - name: tails\nin_tailx'
	echo change >>"$UPSTREAM/plugins/in_tail/in_tail.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = 'untested: in_tail (1 upstream commits)' ]
	# The full name, or the short name after name: in an inputs section, does cover it
	agent_test $'pipeline:\n  inputs:\n    - name: tail'
	run_merge --version v1.0.1
	lacks_path upstream-sync-todo.txt
	agent_test 'see in_tail'
	run_merge --version v1.0.1
	lacks_path upstream-sync-todo.txt
}

@test "areas: a longer plugin name does not cover a shorter one" {
	merge_fixture
	agent_test 'run fluent-bit -i tail_db -o stdout; see in_tail_db'
	mkdir -p "$UPSTREAM/plugins/in_tail_db" "$UPSTREAM/tests/runtime"
	echo db >"$UPSTREAM/plugins/in_tail_db/in_tail_db.c"
	echo change >>"$UPSTREAM/plugins/in_tail/in_tail.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = 'untested: in_tail (1 upstream commits)' ]
	# An upstream test file whose name starts with the area name covers it
	echo test >"$UPSTREAM/tests/runtime/in_tail_rotation.c"
	upstream_release v1.0.2
	run_merge --version v1.0.2
	[ "$status" -eq 0 ]
	lacks_path upstream-sync-todo.txt
}

@test "areas: a short name covers only plugins of the kind of its option or section" {
	merge_fixture
	agent_test $'run fluent-bit -i http -o stdout\npipeline:\n  inputs:\n    - name: forward\n      processors:\n        logs:\n          - name: http\n  outputs:\n    - name: stdout'
	local p
	for p in in_forward out_forward out_http; do
		echo change >>"$UPSTREAM/plugins/$p/$p.c"
	done
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = $'untested: out_forward (1 upstream commits)\nuntested: out_http (1 upstream commits)' ]
	# The option of the right kind, and a name: line in an outputs section, do cover them
	agent_test $'run fluent-bit -i dummy -o http\npipeline:\n  outputs:\n    - name: forward\n  inputs:\n    - name: forward'
	run_merge --version v1.0.1
	lacks_path upstream-sync-todo.txt
	# A name: line outside any section counts for no kind
	agent_test $'- name: forward\n- name: http\n- name: forward'
	run_merge --version v1.0.1
	[ "$(merged upstream-sync-todo.txt)" = $'untested: in_forward (1 upstream commits)\nuntested: out_forward (1 upstream commits)\nuntested: out_http (1 upstream commits)' ]
}

@test "areas: a classic Name line covers a plugin only in a section of its kind" {
	merge_fixture
	agent_test $'[OUTPUT]\n    Name  tail\n[SERVICE]\n    Name tail'
	echo change >>"$UPSTREAM/plugins/in_tail/in_tail.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = 'untested: in_tail (1 upstream commits)' ]
	agent_test $'cat > fluent-bit.conf <<EOF\n[INPUT]\n\tNAME tail\n\tPath /tmp/x\nEOF'
	run_merge --version v1.0.1
	lacks_path upstream-sync-todo.txt
}

@test "areas: upstream test data and helper files do not cover an area" {
	merge_fixture
	mkdir -p "$UPSTREAM/tests/runtime/data/x" "$UPSTREAM/tests/runtime/data/tail/log"
	echo 1 >"$UPSTREAM/src/flb_json.c"
	echo 1 >"$UPSTREAM/src/flb_log.c"
	echo '{}' >"$UPSTREAM/tests/runtime/data/x/sample.json"
	echo line >"$UPSTREAM/tests/runtime/data/tail/log/a.log"
	echo json >"$UPSTREAM/tests/runtime/json.txt"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = $'untested: json (1 upstream commits)\nuntested: log (1 upstream commits)' ]
	# A test source named after the area, or in a directory named after it, covers it
	mkdir -p "$UPSTREAM/tests/internal/log"
	echo t >"$UPSTREAM/tests/internal/flb_json.c"
	echo t >"$UPSTREAM/tests/internal/log/levels.py"
	upstream_release v1.0.2
	run_merge --version v1.0.2
	[ "$status" -eq 0 ]
	lacks_path upstream-sync-todo.txt
	run_areas
	[ "$(area json | jq -c .upstream_tests)" = '["source/tests/internal/flb_json.c"]' ]
	[ "$(area log | jq -c .upstream_tests)" = '["source/tests/internal/log/levels.py"]' ]
}

@test "areas: the bats libraries and helpers are not agent tests" {
	merge_fixture
	mkdir -p "$ORIGIN/testing/bats/lib/bats-assert/src" "$ORIGIN/testing/bats/helpers"
	echo 'engine output' >"$ORIGIN/testing/bats/lib/bats-assert/src/assert.bash"
	echo 'engine -i tail' >"$ORIGIN/testing/bats/helpers/test-helpers.bash"
	commit_ours "bats libraries"
	echo 1 >"$UPSTREAM/src/flb_engine.c"
	echo change >>"$UPSTREAM/plugins/in_tail/in_tail.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = $'untested: engine (1 upstream commits)\nuntested: in_tail (1 upstream commits)' ]
}

@test "areas: version lines in the root CMakeLists.txt need no test" {
	merge_fixture
	sed -i.bak 's/PATCH 0 /PATCH 1 /' "$UPSTREAM/CMakeLists.txt"
	rm "$UPSTREAM/CMakeLists.txt.bak"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	lacks_path upstream-sync-todo.txt
	run_areas
	[ "$(jq -r '.no_test_needed[] | select(.name == "CMakeLists.txt") | .reason' "$OUT/areas/areas.json")" = 'upstream changed only the version lines' ]
	# Any other change to it is listed
	echo 'add_subdirectory(plugins)' >>"$UPSTREAM/CMakeLists.txt"
	upstream_release v1.0.2
	run_merge --version v1.0.2
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = 'untested: CMakeLists.txt (2 upstream commits)' ]
}

@test "areas: a core file is grouped with its header and needs a test" {
	merge_fixture
	mkdir -p "$UPSTREAM/src/http_server" "$UPSTREAM/include/fluent-bit"
	echo one >"$UPSTREAM/src/flb_engine.c"
	git -C "$UPSTREAM" add -A
	git -C "$UPSTREAM" commit -q -m "engine"
	echo two >"$UPSTREAM/include/fluent-bit/flb_engine.h"
	echo hs >"$UPSTREAM/src/http_server/flb_hs.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = $'untested: engine (2 upstream commits)\nuntested: http_server (1 upstream commits)' ]
	run_areas
	[ "$status" -eq 0 ]
	[ "$(area engine | jq -c .files)" = '["source/include/fluent-bit/flb_engine.h","source/src/flb_engine.c"]' ]
	[ "$(area engine | jq -r .kind)" = core ]
	# An agent test covers a core area only with the name as a whole word
	agent_test 'engineering http_server'
	run_merge --version v1.0.1
	[ "$(merged upstream-sync-todo.txt)" = 'untested: engine (2 upstream commits)' ]
}

@test "areas: new options are listed" {
	merge_fixture
	printf '    FLB_CONFIG_MAP_STR, "new_opt", NULL,\n    FLB_CONFIG_MAP_BOOL,"other_opt", "false",\n' >>"$UPSTREAM/plugins/in_tail/in_tail.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	run_areas
	[ "$status" -eq 0 ]
	[ "$(area in_tail | jq -c .new_options)" = '["new_opt","other_opt"]' ]
	grep -q 'New or changed options: `new_opt`' "$OUT/areas/report.md"
}

@test "areas: a documentation change needs no test" {
	merge_fixture
	mkdir -p "$UPSTREAM/documentation"
	echo doc >"$UPSTREAM/documentation/guide.txt"
	echo more >>"$UPSTREAM/README.md"
	echo more >"$UPSTREAM/plugins/in_tail/README.md"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	lacks_path upstream-sync-todo.txt
	run_areas
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	[ "$(jq -c .areas "$OUT/areas/areas.json")" = '[]' ]
	[ "$(jq -c '[.no_test_needed[].name]' "$OUT/areas/areas.json")" = '["Markdown files","documentation"]' ]
}

@test "areas: the report lists conflicts, kept deleted and files removed by upstream" {
	merge_fixture
	text_conflict
	rm -r "$ORIGIN/source/plugins/in_x"
	commit_ours "drop in_x"
	echo change >>"$UPSTREAM/plugins/in_x/in_x.c"
	git -C "$UPSTREAM" rm -q README.md
	git -C "$UPSTREAM" mv examples/old.conf examples/renamed.conf
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	run_areas
	[ "$status" -eq 0 ]
	local report=$OUT/areas/report.md
	cat "$report"
	grep -q 'source/src/core.c' "$report"
	grep -q 'source/plugins/in_x/in_x.c' "$report"
	[ "$(jq -c .removed "$OUT/areas/areas.json")" = '["source/README.md"]' ]
	grep -qx '## Removed by upstream' "$report"
	[ "$(sed -n '/^## Removed by upstream/,/^## /p' "$report" | grep -c 'source/')" -eq 1 ]
}

@test "areas: fails clearly for a commit that is not a sync commit" {
	merge_fixture
	COMMIT=$(git -C "$DOWN" rev-parse origin/main)
	run_areas
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: "*"sync commit"* ]]
	[[ "$stderr" != *Traceback* ]]
	COMMIT=nonexistent
	run_areas
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: "* ]]
}

@test "areas: an upstream test named with a prefix or suffix of the area covers it" {
	merge_fixture
	mkdir -p "$UPSTREAM/tests/internal" "$UPSTREAM/tests/integration/fts"
	local f
	for f in config_format config packs sdk log; do
		echo 1 >"$UPSTREAM/src/flb_$f.c"
	done
	echo t >"$UPSTREAM/tests/internal/config_format_yaml.c"
	echo t >"$UPSTREAM/tests/integration/fts/test_fts_packs.py"
	echo t >"$UPSTREAM/tests/internal/sdk_test.py"
	# Not whole leading or trailing parts
	echo t >"$UPSTREAM/tests/internal/backpacks_x.c"
	echo t >"$UPSTREAM/tests/internal/catalog.c"
	echo t >"$UPSTREAM/tests/internal/a_log_b.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = 'untested: log (1 upstream commits)' ]
	run_areas
	[ "$(area config | jq -c .upstream_tests)" = '["source/tests/internal/config_format_yaml.c"]' ]
	[ "$(area config_format | jq -c .upstream_tests)" = '["source/tests/internal/config_format_yaml.c"]' ]
	[ "$(area packs | jq -c .upstream_tests)" = '["source/tests/integration/fts/test_fts_packs.py"]' ]
	[ "$(area sdk | jq -c .upstream_tests)" = '["source/tests/internal/sdk_test.py"]' ]
}

@test "areas: a route target under an input does not configure an output" {
	merge_fixture
	agent_test $'pipeline:\n  inputs:\n    - name: dummy\n      routes:\n        logs:\n          - name: forward\n            to:\n              outputs:\n                - name: forward\n  outputs:\n    - name: stdout'
	echo change >>"$UPSTREAM/plugins/out_forward/out_forward.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = 'untested: out_forward (1 upstream commits)' ]
}

@test "areas: a test of a longer-named area does not cover a shorter one" {
	merge_fixture
	mkdir -p "$UPSTREAM/plugins/out_azure" "$UPSTREAM/plugins/out_azure_kusto" "$UPSTREAM/plugins/in_tail_rotation" \
		"$UPSTREAM/tests/runtime" "$UPSTREAM/tests/internal"
	echo a >"$UPSTREAM/plugins/out_azure/azure.c"
	echo k >"$UPSTREAM/plugins/out_azure_kusto/kusto.c"
	echo r >"$UPSTREAM/plugins/in_tail_rotation/rotation.c"
	echo change >>"$UPSTREAM/plugins/in_tail/in_tail.c"
	echo 1 >"$UPSTREAM/src/flb_log.c"
	echo 1 >"$UPSTREAM/src/flb_log_event_decoder.c"
	echo t >"$UPSTREAM/tests/runtime/out_azure_kusto.c"
	echo t >"$UPSTREAM/tests/runtime/in_tail_rotation.c"
	echo t >"$UPSTREAM/tests/internal/log_event_decoder.c"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = $'untested: in_tail (1 upstream commits)\nuntested: log (1 upstream commits)\nuntested: out_azure (1 upstream commits)' ]
}

@test "areas: vendored test code is not an upstream test" {
	merge_fixture
	mkdir -p "$UPSTREAM/tests/lib/shunit2" "$UPSTREAM/tests/integration/vendor/opentelemetry"
	echo 1 >"$UPSTREAM/src/flb_lib.c"
	echo 1 >"$UPSTREAM/src/flb_opentelemetry.c"
	echo t >"$UPSTREAM/tests/lib/shunit2/shunit2.sh"
	echo t >"$UPSTREAM/tests/integration/vendor/opentelemetry/trace.py"
	upstream_release v1.0.1
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(merged upstream-sync-todo.txt)" = $'untested: lib (1 upstream commits)\nuntested: opentelemetry (1 upstream commits)' ]
}

@test "areas: a processor name covers the filter of that name" {
	merge_fixture
	mkdir -p "$UPSTREAM/plugins/filter_kubernetes"
	echo k >"$UPSTREAM/plugins/filter_kubernetes/kube.c"
	upstream_release v1.0.1
	agent_test $'pipeline:\n  inputs:\n    - name: dummy\n      processors:\n        logs:\n          - name: kubernetes'
	run_merge --version v1.0.1
	[ "$status" -eq 0 ]
	lacks_path upstream-sync-todo.txt
}
