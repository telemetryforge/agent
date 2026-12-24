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
	unset GH_REPO
	REAL_GIT=$(command -v git)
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

# Run the script from the downstream clone, keeping stdout and stderr apart. A test of the
# options alone has no clone: bash 5.3 fails `cd ""`, so such a test runs in its own directory.
run_sync() {
	cd "${DOWN:-$BATS_TEST_TMPDIR}" || return 1
	REPO_ROOT=${DOWN:-} run --separate-stderr "$SCRIPTS/sync-upstream.sh" "$@"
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
	# the base as read, so that a stale origin/main shows: this script does not fetch
	local base
	base=$(git -C "$DOWN" log -1 --format='%h, committed %cd' --date=short origin/main)
	[[ "${lines[0]}" == "Base:"*"origin/main at $base"*"git fetch"* ]]
	# The sync is complete: nothing is left to do but the review and publishing
	[[ "$output" == *"review-upstream-sync.sh"* ]]
	[[ "$output" == *"publish-upstream-sync.sh"* ]]
}

# The commands that the script prints, in the order of the procedure, with this run's values
@test "prints complete verify, review, publish and push commands, in order, that run as printed" {
	publish_fixture
	run_sync
	[ "$status" -eq 0 ]
	local out_dir run_commit
	out_dir=$(sed -n 's/^Output: *//p' <<<"$output")
	# This run made its own sync commit: the same tree as the fixture's, but its commit time can differ
	run_commit=$(jq -r .commit "$out_dir/merge.json")
	[ "$(git -C "$DOWN" rev-parse "$run_commit^{tree}")" = "$(git -C "$DOWN" rev-parse "$COMMIT^{tree}")" ]
	[[ "$output" == *"Commit:   $run_commit"* ]]
	local verify review dry publish push
	verify=$(grep -n 'upstream_sync.py verify' <<<"$output" | cut -d: -f1 | head -n1)
	review=$(grep -n 'review-upstream-sync.sh' <<<"$output" | cut -d: -f1 | head -n1)
	dry=$(grep -n 'publish-upstream-sync.sh.*--dry-run' <<<"$output" | cut -d: -f1 | head -n1)
	publish=$(grep -n 'publish-upstream-sync.sh' <<<"$output" | grep -v -e '--dry-run' | cut -d: -f1 | head -n1)
	push=$(grep -n 'git .*push origin' <<<"$output" | cut -d: -f1 | head -n1)
	[ -n "$verify" ] && [ -n "$review" ] && [ -n "$dry" ] && [ -n "$publish" ] && [ -n "$push" ]
	[ "$verify" -lt "$review" ] && [ "$review" -lt "$dry" ] && [ "$dry" -lt "$publish" ] && [ "$publish" -lt "$push" ]
	local line
	line=$(grep 'publish-upstream-sync.sh.*--dry-run' <<<"$output" | head -n1)
	[[ "$line" == *"--branch main"* ]]
	[[ "$line" == *"--version v1.0.1"* ]]
	[[ "$line" == *"--commit $run_commit"* ]]
	[[ "$line" == *"--output"* ]]
	# the printed publish line runs as printed
	cd "$DOWN"
	REPO_ROOT=$DOWN run --separate-stderr bash -c "$line"
	echo "status: $status"
	echo "stdout: $output"
	echo "stderr: $stderr"
	[ "$status" -eq 0 ]
	[[ "$output" == *"Dry run"* ]]
	[ -z "$(git -C "$BARE" for-each-ref "refs/heads/$BRANCH")" ]
}

@test "prints a path with a space so that it can be pasted" {
	publish_fixture
	run_sync --worktree "$BATS_TEST_TMPDIR/a worktree"
	[ "$status" -eq 0 ]
	local line
	line=$(grep 'upstream_sync.py verify' <<<"$output" | head -n1)
	cd "$DOWN"
	run --separate-stderr bash -c "$line"
	echo "stdout: $output"
	echo "stderr: $stderr"
	[[ "$stderr" != *"unrecognized"* ]]
	[[ "$output$stderr" == *"upstream-sync-todo.txt"* ]]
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
	[[ "$output" == *"origin/main at $(git -C "$DOWN" rev-parse --short origin/main)"* ]]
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

@test "leaves a branch that another run created while this one was merging" {
	sync_fixture
	upstream_clean_release
	# A git that creates the sync branch, as a second run would, just before the worktree is added
	mkdir "$BATS_TEST_TMPDIR/bin"
	cat >"$BATS_TEST_TMPDIR/bin/git" <<-SH
		#!/bin/bash
		case " \$* " in
		*" worktree add "*) "$REAL_GIT" -C "$DOWN" branch "$BRANCH" origin/main ;;
		esac
		exec "$REAL_GIT" "\$@"
	SH
	chmod +x "$BATS_TEST_TMPDIR/bin/git"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH" run_sync
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"* ]]
	[ "$(git -C "$DOWN" rev-parse "refs/heads/$BRANCH")" = "$(git -C "$DOWN" rev-parse origin/main)" ]
}

@test "a verify that fails for another reason is an error even with a todo file" {
	sync_fixture
	upstream_conflict_release
	mkdir "$BATS_TEST_TMPDIR/bin"
	printf '#!/bin/bash\ncase " $* " in *" verify "*) echo "ERROR: cannot fetch the tags" >&2; exit 1 ;; esac\nexec %s "$@"\n' \
		"$(command -v python3)" >"$BATS_TEST_TMPDIR/bin/python3"
	chmod +x "$BATS_TEST_TMPDIR/bin/python3"
	PATH="$BATS_TEST_TMPDIR/bin:$PATH" run_sync
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"cannot fetch the tags"* ]]
	[[ "$stderr" == *"other than the todo file"* ]]
	[[ "$output" != *"Next:"* ]]
	# the sync itself is kept
	[ -e "$WT/upstream-sync-todo.txt" ]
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

@test "nothing but the design documents refers to the two replaced sync scripts" {
	local old1="sync-upstream""-patches" old2="create-sync""-pr"
	cd "$ROOT"
	run git grep --untracked -n -e "$old1" -e "$old2" -- scripts .github AGENTS.md README.md testing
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
		${1:-printf 'Inputs read: upstream.diff, report.md\\nthe review\\n'}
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
	[ "$(sed -n 2p "$REVIEW_OUT/review.md")" = "the review" ]
	# the file is readable by others, not only by its creator
	[ "$(stat -c %a "$REVIEW_OUT/review.md" 2>/dev/null || stat -f %Lp "$REVIEW_OUT/review.md")" = 644 ]
	# the exact arguments, in order, with no content of the sync in them; the directory is canonical
	printf '%s\n' -p --restricted --strict-mcp-config --tools "Read,Grep,Glob" --add-dir "$(cd "$REVIEW_OUT" && pwd -P)" \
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
	# no emoji or em dash in the prompt or in cubic.yaml. The weekly update copies only .github/ and
	# scripts/ to the LTS branches, which have no cubic.yaml: there only the prompt is checked.
	local files=("$SCRIPTS/upstream-sync-review.md")
	[ ! -e "$ROOT/cubic.yaml" ] || files+=("$ROOT/cubic.yaml")
	run python3 - "${files[@]}" <<-'PY'
		import re, sys
		bad = re.compile("[\u2014\u2600-\u27bf\U0001f300-\U0001faff]")
		for name in sys.argv[1:]:
		    assert not bad.search(open(name, encoding="utf-8").read()), name
	PY
	[ "$status" -eq 0 ]
}

@test "cubic.yaml has one Upstream sync rule and does not set check_drafts" {
	# Cubic reads cubic.yaml from the default branch only, and the LTS branches do not have it
	[ -e "$ROOT/cubic.yaml" ] || skip "no cubic.yaml in this checkout, as on the LTS branches"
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

# A review whose first line is wrong is kept aside and not accepted
rejected_review() {
	review_fixture
	fake_claude "$1"
	run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*"review.rejected.md"* ]]
	[ ! -e "$REVIEW_OUT/review.md" ]
	[ -s "$REVIEW_OUT/review.rejected.md" ]
}

@test "review: rejects 'Inputs read: none'" {
	rejected_review "printf 'Inputs read: none\\n'"
}

@test "review: rejects an Inputs read line that lacks upstream.diff" {
	rejected_review "printf 'Inputs read: report.md\\nreview\\n'"
}

@test "review: rejects an answer without an Inputs read line" {
	rejected_review "printf 'A fine looking review\\n'"
}

@test "review: a good first line removes an earlier rejected review" {
	review_fixture
	fake_claude "printf 'Inputs read: none\\n'"
	run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ -e "$REVIEW_OUT/review.rejected.md" ]
	fake_claude
	run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ "$status" -eq 0 ]
	[ ! -e "$REVIEW_OUT/review.rejected.md" ]
}

@test "review: accepts the Inputs read line after blank lines and in bold" {
	review_fixture
	fake_claude "printf '\\n  \\n**Inputs read: upstream.diff, report.md**\\nthe review\\n'"
	run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ "$status" -eq 0 ]
	grep -q 'the review' "$REVIEW_OUT/review.md"
	# bold or not, it must still name upstream.diff
	fake_claude "printf '\\n**Inputs read: report.md**\\nreview\\n'"
	run_review --worktree "$WT" --output "$REVIEW_OUT"
	[ "$status" -eq 1 ]
	[ ! -e "$REVIEW_OUT/review.md" ]
	[ -s "$REVIEW_OUT/review.rejected.md" ]
}

@test "review: the prompt treats renames and instructions in the diff or a CLAUDE.md as content" {
	local p=$SCRIPTS/upstream-sync-review.md
	grep -qi 'rename' "$p"
	grep -q 'CLAUDE.md' "$p"
	# the script says that --restricted still loads CLAUDE.md files of the worktree
	sed -n '1,/^SCRIPT_DIR=/p' "$SCRIPTS/review-upstream-sync.sh" | grep -q 'CLAUDE.md'
}

@test "review: refuses an output directory inside the worktree, also through a link" {
	review_fixture
	fake_claude
	run_review --worktree "$WT" --output "$WT/review-out"
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"inside"* ]]
	[ ! -e "$WT/review-out" ]
	[ ! -e "$BATS_TEST_TMPDIR/claude.args" ]
	ln -s "$WT/source" "$BATS_TEST_TMPDIR/link"
	run_review --worktree "$WT" --output "$BATS_TEST_TMPDIR/link"
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"inside"* ]]
	run_review --worktree "$WT" --output "$WT"
	[ "$status" -eq 1 ]
	[ -z "$(git -C "$WT" status --porcelain)" ]
}

@test "review: the prompt asks for the Inputs read line and covers a large diff" {
	local p=$SCRIPTS/upstream-sync-review.md
	grep -q '^Inputs read: ' <(sed 's/^ *//' "$p") || grep -q 'Inputs read: <' "$p"
	grep -q 'Inputs read: none' "$p"
	grep -qi 'large' "$p"
	grep -q 'Grep' "$p"
	grep -qi 'in parts' "$p"
	grep -qi 'did not get to' "$p"
}

