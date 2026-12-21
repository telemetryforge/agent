#!/bin/bash
set -euo pipefail

# Publish an upstream sync: push its commit as a new branch and open a draft pull request.
# This and upstream-series-issue.sh are the only sync scripts that need a GitHub login (gh). gh is
# always pointed at the repository of origin (GH_REPO), never at another remote such as upstream.
# The push never forces and never goes to an existing branch, so it cannot overwrite manual work.
#
# Usage: publish-upstream-sync.sh --branch B --version V --commit SHA --output DIR [--scheduled] [--dry-run]
#   --branch     base branch of the PR, such as main or release/26.4-lts
#   --version    upstream release of the sync, vX.Y.Z
#   --commit     sync commit written by "upstream_sync.py merge"
#   --output     directory with the merge.json of that commit; pr-body.md is written there
#   --scheduled  for automatic runs: do nothing, with status 0, when a PR for this version exists,
#                open or closed (a closed PR means someone decided against it); when an older sync PR
#                of the same series is open, only comment on it once per version
#   --dry-run    print what would be done, with the PR body; push nothing and change nothing on GitHub
# Without --scheduled, an open or merged PR for the version, an older open sync PR of the same
# series, or a branch whose PR was closed is an error; a closed PR alone is not.
# When the branch exists on origin without any PR, its PR is opened without pushing only if the tip
# is this sync unchanged (the PR title and the tree of --commit), as after a failed run. Any other
# branch of that name is someone's work: it is left alone, and the run fails, also with --scheduled,
# until its PR is opened by hand or the branch is deleted. PRs from forks are ignored.
# The PR links the full report at REPORT_URL, or the workflow run when run in GitHub Actions.
# Environment: REPORT_URL, UPSTREAM_URL, REPO_ROOT, GH_REPO (default: from origin), GH_TOKEN.

SCRIPT_DIR=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
SYNC_PY=$SCRIPT_DIR/upstream_sync.py
# shellcheck source=SCRIPTDIR/upstream-sync-lib.sh
source "$SCRIPT_DIR/upstream-sync-lib.sh"
REPO_ROOT=$(cd -P "${REPO_ROOT:-$SCRIPT_DIR/..}" >/dev/null 2>&1 && pwd)
LABELS="upstream-sync build-packages"

BRANCH=
VERSION=
COMMIT=
OUTPUT=
SCHEDULED=false
DRY_RUN=false
while [ $# -gt 0 ]; do
	case $1 in
	--branch | --version | --commit | --output)
		[ $# -ge 2 ] || fail "$1 needs a value"
		case $1 in
		--branch) BRANCH=$2 ;;
		--version) VERSION=$2 ;;
		--commit) COMMIT=$2 ;;
		--output) OUTPUT=$2 ;;
		esac
		shift 2
		;;
	--scheduled)
		SCHEDULED=true
		shift
		;;
	--dry-run)
		DRY_RUN=true
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*) fail "unknown option $1; see --help" ;;
	esac
done

if [ -z "$BRANCH" ] || [ -z "$VERSION" ] || [ -z "$COMMIT" ] || [ -z "$OUTPUT" ]; then
	fail "--branch, --version, --commit and --output are required; see --help"
