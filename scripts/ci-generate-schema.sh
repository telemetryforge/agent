#!/bin/bash
set -euo pipefail

# Write the JSON schema of the agent in each release image to the output folder.
# Usage: ci-generate-schema.sh <output dir> <UBI image> <Debian image>
#
# The files only reach the output folder once every schema was generated and is valid JSON,
# so a failure does not leave a partial file there to be uploaded.

if [[ $# -ne 3 ]]; then
	echo "Usage: $0 <output dir> <UBI image> <Debian image>" >&2
	exit 1
fi

OUTPUT_DIR=$1
UBI_IMAGE=$2
DEBIAN_IMAGE=$3

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

generate() {
	local image=$1 file=$2
	echo "INFO: Generating JSON schema from $image"
	if ! docker run --rm "$image" -J >"$WORK_DIR/$file"; then
		echo "ERROR: Failed to generate the JSON schema from $image" >&2
		exit 1
	fi
	# An empty or null document is valid JSON but not a schema
	if ! jq -e 'type == "object"' "$WORK_DIR/$file" >/dev/null; then
		echo "ERROR: The JSON schema from $image is not a JSON object" >&2
		exit 1
	fi
}

generate "$UBI_IMAGE" telemetry-forge-ubi-schema.json
generate "$DEBIAN_IMAGE" telemetry-forge-debian-schema.json
# The UBI image schema is the main one since it has more metadata
cp "$WORK_DIR/telemetry-forge-ubi-schema.json" "$WORK_DIR/telemetry-forge-agent-schema.json"

mkdir -p "$OUTPUT_DIR"
mv "$WORK_DIR"/*.json "$OUTPUT_DIR"/
echo "INFO: Wrote the JSON schemas to $OUTPUT_DIR"