# The diff tests: paths that need care, in a base that has them
diff_fixture() {
	sync_fixture
	local d
	mkdir -p "$UPSTREAM/src/dir with space" "$UPSTREAM/bin" "$UPSTREAM/many"
	printf 'a\nb\nc\n' >"$UPSTREAM/src/dir with space/é.c"
	printf '\000\001\002base\n' >"$UPSTREAM/bin/data.bin"
	printf 'del\n' >"$UPSTREAM/src/deleted_by_us.c"
	printf 'old\nname\n' >"$UPSTREAM/src/old_name.c"
	printf 'plain\n' >"$UPSTREAM/src/untouched.c"
	for d in 1 2 3 4 5; do printf 'base\n' >"$UPSTREAM/many/f$d.c"; done
	git -C "$UPSTREAM" add -A -f
	git -C "$UPSTREAM" commit -q -m "more files"
	git -C "$UPSTREAM" tag -f v1.0.0 >/dev/null
	git -C "$UPSTREAM" archive v1.0.0 | tar -x -C "$ORIGIN/source"
	# our changes before the sync: not to untouched.c, a deletion of deleted_by_us.c
	printf 'a\nours\nc\n' >"$ORIGIN/source/src/dir with space/é.c"
	printf '\000\001\002ours\n' >"$ORIGIN/source/bin/data.bin"
	rm "$ORIGIN/source/src/deleted_by_us.c"
	printf 'old\nours\n' >"$ORIGIN/source/src/old_name.c"
	for d in 1 2 3 4 5; do printf 'ours\n' >"$ORIGIN/source/many/f$d.c"; done
	commit_ours "ours before the sync"
	# upstream changes all of them, renames old_name.c, and changes untouched.c
	printf 'a\nb\nc\nd\n' >"$UPSTREAM/src/dir with space/é.c"
	printf '\000\001\002theirs\n' >"$UPSTREAM/bin/data.bin"
	printf 'del2\n' >"$UPSTREAM/src/deleted_by_us.c"
	git -C "$UPSTREAM" mv src/old_name.c src/new_name.c
	printf 'plain2\n' >"$UPSTREAM/src/untouched.c"
	for d in 1 2 3 4 5; do printf 'theirs\n' >"$UPSTREAM/many/f$d.c"; done
	upstream_release v1.0.1
	run_sync
	[ "$status" -eq 0 ]
}

diff_files() {
	run --separate-stderr python3 -B "$SCRIPTS/upstream_sync.py" diff --repo "$WT" --output "$BATS_TEST_TMPDIR/d"
	[ "$status" -eq 0 ]
	sed -n 's/^diff --git a\/\(.*\) b\/.*$/\1/p' "$BATS_TEST_TMPDIR/d/upstream.diff" | sort
}

@test "diff: has exactly the files that upstream changed and our branch had changed, across chunks" {
	diff_fixture
	# a chunk of two paths, so that the seven files need four git calls
	export UPSTREAM_SYNC_DIFF_CHUNK=2
	local got
	got=$(diff_files)
	echo "$got"
	# deleted_by_us.c: upstream changed it and our content (none) differs from the baseline, so it is in.
	# old_name.c is in as upstream's deletion; new_name.c is not, because we have no such path.
	# untouched.c is out: we did not change it.
	[ "$got" = "$(printf '%s\n' bin/data.bin many/f1.c many/f2.c many/f3.c many/f4.c many/f5.c \
		"src/dir with space/é.c" src/deleted_by_us.c src/old_name.c | sort)" ]
	# a path with a space and a non-ASCII name is written as it is, not quoted
	grep -q '^+++ b/src/dir with space/é.c' "$BATS_TEST_TMPDIR/d/upstream.diff"
	grep -q '^Binary files a/bin/data.bin and b/bin/data.bin differ$' "$BATS_TEST_TMPDIR/d/upstream.diff"
	# every file once
	[ "$(sed -n 's/^diff --git a\/\(.*\) b\/.*$/\1/p' "$BATS_TEST_TMPDIR/d/upstream.diff" | sort | uniq -d | wc -l)" -eq 0 ]
}

@test "diff: has a file whose mode alone upstream changed" {
	sync_fixture
	sed -i.bak 's/^5$/ours/' "$ORIGIN/source/src/core.c"
	rm "$ORIGIN/source/src/core.c.bak"
	commit_ours "ours"
	chmod +x "$UPSTREAM/src/core.c"
	upstream_release v1.0.1
	run_sync
	[ "$status" -eq 0 ]
	local got
	got=$(diff_files)
	echo "$got"
	[ "$got" = src/core.c ]
	grep -q '^new mode 100755$' "$BATS_TEST_TMPDIR/d/upstream.diff"
}

@test "diff: a bad chunk size is an error of diff only" {
	diff_fixture
	local value
	for value in abc 0 -1; do
		UPSTREAM_SYNC_DIFF_CHUNK=$value run --separate-stderr python3 -B "$SCRIPTS/upstream_sync.py" diff \
			--repo "$WT" --output "$BATS_TEST_TMPDIR/d"
		echo "$stderr"
		[ "$status" -eq 1 ]
		[[ "$stderr" == "ERROR: UPSTREAM_SYNC_DIFF_CHUNK"* ]]
		[[ "$stderr" != *Traceback* ]]
	done
	UPSTREAM_SYNC_DIFF_CHUNK=abc run --separate-stderr python3 -B "$SCRIPTS/upstream_sync.py" verify --repo "$WT"
	[[ "$stderr" != *Traceback* ]]
	[[ "$stderr" != *UPSTREAM_SYNC_DIFF_CHUNK* ]]
}

@test "diff: gives the same result with the default chunk size" {
	diff_fixture
	diff_files >"$BATS_TEST_TMPDIR/default.list"
	cp "$BATS_TEST_TMPDIR/d/upstream.diff" "$BATS_TEST_TMPDIR/default.diff"
	UPSTREAM_SYNC_DIFF_CHUNK=1 diff_files >"$BATS_TEST_TMPDIR/one.list"
	cmp "$BATS_TEST_TMPDIR/default.list" "$BATS_TEST_TMPDIR/one.list"
	cmp "$BATS_TEST_TMPDIR/default.diff" "$BATS_TEST_TMPDIR/d/upstream.diff"
}

# ---------------------------------------------------------------------------
# publish-upstream-sync.sh and upstream-series-issue.sh

# A gh that records every call in $GH/calls.jsonl (with GH_REPO and the content of any --body-file)
# and answers from the fixture files $GH/prs.json, $GH/issues.json and $GH/labels.json, which it
# updates as GitHub would. Every call fails without GH_REPO, as gh could then pick another remote.
# GH_STUB_DENY lists "group command" pairs, such as "label create", that fail with HTTP 403;
# GH_STUB_FAIL_ONCE names one pair that fails the first time only.
fake_gh() {
	GH=$BATS_TEST_TMPDIR/gh
	mkdir -p "$GH" "$BATS_TEST_TMPDIR/bin"
	echo '[]' >"$GH/prs.json"
	echo '[]' >"$GH/issues.json"
	echo '[{"name": "upstream-sync"}, {"name": "build-packages"}]' >"$GH/labels.json"
	cat >"$BATS_TEST_TMPDIR/bin/gh" <<-STUB
		#!/bin/bash
		exec python3 -B "$BATS_TEST_TMPDIR/gh-stub.py" "$GH" "\$@"
	STUB
	chmod +x "$BATS_TEST_TMPDIR/bin/gh"
	cat >"$BATS_TEST_TMPDIR/gh-stub.py" <<-'PY'
		import json, os, re, sys
		state, args = sys.argv[1], sys.argv[2:]
		def load(name):
		    return json.load(open(os.path.join(state, name + ".json")))
		def save(name, data):
		    json.dump(data, open(os.path.join(state, name + ".json"), "w"), indent=1)
		def opt(name, default=None):
		    return args[args.index(name) + 1] if name in args else default
		def opts(name):
		    return [args[i + 1] for i, a in enumerate(args) if a == name]
		record = {"args": args, "repo": os.environ.get("GH_REPO"), "host": os.environ.get("GH_HOST")}
		if "--body-file" in args:
		    record["body"] = open(opt("--body-file")).read()
		with open(os.path.join(state, "calls.jsonl"), "a") as f:
		    f.write(json.dumps(record) + "\n")
		if not record["repo"]:
		    sys.exit("gh stub: GH_REPO is not set, so gh would guess the repository from the remotes")
		cmd = " ".join(args[:2])
		if cmd in os.environ.get("GH_STUB_DENY", "").split(","):
		    sys.exit("HTTP 403: Resource not accessible by integration")
		once = os.path.join(state, "failed-once")
		if cmd == os.environ.get("GH_STUB_FAIL_ONCE") and not os.path.exists(once):
		    open(once, "w").close()
		    sys.exit("HTTP 502: Bad Gateway")
		prs, issues = load("prs"), load("issues")
		limit = int(opt("--limit", "30"))
		def next_number():
		    return max([p["number"] for p in prs + issues] + [0]) + 1
		def by_number(items, n):
		    return [i for i in items if i["number"] == int(n)][0]
		if cmd == "pr list":
		    want = opt("--state", "open").upper()
		    out = [p for p in prs if (want == "ALL" or p["state"] == want)
		           and opt("--head") in (None, p["headRefName"]) and opt("--base") in (None, p["baseRefName"])]
		    print(json.dumps(out[:limit]))
		elif cmd == "pr create":
		    labels = [l["name"] for l in load("labels")]
		    for label in opts("--label"):
		        if label not in labels:
		            sys.exit(f"could not add label: '{label}' not found")
		    n = next_number()
		    url = f"https://github.com/test/agent/pull/{n}"
		    prs.append({"number": n, "state": "OPEN", "isDraft": "--draft" in args, "url": url,
		                "isCrossRepository": False, "headRefName": opt("--head"), "baseRefName": opt("--base"),
		                "title": opt("--title"), "body": record["body"],
		                "labels": [{"name": l} for l in opts("--label")], "comments": []})
		    save("prs", prs)
		    print(url)
		elif cmd == "pr comment":
		    by_number(prs, args[2])["comments"].append({"body": record["body"]})
		    save("prs", prs)
		elif args[0] == "api" and re.search(r"/git/commits/", args[1]):
		    import subprocess
		    sha = args[1].rsplit("/", 1)[1]
		    proc = subprocess.run(["git", "--git-dir=" + os.environ["GH_STUB_ORIGIN"], "cat-file", "commit", sha],
		                          capture_output=True, text=True)
		    if proc.returncode:
		        sys.exit("HTTP 404: Not Found")
		    head, message = proc.stdout.split("\n\n", 1)
		    tree = [l.split()[1] for l in head.splitlines() if l.startswith("tree ")][0]
		    print(json.dumps({"sha": sha, "tree": {"sha": tree}, "message": message}))
		elif args[0] == "api":
		    m = re.fullmatch(r"repos/[^/]+/[^/]+/issues/([0-9]+)/comments", [a for a in args if a.startswith("repos/")][0])
		    for c in by_number(prs, m.group(1))["comments"]:
		        print(json.dumps(c["body"]))
		elif cmd == "label list":
		    print(json.dumps(load("labels")[:limit]))
		elif cmd == "label create":
		    save("labels", load("labels") + [{"name": args[2]}])
		elif cmd == "issue list":
		    want = opt("--state", "open").upper()
		    out = [i for i in issues if (want == "ALL" or i["state"] == want)
		           and (opt("--label") is None or opt("--label") in [l["name"] for l in i["labels"]])]
		    print(json.dumps(out[:limit]))
		elif cmd == "issue create":
		    n = next_number()
		    issues.append({"number": n, "state": "OPEN", "title": opt("--title"), "body": record["body"],
		                   "labels": [{"name": l} for l in opts("--label")]})
		    save("issues", issues)
		    print(f"https://github.com/test/agent/issues/{n}")
		elif cmd == "issue edit":
		    by_number(issues, args[2])["body"] = record["body"]
		    save("issues", issues)
		elif cmd == "issue reopen":
		    by_number(issues, args[2])["state"] = "OPEN"
		    save("issues", issues)
		else:
		    sys.exit("gh stub: unknown command " + cmd)
	PY
	PATH=$BATS_TEST_TMPDIR/bin:$PATH
}

