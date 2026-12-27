#!/bin/bash
set -eEu
# This does not work with a symlink to this script
# SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
# See https://stackoverflow.com/a/246128/24637657
SOURCE=${BASH_SOURCE[0]}
while [ -L "$SOURCE" ]; do # resolve $SOURCE until the file is no longer a symlink
  SCRIPT_DIR=$( cd -P "$( dirname "$SOURCE" )" >/dev/null 2>&1 && pwd )
  SOURCE=$(readlink "$SOURCE")
  # if $SOURCE was a relative symlink, we need to resolve it relative to the path where the symlink file was located
  [[ $SOURCE != /* ]] && SOURCE=$SCRIPT_DIR/$SOURCE
done
SCRIPT_DIR=$( cd -P "$( dirname "$SOURCE" )" >/dev/null 2>&1 && pwd )

# shellcheck disable=SC1091
source "$SCRIPT_DIR"/common.sh

REPO_ROOT=${REPO_ROOT:-$SCRIPT_DIR/..}
NEW_TELEMETRY_FORGE_AGENT_VERSION=${NEW_TELEMETRY_FORGE_AGENT_VERSION:?}

# Handle version string with or without a v prefix - we just want semver
if [[ "$NEW_TELEMETRY_FORGE_AGENT_VERSION" =~ ^v?([0-9]+\.[0-9]+\.[0-9]+)$ ]] ; then
    NEW_TELEMETRY_FORGE_AGENT_VERSION=${BASH_REMATCH[1]}
    echo "Valid Telemetry Forge agent version string: $NEW_TELEMETRY_FORGE_AGENT_VERSION"
else
    echo "ERROR: Invalid Telemetry Forge agent semver string: $NEW_TELEMETRY_FORGE_AGENT_VERSION"
    exit 1
fi

# The 25.10 LTS branch uses the old FLUENTDO_AGENT_ names, and gets this script from main
for PREFIX in TELEMETRY_FORGE FLUENTDO; do
    NAME="${PREFIX}_AGENT_VERSION"
    sed_wrapper -i "s/export $NAME=\${$NAME:-.*$/export $NAME=\${$NAME:-$NEW_TELEMETRY_FORGE_AGENT_VERSION}/g" "$REPO_ROOT"/scripts/setup-code.sh
    sed_wrapper -i "s/ARG $NAME=.*$/ARG $NAME=$NEW_TELEMETRY_FORGE_AGENT_VERSION/g" "$REPO_ROOT"/Dockerfile.ubi
    sed_wrapper -i "s/ARG $NAME=.*$/ARG $NAME=$NEW_TELEMETRY_FORGE_AGENT_VERSION/g" "$REPO_ROOT"/Dockerfile.debian
    sed_wrapper -i "s/RELEASE_VERSION=\${$NAME:-.*$/RELEASE_VERSION=\${$NAME:-$NEW_TELEMETRY_FORGE_AGENT_VERSION}/g" "$REPO_ROOT"/install.sh
    sed_wrapper -i "s/$NAME=\${$NAME:-.*$/$NAME=\${$NAME:-$NEW_TELEMETRY_FORGE_AGENT_VERSION}/g" "$REPO_ROOT"/testing/bats/run-bats.sh
    sed_wrapper -i "s/$NAME=\${$NAME:-.*$/$NAME=\${$NAME:-$NEW_TELEMETRY_FORGE_AGENT_VERSION}/g" "$REPO_ROOT"/testing/bats/run-package-functional-tests.sh
    # The README documents the default of the scripts above. The LTS branches have no such README.
    if [ -f "$REPO_ROOT"/testing/bats/README.md ]; then
        sed_wrapper -i "s/^- \`$NAME\` (default: \`[^\`]*\`)/- \`$NAME\` (default: \`$NEW_TELEMETRY_FORGE_AGENT_VERSION\`)/" "$REPO_ROOT"/testing/bats/README.md
    fi
done

# Some additional checks here as this is run regularly so can catch missing changes

# Catch missing updates in the Dockerfile for the UBI image version
# not matching the TELEMETRY_FORGE_AGENT_DISTRO 
# in the Dockerfile which is used in the build metadata and tests
# We extract the UBI version from the base image of the base-builder stage in the Dockerfile:
# e.g. from the following we want to set the TELEMETRY_FORGE_AGENT_DISTRO to ubi/10.2:
# FROM registry.access.redhat.com/ubi10:10.2 AS base-builder
UBI_VERSION=$(grep -Eo 'FROM registry.access.redhat.com/ubi[0-9]+:[0-9\.]+' "$REPO_ROOT"/Dockerfile.ubi | head -n 1 | cut -d: -f2)
if [ -z "$UBI_VERSION" ]; then
    echo "ERROR: Could not extract UBI version from Dockerfile.ubi, please check the format of the FROM line"
    exit 1
fi
sed_wrapper -i -E "s/ARG (TELEMETRY_FORGE|FLUENTDO)_AGENT_DISTRO=.*$/ARG \1_AGENT_DISTRO=ubi\/$UBI_VERSION/g" "$REPO_ROOT"/Dockerfile.ubi
# We want the same check for the Debian image
# e.g. from the following we want to set the TELEMETRY_FORGE_AGENT_DISTRO to debian/trixie:
# FROM debian:trixie-slim AS base-builder
# A dated tag (trixie-20261201-slim) gives debian/trixie, and a numbered one (13-slim or 13.2-slim) gives debian/13 or debian/13.2.
# Any spaces or tabs may separate the words of the FROM line.
DEBIAN_VERSION=$(sed -n -E 's/^[[:space:]]*FROM[[:space:]]+debian:([a-z0-9.]+)(-[0-9]{8})?-slim([@[:space:]].*)?$/\1/p' "$REPO_ROOT"/Dockerfile.debian | head -n 1)
if [ -z "$DEBIAN_VERSION" ]; then
    echo "ERROR: Could not extract Debian version from Dockerfile.debian, please check the format of the FROM line"
    exit 1
fi
sed_wrapper -i -E "s/ARG (TELEMETRY_FORGE|FLUENTDO)_AGENT_DISTRO=.*$/ARG \1_AGENT_DISTRO=debian\/$DEBIAN_VERSION/g" "$REPO_ROOT"/Dockerfile.debian

# Run setup-code.sh to update the agent version in the code
"$REPO_ROOT"/scripts/setup-code.sh
