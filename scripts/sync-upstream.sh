#!/bin/bash
set -euo pipefail

# Run an upstream Fluent Bit sync locally, in a new worktree. The logic is in upstream_sync.py.
# Creates branch sync/upstream-<branch with / as ->-<version> from origin/<branch>, with the
# sync commit on it, and prints what is left to do. Pushes nothing and needs no GitHub login.
#
# Usage: sync-upstream.sh [--branch BRANCH] [--version VERSION] [--worktree DIR] [--output DIR]
#   --branch    tracked branch to sync (default: main), read as origin/BRANCH: fetch it first
#   --version   upstream release vX.Y.Z (default: the target that "check" reports)
#   --worktree  new worktree (default: ../<repository>-sync-<version>)
#   --output    directory for merge.json (default: a new temporary directory)
# Environment: UPSTREAM_URL (upstream repository), UPSTREAM_API (release API), REPO_ROOT.

SCRIPT_DIR=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
SYNC_PY=$SCRIPT_DIR/upstream_sync.py
# shellcheck source=SCRIPTDIR/upstream-sync-lib.sh
source "$SCRIPT_DIR/upstream-sync-lib.sh"
REPO_ROOT=$(cd -P "${REPO_ROOT:-$SCRIPT_DIR/..}" >/dev/null 2>&1 && pwd)

BRANCH=main
VERSION=
WORKTREE=
OUTPUT=
while [ $# -gt 0 ]; do
	case $1 in
	--branch | --version | --worktree | --output)
		[ $# -ge 2 ] || fail "$1 needs a value"
		case $1 in
		--branch) BRANCH=$2 ;;
		--version) VERSION=$2 ;;
		--worktree) WORKTREE=$2 ;;
		--output) OUTPUT=$2 ;;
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

command -v python3 >/dev/null 2>&1 || fail "python3 is required"
command -v git >/dev/null 2>&1 || fail "git is required"

upstream_sync() {
	python3 -B "$SYNC_PY" "$1" --repo "$REPO_ROOT" "${@:2}"
}

# Decide the version
check_args=(--branch "$BRANCH")
[ -z "$VERSION" ] || check_args+=(--version "$VERSION")
checked=$(upstream_sync check "${check_args[@]}") || exit 1

# Print: target (or -), series_change, newer series (comma separated, or -)
parsed=$(python3 -c '
import json, sys
r = json.load(sys.stdin)[0]
print("\t".join([r["target"] or "-", "true" if r["series_change"] else "false", ",".join(r["newer_series"]) or "-"]))
' <<<"$checked") || fail "cannot read the output of check: $checked"
IFS=$'\t' read -r TARGET SERIES_CHANGE NEWER <<<"$parsed"

# This script does not fetch: show the base as read, so that a stale origin/<branch> is visible
base=$(git -C "$REPO_ROOT" log -1 --no-show-signature --format='%h, committed %cd' --date=short \
	--end-of-options "refs/remotes/origin/$BRANCH") || fail "cannot read origin/$BRANCH"
echo "Base:     origin/$BRANCH at $base (as last fetched; run git fetch origin first if that is stale)"

if [ "$TARGET" = "-" ]; then
	echo "Nothing to sync: $BRANCH has the newest release of its series."
	if [ "$NEWER" != "-" ]; then
		echo "Newer series are available (newest release of each): ${NEWER//,/, }"
		echo "To move $BRANCH to one, run again with --version set to one of them."
	fi
	exit 0
fi
VERSION=$TARGET

SYNC_BRANCH=$(sync_branch_name "$BRANCH" "$VERSION")
if [ -z "$WORKTREE" ]; then
	WORKTREE=$(dirname "$REPO_ROOT")/$(basename "$REPO_ROOT")-sync-$VERSION
fi
WORKTREE=$(absolute "$WORKTREE")

# Stop before creating anything
if git -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/$SYNC_BRANCH"; then
	fail "branch $SYNC_BRANCH already exists; nothing was changed. Delete it or continue its sync"
fi
if [ -e "$WORKTREE" ]; then
	fail "$WORKTREE already exists; nothing was changed. Remove it or pass --worktree"
fi
registered=$(git -C "$REPO_ROOT" worktree list --porcelain)
if grep -Fxq "worktree $WORKTREE" <<<"$registered"; then
	fail "$WORKTREE is already a registered worktree; nothing was changed. Run 'git worktree prune' or pass --worktree"
fi

OUTPUT_IS_NEW=false
if [ -z "$OUTPUT" ]; then
	OUTPUT=$(mktemp -d "${TMPDIR:-/tmp}/upstream-sync.XXXXXX")
	OUTPUT_IS_NEW=true
fi
OUTPUT=$(absolute "$OUTPUT")

# Remove what this run created when it fails. The branch and the worktree directory did not
# exist when it started, but another run may have created them since: they are only ours when
# the branch is at the commit of this run.
ADDING=false
COMMIT=""
cleanup() {
	local status=$?
	if [ "$status" -ne 0 ]; then
		if [ "$ADDING" = true ] &&
			[ "$(git -C "$REPO_ROOT" rev-parse -q --verify "refs/heads/$SYNC_BRANCH" 2>/dev/null)" = "$COMMIT" ]; then
			git -C "$REPO_ROOT" worktree remove --force "$WORKTREE" >/dev/null 2>&1 || true
			rm -rf "$WORKTREE"
			git -C "$REPO_ROOT" worktree prune >/dev/null 2>&1 || true
			git -C "$REPO_ROOT" branch -D "$SYNC_BRANCH" >/dev/null 2>&1 || true
		fi
		[ "$OUTPUT_IS_NEW" != true ] || rm -rf "$OUTPUT"
	fi
	exit "$status"
}
trap cleanup EXIT

merge_args=(--branch "$BRANCH" --version "$VERSION" --output "$OUTPUT")
[ "$SERIES_CHANGE" != true ] || merge_args+=(--series-change)
upstream_sync merge "${merge_args[@]}" >/dev/null || exit 1
COMMIT=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["commit"])' "$OUTPUT/merge.json")

