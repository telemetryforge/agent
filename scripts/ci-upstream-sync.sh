#!/bin/bash
set -euo pipefail

# The steps of the upstream sync workflows that have logic, so that they can be run and tested
# locally. cron-upstream-releases.yaml runs "merge" in a job without secrets, which hands the sync
# commit over as a bundle, and "receive" in the job that publishes it. pr-upstream-sync.yaml runs
# "verify-pr". The logic of the sync is in upstream_sync.py. Needs no GitHub login and pushes nothing.
#
# Usage: ci-upstream-sync.sh COMMAND [OPTIONS]
#   merge --branch B [--version V] --output DIR
#       Check all tracked branches into DIR/check-all.json, then sync B to V, or to the target that
#       check reports for B. Without a target, stop with status 0. Otherwise write the sync commit
#       (DIR/merge.json), its report (DIR/areas.json, DIR/report.md) and a bundle of the commit
#       (DIR/sync.bundle). No ref is changed. Writes version= and commit= (both empty without a
#       target) to GITHUB_OUTPUT, and the check result and report to GITHUB_STEP_SUMMARY, when set.
#   bundle --commit SHA --file FILE
#       Write a bundle with the one commit SHA, which must have exactly one parent. The parent is a
#       prerequisite, so the bundle holds only the new objects. No ref is changed.
#   receive --bundle FILE --branch B --version V [--commit SHA]
#       Check a bundle written by "bundle" and add its objects without changing a ref. It must have
#       exactly one head, a commit titled as the sync of V (and SHA when given) whose only parent is
#       the tip of B on origin now. Prints the commit.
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
merge | bundle | receive | verify-pr) ;;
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
	--branch | --version | --output | --commit | --file | --bundle | --repo | --head | --pr-ref)
		[ $# -ge 2 ] || fail "$1 needs a value"
		case $1 in
		--branch) BRANCH=$2 ;;
		--version) VERSION=$2 ;;
		--output) OUTPUT=$2 ;;
		--commit) COMMIT=$2 ;;
		--file | --bundle) FILE=$2 ;;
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

	# All branches, for the issue about newer series; then the entry of this branch
	upstream_sync check >"$OUTPUT/check-all.json" || exit 1
	if [ -n "$VERSION" ]; then
		upstream_sync check --branch "$BRANCH" --version "$VERSION" >"$OUTPUT/check.json" || exit 1
	else
		python3 -c '
import json, sys
entries = [e for e in json.load(open(sys.argv[1])) if e.get("branch") == sys.argv[2]]
if len(entries) != 1:
    sys.exit("ERROR: check reported nothing for " + sys.argv[2])
print(json.dumps(entries, indent=2))
' "$OUTPUT/check-all.json" "$BRANCH" >"$OUTPUT/check.json" || exit 1
	fi
	local parsed target series_change
	parsed=$(python3 -c '
import json, sys
e = json.load(open(sys.argv[1]))[0]
print(e["target"] or "-", "true" if e["series_change"] else "false")
' "$OUTPUT/check.json") || fail "cannot read $OUTPUT/check.json"
	read -r target series_change <<<"$parsed"

	{
		printf '## Upstream sync of %s\n\n### Check of all tracked branches\n\n```json\n' "$BRANCH"
		cat "$OUTPUT/check-all.json"
		printf '```\n\n'
	} | summary

	local version='' commit=''
	if [ "$target" = - ]; then
		echo "Nothing to sync: $BRANCH has the newest release of its series."
		echo "Nothing to sync: $BRANCH has the newest release of its series." | summary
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
		} | summary
	fi
	if [ -n "${GITHUB_OUTPUT:-}" ]; then
		printf 'version=%s\ncommit=%s\n' "$version" "$commit" >>"$GITHUB_OUTPUT"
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
	echo "$sha"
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
verify-pr) cmd_verify_pr ;;
esac
