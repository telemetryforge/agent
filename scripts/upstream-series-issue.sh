#!/bin/bash
set -euo pipefail

# Create or update the one issue that lists newer upstream Fluent Bit series than the ones our
# branches follow, with upstream fixes to consider backporting to each branch. The issue is found
# by its title and label among open and closed issues and updated in place. A closed issue is
# reopened only for a version that it does not list yet; the script never closes it. When no
# branch has a newer series, nothing is created.
# This and publish-upstream-sync.sh are the only sync scripts that need a GitHub login (gh).
#
# Usage: upstream-series-issue.sh --check FILE [--dry-run]
#   --check    output of "upstream_sync.py check" for the tracked branches
#   --dry-run  print what would be done, with the issue body; change nothing on GitHub
# Environment: UPSTREAM_URL, REPO_ROOT, and GH_TOKEN or GH_REPO for gh.

SCRIPT_DIR=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
SYNC_PY=$SCRIPT_DIR/upstream_sync.py
REPO_ROOT=$(cd -P "${REPO_ROOT:-$SCRIPT_DIR/..}" >/dev/null 2>&1 && pwd)
TITLE="Newer upstream Fluent Bit releases"
LABEL=upstream-sync

fail() {
	echo "ERROR: $*" >&2
	exit 1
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

WORK=$(mktemp -d "${TMPDIR:-/tmp}/upstream-series-issue.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
cd "$REPO_ROOT"

gh issue list --state all --label "$LABEL" --limit 200 --json number,title,state,body >"$WORK/issues.json" ||
	fail "gh cannot list the issues labelled $LABEL"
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
	label_list=$(gh label list --limit 1000 --json name) || fail "gh cannot list the labels"
	has_label=$(python3 -c '
import json, sys
print("yes" if any(l["name"] == sys.argv[1] for l in json.load(sys.stdin)) else "no")
' "$LABEL" <<<"$label_list") || fail "cannot read the label list from gh"
fi

if [ "$DRY_RUN" = true ]; then
	echo "Dry run: nothing is changed on GitHub."
	case $ACTION in
	create)
		[ "$has_label" = yes ] || echo "Would create the missing label $LABEL"
		echo "Would create the issue \"$TITLE\", labelled $LABEL"
		;;
	edit) echo "Would update issue #$NUMBER in place" ;;
	unchanged) echo "Issue #$NUMBER is up to date" ;;
	esac
	[ "${REOPEN:-}" != reopen ] || echo "Would reopen issue #$NUMBER, because it does not list every newer version yet"
	echo
	echo "Issue body:"
	echo
	cat "$WORK/issue.md"
	exit 0
fi

case $ACTION in
create)
	if [ "$has_label" != yes ]; then
		# The label is how the issue is found again, so an issue without it would be duplicated
		gh label create "$LABEL" --color 0e8a16 --description "Upstream Fluent Bit sync" >/dev/null ||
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
if [ "${REOPEN:-}" = reopen ]; then
	gh issue reopen "$NUMBER" >/dev/null || fail "gh cannot reopen issue #$NUMBER"
	echo "Reopened issue #$NUMBER, because it did not list every newer version."
fi
