#!/bin/bash
set -euo pipefail

# The steps of the upstream sync workflows that have logic, so that they can be run and tested
# locally. cron-upstream-releases.yaml runs "merge" in a job without secrets, which hands the sync
# commit over as a bundle, and "receive" in the job that publishes it. pr-upstream-sync.yaml runs
# "verify-pr". The logic of the sync is in upstream_sync.py. Needs no GitHub login and pushes nothing.
#
# Usage: ci-upstream-sync.sh COMMAND [OPTIONS]
#   merge --branch B [--version V] --output DIR
#       Check B into DIR/check.json and sync it to V, or to the target that check reports. Without a
#       target there is nothing to sync. Otherwise write the sync commit (DIR/merge.json), its report
#       (DIR/areas.json, DIR/report.md) and a bundle of the commit (DIR/sync.bundle). No ref is
#       changed. Then check all tracked branches into DIR/check-all.json, for the issue about newer
#       series; when that fails it is only a warning, so that one broken branch entry does not stop
#       the sync of the others. Writes version= and commit= (both empty without a target) and
#       check-all=ok or failed to GITHUB_OUTPUT, and the check results and report to
#       GITHUB_STEP_SUMMARY, when set.
#   bundle --commit SHA --file FILE
#       Write a bundle with the one commit SHA, which must have exactly one parent. The parent is a
#       prerequisite, so the bundle holds only the new objects. No ref is changed.
#   receive --bundle FILE --branch B --version V [--commit SHA]
#       Check a bundle written by "bundle" and add its objects without changing a ref. It must have
#       exactly one head, a commit titled as the sync of V (and SHA when given) whose only parent is
#       the tip of B on origin now, and that changes nothing but the paths a sync writes. Prints the
#       commit.
#   validate-check --check FILE
#       Fail unless FILE is the output of upstream_sync.py check: a list of entries with exactly its
#       keys and types, branches tracked in upstream-tracking.json and well-formed versions.
#   verify-pr --repo DIR --head SHA [--pr-ref refs/pull/N/head]
#       Run the upstream_sync.py verify next to this script on the history of DIR up to SHA, so that
#       a PR cannot change the check that it is checked with. Fetches the PR ref from origin of DIR
#       when SHA is missing, and the full history when DIR is shallow.
# GH_TOKEN is optional: it only raises the rate limit of the upstream release API.
# Environment: UPSTREAM_URL, UPSTREAM_API, GH_TOKEN, REPO_ROOT, GITHUB_OUTPUT, GITHUB_STEP_SUMMARY.

SCRIPT_DIR=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
SYNC_PY=$SCRIPT_DIR/upstream_sync.py
# shellcheck source=SCRIPTDIR/upstream-sync-lib.sh
source "$SCRIPT_DIR/upstream-sync-lib.sh"
REPO_ROOT=$(cd -P "${REPO_ROOT:-$SCRIPT_DIR/..}" >/dev/null 2>&1 && pwd)
# The one ref of a bundle; it exists only in the bundle and in a temporary repository
BUNDLE_REF=refs/upstream-sync/commit
SHA_RE='^[0-9a-f]{40}([0-9a-f]{24})?$'
VERSION_RE='^v[0-9]+\.[0-9]+\.[0-9]+$'

[ $# -gt 0 ] || fail "a command is required; see --help"
COMMAND=$1
shift
case $COMMAND in
-h | --help)
	usage
	exit 0
	;;
merge | bundle | receive | validate-check | verify-pr) ;;
*) fail "unknown command $COMMAND; see --help" ;;
esac