ADDING=true
git -C "$REPO_ROOT" worktree add -q -b "$SYNC_BRANCH" "$WORKTREE" "$COMMIT" || fail "cannot create worktree $WORKTREE"
trap - EXIT

echo "Synced $BRANCH to upstream $VERSION."
echo "Branch:   $SYNC_BRANCH"
echo "Worktree: $WORKTREE"
echo "Output:   $OUTPUT"
echo

if verified=$(upstream_sync verify --repo "$WORKTREE" 2>&1); then
	echo "The sync is complete: no conflicts and no untested areas."
	left=false
elif [ -e "$WORKTREE/upstream-sync-todo.txt" ] && grep -qF 'upstream-sync-todo.txt still exists' <<<"$verified"; then
	# verify got as far as comparing the trees: the errors are the work that is left
	left=true
	echo "Work left (from verify):"
	while IFS= read -r line; do echo "  $line"; done <<<"$verified"
	echo
	echo "Listed in upstream-sync-todo.txt:"
	sed 's/^/  /' "$WORKTREE/upstream-sync-todo.txt"
else
	echo "$verified" >&2
	fail "verify failed for a reason other than the todo file; the worktree $WORKTREE was kept"
fi
echo

# The commands of the procedure in AGENTS.md, complete and with this run's values. They name the scripts
# of this checkout by path, because the sync branch may not have them. Quoted so that they can be pasted.
q() { printf '%q' "$1"; }
echo "Commit:   $COMMIT"
echo
echo "Next:"
if [ "$left" = true ]; then
	echo "  # 1. resolve each conflict listed above in the worktree, and add a test for each untested area."
	echo "  #    Remove each finished line from upstream-sync-todo.txt, explain the decision in the commit"
	echo "  #    message, and delete the file when it is empty. Commit in $(q "$WORKTREE")."
fi
echo "  # check that the sync is complete (needs network access to the upstream repository)"
echo "  python3 $(q "$SYNC_PY") verify --repo $(q "$WORKTREE")"
echo "  # optional: review it with Claude Code, read-only, with your own login"
echo "  $(q "$SCRIPT_DIR/review-upstream-sync.sh") --worktree $(q "$WORKTREE") --output $(q "$OUTPUT/review")"
echo "  # publish: first as a dry run, then for real (needs a GitHub login and permission to push)"
publish="$(q "$SCRIPT_DIR/publish-upstream-sync.sh") --branch $(q "$BRANCH") --version $(q "$VERSION") --commit $(q "$COMMIT") --output $(q "$OUTPUT")"
echo "  $publish --dry-run"
echo "  $publish"
echo "  # later commits of the sync branch go up with a plain push, never forced"
echo "  git -C $(q "$WORKTREE") push origin $(q "$SYNC_BRANCH")"
