#!/bin/bash
# Print the container platforms to build as a JSON array, for a workflow matrix.
# They come from `container_platforms` in build-config.json, so each branch can have its own:
# for example 25.10 has no s390x, as its Debian base image is not published for it.
#
# Optional environment variables:
#   CONFIG    - The build configuration (defaults to build-config.json)
#   REQUESTED - A JSON array of the platforms asked for, such as from a PR build comment.
#               Only those the branch builds are kept. Empty means all of them.
#   GITHUB_OUTPUT - If set, the result is also written there as `platforms`
set -euo pipefail

CONFIG=${CONFIG:-build-config.json}
REQUESTED=${REQUESTED:-}
DEFAULT='["amd64","arm64","s390x"]'

if [[ ! -f "$CONFIG" ]]; then
	echo "ERROR: $CONFIG not found" >&2
	exit 1
fi

SUPPORTED=$(jq -c --argjson default "$DEFAULT" '.container_platforms // $default' "$CONFIG")
if ! jq -e 'type == "array" and length > 0 and all(type == "string")' <<<"$SUPPORTED" >/dev/null; then
	echo "ERROR: container_platforms in $CONFIG must be a list of platform names" >&2
	exit 1
fi

if [[ -z "$REQUESTED" ]]; then
	PLATFORMS=$SUPPORTED
else
	if ! jq -e 'type == "array"' <<<"$REQUESTED" >/dev/null 2>&1; then
		echo "ERROR: REQUESTED must be a JSON array, got: $REQUESTED" >&2
		exit 1
	fi
	PLATFORMS=$(jq -c --argjson supported "$SUPPORTED" 'map(select(. as $p | $supported | index($p)))' <<<"$REQUESTED")
	SKIPPED=$(jq -c --argjson supported "$SUPPORTED" 'map(select(. as $p | $supported | index($p) | not))' <<<"$REQUESTED")
	if [[ "$SKIPPED" != "[]" ]]; then
		echo "WARNING: this branch does not build $SKIPPED, building $PLATFORMS" >&2
	fi
	if [[ "$PLATFORMS" == "[]" ]]; then
		echo "ERROR: none of $REQUESTED is built on this branch, which builds $SUPPORTED" >&2
		exit 1
	fi
fi

echo "$PLATFORMS"
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
	echo "platforms=$PLATFORMS" >>"$GITHUB_OUTPUT"
fi