BRANCH=
VERSION=
OUTPUT=
COMMIT=
FILE=
REPO=
HEAD_SHA=
PR_REF=
while [ $# -gt 0 ]; do
	case $1 in
	--branch | --version | --output | --commit | --file | --bundle | --check | --repo | --head | --pr-ref)
		[ $# -ge 2 ] || fail "$1 needs a value"
		case $1 in
		--branch) BRANCH=$2 ;;
		--version) VERSION=$2 ;;
		--output) OUTPUT=$2 ;;
		--commit) COMMIT=$2 ;;
		--file | --bundle | --check) FILE=$2 ;;
		--repo) REPO=$2 ;;
		--head) HEAD_SHA=$2 ;;
		--pr-ref) PR_REF=$2 ;;
		esac
		shift 2
		;;
	-h | --help)
		usage
		exit 0
		;;
	*) fail "unknown option $1; see --help" ;;
	esac
done

command -v git >/dev/null 2>&1 || fail "git is required"
command -v python3 >/dev/null 2>&1 || fail "python3 is required"

check_branch_name() {
	[ -n "$BRANCH" ] || fail "--branch is required; see --help"
	if ! git check-ref-format "refs/heads/$BRANCH" || [[ $BRANCH == -* ]]; then
		fail "--branch '$BRANCH' is not a valid branch name"
	fi
}

check_version() {
	[[ $1 =~ $VERSION_RE ]] || fail "the version must be vX.Y.Z, not '$1'"
}

upstream_sync() {
	python3 -B "$SYNC_PY" "$1" --repo "$REPO_ROOT" "${@:2}"
}

# Append stdin to the job summary when there is one
summary() {
	if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
		cat >>"$GITHUB_STEP_SUMMARY"
	else
		cat >/dev/null
	fi
}

# Write the bundle of commit $1 to the absolute path $2
write_bundle() {
	local sha parents parent common format tmp
	sha=$(git rev-parse --verify --quiet --end-of-options "$1^{commit}") || fail "cannot find commit $1"
	read -r -a parents <<<"$(git rev-list --parents -n 1 "$sha")"
	[ "${#parents[@]}" -eq 2 ] ||
		fail "commit $sha must have exactly one parent, the branch it syncs; it has $((${#parents[@]} - 1))"
	parent=${parents[1]}
	# A temporary repository that reads our objects gets the only ref, so that ours are not changed
	common=$(cd "$(git rev-parse --git-common-dir)" && pwd -P) || fail "cannot find the git directory"
	format=$(git rev-parse --show-object-format) || fail "cannot read the object format"
	tmp=$(mktemp -d "${TMPDIR:-/tmp}/upstream-sync-bundle.XXXXXX")
	git init -q --bare --object-format="$format" "$tmp/repo.git" || {
		rm -rf "$tmp"
		fail "cannot create a temporary repository"
	}
	printf '%s\n' "$common/objects" >"$tmp/repo.git/objects/info/alternates"
	if ! git -C "$tmp/repo.git" update-ref "$BUNDLE_REF" "$sha" ||
		! git -C "$tmp/repo.git" bundle create -q "$2" "$BUNDLE_REF" "^$parent"; then
		rm -rf "$tmp"
		rm -f "$2"
		fail "cannot write the bundle of $sha to $2"
	fi
	rm -rf "$tmp"
}

