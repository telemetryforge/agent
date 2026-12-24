#!/bin/bash
set -euo pipefail

# Regenerate and sign the checksums of releases that are already published.
# Releases before #443 was fixed wrote the checksums before signing the packages, so they do not match.
# Only the .sha256, .sha256.gpg and .sha256.asc files are replaced, the packages are not changed.
# The old checksum files of a release are kept in gs://BUCKET/VERSION/checksums-before-regeneration/ first,
# and files already kept there are never overwritten.
#
# Usage: regenerate-release-checksums.sh VERSION...
#   e.g. regenerate-release-checksums.sh 26.12.3 26.11.5
#
# Environment:
#   GCS_BUCKET  the release bucket (default: fluentdo-agent-release)
#   GPG_KEY     the key to sign the checksums with, required unless DRY_RUN is true
#   DRY_RUN     true to only report which checksums are wrong, without uploading anything, or false to
#               upload them (default: true)
#   WORK_DIR    where to download the packages (default: a temporary folder that is removed afterwards)

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
GCS_BUCKET=${GCS_BUCKET:-fluentdo-agent-release}
GPG_KEY=${GPG_KEY:-}
DRY_RUN=${DRY_RUN:-true}

# The Windows packages are stored gzip-encoded, and gcloud cannot download those in slices: it fails with
# "Cannot have start index greater than total size". Download every file whole, which also decompresses it
# to the file that users download.
export CLOUDSDK_STORAGE_SLICED_OBJECT_DOWNLOAD_THRESHOLD=0

# gcloud storage rsync --exclude skips the files that match, so these keep only the files named
PACKAGES_ONLY='^(?!.*\.(deb|rpm|msi|exe|zip|pkg)$).*'
CHECKSUMS_ONLY='^(?!.*\.sha256(\.gpg|\.asc)?$).*'

if [[ $# -eq 0 ]]; then
	echo "Usage: $0 VERSION..." >&2
	exit 1
fi
for version in "$@"; do
	if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		echo "ERROR: $version is not a version like 26.12.3" >&2
		exit 1
	fi
done
# Anything but false would upload, so a typo such as DRY_RUN=yes must not count as false
if [[ "$DRY_RUN" != "true" && "$DRY_RUN" != "false" ]]; then
	echo "ERROR: DRY_RUN must be true or false, not $DRY_RUN" >&2
	exit 1
fi
if [[ "$DRY_RUN" == "false" && -z "$GPG_KEY" ]]; then
	echo "ERROR: GPG_KEY is required to sign the checksums" >&2
	exit 1
fi

if [[ -z "${WORK_DIR:-}" ]]; then
	WORK_DIR=$(mktemp -d)
	trap 'rm -rf "$WORK_DIR"' EXIT
fi

# Keep the published checksums without overwriting any already kept, so a second run keeps the ones from
# before the first, and still adds those that a failed first run did not keep
back_up() {
	local from=$1 to=$2
	if [[ -n "$(find "$from" -type f -print -quit)" ]]; then
		gcloud storage rsync --recursive --no-clobber "$from" "$to"
	fi
}

failed=()
for version in "$@"; do
	echo "::group::$version"
	release_url="gs://$GCS_BUCKET/$version/output"
	packages="$WORK_DIR/$version/packages"
	old="$WORK_DIR/$version/old"
	mkdir -p "$packages" "$old"

	if ! gcloud storage rsync --recursive --exclude="$PACKAGES_ONLY" "$release_url" "$packages" ||
		! gcloud storage rsync --recursive --exclude="$CHECKSUMS_ONLY" "$release_url" "$old"; then
		echo "ERROR: cannot download $release_url" >&2
		failed+=("$version")
		echo "::endgroup::"
		continue
	fi
	if [[ -z "$(find "$packages" -type f -print -quit)" ]]; then
		echo "ERROR: no packages found in $release_url" >&2
		failed+=("$version")
		echo "::endgroup::"
		continue
	fi

	# Report which of the published checksums are wrong
	wrong=0
	total=0
	while IFS= read -r -d '' checksum; do
		total=$((total + 1))
		package=$packages/${checksum#"$old"/}
		package=${package%.sha256}
		if [[ ! -f "$package" ]] || [[ "$(cut -d' ' -f1 "$checksum")" != "$(sha256sum "$package" | cut -d' ' -f1)" ]]; then
			echo "Wrong: ${checksum#"$old"/}"
			wrong=$((wrong + 1))
		fi
	done < <(find "$old" -type f -name '*.sha256' -print0)
	echo "$version: $wrong of $total published checksums are wrong"

	if ! CHECKSUMS_ONLY=true GPG_KEY=$GPG_KEY BASE_DIR=$packages "$SCRIPT_DIR/sign-packages.sh"; then
		echo "ERROR: cannot generate the checksums of $version" >&2
		failed+=("$version")
		echo "::endgroup::"
		continue
	fi

	if [[ "$DRY_RUN" == "true" ]]; then
		echo "Dry run, nothing uploaded for $version"
	elif ! back_up "$old" "gs://$GCS_BUCKET/$version/checksums-before-regeneration" ||
		! gcloud storage rsync --recursive --exclude="$CHECKSUMS_ONLY" "$packages" "$release_url"; then
		echo "ERROR: cannot upload the checksums of $version" >&2
		failed+=("$version")
	else
		echo "Uploaded the checksums of $version"
	fi
	echo "::endgroup::"
done

if [[ ${#failed[@]} -gt 0 ]]; then
	echo "ERROR: failed for ${failed[*]}" >&2
	exit 1
fi