# The gh calls as "group command" lines, in order; "api" for an API call
gh_calls() {
	python3 -c 'import json, sys
for line in open(sys.argv[1]):
    args = json.loads(line)["args"]
    print("api" if args[0] == "api" else " ".join(args[:2]))' "$GH/calls.jsonl" 2>/dev/null || true
}

# Fail if gh saw any call that writes; an API call reads only without a method or fields
only_gh_reads() {
	local writes
	writes=$(python3 -c 'import json, sys
reads = {"pr list", "pr view", "issue list", "issue view", "label list"}
for line in open(sys.argv[1]):
    args = json.loads(line)["args"]
    if args[0] == "api":
        if not set(args) & {"-X", "--method", "-f", "-F", "--field", "--raw-field", "--input"}:
            continue
    elif " ".join(args[:2]) in reads:
        continue
    print(" ".join(args))' "$GH/calls.jsonl" 2>/dev/null || true)
	echo "write calls: $writes"
	[ -z "$writes" ]
}

# Fail unless every gh call was for the repository given
gh_repo_was() {
	local others
	others=$(python3 -c 'import json, sys
for line in open(sys.argv[1]):
    r = json.loads(line)
    if r["repo"] != sys.argv[2]:
        print(r["repo"], " ".join(r["args"]))' "$GH/calls.jsonl" "$1")
	echo "other repositories: $others"
	[ -s "$GH/calls.jsonl" ] && [ -z "$others" ]
}

# Add a PR to the gh fixture: number state head base [comment body]. CROSS=true makes it a fork's PR.
add_pr() {
	CROSS=${CROSS:-false} python3 - "$GH/prs.json" "$@" <<-'PY'
		import json, os, sys
		path, n, state, head, base = sys.argv[1:6]
		prs = json.load(open(path))
		prs.append({"number": int(n), "state": state, "isDraft": True, "headRefName": head, "baseRefName": base,
		            "isCrossRepository": os.environ["CROSS"] == "true",
		            "title": "x", "body": "", "labels": [], "url": "https://github.com/test/agent/pull/" + n,
		            "comments": [{"body": b} for b in sys.argv[6:]]})
		json.dump(prs, open(path, "w"))
	PY
}

# The comments of a PR in the gh fixture, separated by lines of ---
pr_comments() {
	python3 -c 'import json, sys
for p in json.load(open(sys.argv[1])):
    if p["number"] == int(sys.argv[2]):
        print("\n---\n".join(c["body"] for c in p["comments"]))' "$GH/prs.json" "$1"
}

# Point origin of the clone at a GitHub URL. A git wrapper sends push and ls-remote to the bare
# repository instead, while the configuration, and so "git remote get-url", keeps the GitHub URL.
# It also logs every push.
github_origin() {
	git -C "$DOWN" remote set-url origin "$1"
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	cat >"$BATS_TEST_TMPDIR/bin/git" <<-STUB
		#!/bin/bash
		real=$REAL_GIT
		case \${1:-} in
		push | ls-remote)
			[ "\$1" != push ] || echo "\$*" >>"$BATS_TEST_TMPDIR/push.log"
			url=\$("\$real" config --get remote.origin.url)
			exec "\$real" -c "url.$BARE.insteadOf=\$url" "\$@"
			;;
		esac
		exec "\$real" "\$@"
	STUB
	chmod +x "$BATS_TEST_TMPDIR/bin/git"
	PATH=$BATS_TEST_TMPDIR/bin:$PATH
}

# Everything of the clone that a publish must not change: refs, FETCH_HEAD and local config
local_state() {
	git -C "$DOWN" for-each-ref --format='%(refname) %(objectname)'
	cat "$DOWN/.git/FETCH_HEAD" 2>/dev/null || echo "no FETCH_HEAD"
	git -C "$DOWN" config --local --list
}

# A sync ready to publish: origin is https://github.com/test/agent.git, reached as a bare repository,
# and the clone also has an upstream remote for fluent/fluent-bit, as maintainers' clones do. The sync
# commit exists in the clone and its merge.json is in $OUT. Upstream v1.0.1 has a conflict.
publish_fixture() {
	sync_fixture
	upstream_conflict_release
	BARE=$BATS_TEST_TMPDIR/bare.git
	git clone -q --bare "$ORIGIN" "$BARE"
	git -C "$DOWN" remote add upstream https://github.com/fluent/fluent-bit.git
	git -C "$DOWN" remote set-url origin "$BARE"
	git -C "$DOWN" fetch -q origin
	rm -f "$DOWN/.git/FETCH_HEAD"
	github_origin https://github.com/test/agent.git
	export GH_STUB_ORIGIN=$BARE
	OUT=$BATS_TEST_TMPDIR/out
	python3 -B "$SCRIPTS/upstream_sync.py" merge --repo "$DOWN" --upstream "$UPSTREAM" --branch main \
		--version v1.0.1 --output "$OUT" >/dev/null
	COMMIT=$(jq -r .commit "$OUT/merge.json")
	fake_gh
}

run_publish() {
	cd "$DOWN" || return 1
	REPO_ROOT=$DOWN run --separate-stderr "$SCRIPTS/publish-upstream-sync.sh" --branch main --version v1.0.1 \
		--commit "$COMMIT" --output "$OUT" "$@"
	echo "status: $status"
	echo "stdout: $output"
	echo "stderr: $stderr"
	echo "gh: $(gh_calls | tr '\n' ';')"
}

# The PR that pr create made, as JSON
created_pr() {
	jq -c '[.[] | select(.headRefName == "'"$BRANCH"'" and .isCrossRepository == false)][0]' "$GH/prs.json"
}

pr_creates() {
	gh_calls | grep -c '^pr create' || true
}

@test "publish: pushes the commit and opens a draft PR with the title, base and labels" {
	publish_fixture
	run_publish
	[ "$status" -eq 0 ]
	[ "$(git -C "$BARE" rev-parse "refs/heads/$BRANCH")" = "$COMMIT" ]
	local pr
	pr=$(created_pr)
	[ "$(jq -r .title <<<"$pr")" = "feat: update to upstream v1.0.1" ]
	[ "$(jq -r .baseRefName <<<"$pr")" = main ]
	[ "$(jq -r .isDraft <<<"$pr")" = true ]
	[ "$(jq -c '[.labels[].name]' <<<"$pr")" = '["upstream-sync","build-packages"]' ]
	[[ "$(jq -r .body <<<"$pr")" == *'`source/src/core.c`'* ]]
	[[ "$(jq -r .body <<<"$pr")" == *"compare/v1.0.0...v1.0.1"* ]]
	# the body went through a file and is kept in the output directory
	[ "$(jq -r .body <<<"$pr")" = "$(cat "$OUT/pr-body.md")" ]
	[[ "$output" == *"https://github.com/test/agent/pull/"* ]]
	# the body is never on a command line
	[ -z "$(jq -r 'select(.args | index("--body")) | .args | join(" ")' "$GH/calls.jsonl")" ]
	# every gh call was for origin's repository, not for the upstream remote
	gh_repo_was test/agent
}

@test "publish: links the workflow run as the report when run in a workflow" {
	publish_fixture
	GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=test/agent GITHUB_RUN_ID=42 run_publish
	[ "$status" -eq 0 ]
	[[ "$(jq -r .body <<<"$(created_pr)")" == *"https://github.com/test/agent/actions/runs/42"* ]]
}

@test "lib: reads owner/repo from each form of a GitHub URL" {
	# shellcheck source=../upstream-sync-lib.sh
	source "$SCRIPTS/upstream-sync-lib.sh"
	local url
	for url in https://github.com/test/agent.git https://github.com/test/agent https://github.com/test/agent/ \
		https://user@github.com/test/agent.git git@github.com:test/agent.git git@github.com:test/agent \
		ssh://git@github.com/test/agent.git ssh://git@github.com:22/test/agent; do
		[ "$(github_repo_of_url "$url")" = test/agent ] || {
			echo "failed for $url"
			return 1
		}
	done
	run github_repo_of_url https://gitlab.com/test/agent.git
	[ "$status" -ne 0 ]
	run github_repo_of_url /tmp/repo.git
	[ "$status" -ne 0 ]
}

@test "publish: uses origin's repository given as ssh, and an explicit GH_REPO" {
	publish_fixture
	github_origin git@github.com:test/agent
	run_publish --dry-run
	[ "$status" -eq 0 ]
	[[ "$output" == *"Repository: test/agent"* ]]
	gh_repo_was test/agent
	rm "$GH/calls.jsonl"
	GH_REPO=test/agent.git run_publish --dry-run
	[ "$status" -eq 0 ]
	gh_repo_was test/agent
}

@test "publish: pins GH_HOST to github.com for a github.com origin, also with GH_REPO set" {
	publish_fixture
	GH_HOST=ghe.example.com run_publish --dry-run
	[ "$status" -eq 0 ]
	[ -z "$(jq -r 'select(.host != "github.com") | .args | join(" ")' "$GH/calls.jsonl")" ]
	rm "$GH/calls.jsonl"
	GH_HOST=ghe.example.com GH_REPO=test/agent run_publish --dry-run
	[ "$status" -eq 0 ]
	[ -s "$GH/calls.jsonl" ]
	[ -z "$(jq -r 'select(.host != "github.com") | .args | join(" ")' "$GH/calls.jsonl")" ]
}

@test "publish: checks every push URL of origin, not only the first" {
	publish_fixture
	git -C "$DOWN" config --add remote.origin.pushurl https://github.com/test/agent.git
	git -C "$DOWN" config --add remote.origin.pushurl https://github.com/other/agent.git
	run_publish
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"other/agent"* ]]
	[ ! -e "$BATS_TEST_TMPDIR/push.log" ]
	only_gh_reads
}

@test "publish: refuses to push anywhere but the repository of GH_REPO, before any write" {
	publish_fixture
	GH_REPO=other/fork run_publish
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"other/fork"* ]]
	git -C "$DOWN" config remote.origin.pushurl https://github.com/other/agent.git
	run_publish
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"other/agent"* ]]
	git -C "$DOWN" config --unset remote.origin.pushurl
	git -C "$DOWN" config url.https://github.com/other/x.git.pushInsteadOf https://github.com/test/agent.git
	run_publish
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"push"* ]]
	[ ! -e "$BATS_TEST_TMPDIR/push.log" ]
	only_gh_reads
}

