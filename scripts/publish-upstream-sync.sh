#!/bin/bash
set -euo pipefail

# Publish an upstream sync: push its commit as a new branch and open a draft pull request.
# This and upstream-series-issue.sh are the only sync scripts that need a GitHub login (gh).
# The push never forces and never goes to an existing branch, so it cannot overwrite manual work.
#
# Usage: publish-upstream-sync.sh --branch B --version V --commit SHA --output DIR [--scheduled] [--dry-run]
#   --branch     base branch of the PR, such as main or release/26.4-lts
#   --version    upstream release of the sync, vX.Y.Z
#   --commit     sync commit written by "upstream_sync.py merge"
#   --output     directory with the merge.json of that commit; pr-body.md is written there
#   --scheduled  for automatic runs: do nothing, with status 0, when the branch or a PR for this
#                version exists, open or closed (a closed PR means someone decided against it)
#   --dry-run    print what would be done, with the PR body; push nothing and change nothing on GitHub
# Without --scheduled, an existing branch or open PR for the version is an error; a closed PR is not.
# An older open sync PR of the same series into the same branch gets one comment pointing to the new PR.
# The PR links the full report at REPORT_URL, or the workflow run when run in GitHub Actions.
# Environment: REPORT_URL, UPSTREAM_URL, REPO_ROOT, and GH_TOKEN or GH_REPO for gh.

SCRIPT_DIR=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
SYNC_PY=$SCRIPT_DIR/upstream_sync.py
# shellcheck source=SCRIPTDIR/upstream-sync-lib.sh
source "$SCRIPT_DIR/upstream-sync-lib.sh"
REPO_ROOT=$(cd -P "${REPO_ROOT:-$SCRIPT_DIR/..}" >/dev/null 2>&1 && pwd)
LABELS="upstream-sync build-packages"

fail() {
	echo "ERROR: $*" >&2
	exit 1
}

warn() {
	echo "WARNING: $*" >&2
}

usage() {
	sed -n '/^# Usage:/,/^# Environment:/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"
}