cmd_merge() {
	check_branch_name
	[ -z "$VERSION" ] || check_version "$VERSION"
	[ -n "$OUTPUT" ] || fail "--output is required; see --help"
	OUTPUT=$(absolute "$OUTPUT")
	mkdir -p "$OUTPUT" || fail "cannot create $OUTPUT"
	cd "$REPO_ROOT"

	# This branch first: its sync must not depend on the entries of the other branches
	local check_args=(--branch "$BRANCH")
	[ -z "$VERSION" ] || check_args+=(--version "$VERSION")
	upstream_sync check "${check_args[@]}" >"$OUTPUT/check.json" || exit 1
	local parsed target series_change
	parsed=$(python3 -c '
import json, sys
e = json.load(open(sys.argv[1]))[0]
print(e["target"] or "-", "true" if e["series_change"] else "false")
' "$OUTPUT/check.json") || fail "cannot read $OUTPUT/check.json"
	read -r target series_change <<<"$parsed"

	{
		printf '## Upstream sync of %s\n\n### Check of the branch\n\n```json\n' "$BRANCH"
		cat "$OUTPUT/check.json"
		printf '```\n\n'
	} | summary

	local version='' commit=''
	if [ "$target" = - ]; then
		echo "Nothing to sync: $BRANCH has the newest release of its series."
		printf 'Nothing to sync: %s has the newest release of its series.\n\n' "$BRANCH" | summary
	else
		check_version "$target"
		version=$target
		local merge_args=(--branch "$BRANCH" --version "$version" --output "$OUTPUT")
		[ "$series_change" != true ] || merge_args+=(--series-change)
		upstream_sync merge "${merge_args[@]}" >/dev/null || exit 1
		commit=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["commit"])' \
			"$OUTPUT/merge.json") || fail "cannot read $OUTPUT/merge.json"
		[[ $commit =~ $SHA_RE ]] || fail "merge.json has no commit"
		upstream_sync areas --commit "$commit" --output "$OUTPUT" || exit 1
		write_bundle "$commit" "$OUTPUT/sync.bundle"
		echo "Synced $BRANCH to upstream $version as commit $commit, in $OUTPUT/sync.bundle"
		{
			printf 'Synced to upstream %s as commit %s.\n\n### Report\n\n' "$version" "$commit"
			cat "$OUTPUT/report.md"
			printf '\n'
		} | summary
	fi

	# All branches, only for the issue about newer series
	local check_all=ok errors
	if errors=$(upstream_sync check 2>&1 >"$OUTPUT/check-all.json"); then
		{
			printf '### Check of all tracked branches\n\n```json\n'
			cat "$OUTPUT/check-all.json"
			printf '```\n'
		} | summary
	else
		check_all=failed
		rm -f "$OUTPUT/check-all.json"
		warn "the check of all tracked branches failed, so the issue about newer series is not updated: $errors"
		{
			printf '### Check of all tracked branches\n\nWARNING: it failed, so the issue about newer series is not updated:\n\n```text\n'
			printf '%s\n' "$errors"
			printf '```\n'
		} | summary
	fi
	if [ -n "${GITHUB_OUTPUT:-}" ]; then
		printf 'version=%s\ncommit=%s\ncheck-all=%s\n' "$version" "$commit" "$check_all" >>"$GITHUB_OUTPUT"
	fi
}

cmd_bundle() {
	if [ -z "$COMMIT" ] || [ -z "$FILE" ]; then
		fail "--commit and --file are required; see --help"
	fi
	FILE=$(absolute "$FILE")
	cd "$REPO_ROOT"
	write_bundle "$COMMIT" "$FILE"
}

