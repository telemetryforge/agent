#!/usr/bin/env bats
# Tests for scripts/sync-upstream.sh. They need git, python3 and jq, and use local repositories only.

bats_require_minimum_version 1.5.0

load sync-helpers

setup() {
	SCRIPTS=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
	ROOT=$(cd "$SCRIPTS/.." && pwd)
	UPSTREAM=$BATS_TEST_TMPDIR/upstream
	export UPSTREAM_API=file://$BATS_TEST_TMPDIR/api
	export UPSTREAM_URL=$UPSTREAM
	export TMPDIR=$BATS_TEST_TMPDIR/tmp
	mkdir -p "$TMPDIR"
	WT=$BATS_TEST_TMPDIR/down-sync-v1.0.1
	BRANCH=sync/upstream-main-v1.0.1
}

teardown() {
	[ -z "${SERVER_PID:-}" ] || kill "$SERVER_PID" 2>/dev/null || true
}

# The fixture of the merge tests, with the tracking file in origin, as in the real repository
sync_fixture() {
	merge_fixture
	cp "$DOWN/upstream-tracking.json" "$ORIGIN/upstream-tracking.json"
	commit_ours "add tracking file"
	rm "$DOWN/upstream-tracking.json"
	git -C "$DOWN" merge -q --ff-only origin/main
}

# Upstream v1.0.1 changes src/core.c and README.md, which needs no new test
upstream_clean_release() {
	printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n' >"$UPSTREAM/src/core.c"
	echo more >>"$UPSTREAM/README.md"
	upstream_release v1.0.1
}

# Our src/core.c and upstream's both change line 5: a text conflict
upstream_conflict_release() {
	sed -i.bak 's/^5$/ours/' "$ORIGIN/source/src/core.c"
	rm "$ORIGIN/source/src/core.c.bak"
	commit_ours "ours"
	sed -i.bak 's/^5$/theirs/' "$UPSTREAM/src/core.c"
	rm "$UPSTREAM/src/core.c.bak"
	upstream_release v1.0.1
}

# Run the script from the downstream clone, keeping stdout and stderr apart
run_sync() {
	cd "$DOWN" || return 1
	REPO_ROOT=$DOWN run --separate-stderr "$SCRIPTS/sync-upstream.sh" "$@"
	echo "status: $status"
	echo "stdout: $output"
	echo "stderr: $stderr"
}

# Every ref of a repository, to compare before and after
refs() {
	git -C "$1" for-each-ref --format='%(refname) %(objectname)'
}

@test "creates the branch and worktree from origin/main" {
	sync_fixture
	upstream_clean_release
	run_sync
	[ "$status" -eq 0 ]
	[ "$(git -C "$WT" rev-parse --abbrev-ref HEAD)" = "$BRANCH" ]
	[ "$(git -C "$WT" rev-parse HEAD^)" = "$(git -C "$DOWN" rev-parse origin/main)" ]
	[ "$(git -C "$WT" log -1 --format=%s)" = "feat: update to upstream v1.0.1" ]
	[ "$(cat "$WT/source/src/core.c")" = "$(printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n10')" ]
	[ -z "$(git -C "$WT" status --porcelain)" ]
	[[ "$output" == *"$BRANCH"* ]]
	[[ "$output" == *"$WT"* ]]
	# The sync is complete: nothing is left to do but the review and publishing
	[[ "$output" == *"review-upstream-sync.sh"* ]]
	[[ "$output" == *"publish-upstream-sync.sh"* ]]
}