# Make a path absolute without requiring it to exist
absolute() {
	case $1 in
	/*) printf '%s\n' "$1" ;;
	*) printf '%s/%s\n' "$PWD" "$1" ;;
	esac
}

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

SYNC_BRANCH=$(sync_branch_name "$BRANCH" "$VERSION")

# The full report: given, or the workflow run that has it as an artifact
REPORT=${REPORT_URL:-}
if [ -z "$REPORT" ] && [ -n "${GITHUB_RUN_ID:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
	REPORT=${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID
fi
body_args=(--merge "$MERGE_JSON" --branch "$BRANCH")
[ -z "$REPORT" ] || body_args+=(--report-url "$REPORT")
python3 -B "$SYNC_PY" pr-body "${body_args[@]}" >"$BODY_FILE" || fail "cannot write the PR body to $BODY_FILE"

# Read everything first; nothing below writes until the dry run has stopped
remote_ref=$(git ls-remote origin "refs/heads/$SYNC_BRANCH") || fail "cannot list the branches of origin"
prs=$(gh pr list --head "$SYNC_BRANCH" --state all --limit 100 --json number,state) ||
	fail "gh cannot list the PRs of $SYNC_BRANCH"
existing=$(python3 -c '
import json, sys
for p in json.load(sys.stdin):
    print(int(p["number"]), p["state"])
' <<<"$prs") || fail "cannot read the PR list from gh: $prs"
open_pr=$(awk 'NF == 2 && $2 == "OPEN" { print "#" $1; exit }' <<<"$existing")
closed_pr=$(awk 'NF == 2 && $2 != "OPEN" { print "#" $1; exit }' <<<"$existing")

if [ "$SCHEDULED" = true ]; then
	if [ -n "$remote_ref" ]; then
		echo "Nothing to do: branch $SYNC_BRANCH already exists on origin."
		exit 0
	fi
	if [ -n "$open_pr$closed_pr" ]; then
		echo "Nothing to do: PR ${open_pr:-$closed_pr} already exists for $VERSION into $BRANCH."
		exit 0
	fi
else
	[ -z "$remote_ref" ] ||
		fail "branch $SYNC_BRANCH already exists on origin; nothing was pushed. Continue in its PR, or delete the branch to publish again"
	[ -z "$open_pr" ] || fail "PR $open_pr for $SYNC_BRANCH is already open; nothing was pushed"
	[ -z "$closed_pr" ] || echo "PR $closed_pr for $VERSION was closed; publishing again because this run was started by hand."
fi

# Older open sync PRs of the same series into the same branch, which get one comment each
base_prs=$(gh pr list --base "$BRANCH" --state open --limit 200 --json number,headRefName) ||
	fail "gh cannot list the open PRs into $BRANCH"
older=$(python3 -c '
import json, re, sys
prefix, version = sys.argv[1], sys.argv[2]
new = tuple(int(x) for x in version[1:].split("."))
for p in json.load(sys.stdin):
    m = re.fullmatch(re.escape(prefix) + r"v([0-9]+)\.([0-9]+)\.([0-9]+)", p.get("headRefName") or "")
    if m:
        old = tuple(int(x) for x in m.groups())
        if old[:2] == new[:2] and old < new:
            print(int(p["number"]))
' "$(sync_branch_name "$BRANCH" "")" "$VERSION" <<<"$base_prs") || fail "cannot read the PR list from gh: $base_prs"

# The marker, not the wording, tells that a PR already points to the PR of this version
MARKER="<!-- upstream-sync-newer: $VERSION -->"
to_comment=
for number in $older; do
	comments=$(gh pr view "$number" --json comments) || fail "gh cannot read the comments of PR #$number"
	found=$(python3 -c '
import json, sys
comments = json.load(sys.stdin).get("comments") or []
print("yes" if any(sys.argv[1] in (c.get("body") or "") for c in comments) else "no")
' "$MARKER" <<<"$comments") || fail "cannot read the comments of PR #$number"
	if [ "$found" = yes ]; then
		echo "PR #$number already points to the PR of $VERSION."
	else
		to_comment="$to_comment $number"
	fi
done

label_list=$(gh label list --limit 1000 --json name) || fail "gh cannot list the labels"
have_labels=$(python3 -c 'import json, sys; print("\n".join(l["name"] for l in json.load(sys.stdin)))' <<<"$label_list") ||
	fail "cannot read the label list from gh"
missing=
for label in $LABELS; do
	grep -Fxq -- "$label" <<<"$have_labels" || missing="$missing $label"
done

if [ "$DRY_RUN" = true ]; then
	echo "Dry run: nothing is pushed and nothing is changed on GitHub."
	for label in $missing; do
		echo "Would create the missing label $label, or open the PR without it if that is not allowed"
	done
	echo "Would push $SHA to origin as $SYNC_BRANCH"
	echo "Would open a draft PR from $SYNC_BRANCH into $BRANCH, labelled ${LABELS// /, }: $TITLE"
	for number in $to_comment; do
		echo "Would comment on PR #$number, an older sync of the same series, with a link to the new PR"
	done
	echo
	echo "PR body ($BODY_FILE):"
	echo
	cat "$BODY_FILE"
	exit 0
fi

for label in $missing; do
	if ! gh label create "$label" --color 0e8a16 --description "Upstream Fluent Bit sync" >/dev/null; then
		warn "label $label is missing and cannot be created; the PR is opened without it"
	fi
done
label_list=$(gh label list --limit 1000 --json name) || fail "gh cannot list the labels"
have_labels=$(python3 -c 'import json, sys; print("\n".join(l["name"] for l in json.load(sys.stdin)))' <<<"$label_list") ||
	fail "cannot read the label list from gh"

# A plain push of a new branch: rejected if the branch appeared in the meantime
git push origin "$SHA:refs/heads/$SYNC_BRANCH" ||
	fail "the push of $SYNC_BRANCH to origin was rejected or failed; nothing else was done"

create_args=(pr create --draft --base "$BRANCH" --head "$SYNC_BRANCH" --title "$TITLE" --body-file "$BODY_FILE")
for label in $LABELS; do
	if grep -Fxq -- "$label" <<<"$have_labels"; then
		create_args+=(--label "$label")
	fi
done
created=$(gh "${create_args[@]}") ||
	fail "branch $SYNC_BRANCH was pushed, but the PR could not be opened. Open it by hand with: gh pr create --draft --base '$BRANCH' --head '$SYNC_BRANCH' --title '$TITLE' --body-file '$BODY_FILE'"
URL=$(tail -n 1 <<<"$created")
[[ $URL =~ ^https://[^[:space:]]+$ ]] || fail "the PR was opened, but gh printed no link to it: $created"
echo "Opened $URL"

COMMENT_FILE=$OUTPUT/pr-comment.md
{
	echo "$MARKER"
	echo "Upstream released $VERSION in the same series. It is synced in $URL, which also has the upstream"
	echo "changes of this PR. This PR can be closed if that one is taken instead. Conflict resolutions made"
	echo "here need to be carried over."
} >"$COMMENT_FILE"
failed=
for number in $to_comment; do
	if gh pr comment "$number" --body-file "$COMMENT_FILE" >/dev/null; then
		echo "Commented on PR #$number, an older sync of the same series."
	else
		failed="$failed #$number"
	fi
done
[ -z "$failed" ] || fail "the PR was opened, but the comment pointing to it could not be added to:$failed"