@test "publish: refuses fluent/fluent-bit, an origin it cannot read and a bad GH_REPO, before any gh call" {
	publish_fixture
	github_origin git@github.com:fluent/fluent-bit.git
	run_publish --dry-run
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"fluent/fluent-bit"* ]]
	github_origin https://github.com/test/agent.git
	GH_REPO=Fluent/Fluent-Bit run_publish --dry-run
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"fluent/fluent-bit"* ]]
	GH_REPO=fluent/fluent-bit.git run_publish --dry-run
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"fluent/fluent-bit"* ]]
	GH_REPO='test/agent; x' run_publish --dry-run
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR: GH_REPO"* ]]
	git -C "$DOWN" remote set-url origin "$BARE"
	run_publish --dry-run
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"origin"* ]]
	[ ! -e "$GH/calls.jsonl" ]
}

@test "publish: scheduled does nothing when the branch and its PR exist" {
	publish_fixture
	git -C "$BARE" branch "$BRANCH" main
	add_pr 3 OPEN "$BRANCH" main
	local before
	before=$(refs "$BARE")
	run_publish --scheduled
	[ "$status" -eq 0 ]
	[[ "$output" == *"Nothing to do"*"#3"* ]]
	[ "$(refs "$BARE")" = "$before" ]
	only_gh_reads
}

@test "publish: scheduled does nothing when an open or a closed PR exists for the version" {
	publish_fixture
	local state
	for state in OPEN CLOSED MERGED; do
		echo '[]' >"$GH/prs.json"
		add_pr 3 "$state" "$BRANCH" main
		run_publish --scheduled
		[ "$status" -eq 0 ]
		[[ "$output" == *"#3"* ]]
		[ -z "$(refs "$BARE" | grep "$BRANCH")" ]
		only_gh_reads
	done
}

@test "publish: a manual run stops on an open PR, or a branch whose PR was closed" {
	publish_fixture
	add_pr 3 OPEN "$BRANCH" main
	run_publish
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"#3"* ]]
	only_gh_reads
	echo '[]' >"$GH/prs.json"
	add_pr 3 CLOSED "$BRANCH" main
	git -C "$BARE" branch "$BRANCH" main
	run_publish
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"$BRANCH"*"#3"* ]]
	only_gh_reads
}

@test "publish: a manual run publishes again after a closed PR" {
	publish_fixture
	add_pr 3 CLOSED "$BRANCH" main
	run_publish
	[ "$status" -eq 0 ]
	[ "$(git -C "$BARE" rev-parse "refs/heads/$BRANCH")" = "$COMMIT" ]
	[ "$(jq -r .state <<<"$(jq -c '[.[] | select(.number != 3)][0]' "$GH/prs.json")")" = OPEN ]
}

@test "publish: a failed PR creation is retried for the pushed branch, without a second push" {
	publish_fixture
	GH_STUB_FAIL_ONCE="pr create" run_publish --scheduled
	[ "$status" -eq 1 ]
	local before
	before=$(local_state)
	[ "$(git -C "$BARE" rev-parse "refs/heads/$BRANCH")" = "$COMMIT" ]
	# the hint opens the PR as the script would, with the labels, and promises no later run
	[[ "$stderr" == *"gh pr create --draft"*"--label upstream-sync --label build-packages"* ]]
	[[ "$stderr" != *"The next run opens it"* ]]
	run_publish --scheduled
	[ "$status" -eq 0 ]
	[[ "$output" == *"already on origin"* ]]
	[ "$(grep -c . "$BATS_TEST_TMPDIR/push.log")" -eq 1 ]
	[ "$(pr_creates)" -eq 2 ]
	[ "$(jq -r .title <<<"$(created_pr)")" = "feat: update to upstream v1.0.1" ]
	[ "$(local_state)" = "$before" ]
}

@test "publish: a pushed branch whose PR failed is an error for a scheduled run once the base moved" {
	publish_fixture
	GH_STUB_FAIL_ONCE="pr create" run_publish --scheduled
	[ "$status" -eq 1 ]
	[ "$(git -C "$BARE" rev-parse "refs/heads/$BRANCH")" = "$COMMIT" ]
	# main moves on: the next scheduled run makes another sync commit of the same version
	local work=$BATS_TEST_TMPDIR/work
	git clone -q "$BARE" "$work"
	git -C "$work" -c user.name=Other -c user.email=other@example.com -c commit.gpgsign=false \
		commit -q --allow-empty -m "later change"
	echo later >"$work/later.txt"
	git -C "$work" add later.txt
	git -C "$work" -c user.name=Other -c user.email=other@example.com -c commit.gpgsign=false \
		commit -q -m "later file"
	git -C "$work" push -q origin main
	git -C "$DOWN" fetch -q "$BARE" "+refs/heads/main:refs/remotes/origin/main"
	python3 -B "$SCRIPTS/upstream_sync.py" merge --repo "$DOWN" --upstream "$UPSTREAM" --branch main \
		--version v1.0.1 --output "$OUT" >/dev/null
	COMMIT=$(jq -r .commit "$OUT/merge.json")
	run_publish --scheduled
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"$BRANCH"*"no PR"* ]]
	[[ "$stderr" == *"gh pr create --draft --base 'main' --head '$BRANCH'"*"delete the branch"* ]]
	[ "$(pr_creates)" -eq 1 ]
	[ "$(grep -c . "$BATS_TEST_TMPDIR/push.log")" -eq 1 ]
}

# Put a commit on the sync branch of origin
origin_branch() {
	git -C "$BARE" update-ref "refs/heads/$BRANCH" "$1"
}

# Copy the sync commit and its objects into the bare origin, without any ref
objects_to_bare() {
	printf '%s\n' "$COMMIT" | git -C "$DOWN" pack-objects --revs --stdout -q | git -C "$BARE" unpack-objects -q
}

# A commit in the bare origin with this tree, parent and message
bare_commit() {
	git -C "$BARE" -c commit.gpgsign=false -c user.name=Other -c user.email=other@example.com \
		commit-tree -p "$2" -m "$3" "$1"
}

@test "publish: adopts the leftover of a failed publish of the same sync from another run" {
	publish_fixture
	# another run made the same sync: same tree and title, another SHA
	objects_to_bare
	local other
	other=$(GIT_COMMITTER_DATE="2001-01-01T00:00:00Z" bare_commit "$COMMIT^{tree}" "$COMMIT^" "feat: update to upstream v1.0.1")
	origin_branch "$other"
	local before
	before=$(local_state)
	run_publish
	[ "$status" -eq 0 ]
	[[ "$output" == *"already on origin"* ]]
	[ ! -e "$BATS_TEST_TMPDIR/push.log" ]
	[ "$(git -C "$BARE" rev-parse "refs/heads/$BRANCH")" = "$other" ]
	[ "$(jq -r .title <<<"$(created_pr)")" = "feat: update to upstream v1.0.1" ]
	[ "$(local_state)" = "$before" ]
}

@test "publish: leaves alone a sync branch with a commit on top" {
	publish_fixture
	objects_to_bare
	local fix before
	fix=$(bare_commit "$COMMIT^{tree}" "$COMMIT" "fix(sync): resolve the conflict")
	origin_branch "$fix"
	before=$(local_state)
	# a scheduled run fails too, so that a branch without a PR does not stall unnoticed
	run_publish --scheduled
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"$BRANCH"*"other content"*"no PR"* ]]
	[[ "$stderr" == *"gh pr create --draft --base 'main' --head '$BRANCH'"*"delete the branch"* ]]
	only_gh_reads
	run_publish
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"$BRANCH"*"other content"* ]]
	only_gh_reads
	[ "$(git -C "$BARE" rev-parse "refs/heads/$BRANCH")" = "$fix" ]
	[ ! -e "$BATS_TEST_TMPDIR/push.log" ]
	[ "$(local_state)" = "$before" ]
}

@test "publish: leaves alone an unrelated branch with the sync branch name, and fails" {
	publish_fixture
	origin_branch "$(git -C "$BARE" rev-parse main)"
	local before
	before=$(local_state)
	run_publish --scheduled
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"$BRANCH"*"other content"* ]]
	only_gh_reads
	[ ! -e "$BATS_TEST_TMPDIR/push.log" ]
	[ "$(local_state)" = "$before" ]
}

@test "publish: a merged PR is reported as merged" {
	publish_fixture
	add_pr 3 MERGED "$BRANCH" main
	run_publish --scheduled
	[ "$status" -eq 0 ]
	[[ "$output" == *"#3"*"merged"* ]]
	[[ "$output" != *"closed"* ]]
}

@test "publish: a manual run after the PR of the version was merged is an error and publishes nothing" {
	publish_fixture
	add_pr 3 MERGED "$BRANCH" main
	run_publish
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"#3"*"merged"* ]]
	[ -z "$(refs "$BARE" | grep "$BRANCH")" ]
	[ ! -e "$BATS_TEST_TMPDIR/push.log" ]
	only_gh_reads
}

@test "publish: scheduled, an older open PR of the series gets one comment per new version, and no PR or push" {
	publish_fixture
	add_pr 3 OPEN sync/upstream-main-v1.0.0 main
	add_pr 4 OPEN sync/upstream-main-v1.1.0 main
	add_pr 5 OPEN sync/upstream-release-1.0-lts-v1.0.0 release/1.0-lts
	local before
	before=$(refs "$BARE")
	run_publish --scheduled
	[ "$status" -eq 0 ]
	[[ "$output" == *"#3"* ]]
	[ "$(refs "$BARE")" = "$before" ]
	[ "$(pr_creates)" -eq 0 ]
	local comments
	comments=$(pr_comments 3)
	[[ "$comments" == "<!-- upstream-sync-newer: v1.0.1 -->"* ]]
	[[ "$comments" == *"v1.0.1"*"close"* ]]
	[[ "$comments" == *"scripts/sync-upstream.sh --branch main --version v1.0.1"* ]]
	# merging this PR unblocks the newer version too, and publishing is named with its arguments
	[[ "$comments" == *"Merging or closing this PR"*"v1.0.1"* ]]
	[[ "$comments" == *"publish-upstream-sync.sh --branch main --version v1.0.1 --commit "*" --output "* ]]
	# another series and another base branch are left alone
	[ -z "$(pr_comments 4)" ]
	[ -z "$(pr_comments 5)" ]
	run_publish --scheduled
	[ "$status" -eq 0 ]
	[ "$(pr_comments 3)" = "$comments" ]
	[ "$(gh_calls | grep -c '^pr comment')" -eq 1 ]
}

@test "publish: an older PR that has the marker already gets no comment" {
	publish_fixture
	add_pr 3 OPEN sync/upstream-main-v1.0.0 main $'Some text\n<!-- upstream-sync-newer: v1.0.1 -->'
	run_publish --scheduled
	[ "$status" -eq 0 ]
	only_gh_reads
	[ "$(gh_calls | grep -c '^api')" -eq 1 ]
}

@test "publish: a manual run stops on an older open PR of the series, without a comment" {
	publish_fixture
	add_pr 3 OPEN sync/upstream-main-v1.0.0 main
	run_publish
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"#3"* ]]
	only_gh_reads
	[ -z "$(refs "$BARE" | grep "$BRANCH")" ]
}