cmd_receive() {
	[ -n "$FILE" ] || fail "--bundle is required; see --help"
	check_branch_name
	[ -n "$VERSION" ] || fail "--version is required; see --help"
	check_version "$VERSION"
	[ -z "$COMMIT" ] || [[ $COMMIT =~ $SHA_RE ]] || fail "--commit must be a full commit SHA, not '$COMMIT'"
	FILE=$(absolute "$FILE")
	[ -f "$FILE" ] || fail "$FILE does not exist"
	cd "$REPO_ROOT"

	local heads sha ref tip parents subject title="feat: update to upstream $VERSION"
	heads=$(git bundle list-heads "$FILE") || fail "$FILE is not a git bundle"
	[ "$(grep -c . <<<"$heads")" -eq 1 ] || fail "the bundle must have exactly one head; it has: $heads"
	read -r sha ref <<<"$heads"
	if ! [[ $sha =~ $SHA_RE ]] || [ "$ref" != "$BUNDLE_REF" ]; then
		fail "the head of the bundle must be a commit as $BUNDLE_REF, not: $heads"
	fi
	[ -z "$COMMIT" ] || [ "$sha" = "$COMMIT" ] || fail "the bundle has commit $sha, not $COMMIT"
	git bundle verify -q "$FILE" >/dev/null 2>&1 ||
		fail "the bundle needs commits that this repository does not have; it must be based on $BRANCH"

	# The tip of the branch on origin now, not as fetched earlier
	tip=$(git ls-remote origin "refs/heads/$BRANCH" | awk -v r="refs/heads/$BRANCH" '$2 == r { print $1 }') ||
		fail "cannot list the branches of origin"
	[[ $tip =~ $SHA_RE ]] || fail "cannot find $BRANCH on origin"

	# Objects only: no ref is written
	git bundle unbundle "$FILE" >/dev/null || fail "cannot read the objects of the bundle"
	[ "$(git cat-file -t "$sha")" = commit ] || fail "the head of the bundle, $sha, is not a commit"
	read -r -a parents <<<"$(git rev-list --parents -n 1 "$sha")"
	[ "${#parents[@]}" -eq 2 ] ||
		fail "commit $sha must have exactly one parent, the tip of $BRANCH; it has $((${#parents[@]} - 1))"
	[ "${parents[1]}" = "$tip" ] ||
		fail "the parent of $sha is ${parents[1]}, not $tip, the tip of $BRANCH on origin now"
	subject=$(git log -1 --no-show-signature --format=%s "$sha")
	[ "$subject" = "$title" ] || fail "commit $sha has the title '$subject', not '$title'"
	check_sync_paths "${parents[1]}" "$sha"
	echo "$sha"
}

# Fail unless commit $2 changes only what a sync commit writes, compared with its parent $1.
# build_sync_tree in upstream_sync.py takes the root tree of the parent and sets only three
# entries: source (a tree), upstream-sync-todo.txt and upstream-tracking.json (files, mode 100644).
# Anything else, a gitlink, or another type of these entries could run code with our secrets once
# pushed, so it is refused. Paths are compared as raw bytes from NUL-separated output, without
# rename detection, so that no quoting or newline in a name can hide one.
check_sync_paths() {
	python3 -c '
import json, subprocess, sys

parent, commit = sys.argv[1:3]
FILES = (b"upstream-sync-todo.txt", b"upstream-tracking.json")


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True).stdout


def fail(message, path):
    shown = json.dumps(path.decode("utf-8", "backslashreplace"))
    sys.stderr.write(f"ERROR: the sync commit {commit} {message}: {shown}\n")
    sys.exit(1)


root = {}
for record in git("ls-tree", "-z", commit + "^{tree}").split(b"\0"):
    if record:
        meta, name = record.split(b"\t", 1)
        mode, kind, _ = meta.split(b" ")
        root[name] = (mode, kind)
if root.get(b"source") != (b"040000", b"tree"):
    fail("has no directory", b"source")
for name in FILES:
    if name in root and root[name] != (b"100644", b"blob"):
        fail("has something other than a regular file as", name)

fields = git("diff-tree", "-r", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", parent, commit).split(b"\0")
for meta, path in zip(fields[0::2], fields[1::2]):
    if not meta.startswith(b":"):
        sys.exit("ERROR: cannot read the changes of the sync commit " + commit)
    new_mode = meta[1:].split(b" ")[1]
    if path in FILES:
        if new_mode != b"100644":
            fail("deletes or changes the type of", path)
    elif not path.startswith(b"source/"):
        fail("changes a path outside source/", path)
    elif new_mode == b"160000":
        fail("adds a gitlink", path)
' "$1" "$2" || exit 1
}