@test "prints the output directory, a new temporary one by default" {
	sync_fixture
	upstream_clean_release
	run_sync
	[ "$status" -eq 0 ]
	local out
	out=$(sed -n 's/^Output: *//p' <<<"$output")
	[[ "$out" == "$TMPDIR"/* ]]
	[ "$(jq -r .to "$out/merge.json")" = v1.0.1 ]
}

@test "uses the output directory and worktree it is given" {
	sync_fixture
	upstream_clean_release
	run_sync --worktree "$BATS_TEST_TMPDIR/elsewhere" --output "$BATS_TEST_TMPDIR/results" --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(git -C "$BATS_TEST_TMPDIR/elsewhere" rev-parse --abbrev-ref HEAD)" = "$BRANCH" ]
	[ "$(jq -r .to "$BATS_TEST_TMPDIR/results/merge.json")" = v1.0.1 ]
	[ ! -e "$WT" ]
}

@test "works with a gh that always fails" {
	sync_fixture
	upstream_clean_release
	mkdir "$BATS_TEST_TMPDIR/bin"
	printf '#!/bin/bash\necho "$@" >>"%s/gh.log"\nexit 1\n' "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/bin/gh"
	chmod +x "$BATS_TEST_TMPDIR/bin/gh"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH" run_sync
	[ "$status" -eq 0 ]
	[ ! -e "$BATS_TEST_TMPDIR/gh.log" ]
	! grep -qE '(^|[^[:alnum:]_-])gh[[:space:]]' "$SCRIPTS/sync-upstream.sh"
}

@test "leaves the current checkout and its uncommitted changes alone" {
	sync_fixture
	upstream_clean_release
	echo "mine" >>"$DOWN/source/src/core.c"
	echo "new" >"$DOWN/untracked.txt"
	git -C "$DOWN" add source/src/core.c
	echo "more" >>"$DOWN/source/src/core.c"
	local head status_before diff_before
	head=$(git -C "$DOWN" rev-parse HEAD)
	status_before=$(git -C "$DOWN" status --porcelain)
	diff_before=$(git -C "$DOWN" diff HEAD)
	run_sync
	[ "$status" -eq 0 ]
	[ "$(git -C "$DOWN" rev-parse HEAD)" = "$head" ]
	[ "$(git -C "$DOWN" rev-parse --abbrev-ref HEAD)" = main ]
	[ "$(git -C "$DOWN" status --porcelain)" = "$status_before" ]
	[ "$(git -C "$DOWN" diff HEAD)" = "$diff_before" ]
	[ "$(cat "$DOWN/untracked.txt")" = new ]
}

@test "does not push or change any other ref" {
	sync_fixture
	upstream_clean_release
	local origin_before down_before
	origin_before=$(refs "$ORIGIN")
	down_before=$(refs "$DOWN")
	run_sync
	[ "$status" -eq 0 ]
	[ "$(refs "$ORIGIN")" = "$origin_before" ]
	# Only the new branch is added to the clone
	[ "$(refs "$DOWN" | grep -v '^refs/heads/sync/')" = "$down_before" ]
	[ "$(refs "$DOWN" | grep -c '^refs/heads/sync/')" -eq 1 ]
	! grep -q 'git push' "$SCRIPTS/sync-upstream.sh"
}

@test "stops when the branch exists and changes nothing" {
	sync_fixture
	upstream_clean_release
	git -C "$DOWN" branch "$BRANCH" origin/main
	local before
	before=$(refs "$DOWN")
	run_sync
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"$BRANCH"* ]]
	[ ! -e "$WT" ]
	[ "$(refs "$DOWN")" = "$before" ]
	[ -z "$(git -C "$DOWN" worktree list --porcelain | grep -F "$WT")" ]
	[ -z "$(ls -A "$TMPDIR")" ]
}

@test "stops when the worktree directory exists and changes nothing" {
	sync_fixture
	upstream_clean_release
	mkdir -p "$WT"
	echo keep >"$WT/file"
	local before
	before=$(refs "$DOWN")
	run_sync
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"$WT"* ]]
	[ "$(cat "$WT/file")" = keep ]
	[ "$(refs "$DOWN")" = "$before" ]
	[ -z "$(ls -A "$TMPDIR")" ]
}

@test "stops when the worktree is already registered" {
	sync_fixture
	upstream_clean_release
	git -C "$DOWN" worktree add -q --detach "$WT" origin/main
	rm -rf "$WT"
	local before
	before=$(refs "$DOWN")
	run_sync
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
	[ "$(refs "$DOWN")" = "$before" ]
}

@test "says there is nothing to sync, naming a newer series, and creates nothing" {
	sync_fixture
	git -C "$UPSTREAM" tag v1.1.0
	echo '{"draft": false, "prerelease": false}' >"$BATS_TEST_TMPDIR/api/releases/tags/v1.1.0"
	local before
	before=$(refs "$DOWN")
	run_sync --output "$BATS_TEST_TMPDIR/results"
	[ "$status" -eq 0 ]
	[[ "$output" == *"Nothing to sync"* ]]
	[[ "$output" == *"v1.1.0"* ]]
	[ ! -e "$WT" ]
	[ ! -e "$BATS_TEST_TMPDIR/results" ]
	[ -z "$(ls -A "$TMPDIR")" ]
	[ "$(refs "$DOWN")" = "$before" ]
}

@test "moves main to a later series with --version" {
	sync_fixture
	printf '1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n' >"$UPSTREAM/src/core.c"
	upstream_release v1.1.0
	run_sync --version v1.1.0
	[ "$status" -eq 0 ]
	[ "$(jq -r .branches.main.series "$BATS_TEST_TMPDIR/down-sync-v1.1.0/upstream-tracking.json")" = 1.1 ]
	[ "$(git -C "$BATS_TEST_TMPDIR/down-sync-v1.1.0" rev-parse --abbrev-ref HEAD)" = sync/upstream-main-v1.1.0 ]
}

@test "uses the target that check reports, and --branch with a slash in its name" {
	sync_fixture
	git -C "$ORIGIN" checkout -q -b release/1.0-lts main
	git -C "$DOWN" fetch -q
	jq '.branches["release/1.0-lts"] = {series: "1.0"}' "$DOWN/upstream-tracking.json" >"$BATS_TEST_TMPDIR/t.json"
	mv "$BATS_TEST_TMPDIR/t.json" "$DOWN/upstream-tracking.json"
	upstream_clean_release
	run_sync --branch release/1.0-lts
	[ "$status" -eq 0 ]
	[ "$(git -C "$BATS_TEST_TMPDIR/down-sync-v1.0.1" rev-parse --abbrev-ref HEAD)" = sync/upstream-release-1.0-lts-v1.0.1 ]
}

@test "lists the work left after a conflict, with status 0" {
	sync_fixture
	upstream_conflict_release
	run_sync
	[ "$status" -eq 0 ]
	[ -e "$WT/upstream-sync-todo.txt" ]
	[[ "$output" == *"upstream-sync-todo.txt"* ]]
	[[ "$output" == *"source/src/core.c"* ]]
	[[ "$output" == *"verify"* ]]
	# the commands to run next work in the new worktree
	cd "$WT"
	run --separate-stderr python3 "$SCRIPTS/upstream_sync.py" verify --repo "$WT" --upstream "$UPSTREAM"
	[ "$status" -eq 1 ]
}

@test "fails clearly for a version that is not a release" {
	sync_fixture
	upstream_clean_release
	run_sync --version v9.9.9
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"* ]]
	[ ! -e "$WT" ]
	[ -z "$(ls -A "$TMPDIR")" ]
}

@test "leaves no branch or worktree when merge fails" {
	sync_fixture
	upstream_clean_release
	echo file >"$BATS_TEST_TMPDIR/afile"
	local before
	before=$(refs "$DOWN")
	run_sync --output "$BATS_TEST_TMPDIR/afile"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"* ]]
	[ ! -e "$WT" ]
	[ "$(refs "$DOWN")" = "$before" ]
}

@test "leaves no branch or worktree when the worktree cannot be added" {
	sync_fixture
	upstream_clean_release
	echo file >"$BATS_TEST_TMPDIR/afile"
	local before
	before=$(refs "$DOWN")
	run_sync --worktree "$BATS_TEST_TMPDIR/afile/sub"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"* ]]
	[ "$(refs "$DOWN")" = "$before" ]
	[ -z "$(git -C "$DOWN" worktree list --porcelain | grep -F afile)" ]
	[ -z "$(ls -A "$TMPDIR")" ]
}

@test "fails with an error when the output of check cannot be read" {
	sync_fixture
	upstream_clean_release
	mkdir "$BATS_TEST_TMPDIR/bin"
	printf '#!/bin/bash\nif [ "${3:-}" = check ]; then echo "[]"; exit 0; fi\nexec %s "$@"\n' "$(command -v python3)" \
		>"$BATS_TEST_TMPDIR/bin/python3"
	chmod +x "$BATS_TEST_TMPDIR/bin/python3"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH" run_sync
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR: cannot read the output of check"* ]]
	[ ! -e "$WT" ]
}

@test "rejects unknown options and options without a value" {
	run_sync --bogus
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
	run_sync --branch
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
}

@test "no script or workflow refers to the two replaced sync scripts" {
	local old1="sync-upstream""-patches" old2="create-sync""-pr"
	cd "$ROOT"
	run git grep --untracked -n -e "$old1" -e "$old2" -- scripts .github
	echo "$output"
	[ "$status" -eq 1 ]
	[ ! -e "$SCRIPTS/$old1.sh" ]
	[ ! -e "$SCRIPTS/$old2.sh" ]
}
