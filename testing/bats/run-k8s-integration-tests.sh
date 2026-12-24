#!/bin/bash
set -euo pipefail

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
REPO_ROOT=${REPO_ROOT:-"$SCRIPT_DIR/../.."}

# Set up KIND and build/load the image then run tests

# Allow overriding container runtime, default to docker
export CONTAINER_RUNTIME=${CONTAINER_RUNTIME:-docker}

export TELEMETRY_FORGE_AGENT_IMAGE=${TELEMETRY_FORGE_AGENT_IMAGE:-${FLUENTDO_AGENT_IMAGE:-ghcr.io/telemetryforge/agent/ubi}}
# Set this to `local` to build and use a local image
export TELEMETRY_FORGE_AGENT_TAG=${TELEMETRY_FORGE_AGENT_TAG:-${FLUENTDO_AGENT_TAG:-main}}
# The K8S tests of this branch read the FLUENTDO_AGENT_* names
export FLUENTDO_AGENT_IMAGE=$TELEMETRY_FORGE_AGENT_IMAGE
export FLUENTDO_AGENT_TAG=$TELEMETRY_FORGE_AGENT_TAG

CONTAINER_IMAGE="${TELEMETRY_FORGE_AGENT_IMAGE}:${TELEMETRY_FORGE_AGENT_TAG}"
KIND_CLUSTER_NAME=${KIND_CLUSTER_NAME:-kind}
KIND_VERSION=${KIND_VERSION:-v1.34.0}
KIND_NODE_IMAGE=${KIND_NODE_IMAGE:-kindest/node:$KIND_VERSION}

# Loading the image into KIND below uses `docker save --platform`, which needs Docker 28 or later
if [[ "$CONTAINER_RUNTIME" == "docker" ]]; then
	for part in Client Server; do
		# Docker prints its own error when the daemon cannot be reached
		DOCKER_VERSION=$("$CONTAINER_RUNTIME" version --format "{{.$part.Version}}" || true)
		DOCKER_MAJOR=${DOCKER_VERSION%%.*}
		if [[ ! "$DOCKER_MAJOR" =~ ^[0-9]+$ ]] || (( DOCKER_MAJOR < 28 )); then
			echo "ERROR: Docker 28 or later is required (docker save --platform), found Docker $part version '${DOCKER_VERSION}'"
			exit 1
		fi
	done
fi

echo "INFO: Using container image: $CONTAINER_IMAGE"
echo "INFO: Using KIND cluster name: $KIND_CLUSTER_NAME"
echo "INFO: Using KIND node image: $KIND_NODE_IMAGE"

# Always attempt to pull the latest image unless we are using a local image
if [[ "$TELEMETRY_FORGE_AGENT_TAG" == "local" ]]; then
	# Build the local image if needed, assume if TELEMETRY_FORGE_AGENT_IMAGE ends in "ubi" we build the Dockerfile.ubi
	if [[ "$TELEMETRY_FORGE_AGENT_IMAGE" == *"ubi" ]]; then
		echo "INFO: Building local UBI image"
		"$CONTAINER_RUNTIME" build -t "$CONTAINER_IMAGE" -f "$REPO_ROOT"/Dockerfile.ubi "$REPO_ROOT"
	else
		echo "INFO: Building local Debian image"
		"$CONTAINER_RUNTIME" build -t "$CONTAINER_IMAGE" -f "$REPO_ROOT"/Dockerfile.debian "$REPO_ROOT"
	fi
elif ! "$CONTAINER_RUNTIME" pull "$CONTAINER_IMAGE"; then
	echo "ERROR: Remote image does not exist"
	exit 1
else
	echo "INFO: Remote image exists and latest version pulled"
fi

if ! command -v bats &> /dev/null ; then
	echo "ERROR: Missing bats, please install"
	exit 1
fi
if ! command -v kubectl &> /dev/null ; then
	echo "ERROR: Missing kubectl, please install kubectl v1.20+"
	exit 1
fi
if ! command -v helm &> /dev/null ; then
	echo "ERROR: Missing helm, please install helm v3+"
	exit 1
fi
if ! command -v kind &> /dev/null ; then
	echo "ERROR: Missing kind, please install kind v0.30+"
	exit 1
fi

echo "INFO: Creating KIND cluster"
# Clean up any old cluster
kind delete cluster --name "$KIND_CLUSTER_NAME" 2>/dev/null || true
kind create cluster --name "$KIND_CLUSTER_NAME" --image "$KIND_NODE_IMAGE" --wait 120s

echo "INFO: Loading image into KIND"
if [[ "$CONTAINER_RUNTIME" == "docker" ]]; then
	# With the containerd image store (the default for new Docker 29 installs), a pulled multi-arch image keeps
	# its full index but only the layers for this platform. `kind load docker-image` exports that index and the import
	# then fails with "content digest ... not found", so export only the platform of the Docker server.
	IMAGE_PLATFORM=$("$CONTAINER_RUNTIME" version --format '{{.Server.Os}}/{{.Server.Arch}}')
	IMAGE_ARCHIVE=$(mktemp "${TMPDIR:-/tmp}/agent-image.XXXXXX")
	trap 'rm -f "$IMAGE_ARCHIVE"' EXIT
	"$CONTAINER_RUNTIME" save --platform "$IMAGE_PLATFORM" --output "$IMAGE_ARCHIVE" "$CONTAINER_IMAGE"
	kind load image-archive "$IMAGE_ARCHIVE" --name "$KIND_CLUSTER_NAME"
else
	kind load docker-image "$CONTAINER_IMAGE" --name "$KIND_CLUSTER_NAME"
fi

# Allow us to specify a specific test if we want
if [ "$#" -gt 0 ]; then
	"$SCRIPT_DIR"/run-bats.sh "$@"
else
	"$SCRIPT_DIR"/run-bats.sh --filter-tags 'integration,k8s' --recursive "$SCRIPT_DIR/tests"
fi

echo "INFO: All tests complete"