@test "publish: an open PR of another series does not block" {
	publish_fixture
	add_pr 4 OPEN sync/upstream-main-v1.1.0 main
	run_publish --scheduled
	[ "$status" -eq 0 ]
	[ "$(jq -r .title <<<"$(created_pr)")" = "feat: update to upstream v1.0.1" ]
}

@test "publish: PRs from forks with our branch names are ignored" {
	publish_fixture
	CROSS=true add_pr 3 OPEN "$BRANCH" main
	CROSS=true add_pr 4 CLOSED "$BRANCH" main
	CROSS=true add_pr 5 OPEN sync/upstream-main-v1.0.0 main
	run_publish --scheduled
	[ "$status" -eq 0 ]
	[ "$(git -C "$BARE" rev-parse "refs/heads/$BRANCH")" = "$COMMIT" ]
	[ "$(jq -r .title <<<"$(created_pr)")" = "feat: update to upstream v1.0.1" ]
	[ -z "$(pr_comments 5)" ]
}

@test "publish: a PR list as long as its limit is an error, not a silently cut list" {
	publish_fixture
	add_pr 3 OPEN x main
	add_pr 4 OPEN y main
	add_pr 5 OPEN z main
	UPSTREAM_SYNC_GH_LIMIT=3 run_publish --scheduled
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*"limit"* ]]
	[ "$(pr_creates)" -eq 0 ]
	UPSTREAM_SYNC_GH_LIMIT=4 run_publish --scheduled
	[ "$status" -eq 0 ]
	[ "$(pr_creates)" -eq 1 ]
}

@test "publish: a rejected push fails with status 1, is not forced, and opens no PR" {
	publish_fixture
	printf '#!/bin/sh\necho "rejected by hook" >&2\nexit 1\n' >"$BARE/hooks/pre-receive"
	chmod +x "$BARE/hooks/pre-receive"
	git -C "$BARE" config core.hooksPath "$BARE/hooks"
	run_publish
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*"push"* ]]
	[ "$(wc -l <"$BATS_TEST_TMPDIR/push.log")" -eq 1 ]
	! grep -qE -- '--force|\+' "$BATS_TEST_TMPDIR/push.log"
	grep -qF "origin $COMMIT:refs/heads/$BRANCH" "$BATS_TEST_TMPDIR/push.log"
	[ "$(pr_creates)" -eq 0 ]
	[ -z "$(refs "$BARE" | grep "$BRANCH")" ]
}

@test "publish: a dry run prints the repository, the plan and the body and makes no write call" {
	publish_fixture
	echo '[]' >"$GH/labels.json"
	local before
	before=$(refs "$BARE")
	run_publish --dry-run
	[ "$status" -eq 0 ]
	[[ "$output" == *"Repository: test/agent"* ]]
	[[ "$output" == *"feat: update to upstream v1.0.1"* ]]
	[[ "$output" == *'`source/src/core.c`'* ]]
	[[ "$output" == *"upstream-sync"* ]]
	[ "$(refs "$BARE")" = "$before" ]
	only_gh_reads
	# also when it would comment on an older PR
	add_pr 3 OPEN sync/upstream-main-v1.0.0 main
	run_publish --dry-run --scheduled
	[ "$status" -eq 0 ]
	[[ "$output" == *"Would comment on PR #3"* ]]
	only_gh_reads
	[ -z "$(pr_comments 3)" ]
}

@test "publish: creates a missing label" {
	publish_fixture
	echo '[{"name": "build-packages"}]' >"$GH/labels.json"
	run_publish
	[ "$status" -eq 0 ]
	[ "$(jq -c '[.labels[].name]' <<<"$(created_pr)")" = '["upstream-sync","build-packages"]' ]
}

@test "publish: goes on without a missing label that it cannot create" {
	publish_fixture
	echo '[{"name": "build-packages"}]' >"$GH/labels.json"
	GH_STUB_DENY="label create" run_publish
	[ "$status" -eq 0 ]
	[[ "$stderr" == *"WARNING:"*"upstream-sync"* ]]
	[ "$(jq -c '[.labels[].name]' <<<"$(created_pr)")" = '["build-packages"]' ]
}

@test "publish: refuses a commit that is not the sync of the version" {
	publish_fixture
	COMMIT=$(git -C "$DOWN" rev-parse origin/main)
	run_publish
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
	[ ! -e "$GH/calls.jsonl" ]
}

@test "publish: rejects bad options" {
	fake_gh
	run --separate-stderr "$SCRIPTS/publish-upstream-sync.sh" --branch main --version 'v1.0.1;x' --commit abc --output x
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
	run --separate-stderr "$SCRIPTS/publish-upstream-sync.sh" --branch main --version v1.0.1
	[ "$status" -eq 1 ]
	run --separate-stderr "$SCRIPTS/publish-upstream-sync.sh" --bogus
	[ "$status" -eq 1 ]
	[ ! -e "$GH/calls.jsonl" ]
}

# One later series with two fixes in plugins; the downstream origin is https://github.com/test/agent.git
issue_fixture() {
	new_upstream v1.0.0
	mkdir -p "$UPSTREAM/plugins/x" "$UPSTREAM/documentation"
	echo 1 >"$UPSTREAM/plugins/x/x.c"
	git -C "$UPSTREAM" add -A
	git -C "$UPSTREAM" commit -q -m "in_tail: fix crash for @someone"
	echo 1 >"$UPSTREAM/documentation/x.md"
	git -C "$UPSTREAM" add -A
	git -C "$UPSTREAM" commit -q -m "docs: update"
	upstream_release v1.1.0
	new_downstream release/1.0-lts:1.0:v1.0.0
	git -C "$DOWN" remote set-url origin https://github.com/test/agent.git
	git -C "$DOWN" config "url.$BATS_TEST_TMPDIR/origin.insteadOf" https://github.com/test/agent.git
	git -C "$DOWN" remote add upstream https://github.com/fluent/fluent-bit.git
	CHECK=$BATS_TEST_TMPDIR/check.json
	check_with v1.1.0
	fake_gh
}

# Write the check output with these newer series for the LTS branch
check_with() {
	local list
	list=$(printf '"%s", ' "$@")
	cat >"$CHECK" <<-JSON
		[{"branch": "release/1.0-lts", "series": "1.0", "baseline": "v1.0.0", "target": null,
		  "newer_series": [${list%, }], "series_change": false}]
	JSON
}

# An upstream release in plugins/x
upstream_fix_release() {
	echo "$1" >>"$UPSTREAM/plugins/x/x.c"
	git -C "$UPSTREAM" add -A
	git -C "$UPSTREAM" commit -q -m "$1"
	upstream_release "$2"
}

run_issue() {
	cd "$DOWN" || return 1
	REPO_ROOT=$DOWN run --separate-stderr "$SCRIPTS/upstream-series-issue.sh" --check "$CHECK" "$@"
	echo "status: $status"
	echo "stdout: $output"
	echo "stderr: $stderr"
	echo "gh: $(gh_calls | tr '\n' ';')"
}

issue_field() {
	jq -r ".[0].$1" "$GH/issues.json"
}

close_issue() {
	python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); d[0]["state"] = "CLOSED"; json.dump(d, open(sys.argv[1], "w"))' "$GH/issues.json"
}

@test "issue: creates the issue with its title and label, in origin's repository" {
	issue_fixture
	run_issue
	[ "$status" -eq 0 ]
	[ "$(jq length "$GH/issues.json")" -eq 1 ]
	[ "$(issue_field title)" = "Newer upstream Fluent Bit releases" ]
	[ "$(jq -c '[.[0].labels[].name]' "$GH/issues.json")" = '["upstream-sync"]' ]
	[[ "$(issue_field body)" == *"v1.1.0"* ]]
	[[ "$(issue_field body)" == *'`@someone`'* ]]
	[[ "$(issue_field body)" != *"docs: update"* ]]
	gh_repo_was test/agent
}

@test "issue: refuses fluent/fluent-bit before any gh call" {
	issue_fixture
	git -C "$DOWN" remote set-url origin git@github.com:fluent/fluent-bit.git
	run_issue --dry-run
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"fluent/fluent-bit"* ]]
	[ ! -e "$GH/calls.jsonl" ]
}

@test "issue: updates the issue in place, and a second run changes nothing" {
	issue_fixture
	run_issue
	upstream_fix_release "out_http: fix leak" v1.1.1
	check_with v1.1.1
	run_issue
	[ "$status" -eq 0 ]
	[ "$(jq length "$GH/issues.json")" -eq 1 ]
	[[ "$(issue_field body)" == *'out\_http: fix leak'* ]]
	[ "$(gh_calls | grep -c '^issue edit')" -eq 1 ]
	run_issue
	[ "$status" -eq 0 ]
	[ "$(gh_calls | grep -c '^issue edit')" -eq 1 ]
	[ "$(gh_calls | grep -c '^issue create')" -eq 1 ]
}

@test "issue: a closed issue is not reopened for a patch release, and is for a new series, before its edit" {
	issue_fixture
	run_issue
	close_issue
	upstream_fix_release "out_http: fix leak" v1.1.1
	check_with v1.1.1
	run_issue
	[ "$status" -eq 0 ]
	[ "$(issue_field state)" = CLOSED ]
	[[ "$(issue_field body)" == *'out\_http: fix leak'* ]]
	[ "$(gh_calls | grep -c '^issue reopen')" -eq 0 ]
	upstream_fix_release "out_s3: fix crash" v2.0.0
	check_with v1.1.1 v2.0.0
	run_issue
	[ "$status" -eq 0 ]
	[ "$(issue_field state)" = OPEN ]
	[ "$(jq length "$GH/issues.json")" -eq 1 ]
	# reopened first, so that a failed edit cannot lose the reopening
	[ "$(gh_calls | grep -E '^issue (reopen|edit)' | tail -2 | tr '\n' ';')" = "issue reopen;issue edit;" ]
}

@test "issue: no newer series creates nothing" {
	issue_fixture
	check_with
	sed -i.bak 's/\[""\]/[]/' "$CHECK"
	run_issue
	[ "$status" -eq 0 ]
	[[ "$output" == *"No newer"* ]]
	only_gh_reads
	[ "$(jq length "$GH/issues.json")" -eq 0 ]
}

@test "issue: a dry run prints the repository and the body and makes no write call" {
	issue_fixture
	echo '[]' >"$GH/labels.json"
	run_issue --dry-run
	[ "$status" -eq 0 ]
	[[ "$output" == *"Repository: test/agent"* ]]
	[[ "$output" == *"Newer upstream Fluent Bit releases"* ]]
	[[ "$output" == *"<!-- upstream-sync-issue series: 1.1 -->"* ]]
	only_gh_reads
}

@test "issue: fails without creating an issue when its label is missing and cannot be created" {
	issue_fixture
	echo '[]' >"$GH/labels.json"
	GH_STUB_DENY="label create" run_issue
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR: label upstream-sync"* ]]
	[ "$(jq length "$GH/issues.json")" -eq 0 ]
}

@test "issue: a failing gh read is an error" {
	issue_fixture
	GH_STUB_DENY="issue list" run_issue
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"* ]]
	[ "$(jq length "$GH/issues.json")" -eq 0 ]
}

