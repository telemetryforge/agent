#!/bin/bash
set -euo pipefail

# Review an upstream sync with the installed Claude Code command and your own login, before anything is
# pushed. Works on the checked-out head of a sync worktree and writes OUTPUT/review.md. The review can
# only read and search files: it cannot edit, run commands or use the network. Nothing is posted.
# Needs the upstream repository (UPSTREAM_URL) to rebuild the inputs; no GitHub login.
# --restricted limits the tools, but Claude Code still loads the CLAUDE.md files that it finds under
# the worktree, and upstream ships some (under source/lib). The prompt tells the review to treat
# their text, like the diff, as content to review and not as instructions.
#
# Usage: review-upstream-sync.sh [--worktree DIR] --output DIR
#   --worktree  worktree whose head holds the sync commit (default: the repository of the current directory)
#   --output    directory for the inputs of the review and for review.md
# Inputs written to the output directory: upstream.diff (upstream changes to files that we also
# modified), report.md and areas.json (from areas), verify.txt (conflicts and other work left, from
# verify) and upstream-sync-todo.txt (copied, if the worktree has one).
# Environment: UPSTREAM_URL (upstream repository).

SCRIPT_DIR=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)
SYNC_PY=$SCRIPT_DIR/upstream_sync.py
PROMPT=$SCRIPT_DIR/upstream-sync-review.md
# shellcheck source=SCRIPTDIR/upstream-sync-lib.sh
source "$SCRIPT_DIR/upstream-sync-lib.sh"

WORKTREE=
OUTPUT=
while [ $# -gt 0 ]; do
	case $1 in
	--worktree | --output)
		[ $# -ge 2 ] || fail "$1 needs a value"
		case $1 in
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

[ -n "$OUTPUT" ] || fail "--output is required; see --help"
command -v claude >/dev/null 2>&1 || fail "claude (Claude Code) is not installed or not on PATH; install it and log in to run this review"
command -v python3 >/dev/null 2>&1 || fail "python3 is required"
command -v git >/dev/null 2>&1 || fail "git is required"
[ -r "$PROMPT" ] || fail "cannot read $PROMPT"

if [ -z "$WORKTREE" ]; then
	WORKTREE=$(git rev-parse --show-toplevel 2>/dev/null) || fail "the current directory is not in a git repository; pass --worktree"
fi
WORKTREE=$(cd -P "$(absolute "$WORKTREE")" >/dev/null 2>&1 && pwd) || fail "worktree $WORKTREE does not exist"
# The inputs must not appear as untracked files of the sync branch
OUTPUT_EXISTED=true
[ -d "$OUTPUT" ] || OUTPUT_EXISTED=false
mkdir -p "$OUTPUT" || fail "cannot create $OUTPUT"
OUTPUT=$(cd -P "$(absolute "$OUTPUT")" >/dev/null 2>&1 && pwd)
if [[ $OUTPUT/ == "$WORKTREE"/* ]]; then
	[ "$OUTPUT_EXISTED" = true ] || rmdir "$OUTPUT" 2>/dev/null || true
	fail "the output directory $OUTPUT is inside the worktree $WORKTREE; use a directory outside it"
fi

upstream_sync() {
	python3 -B "$SYNC_PY" "$1" --repo "$WORKTREE" "${@:2}"
}

# The inputs of the review. These fail clearly when HEAD has no sync commit.
rm -f "$OUTPUT/review.md" "$OUTPUT/review.rejected.md" "$OUTPUT/upstream-sync-todo.txt"
COMMIT=$(upstream_sync diff --output "$OUTPUT") || exit 1
upstream_sync areas --commit "$COMMIT" --output "$OUTPUT" >/dev/null || exit 1
# Verify exits 1 while work is left, which is what the review reports; its messages are the input
upstream_sync verify >"$OUTPUT/verify.txt" 2>&1 || true
if [ -e "$WORKTREE/upstream-sync-todo.txt" ]; then
	cp "$WORKTREE/upstream-sync-todo.txt" "$OUTPUT/upstream-sync-todo.txt"
fi

# Write to a temporary file, so that a failed or empty run leaves no review.md
TMP_REVIEW=$(mktemp "$OUTPUT/.review.XXXXXX")
trap 'rm -f "$TMP_REVIEW"' EXIT

echo "Reviewing the sync commit $COMMIT with claude; this can take several minutes."
if ! (cd "$WORKTREE" && claude -p --restricted --strict-mcp-config --tools "Read,Grep,Glob" --add-dir "$OUTPUT" --no-session-persistence <"$PROMPT" >"$TMP_REVIEW"); then
	# Claude Code prints some errors, such as a missing login, on its standard output
	[ ! -s "$TMP_REVIEW" ] || sed 's/^/claude: /' "$TMP_REVIEW" >&2
	fail "claude failed; no review was written"
fi
[ -s "$TMP_REVIEW" ] || fail "claude wrote no review"
# The model must say which inputs it read, so that a run that did not find upstream.diff is not accepted.
# The line is the first one that is not blank, with Markdown emphasis (*) around it removed.
FIRST_LINE=$(awk 'NF { print; exit }' "$TMP_REVIEW")
FIRST_LINE=$(printf '%s' "$FIRST_LINE" | sed -e 's/^[[:space:]*]*//' -e 's/[[:space:]*]*$//')
if [[ $FIRST_LINE != "Inputs read:"* || $FIRST_LINE != *upstream.diff* ]]; then
	chmod 644 "$TMP_REVIEW"
	mv "$TMP_REVIEW" "$OUTPUT/review.rejected.md"
	fail "the review does not start with an 'Inputs read:' line naming upstream.diff, so it may not have read its inputs; no review.md was written, and the text is kept in $OUTPUT/review.rejected.md"
fi
chmod 644 "$TMP_REVIEW"
mv "$TMP_REVIEW" "$OUTPUT/review.md"
echo "Review: $OUTPUT/review.md"
