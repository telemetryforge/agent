#!/bin/bash
set -euo pipefail

# Create or update the one issue that lists newer upstream Fluent Bit series than the ones our
# branches follow, with upstream fixes to consider backporting. The issue is found by its title
# and label among open and closed issues and updated in place. A closed issue is reopened only for
# a series that it does not list yet; the script never closes it. When no branch has a newer
# series, nothing is created.
# This and publish-upstream-sync.sh are the only sync scripts that need a GitHub login (gh). gh is
# always pointed at the repository of origin (GH_REPO), never at another remote such as upstream.
#
# Usage: upstream-series-issue.sh --check FILE [--dry-run]
#   --check    output of "upstream_sync.py check" for the tracked branches
#   --dry-run  print what would be done, with the issue body; change nothing on GitHub
# Environment: UPSTREAM_URL, REPO_ROOT, GH_REPO (default: from origin), GH_TOKEN.

SCRIPT_DIR=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
SYNC_PY=$SCRIPT_DIR/upstream_sync.py
# shellcheck source=SCRIPTDIR/upstream-sync-lib.sh
source "$SCRIPT_DIR/upstream-sync-lib.sh"
REPO_ROOT=$(cd -P "${REPO_ROOT:-$SCRIPT_DIR/..}" >/dev/null 2>&1 && pwd)
TITLE="Newer upstream Fluent Bit releases"
LABEL=upstream-sync

CHECK=
DRY_RUN=false
while [ $# -gt 0 ]; do
	case $1 in
	--check)
		[ $# -ge 2 ] || fail "$1 needs a value"
		CHECK=$2
		shift 2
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

[ -n "$CHECK" ] || fail "--check is required; see --help"
CHECK=$(absolute "$CHECK")
[ -f "$CHECK" ] || fail "$CHECK does not exist"
command -v python3 >/dev/null 2>&1 || fail "python3 is required"
command -v gh >/dev/null 2>&1 || fail "gh (GitHub CLI) is required; it needs a GitHub login"

cd "$REPO_ROOT"
use_our_github_repo
WORK=$(mktemp -d "${TMPDIR:-/tmp}/upstream-series-issue.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

[ "$DRY_RUN" != true ] || echo "Dry run: nothing is changed on GitHub."
echo "Repository: $GH_REPO"

issues=$(gh issue list --state all --label "$LABEL" --limit "$GH_LIST_LIMIT" --json number,title,state,body) ||
	fail "gh cannot list the issues labelled $LABEL"
check_gh_list <<<"$issues" >"$WORK/issues.json" ||
	fail "cannot read the issue list from gh, or it reached its limit of $GH_LIST_LIMIT"
plan=$(python3 -B "$SYNC_PY" issue-body --repo "$REPO_ROOT" --check "$CHECK" --issues "$WORK/issues.json" \
	--output "$WORK") || exit 1
read -r ACTION NUMBER REOPEN <<<"$plan" || true
case $ACTION in
none | create) ;;
edit | unchanged) [[ ${NUMBER:-} =~ ^[0-9]+$ ]] || fail "unexpected plan from issue-body: $plan" ;;
*) fail "unexpected plan from issue-body: $plan" ;;
esac

if [ "$ACTION" = none ]; then
	echo "No newer upstream series for any branch; no issue is created or changed."
	exit 0
fi

if [ "$ACTION" = create ]; then
	have_labels=$(label_names) || fail "gh cannot list the labels, or the list reached its limit of $GH_LIST_LIMIT"
	has_label=no
	! grep -Fxq -- "$LABEL" <<<"$have_labels" || has_label=yes
fi

if [ "$DRY_RUN" = true ]; then
	[ "${REOPEN:-}" != reopen ] || echo "Would reopen issue #$NUMBER, because it does not list every newer series yet"
	case $ACTION in
	create)
		[ "$has_label" = yes ] || echo "Would create the missing label $LABEL"
		echo "Would create the issue \"$TITLE\", labelled $LABEL"
		;;
	edit) echo "Would update issue #$NUMBER in place" ;;
	unchanged) echo "Issue #$NUMBER is up to date" ;;
	esac
	echo
	echo "Issue body:"
	echo
	cat "$WORK/issue.md"
	exit 0
fi

# Reopen before the edit: the edit writes the new record, after which a failed reopening
# would never be tried again
if [ "${REOPEN:-}" = reopen ]; then
	gh issue reopen "$NUMBER" >/dev/null || fail "gh cannot reopen issue #$NUMBER"
	echo "Reopened issue #$NUMBER, because it did not list every newer series."
fi
case $ACTION in
create)
	if [ "$has_label" != yes ]; then
		# The label is how the issue is found again, so an issue without it would be duplicated
		create_sync_label "$LABEL" ||
			fail "label $LABEL is missing and cannot be created; no issue was created, because the label is how it is found"
	fi
	url=$(gh issue create --title "$TITLE" --label "$LABEL" --body-file "$WORK/issue.md") ||
		fail "gh cannot create the issue"
	echo "Created $(tail -n 1 <<<"$url")"
	;;
edit)
	gh issue edit "$NUMBER" --body-file "$WORK/issue.md" >/dev/null || fail "gh cannot update issue #$NUMBER"
	echo "Updated issue #$NUMBER."
	;;
unchanged)
	echo "Issue #$NUMBER is up to date."
	;;
esac