fi
[[ $VERSION =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "--version must be vX.Y.Z, not '$VERSION'"
[[ $COMMIT =~ ^[0-9a-f]{7,64}$ ]] || fail "--commit must be a commit SHA, not '$COMMIT'"
git check-ref-format "refs/heads/$BRANCH" || fail "--branch '$BRANCH' is not a valid branch name"
command -v git >/dev/null 2>&1 || fail "git is required"
command -v python3 >/dev/null 2>&1 || fail "python3 is required"
command -v gh >/dev/null 2>&1 || fail "gh (GitHub CLI) is required to publish; it needs a GitHub login"

OUTPUT=$(absolute "$OUTPUT")
MERGE_JSON=$OUTPUT/merge.json
BODY_FILE=$OUTPUT/pr-body.md
TITLE="feat: update to upstream $VERSION"
cd "$REPO_ROOT"

# The commit must be the sync of this version that merge.json describes
SHA=$(git rev-parse --verify --quiet --end-of-options "$COMMIT^{commit}") || fail "cannot find commit $COMMIT in $REPO_ROOT"
subject=$(git log -1 --format=%s "$SHA")
[ "$subject" = "$TITLE" ] || fail "$COMMIT is not the sync commit of $VERSION; its title is: $subject"
[ -f "$MERGE_JSON" ] || fail "$MERGE_JSON is missing; pass the --output directory of upstream_sync.py merge"
recorded=$(python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["commit"], d["to"])' "$MERGE_JSON") ||
	fail "cannot read $MERGE_JSON"
[ "$recorded" = "$SHA $VERSION" ] || fail "$MERGE_JSON describes another sync ($recorded), not $SHA for $VERSION"

use_our_github_repo
check_push_target
SYNC_BRANCH=$(sync_branch_name "$BRANCH" "$VERSION")

# The full report: given, or the workflow run that has it as an artifact
REPORT=${REPORT_URL:-}
if [ -z "$REPORT" ] && [ -n "${GITHUB_RUN_ID:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
	REPORT=${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID
fi
body_args=(--merge "$MERGE_JSON" --branch "$BRANCH")
[ -z "$REPORT" ] || body_args+=(--report-url "$REPORT")
python3 -B "$SYNC_PY" pr-body "${body_args[@]}" >"$BODY_FILE" || fail "cannot write the PR body to $BODY_FILE"

[ "$DRY_RUN" != true ] || echo "Dry run: nothing is pushed and nothing is changed on GitHub."
echo "Repository: $GH_REPO"

# Read everything first; nothing below writes until the dry run has stopped
remote_ref=$(git ls-remote origin "refs/heads/$SYNC_BRANCH") || fail "cannot list the branches of origin"
head_prs=$(our_prs --head "$SYNC_BRANCH" --state all) ||
	fail "gh cannot list the PRs of $SYNC_BRANCH, or the list reached its limit of $GH_LIST_LIMIT"
open_pr=$(awk -v b="$SYNC_BRANCH" '$3 == b && $2 == "OPEN" { print "#" $1; exit }' <<<"$head_prs")
closed_line=$(awk -v b="$SYNC_BRANCH" '$3 == b && $2 != "OPEN" { print "#" $1, $2; exit }' <<<"$head_prs")
closed_pr=${closed_line%% *}
closed_how=closed
[ "${closed_line##* }" != MERGED ] || closed_how=merged

if [ -n "$open_pr" ]; then
	[ "$SCHEDULED" != true ] || {
		echo "Nothing to do: PR $open_pr for $VERSION into $BRANCH is open."
		exit 0
	}
	fail "PR $open_pr for $SYNC_BRANCH is already open; nothing was pushed"
fi
if [ -n "$closed_pr" ]; then
	[ "$SCHEDULED" != true ] || {
		if [ "$closed_how" = merged ]; then
			echo "Nothing to do: PR $closed_pr for $VERSION into $BRANCH was merged."
		else
			echo "Nothing to do: PR $closed_pr for $VERSION into $BRANCH was closed, so someone decided against it."
		fi
		exit 0
	}
	[ "$closed_how" != merged ] ||
		fail "PR $closed_pr for $VERSION into $BRANCH was already merged; nothing was pushed"
	[ -z "$remote_ref" ] ||
		fail "branch $SYNC_BRANCH exists on origin and its PR $closed_pr was $closed_how; delete the branch to publish again"
	echo "PR $closed_pr for $VERSION was $closed_how; publishing again because this run was started by hand."
fi

# An older open sync PR of the same series into the same branch holds this version back
base_prs=$(our_prs --base "$BRANCH" --state open) ||
	fail "gh cannot list the open PRs into $BRANCH, or the list reached its limit of $GH_LIST_LIMIT"
older=$(python3 -c '
import re, sys
prefix, version = sys.argv[1], sys.argv[2]
new = tuple(int(x) for x in version[1:].split("."))
for line in sys.stdin.read().splitlines():
    if not line:
        continue
    number, _, head = line.split(" ", 2)
    m = re.fullmatch(re.escape(prefix) + r"v([0-9]+)\.([0-9]+)\.([0-9]+)", head)
    if m:
        old = tuple(int(x) for x in m.groups())
        if old[:2] == new[:2] and old < new:
            print(number)
' "$(sync_branch_name "$BRANCH" "")" "$VERSION" <<<"$base_prs") || fail "cannot read the open PRs into $BRANCH"

if [ -n "$older" ]; then
	older_list=
	for number in $older; do
		older_list="${older_list:+$older_list, }#$number"
	done
	[ "$SCHEDULED" = true ] ||
		fail "the sync PR $older_list of an older release of this series is open; close it before publishing $VERSION"
	# The marker carries the version, so each newer release is mentioned once
	MARKER="<!-- upstream-sync-newer: $VERSION -->"
	to_comment=
	for number in $older; do
		bodies=$(gh api --paginate "repos/$GH_REPO/issues/$number/comments" --jq '.[].body | @json') ||
			fail "gh cannot read the comments of PR #$number"
		found=$(python3 -c '
import json, sys
print("yes" if any(sys.argv[1] in json.loads(line) for line in sys.stdin.read().splitlines() if line) else "no")
' "$MARKER" <<<"$bodies") || fail "cannot read the comments of PR #$number"
		if [ "$found" = yes ]; then
			echo "PR #$number already says that $VERSION exists."
		else
			to_comment="$to_comment $number"
		fi
	done
	COMMENT_FILE=$OUTPUT/pr-comment.md
	{
		echo "$MARKER"
		echo "Upstream released $VERSION in the same series. No second PR is opened while this one is open."
		echo
		echo "Merging or closing this PR unblocks $VERSION: the next scheduled run then opens a PR for $VERSION."
		echo "After a merge, that PR syncs from the version of this PR to $VERSION."
		echo
		echo "To move to $VERSION by hand instead, close this PR and run the sync in a checkout of \`main\` with"
		echo "\`scripts/sync-upstream.sh --branch $BRANCH --version $VERSION\`, then publish it with the command that it"
		echo "prints: \`scripts/publish-upstream-sync.sh --branch $BRANCH --version $VERSION --commit <commit> --output <directory>\`."
		echo "Conflict resolutions made here need to be carried over."
	} >"$COMMENT_FILE"
	for number in $to_comment; do
		if [ "$DRY_RUN" = true ]; then
			echo "Would comment on PR #$number, which syncs an older release of the same series, that $VERSION exists"
		else
			gh pr comment "$number" --body-file "$COMMENT_FILE" >/dev/null || fail "gh cannot comment on PR #$number"
			echo "Commented on PR #$number that $VERSION exists."
		fi
	done
	echo "No PR for $VERSION while $older_list is open."
	exit 0
fi

# A branch without any PR is reused only when it is the unchanged leftover of a failed publish of this
# sync: its tip has the PR title and the tree of --commit. Anything else is someone's branch.
REUSE=false
if [ -n "$remote_ref" ]; then
	tip=${remote_ref%%[[:space:]]*}
	[[ $tip =~ ^[0-9a-f]{40,64}$ ]] || fail "unexpected answer from git ls-remote: $remote_ref"
	tip_json=$(gh api "repos/$GH_REPO/git/commits/$tip") || fail "gh cannot read commit $tip, the tip of $SYNC_BRANCH"
	tip_info=$(python3 -c '
import json, sys
d = json.load(sys.stdin)
print(d["tree"]["sha"])
print((d["message"].splitlines() or [""])[0])
' <<<"$tip_json") || fail "cannot read commit $tip from gh"
	tip_tree=$(sed -n 1p <<<"$tip_info")
	tip_subject=$(sed -n 2p <<<"$tip_info")
	if [ "$tip_subject" = "$TITLE" ] && [ "$tip_tree" = "$(git rev-parse "$SHA^{tree}")" ]; then
		REUSE=true
	else
		# Also for a scheduled run: a branch without a PR would otherwise stall unnoticed
		fail "branch $SYNC_BRANCH exists on origin with other content than this sync (its tip $tip is not an unchanged sync commit of $VERSION) and has no PR; it was left alone and no PR was opened. Open its PR by hand with: gh pr create --draft --base '$BRANCH' --head '$SYNC_BRANCH' --title '$TITLE', or delete the branch so that a later run publishes this sync"
	fi
fi

have_labels=$(label_names) || fail "gh cannot list the labels, or the list reached its limit of $GH_LIST_LIMIT"
missing=
for label in $LABELS; do
	grep -Fxq -- "$label" <<<"$have_labels" || missing="$missing $label"
done

if [ "$DRY_RUN" = true ]; then
	for label in $missing; do
		echo "Would create the missing label $label, or open the PR without it if that is not allowed"
	done
	if [ "$REUSE" = true ]; then
		echo "Branch $SYNC_BRANCH is already on origin with this sync and no PR; would open its PR without pushing"
	else
		echo "Would push $SHA to origin as $SYNC_BRANCH"
	fi
	echo "Would open a draft PR from $SYNC_BRANCH into $BRANCH, labelled ${LABELS// /, }: $TITLE"
	echo
	echo "PR body ($BODY_FILE):"
	echo
	cat "$BODY_FILE"
	exit 0
fi

for label in $missing; do
	if create_sync_label "$label"; then
		have_labels="$have_labels
$label"
	else
		warn "label $label is missing and cannot be created; the PR is opened without it"
	fi
done

if [ "$REUSE" = true ]; then
	echo "Branch $SYNC_BRANCH is already on origin with this sync, from an earlier run whose PR was not opened; opening its PR without pushing."
else
	# A plain push of a new branch: rejected if the branch appeared in the meantime
	git push origin "$SHA:refs/heads/$SYNC_BRANCH" ||
		fail "the push of $SYNC_BRANCH to origin was rejected or failed; nothing else was done"
fi

create_args=(pr create --draft --base "$BRANCH" --head "$SYNC_BRANCH" --title "$TITLE" --body-file "$BODY_FILE")
hint_labels=
for label in $LABELS; do
	if grep -Fxq -- "$label" <<<"$have_labels"; then
		create_args+=(--label "$label")
		hint_labels="$hint_labels --label $label"
	fi
done
created=$(gh "${create_args[@]}") ||
	fail "branch $SYNC_BRANCH is on origin, but its PR could not be opened. Open it by hand with: gh pr create --draft --base '$BRANCH' --head '$SYNC_BRANCH' --title '$TITLE' --body-file '$BODY_FILE'$hint_labels. A later run opens it only while the branch holds this sync unchanged and $BRANCH has not changed; otherwise that run fails until the PR is opened or the branch is deleted"
URL=$(tail -n 1 <<<"$created")
[[ $URL =~ ^https://[^[:space:]]+$ ]] || fail "the PR was opened, but gh printed no link to it: $created"
echo "Opened $URL"
