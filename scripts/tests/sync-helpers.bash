# Helpers shared by the bats tests of the upstream sync: a fake upstream, a downstream
# clone with its origin, and a local release API. Load with: load sync-helpers
#
# The tests that load this file use the variables it sets (SERVER_PID, OUT and others).
# shellcheck shell=bash disable=SC2034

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
# shellcheck disable=SC2120 # the tags are optional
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
	local _
	for _ in $(seq 1 50); do
		[ -s "$BATS_TEST_TMPDIR/port" ] && break
		sleep 0.1
	done
	local port
	port=$(cat "$BATS_TEST_TMPDIR/port")
	export UPSTREAM_API=http://127.0.0.1:$port
}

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
	# shellcheck disable=SC2119 # no tags: the fixture makes its own release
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