@test "upstream sync scripts: only publish, issue and the lib use gh" {
	cd "$ROOT"
	run git grep --untracked -lE '(^|[^[:alnum:]_./-])gh (pr|issue|label|api|release|repo|run|auth)' -- \
		'scripts/*upstream*.sh' 'scripts/upstream-sync-*' 'scripts/upstream_sync.py'
	echo "$output"
	[ "$(printf '%s\n' "$output" | sort)" = "$(printf '%s\n' scripts/publish-upstream-sync.sh \
		scripts/upstream-series-issue.sh scripts/upstream-sync-lib.sh)" ]
	# the scripts without a login call none of the lib's gh functions
	run grep -nE 'use_our_github_repo|our_prs|label_names|create_sync_label' "$SCRIPTS/sync-upstream.sh" \
		"$SCRIPTS/review-upstream-sync.sh" "$SCRIPTS/ci-upstream-sync.sh"
	[ "$status" -eq 1 ]
}

# ---------------------------------------------------------------------------
# ci-upstream-sync.sh: the steps of the workflows that have logic

run_ci() {
	REPO_ROOT=${CI_REPO:-$DOWN} run --separate-stderr "$SCRIPTS/ci-upstream-sync.sh" "$@"
	echo "status: $status"
	echo "stdout: $output"
	echo "stderr: $stderr"
}

# A sync commit of v1.0.1 in the clone, as the merge job leaves it, and a second full clone of
# origin, as the publish job checks it out. The merge job's files are in $OUT.
# Arguments: a function that makes the upstream release, its version, and more merge options.
ci_fixture() {
	local release=${1:-upstream_clean_release}
	CI_VERSION=${2:-v1.0.1}
	sync_fixture
	"$release"
	OUT=$BATS_TEST_TMPDIR/out
	python3 -B "$SCRIPTS/upstream_sync.py" merge --repo "$DOWN" --upstream "$UPSTREAM" --branch main \
		--version "$CI_VERSION" --output "$OUT" "${@:3}" >/dev/null
	COMMIT=$(jq -r .commit "$OUT/merge.json")
	PARENT=$(git -C "$DOWN" rev-parse origin/main)
	RECV=$BATS_TEST_TMPDIR/recv
	git clone -q "$ORIGIN" "$RECV"
}

# Write a bundle by hand from the clone, with a temporary ref for each commit given: the first
# as the ref that the script uses, the others as refs/test/cN
raw_bundle() {
	local file=$1 i=0 commit ref refs=()
	shift
	for commit in "$@"; do
		i=$((i + 1))
		ref=refs/test/c$i
		[ "$i" -gt 1 ] || ref=refs/upstream-sync/commit
		git -C "$DOWN" update-ref "$ref" "$commit"
		refs+=("$ref")
	done
	git -C "$DOWN" bundle create -q "$file" "${refs[@]}" "^$PARENT"
	for ref in "${refs[@]}"; do
		git -C "$DOWN" update-ref -d "$ref"
	done
}

# A commit on top of a parent in the clone, with a title and the tree of the sync commit
commit_with() {
	local title=$1
	shift
	git -C "$DOWN" commit-tree "$COMMIT^{tree}" "$@" -m "$title"
}

@test "ci bundle: holds the one commit, needs its parent and changes no ref" {
	ci_fixture
	local before
	before=$(refs "$DOWN")
	run_ci bundle --commit "$COMMIT" --file "$BATS_TEST_TMPDIR/sync.bundle"
	[ "$status" -eq 0 ]
	[ "$(refs "$DOWN")" = "$before" ]
	run git bundle list-heads "$BATS_TEST_TMPDIR/sync.bundle"
	[ "${#lines[@]}" -eq 1 ]
	[ "${lines[0]%% *}" = "$COMMIT" ]
	# the parent is a prerequisite: the bundle does not carry the history before the sync
	git init -q "$BATS_TEST_TMPDIR/empty"
	run git -C "$BATS_TEST_TMPDIR/empty" bundle verify "$BATS_TEST_TMPDIR/sync.bundle"
	[ "$status" -ne 0 ]
	[[ "$output" == *"$PARENT"* ]]
}

@test "ci bundle: refuses a commit that is missing or does not have exactly one parent" {
	ci_fixture
	run_ci bundle --commit 0123456789abcdef0123456789abcdef01234567 --file "$BATS_TEST_TMPDIR/b"
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
	local two
	two=$(commit_with "feat: update to upstream v1.0.1" -p "$PARENT" -p "$PARENT^")
	run_ci bundle --commit "$two" --file "$BATS_TEST_TMPDIR/b"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"one parent"* ]]
	[ ! -e "$BATS_TEST_TMPDIR/b" ]
}

@test "ci receive: adds the commit of a good bundle without changing a ref, and prints it" {
	ci_fixture
	run_ci bundle --commit "$COMMIT" --file "$BATS_TEST_TMPDIR/sync.bundle"
	[ "$status" -eq 0 ]
	local before
	before=$(refs "$RECV")
	CI_REPO=$RECV run_ci receive --bundle "$BATS_TEST_TMPDIR/sync.bundle" --branch main --version v1.0.1 \
		--commit "$COMMIT"
	[ "$status" -eq 0 ]
	[ "$output" = "$COMMIT" ]
	[ "$(git -C "$RECV" cat-file -t "$COMMIT")" = commit ]
	[ "$(refs "$RECV")" = "$before" ]
	# the publish script accepts the received commit with the merge job's files
	[ "$(git -C "$RECV" log -1 --format=%s "$COMMIT")" = "feat: update to upstream v1.0.1" ]
}

@test "ci receive: rejects a commit with another title" {
	ci_fixture
	raw_bundle "$BATS_TEST_TMPDIR/b" "$(commit_with "feat: update to upstream v1.0.2" -p "$PARENT")"
	CI_REPO=$RECV run_ci receive --bundle "$BATS_TEST_TMPDIR/b" --branch main --version v1.0.1
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*"title"* ]]
}

@test "ci receive: rejects a commit with an extra parent" {
	ci_fixture
	raw_bundle "$BATS_TEST_TMPDIR/b" "$(commit_with "feat: update to upstream v1.0.1" -p "$PARENT" -p "$PARENT^")"
	CI_REPO=$RECV run_ci receive --bundle "$BATS_TEST_TMPDIR/b" --branch main --version v1.0.1
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*"exactly one parent"* ]]
}

@test "ci receive: rejects a commit whose parent is not the tip of the branch on origin" {
	ci_fixture
	raw_bundle "$BATS_TEST_TMPDIR/b" "$(commit_with "feat: update to upstream v1.0.1" -p "$PARENT^")"
	CI_REPO=$RECV run_ci receive --bundle "$BATS_TEST_TMPDIR/b" --branch main --version v1.0.1
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*"not $PARENT, the tip of main on origin"* ]]
}

@test "ci receive: rejects the sync when the branch moved on origin since the merge" {
	ci_fixture
	run_ci bundle --commit "$COMMIT" --file "$BATS_TEST_TMPDIR/sync.bundle"
	git -C "$ORIGIN" commit -q --allow-empty -m "moved on"
	git -C "$RECV" fetch -q
	CI_REPO=$RECV run_ci receive --bundle "$BATS_TEST_TMPDIR/sync.bundle" --branch main --version v1.0.1
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*"tip"* ]]
}

@test "ci receive: rejects a bundle with more than one head" {
	ci_fixture
	raw_bundle "$BATS_TEST_TMPDIR/b" "$COMMIT" "$(commit_with "feat: update to upstream v1.0.1" -p "$PARENT")"
	CI_REPO=$RECV run_ci receive --bundle "$BATS_TEST_TMPDIR/b" --branch main --version v1.0.1
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*"exactly one head"* ]]
}

@test "ci receive: rejects another commit than the merge job reported, and bad options" {
	ci_fixture
	run_ci bundle --commit "$COMMIT" --file "$BATS_TEST_TMPDIR/sync.bundle"
	CI_REPO=$RECV run_ci receive --bundle "$BATS_TEST_TMPDIR/sync.bundle" --branch main --version v1.0.1 \
		--commit "$PARENT"
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
	CI_REPO=$RECV run_ci receive --bundle "$BATS_TEST_TMPDIR/sync.bundle" --branch main --version 'v1.0.1; x'
	[ "$status" -eq 1 ]
	CI_REPO=$RECV run_ci receive --bundle "$BATS_TEST_TMPDIR/missing" --branch main --version v1.0.1
	[ "$status" -eq 1 ]
	CI_REPO=$RECV run_ci receive --bundle "$BATS_TEST_TMPDIR/sync.bundle" --branch '-x' --version v1.0.1
	[ "$status" -eq 1 ]
	run_ci nonsense
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
	run_ci bundle --commit
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
}

@test "ci merge: writes the check, the sync, its report and bundle, the outputs and a summary" {
	sync_fixture
	upstream_clean_release
	local before
	before=$(refs "$DOWN")
	cd "$DOWN"
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output GITHUB_STEP_SUMMARY=$BATS_TEST_TMPDIR/summary \
		run_ci merge --branch main --output "$BATS_TEST_TMPDIR/out"
	[ "$status" -eq 0 ]
	local commit
	commit=$(jq -r .commit "$BATS_TEST_TMPDIR/out/merge.json")
	[ "$(cat "$BATS_TEST_TMPDIR/gh-output")" = "$(printf 'version=v1.0.1\ncommit=%s' "$commit")" ]
	[ "$(jq -c . "$BATS_TEST_TMPDIR/out/result.json")" = "$(printf '{"branch":"main","version":"v1.0.1","commit":"%s"}' "$commit")" ]
	# the check of all branches is a job of its own now
	[ ! -e "$BATS_TEST_TMPDIR/out/check-all.json" ]
	# verify ran on the sync commit, and its result is in the summary
	[ -e "$BATS_TEST_TMPDIR/out/verify.txt" ]
	grep -q '^### Verify' "$BATS_TEST_TMPDIR/summary"
	[ -s "$BATS_TEST_TMPDIR/out/areas.json" ]
	[ -s "$BATS_TEST_TMPDIR/out/report.md" ]
	[ "$(git bundle list-heads "$BATS_TEST_TMPDIR/out/sync.bundle" | cut -d' ' -f1)" = "$commit" ]
	[ "$(refs "$DOWN")" = "$before" ]
	# the summary has the check result and the whole report
	grep -Fq '"target": "v1.0.1"' "$BATS_TEST_TMPDIR/summary"
	grep -Fxf "$BATS_TEST_TMPDIR/out/report.md" "$BATS_TEST_TMPDIR/summary" >/dev/null
	[ "$(grep -Fxf "$BATS_TEST_TMPDIR/out/report.md" "$BATS_TEST_TMPDIR/summary" | wc -l)" -ge "$(grep -c . "$BATS_TEST_TMPDIR/out/report.md")" ]
	# the bundle is received by a fresh clone of origin
	git clone -q "$ORIGIN" "$BATS_TEST_TMPDIR/recv"
	CI_REPO=$BATS_TEST_TMPDIR/recv run_ci receive --bundle "$BATS_TEST_TMPDIR/out/sync.bundle" --branch main \
		--version v1.0.1 --commit "$commit"
	[ "$status" -eq 0 ]
}

