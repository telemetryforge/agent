#!/bin/bash
# Work out the next release tag for a commit, and refuse to release the same commit of main
# twice so that a broken main is noticed. Requires all tags to be present.
#
# The same commit of another branch is always released again, so that the regular release of a
# stable branch picks up dependency updates, such as newer base images. It only gets a warning,
# which says so when the branch has newer commits: then none of them has passed its tests.
#
# Required environment variables:
#   BRANCH - Branch to release: "main" uses vYY.M.W, others the next number after the last tag
#   SHA - The commit to release, or "none" to only work out the tag, e.g. for the next version
#   TAG_PREFIX - Series of the tags of a branch that is not main, e.g. "v26.4" or "v26.4*"
#
# Optional environment variables:
#   ALLOW_REPEAT - Set to "true" to release a commit of main again, e.g. to refresh the base images
#   RELEASE_DATE - Use this date instead of today, e.g. 2026-12-21 or "+7 days"
set -euo pipefail

BRANCH=${BRANCH:?"ERROR: BRANCH environment variable is required"}
SHA=${SHA:?"ERROR: SHA environment variable is required"}
ALLOW_REPEAT=${ALLOW_REPEAT:-false}
RELEASE_DATE=$(date -d "${RELEASE_DATE:-today}" +%F)

# Print the release tags (vX.Y.Z) of the given tag list arguments, oldest first.
# The pattern of git only narrows the list: "v25.10.*" also matches "v25.10.1-rc1".
# A failure of git, such as for a commit it does not know, is a failure: no tags at all
# would let the same commit be released twice.
release_tags() {
	local series_regex=$1 tags
	shift
	if ! tags=$(git tag --list --sort=version:refname "$@"); then
		echo "ERROR: cannot list the tags: git tag --list $*" >&2
		return 1
	fi
	grep -E "^${series_regex}\.[0-9]+$" <<<"$tags" || true
}

if [[ "$BRANCH" == "main" ]]; then
	SERIES_REGEX='v[0-9]+\.[0-9]+'
	TAG_PATTERN='v*'
	# An LTS release can tag the commit that main is at too. The series of the LTS branches
	# are not main releases any more, so do not count their tags.
	LTS_SERIES=$(git for-each-ref --format='%(refname:lstrip=-1)' 'refs/heads/release/*-lts' 'refs/remotes/*/release/*-lts' |
		sed -n 's/^\([0-9]*\.[0-9]*\)-lts$/v\1/p' | paste -sd' ')
