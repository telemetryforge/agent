#!/bin/bash
# Shared by the upstream sync scripts. Source it: it only defines functions and constants.
# The gh functions are for publish-upstream-sync.sh and upstream-series-issue.sh only.

# Lists from gh are requested up to this many entries; a list that reaches it is an error,
# so that nothing is cut silently. Lowered in tests.
GH_LIST_LIMIT=${UPSTREAM_SYNC_GH_LIMIT:-1000}

fail() {
	echo "ERROR: $*" >&2
	exit 1
}

warn() {
	echo "WARNING: $*" >&2
}

# Print the usage comment of the running script: its lines from "# Usage:" to "# Environment:"
usage() {
	sed -n '/^# Usage:/,/^# Environment:/s/^# \{0,1\}//p' "$0"
}

# Make a path absolute without requiring it to exist
absolute() {
	case $1 in
	/*) printf '%s\n' "$1" ;;
	*) printf '%s/%s\n' "$PWD" "$1" ;;
	esac
}

# Print the branch of a sync: sync/upstream-<base branch, with / as ->-<version>.
# With an empty version, print the prefix shared by every sync branch of that base branch.
sync_branch_name() {
	printf 'sync/upstream-%s-%s\n' "${1//\//-}" "$2"
}

# Print owner/repo of a GitHub remote URL: https://[user@]github.com/o/r, git@github.com:o/r or
# ssh://git@github.com[:port]/o/r, each with or without .git and a trailing slash. Fails for others.
github_repo_of_url() {
	local url=${1%/} pattern
	pattern='^(https://([^@/]+@)?github\.com/|git@github\.com:|ssh://git@github\.com(:[0-9]+)?/)([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$'
	[[ $url =~ $pattern ]] || return 1
	local owner=${BASH_REMATCH[4]} repo=${BASH_REMATCH[5]%.git}
	[ -n "$repo" ] || return 1
	printf '%s/%s\n' "$owner" "$repo"
}

# Export GH_REPO as owner/repo of origin, so that gh never picks another remote such as upstream,
# and GH_HOST=github.com with it, so that a GH_HOST set for another server cannot redirect gh.
# An already set, non-empty GH_REPO must be owner/repo (a trailing .git is dropped) and is kept,
# also on github.com. Refuses fluent/fluent-bit.
use_our_github_repo() {
	local repo url lower
	if [ -n "${GH_REPO:-}" ]; then
		repo=${GH_REPO%.git}
		[[ $repo =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || fail "GH_REPO must be owner/repo, not '$GH_REPO'"
	else
		url=$(git config --get remote.origin.url) || fail "this repository has no origin remote; set GH_REPO to owner/repo"
		repo=$(github_repo_of_url "$url") ||
			fail "cannot tell the GitHub repository from the origin URL $url; set GH_REPO to owner/repo"
	fi
	export GH_HOST=github.com
	lower=$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]')
	[ "$lower" != fluent/fluent-bit ] ||
		fail "the repository is $repo, which is upstream fluent/fluent-bit; run this in a clone of our repository or set GH_REPO"
	export GH_REPO=$repo
}

# Fail unless every push to origin goes to the repository that GH_REPO names; a pushurl or
# pushInsteadOf could send it elsewhere, and git pushes to each of several push URLs
check_push_target() {
	local urls url repo want
	urls=$(git remote get-url --push --all origin) || fail "cannot read the push URLs of origin"
	[ -n "$urls" ] || fail "origin has no push URL"
	want=$(printf '%s' "$GH_REPO" | tr '[:upper:]' '[:lower:]')
	while IFS= read -r url; do
		repo=$(github_repo_of_url "$url") ||
			fail "origin pushes to $url, which is not the GitHub repository $GH_REPO; nothing was done"
		[ "$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]')" = "$want" ] ||
			fail "origin pushes to $repo, not to $GH_REPO that gh works on; nothing was done"
	done <<<"$urls"
}

# Check that a gh JSON list on stdin is shorter than GH_LIST_LIMIT and print it again
# (python3 reads the list once; the caller parses what it needs)
check_gh_list() {
	python3 -c '
import json, sys
data = json.load(sys.stdin)
if not isinstance(data, list):
    sys.exit("gh did not print a list")
if len(data) >= int(sys.argv[1]):
    sys.exit("gh printed %d entries, the list limit, so some may be missing" % len(data))
print(json.dumps(data))
' "$GH_LIST_LIMIT"
}

# Print "number state headRefName" for each PR of our repository that gh pr list finds with the
# given arguments; PRs from forks are left out, as they can use our branch names
our_prs() {
	local json
	json=$(gh pr list "$@" --limit "$GH_LIST_LIMIT" --json number,state,headRefName,isCrossRepository) || return 1
	json=$(check_gh_list <<<"$json") || return 1
	python3 -c '
import json, sys
for p in json.load(sys.stdin):
    if not p.get("isCrossRepository"):
        print(int(p["number"]), p["state"], p["headRefName"])
' <<<"$json"
}

# Print the label names of the repository, one per line
label_names() {
	local json
	json=$(gh label list --limit "$GH_LIST_LIMIT" --json name) || return 1
	json=$(check_gh_list <<<"$json") || return 1
	python3 -c 'import json, sys; print("\n".join(l["name"] for l in json.load(sys.stdin)))' <<<"$json"
}

# Create a label of the upstream sync; fails when the token may not create labels
create_sync_label() {
	gh label create "$1" --color 0e8a16 --description "Upstream Fluent Bit sync" >/dev/null
}