cmd_validate_check() {
	[ -n "$FILE" ] || fail "--check is required; see --help"
	FILE=$(absolute "$FILE")
	[ -f "$FILE" ] || fail "$FILE does not exist"
	python3 -c '
import json, re, sys

path, tracking_path = sys.argv[1:3]
VERSION = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+")
SERIES = re.compile(r"[0-9]+\.[0-9]+")
KEYS = {"branch", "series", "baseline", "target", "newer_series", "series_change"}


def fail(message):
    sys.stderr.write(f"ERROR: {path} is not the output of check: {message}\n")
    sys.exit(1)


def version(value):
    return isinstance(value, str) and VERSION.fullmatch(value) is not None


try:
    with open(tracking_path, encoding="utf-8") as f:
        tracked = set(json.load(f)["branches"])
except (OSError, ValueError, KeyError, TypeError) as exc:
    sys.stderr.write(f"ERROR: cannot read the tracked branches from {tracking_path}: {exc}\n")
    sys.exit(1)
try:
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
except (OSError, ValueError) as exc:
    fail(str(exc))
if not isinstance(data, list) or not data:
    fail("not a list of entries")
for i, e in enumerate(data):
    if not isinstance(e, dict) or set(e) != KEYS:
        fail(f"entry {i} does not have exactly the keys {sorted(KEYS)}")
    if not isinstance(e["branch"], str) or e["branch"] not in tracked:
        fail(f"entry {i} names a branch that upstream-tracking.json does not track")
    if not isinstance(e["series"], str) or not SERIES.fullmatch(e["series"]):
        fail(f"entry {i} has a series that is not X.Y")
    if not version(e["baseline"]):
        fail(f"entry {i} has a baseline that is not vX.Y.Z")
    if e["target"] is not None and not version(e["target"]):
        fail(f"entry {i} has a target that is neither null nor vX.Y.Z")
    if not isinstance(e["newer_series"], list) or not all(version(v) for v in e["newer_series"]):
        fail(f"entry {i} has newer_series that are not a list of vX.Y.Z")
    if not isinstance(e["series_change"], bool):
        fail(f"entry {i} has a series_change that is not true or false")
' "$FILE" "$REPO_ROOT/upstream-tracking.json" || exit 1
}

cmd_verify_pr() {
	if [ -z "$REPO" ] || [ -z "$HEAD_SHA" ]; then
		fail "--repo and --head are required; see --help"
	fi
	[[ $HEAD_SHA =~ $SHA_RE ]] || fail "--head must be a full commit SHA, not '$HEAD_SHA'"
	[ -z "$PR_REF" ] || [[ $PR_REF =~ ^refs/pull/[0-9]+/head$ ]] ||
		fail "--pr-ref must be refs/pull/N/head, not '$PR_REF'"
	REPO=$(absolute "$REPO")
	git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || fail "$REPO is not a git repository"

	if ! git -C "$REPO" cat-file -e "$HEAD_SHA^{commit}" 2>/dev/null; then
		[ -n "$PR_REF" ] || fail "commit $HEAD_SHA is missing from $REPO; pass --pr-ref to fetch it"
		echo "Fetching $PR_REF, as $HEAD_SHA is missing"
		git -C "$REPO" fetch -q --no-tags origin "$PR_REF" || fail "cannot fetch $PR_REF from origin"
		git -C "$REPO" cat-file -e "$HEAD_SHA^{commit}" 2>/dev/null ||
			fail "commit $HEAD_SHA is not in $PR_REF; the PR may have changed since this run started"
	fi
	if [ "$(git -C "$REPO" rev-parse --is-shallow-repository)" = true ]; then
		echo "Fetching the full history, as $REPO is shallow"
		local refs=('+refs/heads/*:refs/remotes/origin/*')
		[ -z "$PR_REF" ] || refs+=("$PR_REF")
		git -C "$REPO" fetch -q --no-tags --unshallow origin "${refs[@]}" ||
			fail "cannot fetch the full history into $REPO"
	fi
	echo "Verifying the sync in the history of $HEAD_SHA with $SYNC_PY"
	python3 -B "$SYNC_PY" verify --repo "$REPO" --head "$HEAD_SHA"
}

case $COMMAND in
merge) cmd_merge ;;
bundle) cmd_bundle ;;
receive) cmd_receive ;;
validate-check) cmd_validate_check ;;
verify-pr) cmd_verify_pr ;;
esac