@test "ci merge: with nothing to sync, writes the check and empty outputs, and no bundle" {
	sync_fixture
	upstream_release v1.1.0
	cd "$DOWN"
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output GITHUB_STEP_SUMMARY=$BATS_TEST_TMPDIR/summary \
		run_ci merge --branch main --output "$BATS_TEST_TMPDIR/out"
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/gh-output")" = "$(printf 'version=\ncommit=')" ]
	[ "$(jq -c . "$BATS_TEST_TMPDIR/out/result.json")" = '{"branch":"main","version":"","commit":""}' ]
	[ ! -e "$BATS_TEST_TMPDIR/out/sync.bundle" ]
	[ ! -e "$BATS_TEST_TMPDIR/out/merge.json" ]
	grep -q "Nothing to sync" "$BATS_TEST_TMPDIR/summary"
	[[ "$output" == *"Nothing to sync"* ]]
}

@test "ci merge: a version given moves main to a later series" {
	sync_fixture
	upstream_release v1.1.0
	cd "$DOWN"
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output run_ci merge --branch main --version v1.1.0 \
		--output "$BATS_TEST_TMPDIR/out"
	[ "$status" -eq 0 ]
	grep -qx 'version=v1.1.0' "$BATS_TEST_TMPDIR/gh-output"
	local commit
	commit=$(jq -r .commit "$BATS_TEST_TMPDIR/out/merge.json")
	[ "$(git -C "$DOWN" show "$commit:upstream-tracking.json" | jq -r '.branches.main.series')" = 1.1 ]
}

@test "ci merge: verify does not fail the merge of a sync with work left, and goes to the summary" {
	sync_fixture
	upstream_conflict_release
	cd "$DOWN"
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output GITHUB_STEP_SUMMARY=$BATS_TEST_TMPDIR/summary \
		run_ci merge --branch main --output "$BATS_TEST_TMPDIR/out"
	[ "$status" -eq 0 ]
	grep -q '^ERROR: .*upstream-sync-todo.txt' "$BATS_TEST_TMPDIR/out/verify.txt"
	grep -q '^ERROR: .*upstream-sync-todo.txt' "$BATS_TEST_TMPDIR/summary"
	[ -s "$BATS_TEST_TMPDIR/out/sync.bundle" ]
}

@test "ci merge: fails for a branch that is not tracked, and for a failing merge" {
	sync_fixture
	upstream_clean_release
	cd "$DOWN"
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output run_ci merge --branch other --output "$BATS_TEST_TMPDIR/out"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"* ]]
	[ ! -s "$BATS_TEST_TMPDIR/gh-output" ]
	run_ci merge --branch main --version v9.9.9 --output "$BATS_TEST_TMPDIR/out2"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"* ]]
	[ ! -e "$BATS_TEST_TMPDIR/out2/sync.bundle" ]
}

# A PR clone of origin that lacks the head commit, which origin has as refs/pull/1/head
pr_fixture() {
	sync_fixture
	"$@"
	run_sync
	[ "$status" -eq 0 ]
	HEAD_SHA=$(git -C "$WT" rev-parse HEAD)
	git -C "$WT" push -q "$ORIGIN" "HEAD:refs/pull/1/head"
	PR=$BATS_TEST_TMPDIR/pr
	git clone -q "file://$ORIGIN" "$PR"
	! git -C "$PR" cat-file -e "$HEAD_SHA^{commit}"
}

@test "ci verify-pr: fetches the PR head when it is missing and passes for a complete sync" {
	pr_fixture upstream_clean_release
	run_ci verify-pr --repo "$PR" --head "$HEAD_SHA" --pr-ref refs/pull/1/head
	[ "$status" -eq 0 ]
	[ "$(git -C "$PR" cat-file -t "$HEAD_SHA")" = commit ]
}

@test "ci verify-pr: fails with ERROR lines for an incomplete sync" {
	pr_fixture upstream_conflict_release
	run_ci verify-pr --repo "$PR" --head "$HEAD_SHA" --pr-ref refs/pull/1/head
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"* ]]
}

@test "ci verify-pr: writes the result to the job summary and each warning as an escaped annotation" {
	sync_fixture
	local odd='source/examples/a%b::c```.conf'
	printf 'x\n' >"$UPSTREAM/${odd#source/}"
	upstream_clean_release
	run_sync
	[ "$status" -eq 0 ]
	echo local >>"$WT/$odd"
	git -C "$WT" commit -q -am "edit after the merge"
	HEAD_SHA=$(git -C "$WT" rev-parse HEAD)
	git -C "$WT" push -q "$ORIGIN" "HEAD:refs/pull/1/head"
	PR=$BATS_TEST_TMPDIR/pr
	git clone -q "file://$ORIGIN" "$PR"
	GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY=$BATS_TEST_TMPDIR/summary \
		run_ci verify-pr --repo "$PR" --head "$HEAD_SHA" --pr-ref refs/pull/1/head
	[ "$status" -eq 0 ]
	[[ "$stderr" == *"WARNING: $odd"* ]]
	grep -Fq "WARNING: $odd" "$BATS_TEST_TMPDIR/summary"
	# the fence is longer than any run of backticks in the text
	grep -qx '````' "$BATS_TEST_TMPDIR/summary"
	local annotation
	annotation=$(grep '^::warning::' <<<"$output")
	[ "$(grep -c . <<<"$annotation")" -eq 1 ]
	[[ "$annotation" == *'source/examples/a%25b: :c```.conf'* ]]
	[[ "${annotation#::warning::}" != *"::"* ]]
}

@test "ci verify-pr: an incomplete sync puts its errors in the summary and fails" {
	pr_fixture upstream_conflict_release
	GITHUB_ACTIONS=true GITHUB_STEP_SUMMARY=$BATS_TEST_TMPDIR/summary \
		run_ci verify-pr --repo "$PR" --head "$HEAD_SHA" --pr-ref refs/pull/1/head
	[ "$status" -eq 1 ]
	grep -q '^ERROR: .*upstream-sync-todo.txt' "$BATS_TEST_TMPDIR/summary"
	[[ "$stderr" == *"ERROR:"* ]]
}

@test "ci verify-pr: fetches the full history of a shallow clone" {
	pr_fixture upstream_clean_release
	rm -rf "$PR"
	git clone -q --depth 1 "file://$ORIGIN" "$PR"
	git -C "$PR" fetch -q --depth 1 origin refs/pull/1/head
	[ "$(git -C "$PR" rev-parse --is-shallow-repository)" = true ]
	run_ci verify-pr --repo "$PR" --head "$HEAD_SHA" --pr-ref refs/pull/1/head
	[ "$status" -eq 0 ]
	[ "$(git -C "$PR" rev-parse --is-shallow-repository)" = false ]
}

@test "ci verify-pr: rejects a bad head, a bad PR ref and a head that cannot be found" {
	pr_fixture upstream_clean_release
	run_ci verify-pr --repo "$PR" --head 'HEAD~1' --pr-ref refs/pull/1/head
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
	run_ci verify-pr --repo "$PR" --head "$HEAD_SHA" --pr-ref 'refs/heads/main'
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
	run_ci verify-pr --repo "$PR" --head 0123456789abcdef0123456789abcdef01234567 --pr-ref refs/pull/1/head
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
}

# ---------------------------------------------------------------------------
# ci-upstream-sync.sh, fix round 1: what a received sync commit may change, the check JSON, and a
# broken branch entry

# Make a commit on top of $PARENT with the sync title of $CI_VERSION and the tree of the sync commit,
# changed by update-index arguments given (for example --cacheinfo MODE,SHA,PATH), through a
# temporary index
tampered_commit() {
	local index=$BATS_TEST_TMPDIR/tampered.index tree
	rm -f "$index"
	GIT_INDEX_FILE=$index git -C "$DOWN" read-tree "$COMMIT^{tree}"
	GIT_INDEX_FILE=$index git -C "$DOWN" update-index "$@"
	tree=$(GIT_INDEX_FILE=$index git -C "$DOWN" write-tree)
	git -C "$DOWN" commit-tree "$tree" -p "$PARENT" -m "feat: update to upstream $CI_VERSION"
}

# A blob with the given content in the clone
blob() {
	printf '%s\n' "$1" | git -C "$DOWN" hash-object -w --stdin
}

# Receive a bundle of the commit given, made by hand
receive_commit() {
	raw_bundle "$BATS_TEST_TMPDIR/b" "$1"
	CI_REPO=$RECV run_ci receive --bundle "$BATS_TEST_TMPDIR/b" --branch main --version "$CI_VERSION"
}

@test "ci receive: rejects a sync commit that adds a workflow" {
	ci_fixture
	receive_commit "$(tampered_commit --add --cacheinfo "100644,$(blob evil),.github/workflows/evil.yaml")"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*".github/workflows/evil.yaml"* ]]
}

@test "ci receive: rejects a sync commit that changes a script" {
	ci_fixture
	receive_commit "$(tampered_commit --add --cacheinfo "100755,$(blob evil),scripts/x.sh")"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*"scripts/x.sh"* ]]
}

@test "ci receive: rejects paths that only start like an allowed one" {
	ci_fixture
	local path
	for path in source-evil/x upstream-sync-todo.txt.sh upstream-tracking.json.d/x sourcex; do
		receive_commit "$(tampered_commit --add --cacheinfo "100644,$(blob evil),$path")"
		[ "$status" -eq 1 ]
		[[ "$stderr" == *"ERROR:"*"$path"* ]]
	done
}

@test "ci receive: rejects a path with a newline that hides an allowed one" {
	ci_fixture
	receive_commit "$(tampered_commit --add --cacheinfo "100644,$(blob evil),.github/x
source/y")"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*".github/x"* ]]
}

@test "ci receive: rejects a gitlink under source/" {
	ci_fixture
	receive_commit "$(tampered_commit --add --cacheinfo "160000,$PARENT,source/sub")"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"*"source/sub"* ]]
}

@test "ci receive: rejects upstream-tracking.json or the todo file as a symlink" {
	ci_fixture
	local path
	for path in upstream-tracking.json upstream-sync-todo.txt; do
		receive_commit "$(tampered_commit --add --cacheinfo "120000,$(blob .github/workflows/x.yaml),$path")"
		[ "$status" -eq 1 ]
		[[ "$stderr" == *"ERROR:"*"$path"* ]]
	done
}

@test "ci receive: rejects source as a file or a symlink instead of a directory" {
	ci_fixture
	local mode
	for mode in 100644 120000; do
		local index=$BATS_TEST_TMPDIR/source.index tree
		rm -f "$index"
		GIT_INDEX_FILE=$index git -C "$DOWN" read-tree "$COMMIT^{tree}"
		GIT_INDEX_FILE=$index git -C "$DOWN" rm -q -r -f --cached source
		GIT_INDEX_FILE=$index git -C "$DOWN" update-index --add --cacheinfo "$mode,$(blob x),source"
		tree=$(GIT_INDEX_FILE=$index git -C "$DOWN" write-tree)
		receive_commit "$(git -C "$DOWN" commit-tree "$tree" -p "$PARENT" -m "feat: update to upstream v1.0.1")"
		[ "$status" -eq 1 ]
		[[ "$stderr" == *"ERROR:"*"source"* ]]
	done
}

@test "ci receive: accepts a sync commit with a todo file" {
	ci_fixture upstream_conflict_release
	git -C "$DOWN" cat-file -e "$COMMIT:upstream-sync-todo.txt"
	receive_commit "$COMMIT"
	[ "$status" -eq 0 ]
	[ "$output" = "$COMMIT" ]
}

