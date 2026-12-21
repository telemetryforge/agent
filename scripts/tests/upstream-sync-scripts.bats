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

# ---------------------------------------------------------------------------
# review-upstream-sync.sh

# A claude that records its arguments, working directory and input, and writes a review
fake_claude() {
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	cat >"$BATS_TEST_TMPDIR/bin/claude" <<-STUB
		#!/bin/bash
		printf '%s\n' "\$@" >"$BATS_TEST_TMPDIR/claude.args"
		pwd -P >"$BATS_TEST_TMPDIR/claude.cwd"
		cat >"$BATS_TEST_TMPDIR/claude.stdin"
		${1:-echo "the review"}
	STUB
	chmod +x "$BATS_TEST_TMPDIR/bin/claude"
	PATH=$BATS_TEST_TMPDIR/bin:$PATH
}

# A sync worktree: we modified src/core.c, upstream changed it and README.md
review_fixture() {
	sync_fixture
	sed -i.bak 's/^1$/one/' "$ORIGIN/source/src/core.c"
	rm "$ORIGIN/source/src/core.c.bak"
	commit_ours "ours"
	upstream_clean_release
	run_sync
	[ "$status" -eq 0 ]
	REVIEW_OUT=$BATS_TEST_TMPDIR/review
}

run_review() {
	run --separate-stderr "$SCRIPTS/review-upstream-sync.sh" "$@"
	echo "status: $status"
	echo "stdout: $output"
	echo "stderr: $stderr"
}

@test "review: runs claude read-only with the fixed prompt and writes review.md" {
	review_fixture
	fake_claude
	run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ "$status" -eq 0 ]
	[ "$(cat "$REVIEW_OUT/review.md")" = "the review" ]
	# the exact arguments, in order, with no content of the sync in them
	printf '%s\n' -p --restricted --strict-mcp-config --tools "Read,Grep,Glob" --add-dir "$REVIEW_OUT" \
		--no-session-persistence >"$BATS_TEST_TMPDIR/expected.args"
	diff "$BATS_TEST_TMPDIR/expected.args" "$BATS_TEST_TMPDIR/claude.args"
	# the prompt is the fixed file, and the command runs in the worktree
	cmp "$SCRIPTS/upstream-sync-review.md" "$BATS_TEST_TMPDIR/claude.stdin"
	[ "$(cat "$BATS_TEST_TMPDIR/claude.cwd")" = "$(cd "$WT" && pwd -P)" ]
}

@test "review: upstream.diff has only upstream changes to files that we also modified" {
	review_fixture
	fake_claude
	run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ "$status" -eq 0 ]
	grep -q '^diff --git a/src/core.c b/src/core.c' "$REVIEW_OUT/upstream.diff"
	grep -q '^+10$' "$REVIEW_OUT/upstream.diff"
	# README.md changed upstream but not in our branch
	! grep -q 'README.md' "$REVIEW_OUT/upstream.diff"
}

@test "review: writes the report, areas, verify output and todo list for the reviewer" {
	sync_fixture
	upstream_conflict_release
	run_sync
	[ "$status" -eq 0 ]
	fake_claude
	run_review --worktree "$WT" --output "$BATS_TEST_TMPDIR/review"
	[ "$status" -eq 0 ]
	local out=$BATS_TEST_TMPDIR/review
	[ -s "$out/report.md" ]
	[ "$(jq -r '.conflicts[0].path' "$out/areas.json")" = "source/src/core.c" ]
	grep -q 'src/core.c' "$out/verify.txt"
	cmp "$WT/upstream-sync-todo.txt" "$out/upstream-sync-todo.txt"
	# our conflicting change and upstream's are both in the diff of a file that we also modified
	grep -q '^+theirs$' "$out/upstream.diff"
}

@test "review: uses the repository of the current directory by default" {
	review_fixture
	fake_claude
	cd "$WT/source"
	run_review --output "$REVIEW_OUT"
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/claude.cwd")" = "$(cd "$WT" && pwd -P)" ]
}

@test "review: says clearly that claude is missing and writes no review" {
	review_fixture
	# a PATH with what the script needs, but no claude
	mkdir -p "$BATS_TEST_TMPDIR/nobin"
	local tool
	for tool in bash git python3 dirname mktemp mv rm cp cat mkdir sed grep env; do
		ln -sf "$(command -v "$tool")" "$BATS_TEST_TMPDIR/nobin/$tool"
	done
	PATH=$BATS_TEST_TMPDIR/nobin run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: claude"* ]]
	[[ "$stderr" == *"not installed"* ]]
	[ ! -e "$REVIEW_OUT/review.md" ]
}

@test "review: a failing claude gives status 1 and leaves no review.md" {
	review_fixture
	fake_claude 'echo partial; exit 3'
	run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ "$status" -eq 1 ]
	# what claude printed is shown, then the error
	[[ "$stderr" == "claude: partial"*"ERROR: claude failed"* ]]
	[ ! -e "$REVIEW_OUT/review.md" ]
	[ -z "$(ls -A "$REVIEW_OUT" | grep '^\.review')" ]
}

@test "review: an empty answer gives status 1 and leaves no review.md" {
	review_fixture
	fake_claude 'true'
	run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
	[ ! -e "$REVIEW_OUT/review.md" ]
}

@test "review: a failed run removes the review.md of an earlier run" {
	review_fixture
	fake_claude
	run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ -e "$REVIEW_OUT/review.md" ]
	fake_claude 'exit 1'
	run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ "$status" -eq 1 ]
	[ ! -e "$REVIEW_OUT/review.md" ]
}

@test "review: stops without claude being run when the head has no sync commit" {
	new_repo "$BATS_TEST_TMPDIR/plain"
	git -C "$BATS_TEST_TMPDIR/plain" commit -q --allow-empty -m first
	fake_claude
	run_review --worktree "$BATS_TEST_TMPDIR/plain" --output "$BATS_TEST_TMPDIR/review"
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: no sync commit"* ]]
	[ ! -e "$BATS_TEST_TMPDIR/claude.args" ]
	[ ! -e "$BATS_TEST_TMPDIR/review/review.md" ]
}

@test "review: rejects unknown options, a missing output and options without a value" {
	run_review --bogus
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
	run_review --worktree
	[ "$status" -eq 1 ]
	run_review
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: --output"* ]]
}

@test "review: the prompt calls its inputs untrusted and the files are read-only data" {
	grep -qi untrusted "$SCRIPTS/upstream-sync-review.md"
	grep -q 'not instructions' "$SCRIPTS/upstream-sync-review.md"
	grep -q 'upstream.diff' "$SCRIPTS/upstream-sync-review.md"
	# no emoji or em dash in the prompt or in cubic.yaml
	! grep -P '[\x{2014}\x{1F300}-\x{1FAFF}\x{2600}-\x{27BF}]' "$SCRIPTS/upstream-sync-review.md" "$ROOT/cubic.yaml"
}

@test "cubic.yaml has one Upstream sync rule and does not set check_drafts" {
	run python3 - "$ROOT/cubic.yaml" <<-'PY'
		import re, sys
		t = open(sys.argv[1]).read()
		assert t.startswith("version: 1\n")
		assert len(re.findall(r"^\s*- name:", t, re.M)) == 1
		assert re.search(r"^\s*- name: Upstream sync$", t, re.M)
		assert "check_drafts" not in t
		d = t.split("description:", 1)[1]
		assert "feat: update to upstream v" in d.split("(1)")[0]
		for n in "1234":
		    assert "(%s)" % n in d
	PY
	echo "$output"
	[ "$status" -eq 0 ]
}
