#!/bin/bash
# Work out the next release tag for a commit, and refuse to release the same commit of main
# twice so that a broken main is noticed. Requires all tags to be present.
#
# Required environment variables:
#   BRANCH - Branch to release: "main" uses vYY.M.W, others the next number after the last tag
#   SHA - The commit to release
#   TAG_PREFIX - Glob for the existing tags of a branch that is not main, e.g. "v26.4*"
#
# Optional environment variables:
#   ALLOW_REPEAT - Set to "true" to release a commit again, e.g. to refresh the base images
#   RELEASE_DATE - Use this date instead of today, e.g. 2026-12-21
set -euo pipefail

BRANCH=${BRANCH:?"ERROR: BRANCH environment variable is required"}
SHA=${SHA:?"ERROR: SHA environment variable is required"}
ALLOW_REPEAT=${ALLOW_REPEAT:-false}
RELEASE_DATE=${RELEASE_DATE:-$(date +%F)}

if [[ "$BRANCH" == "main" ]]; then
	TAG_PREFIX='v*'
else
	TAG_PREFIX=${TAG_PREFIX:?"ERROR: TAG_PREFIX environment variable is required"}
fi

RELEASED_AS=$(git tag --points-at "$SHA" --list "$TAG_PREFIX" --sort=version:refname | paste -sd' ')
if [[ -n "$RELEASED_AS" ]]; then
	MESSAGE="Commit $SHA of $BRANCH was already released as: $RELEASED_AS. No newer commit has passed its tests."
	if [[ "$BRANCH" == "main" && "$ALLOW_REPEAT" != "true" ]]; then
		echo "::error::$MESSAGE Fix the build, or run this by hand with allow-repeat to release it again."
		exit 1
	fi
	echo "::warning::$MESSAGE"
fi

if [[ "$BRANCH" == "main" ]]; then
	# Format: vYY.M.W, for the Monday of this week as a scheduled run can start a day late
	DAYS_SINCE_MONDAY=$(($(date -d "$RELEASE_DATE" +%u) - 1))
	MONDAY=$(date -d "$RELEASE_DATE - $DAYS_SINCE_MONDAY days" +%F)
	SERIES=$(date -d "$MONDAY" +v%y.%-m)
	NUMBER=$((($(date -d "$MONDAY" +%-d) - 1) / 7 + 1))
	# The number may be in use after an extra release
	while git rev-parse -q --verify "refs/tags/$SERIES.$NUMBER" >/dev/null; do
		NUMBER=$((NUMBER + 1))
	done
else
	LAST_TAG=$(git tag --list "$TAG_PREFIX" --sort=-version:refname | head -n 1)
	if [[ ! "$LAST_TAG" =~ ^(v[0-9]+\.[0-9]+)\.([0-9]+)$ ]]; then
		echo "ERROR: no usable last tag for '$TAG_PREFIX': '$LAST_TAG'" >&2
		exit 1
	fi
	SERIES=${BASH_REMATCH[1]}
	NUMBER=$((BASH_REMATCH[2] + 1))
fi

TAG_NAME=$SERIES.$NUMBER
echo "INFO: next tag for $SHA of $BRANCH is $TAG_NAME"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
	echo "tag-name=$TAG_NAME" >>"$GITHUB_OUTPUT"
fi