else
	TAG_PREFIX=${TAG_PREFIX:?"ERROR: TAG_PREFIX environment variable is required"}
	# Accept "v26.4", "v26.4." and "v26.4*" for the series v26.4, but not "v26.40"
	SERIES=${TAG_PREFIX%\*}
	SERIES=${SERIES%.}
	if [[ ! "$SERIES" =~ ^v[0-9]+\.[0-9]+$ ]]; then
		echo "ERROR: TAG_PREFIX must name a series like v26.4, not '$TAG_PREFIX'" >&2
		exit 1
	fi
	SERIES_REGEX=${SERIES//./\\.}
	TAG_PATTERN="$SERIES.*"
	LTS_SERIES=""
fi

if [[ "$SHA" != "none" ]]; then
	# git tag --points-at lists nothing for a full SHA that it does not have, which would
	# pass the check below
	if ! git rev-parse -q --verify "$SHA^{commit}" >/dev/null; then
		echo "ERROR: $SHA is not a commit of this repository, fetch it with its tags first" >&2
		exit 1
	fi
	RELEASED_AS=""
	# Not in the list of the loop, where a failure would be ignored
	TAGS=$(release_tags "$SERIES_REGEX" --points-at "$SHA" "$TAG_PATTERN")
	for TAG in $TAGS; do
		if [[ " $LTS_SERIES " != *" ${TAG%.*} "* ]]; then
			RELEASED_AS="${RELEASED_AS:+$RELEASED_AS }$TAG"
		fi
	done
	if [[ -n "$RELEASED_AS" ]]; then
		MESSAGE="Commit $SHA of $BRANCH was already released as: $RELEASED_AS."
		if [[ "$BRANCH" == "main" ]]; then
			MESSAGE="$MESSAGE No newer commit has passed its tests."
			if [[ "$ALLOW_REPEAT" != "true" ]]; then
				echo "::error::$MESSAGE Fix the build, or run this by hand with allow-repeat to release it again."
				exit 1
			fi
		else
			# The remote branch is the one that is up to date in a workflow checkout
			HEAD_SHA=$(git rev-parse -q --verify "refs/remotes/origin/$BRANCH^{commit}" ||
				git rev-parse -q --verify "refs/heads/$BRANCH^{commit}" || true)
			if [[ -z "$HEAD_SHA" ]]; then
				MESSAGE="$MESSAGE Cannot find branch $BRANCH to check for newer commits."
			elif [[ "$HEAD_SHA" == "$(git rev-parse "$SHA^{commit}")" ]]; then
				MESSAGE="$MESSAGE It is still the head of the branch."
			elif ! git merge-base --is-ancestor "$SHA" "$HEAD_SHA"; then
				MESSAGE="$MESSAGE It is not in the history of $BRANCH any more."
			else
				MESSAGE="$MESSAGE $BRANCH has newer commits and none of them has passed its tests: fix the build of $BRANCH."
			fi
			MESSAGE="$MESSAGE Releasing it again to pick up dependency updates."
		fi
		echo "::warning::$MESSAGE"
	fi
fi

if [[ "$BRANCH" == "main" ]]; then
	# Format: vYY.M.W, for the Monday of this week as a scheduled run can start a day late.
	# W is the week of the month of that Monday, so a month with five Mondays has a fifth release.
	DAYS_SINCE_MONDAY=$(($(date -d "$RELEASE_DATE" +%u) - 1))
	MONDAY=$(date -d "$RELEASE_DATE - $DAYS_SINCE_MONDAY days" +%F)
	SERIES=$(date -d "$MONDAY" +v%y.%-m)
	NUMBER=$((($(date -d "$MONDAY" +%-d) - 1) / 7 + 1))
	# The number may be in use after an extra release
	while git rev-parse -q --verify "refs/tags/$SERIES.$NUMBER" >/dev/null; do
		NUMBER=$((NUMBER + 1))
	done
	# Versions only go up: after a release ahead of its week, such as v26.12.4 with no
	# v26.12.2, the free number of an earlier week is older than the last release.
	LAST_TAG=""
	TAGS=$(release_tags "$SERIES_REGEX" "$TAG_PATTERN")
	for TAG in $TAGS; do
		if [[ " $LTS_SERIES " != *" ${TAG%.*} "* ]]; then
			LAST_TAG=$TAG
		fi
	done
	if [[ -n "$LAST_TAG" ]]; then
		NEWEST=$(printf '%s\n' "$LAST_TAG" "$SERIES.$NUMBER" | sort -V | tail -n 1)
		if [[ "$NEWEST" == "$LAST_TAG" ]]; then
			SERIES=${LAST_TAG%.*}
			NUMBER=$((${LAST_TAG##*.} + 1))
		fi
	fi
else
	# tail reads all of its input, unlike head which can make git fail with SIGPIPE
	LAST_TAG=$(release_tags "$SERIES_REGEX" "$TAG_PATTERN" | tail -n 1)
	if [[ ! "$LAST_TAG" =~ ^(v[0-9]+\.[0-9]+)\.([0-9]+)$ ]]; then
		echo "ERROR: no usable last tag for '$TAG_PREFIX': '$LAST_TAG'" >&2
		exit 1
	fi
	NUMBER=$((BASH_REMATCH[2] + 1))
fi

TAG_NAME=$SERIES.$NUMBER
echo "INFO: next tag for $SHA of $BRANCH is $TAG_NAME"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
	echo "tag-name=$TAG_NAME" >>"$GITHUB_OUTPUT"
fi
