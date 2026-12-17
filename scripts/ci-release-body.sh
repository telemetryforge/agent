#!/bin/bash
set -euo pipefail

# Print the body of a GitHub release.
# Images are only listed when the image build succeeded and gave a tag, so the release never names an image without one.
#
# Environment:
#   REF_NAME            the tag being released, e.g. v26.12.3
#   VERSION             the agent version
#   OSS_VERSION         the Fluent Bit version
#   LINUX_TARGETS       the Linux targets as a readable list
#   IMAGE_BUILD_RESULT  the result of the image build job (success, failure, cancelled or skipped)
#   IMAGE_TAG           the tag of the images, may be empty when the image build failed
#   UBI_IMAGE_NAME      the base name of the UBI image
#   DEBIAN_IMAGE_NAME   the base name of the Debian image

: "${REF_NAME:?}" "${VERSION:?}" "${OSS_VERSION:?}"

cat <<EOF
Telemetry Forge Agent release for ${REF_NAME} version

Version: ${VERSION}
OSS Version: ${OSS_VERSION}

Targets:
  - Windows: 2022/2025
  - Linux: ${LINUX_TARGETS:-}

EOF

if [[ "${IMAGE_BUILD_RESULT:-}" == "success" && -n "${IMAGE_TAG:-}" ]]; then
	cat <<EOF
Images:
  - ${UBI_IMAGE_NAME:?}:${IMAGE_TAG}
  - ${DEBIAN_IMAGE_NAME:?}:${IMAGE_TAG}
EOF
else
	echo "Images: none, the container image build did not succeed"
fi