@test "ci receive: accepts a sync commit that changes the tracked series" {
	ci_fixture new_series_release v1.1.0 --series-change
	[ -n "$(git -C "$DOWN" diff --name-only "$PARENT" "$COMMIT" -- upstream-tracking.json)" ]
	receive_commit "$COMMIT"
	[ "$status" -eq 0 ]
}

# Upstream starts series 1.1
new_series_release() {
	upstream_release v1.1.0
}

# A check output that is valid for the fixture: main is tracked
good_check() {
	cat >"$BATS_TEST_TMPDIR/check.json" <<-'JSON'
		[{"branch": "main", "series": "1.0", "baseline": "v1.0.0", "target": "v1.0.1",
		  "newer_series": ["v1.1.0"], "series_change": false}]
	JSON
}

@test "ci validate-check: accepts the output of check" {
	sync_fixture
	upstream_clean_release
	cd "$DOWN"
	run_ci check-all --output "$BATS_TEST_TMPDIR/out"
	[ "$status" -eq 0 ]
	run_ci validate-check --check "$BATS_TEST_TMPDIR/out/check-all.json"
	[ "$status" -eq 0 ]
	good_check
	run_ci validate-check --check "$BATS_TEST_TMPDIR/check.json"
	[ "$status" -eq 0 ]
}

@test "ci validate-check: rejects anything but entries with the expected keys, types and values" {
	sync_fixture
	local bad
	while IFS= read -r bad; do
		good_check
		jq -c "$bad" "$BATS_TEST_TMPDIR/check.json" >"$BATS_TEST_TMPDIR/bad.json"
		run_ci validate-check --check "$BATS_TEST_TMPDIR/bad.json"
		echo "case: $bad"
		[ "$status" -eq 1 ]
		[[ "$stderr" == "ERROR:"* ]]
	done <<-'CASES'
		.[0]
		{}
		.[0].extra = 1
		del(.[0].series_change)
		.[0].branch = "release/x"
		.[0].branch = 1
		.[0].series = "1.x"
		.[0].series = "1.0\n"
		.[0].baseline = "1.0.0"
		.[0].target = "v1.0.1 [x](https://e.com)"
		.[0].target = 101
		.[0].newer_series = ["v1.1.0", "@someone"]
		.[0].newer_series = "v1.1.0"
		.[0].series_change = "false"
		. + [1]
		. + [.[0]]
	CASES
	echo 'not json' >"$BATS_TEST_TMPDIR/bad.json"
	run_ci validate-check --check "$BATS_TEST_TMPDIR/bad.json"
	[ "$status" -eq 1 ]
	run_ci validate-check --check "$BATS_TEST_TMPDIR/missing.json"
	[ "$status" -eq 1 ]
}

@test "ci validate-check: rejects a result that leaves out a tracked branch" {
	sync_fixture
	good_check
	jq '.branches["release/1.0-lts"] = .branches.main' "$DOWN/upstream-tracking.json" >"$BATS_TEST_TMPDIR/tracking.json"
	cp "$BATS_TEST_TMPDIR/tracking.json" "$DOWN/upstream-tracking.json"
	run_ci validate-check --check "$BATS_TEST_TMPDIR/check.json"
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"release/1.0-lts"* ]]
	jq -c '. + [.[0] | .branch = "release/1.0-lts"]' "$BATS_TEST_TMPDIR/check.json" >"$BATS_TEST_TMPDIR/both.json"
	run_ci validate-check --check "$BATS_TEST_TMPDIR/both.json"
	[ "$status" -eq 0 ]
}

@test "ci merge: a broken entry of another branch does not stop the sync of this branch" {
	sync_fixture
	upstream_clean_release
	jq '.branches["release/gone"] = {series: "1.0"}' "$DOWN/upstream-tracking.json" >"$BATS_TEST_TMPDIR/t.json"
	cp "$BATS_TEST_TMPDIR/t.json" "$DOWN/upstream-tracking.json"
	cd "$DOWN"
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output run_ci merge --branch main --output "$BATS_TEST_TMPDIR/out"
	[ "$status" -eq 0 ]
	grep -qx 'version=v1.0.1' "$BATS_TEST_TMPDIR/gh-output"
	[ -s "$BATS_TEST_TMPDIR/out/sync.bundle" ]
}

@test "ci check-all: writes the check of all tracked branches and check-all=ok" {
	sync_fixture
	upstream_clean_release
	cd "$DOWN"
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output GITHUB_STEP_SUMMARY=$BATS_TEST_TMPDIR/summary \
		run_ci check-all --output "$BATS_TEST_TMPDIR/out"
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/gh-output")" = check-all=ok ]
	[ "$(jq -r '.[0].target' "$BATS_TEST_TMPDIR/out/check-all.json")" = v1.0.1 ]
	grep -Fq '"target": "v1.0.1"' "$BATS_TEST_TMPDIR/summary"
}

@test "ci check-all: a broken entry is a warning with status 0 and check-all=failed" {
	sync_fixture
	upstream_clean_release
	jq '.branches["release/gone"] = {series: "1.0"}' "$DOWN/upstream-tracking.json" >"$BATS_TEST_TMPDIR/t.json"
	cp "$BATS_TEST_TMPDIR/t.json" "$DOWN/upstream-tracking.json"
	cd "$DOWN"
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output GITHUB_STEP_SUMMARY=$BATS_TEST_TMPDIR/summary \
		run_ci check-all --output "$BATS_TEST_TMPDIR/out"
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/gh-output")" = check-all=failed ]
	[ ! -e "$BATS_TEST_TMPDIR/out/check-all.json" ]
	[[ "$stderr" == *"WARNING:"*"release/gone"* ]]
	grep -q 'WARNING' "$BATS_TEST_TMPDIR/summary"
	grep -q 'release/gone' "$BATS_TEST_TMPDIR/summary"
}

# A tracking file in the clone with the given branch names, each on series 1.0
tracked() {
	local args=() b
	for b in "$@"; do
		args+=(--arg "$b" 1.0)
	done
	jq -n '{branches: ($ARGS.named | map_values({series: .}))}' "${args[@]}" >"$DOWN/upstream-tracking.json"
}

@test "ci branches: lists every tracked branch for the matrix, with an artifact name without a slash" {
	sync_fixture
	tracked main release/26.4-lts
	cd "$DOWN"
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output run_ci branches
	[ "$status" -eq 0 ]
	local want='[{"branch":"main","artifact":"upstream-sync-main"},{"branch":"release/26.4-lts","artifact":"upstream-sync-release-26.4-lts"}]'
	[ "$(jq -c . <<<"$output")" = "$want" ]
	[ "$(sed -n 's/^matrix=//p' "$BATS_TEST_TMPDIR/gh-output" | jq -c .)" = "$want" ]
	[ "$(grep -c . "$BATS_TEST_TMPDIR/gh-output")" -eq 1 ]
	# empty values, as the workflow passes them, mean every branch
	run_ci branches --branch "" --version ""
	[ "$status" -eq 0 ]
	[ "$(jq -c . <<<"$output")" = "$want" ]
}

@test "ci branches: a named branch is the only one, and a version needs a named branch" {
	sync_fixture
	tracked main release/26.4-lts
	cd "$DOWN"
	run_ci branches --branch release/26.4-lts --version v1.0.1
	[ "$status" -eq 0 ]
	[ "$(jq -c . <<<"$output")" = '[{"branch":"release/26.4-lts","artifact":"upstream-sync-release-26.4-lts"}]' ]
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output run_ci branches --version v1.0.1
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"--version"*"--branch"* ]]
	[ ! -e "$BATS_TEST_TMPDIR/gh-output" ]
	run_ci branches --branch release/other
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"release/other"*"upstream-tracking.json"* ]]
	run_ci branches --branch main --version 1.0.1
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
}

@test "ci branches: refuses a tracked name that is not a safe branch name, before any output" {
	sync_fixture
	cd "$DOWN"
	local bad
	for bad in 'bad name' '-x' 'a..b' 'a$(id)' 'a"b' 'release/x.lock'; do
		tracked main "$bad"
		GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output run_ci branches
		[ "$status" -eq 1 ]
		[[ "$stderr" == "ERROR:"* ]]
		[ -z "$output" ]
		[ ! -e "$BATS_TEST_TMPDIR/gh-output" ]
	done
	# two names with the same artifact name
	tracked release/a release-a
	run_ci branches
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"artifact"* ]]
	# no branch at all
	tracked
	run_ci branches
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"* ]]
}

@test "ci result: hands the version and commit of a merge artifact to the publish job, after checks" {
	sync_fixture
	upstream_clean_release
	cd "$DOWN"
	run_ci merge --branch main --output "$BATS_TEST_TMPDIR/out"
	[ "$status" -eq 0 ]
	local commit
	commit=$(jq -r .commit "$BATS_TEST_TMPDIR/out/merge.json")
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output run_ci result --output "$BATS_TEST_TMPDIR/out" --branch main
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/gh-output")" = "$(printf 'version=v1.0.1\ncommit=%s' "$commit")" ]
	# another branch than the matrix entry
	run_ci result --output "$BATS_TEST_TMPDIR/out" --branch release/x
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"release/x"* ]]
	# bad values
	local bad
	for bad in '{"branch":"main","version":"v1.0.1\nx=y","commit":"'"$commit"'"}' \
		'{"branch":"main","version":"v1.0.1","commit":"HEAD"}' \
		'{"branch":"main","version":"","commit":"'"$commit"'"}' \
		'{"branch":"main","version":"v1.0.1","commit":"'"$commit"'","x":1}' '[]'; do
		printf '%s\n' "$bad" >"$BATS_TEST_TMPDIR/out/result.json"
		rm -f "$BATS_TEST_TMPDIR/gh-output"
		GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output run_ci result --output "$BATS_TEST_TMPDIR/out" --branch main
		[ "$status" -eq 1 ]
		[ ! -e "$BATS_TEST_TMPDIR/gh-output" ]
	done
	# nothing to sync
	printf '{"branch":"main","version":"","commit":""}\n' >"$BATS_TEST_TMPDIR/out/result.json"
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output run_ci result --output "$BATS_TEST_TMPDIR/out" --branch main
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/gh-output")" = "$(printf 'version=\ncommit=')" ]
	# a merge that did not finish
	rm "$BATS_TEST_TMPDIR/out/result.json"
	run_ci result --output "$BATS_TEST_TMPDIR/out" --branch main
	[ "$status" -eq 1 ]
	[[ "$stderr" == "ERROR:"*"result.json"* ]]
}

@test "ci merge: a broken entry of the branch itself fails" {
	sync_fixture
	upstream_clean_release
	jq '.branches["release/gone"] = {series: "1.0"}' "$DOWN/upstream-tracking.json" >"$BATS_TEST_TMPDIR/t.json"
	cp "$BATS_TEST_TMPDIR/t.json" "$DOWN/upstream-tracking.json"
	cd "$DOWN"
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/gh-output run_ci merge --branch release/gone --output "$BATS_TEST_TMPDIR/out"
	[ "$status" -eq 1 ]
	[[ "$stderr" == *"ERROR:"* ]]
	[ ! -s "$BATS_TEST_TMPDIR/gh-output" ]
}
