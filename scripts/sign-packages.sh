#!/bin/bash
set -eu

# Simple script to automatically sign all packages, then generate checksums for all packages and sign the checksums.
# The packages are signed first because signing changes them, so checksums written before would not match.
# With CHECKSUMS_ONLY=true the packages are left as they are and only their checksums are generated and signed,
# which is how the checksums of packages that were already published are regenerated.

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

GPG_KEY=${GPG_KEY:-}
BASE_DIR=${BASE_DIR:-$SCRIPT_DIR/..}
CHECKSUMS_ONLY=${CHECKSUMS_ONLY:-false}

echo "INFO: Searching $BASE_DIR"

# Fail when a tool is missing, so a release is never published unsigned or without checksums
require() {
	if ! command -v "$1" &>/dev/null; then
		echo "ERROR: $1 is required to $2" >&2
		exit 1
	fi
}

# Put the files that find lists into FILES, and fail when find fails.
# (find in a process substitution would hide its failure, and skip the files it could not read.)
find_files() {
	local list file
	list=$(mktemp)
	if ! find "$@" -print0 >"$list"; then
		rm -f "$list"
		echo "ERROR: cannot search $1" >&2
		exit 1
	fi
	FILES=()
	while IFS= read -r -d '' file; do
		FILES+=("$file")
	done <"$list"
	rm -f "$list"
}

# Run a command on each file under a folder when the name of the file (not of a folder) matches a pattern,
# and fail when the command fails.
# (find -exec ... \; ignores the result of the command.)
for_each_file() {
	local dir=$1 pattern=$2 file
	shift 2
	find_files "$dir" -type f -name "$pattern"
	for file in "${FILES[@]}"; do
		echo "$file"
		"$@" "$file"
	done
}

if [[ ! -d "$BASE_DIR" ]]; then
	echo "ERROR: $BASE_DIR is not a folder" >&2
	exit 1
fi

# Anything else would sign the packages again, which must not happen to published packages
if [[ "$CHECKSUMS_ONLY" != "true" && "$CHECKSUMS_ONLY" != "false" ]]; then
	echo "ERROR: CHECKSUMS_ONLY must be true or false, not $CHECKSUMS_ONLY" >&2
	exit 1
fi

if [[ "$CHECKSUMS_ONLY" == "true" ]]; then
	echo "INFO: CHECKSUMS_ONLY is set so the packages are not signed"
	if [[ -z "$GPG_KEY" ]]; then
		echo "WARNING: no GPG_KEY defined so the checksums will not be signed" >&2
	fi
	# Old checksums and their signatures are replaced, and gpg will not overwrite a signature
	find_files "$BASE_DIR" -type f \( -name "*.sha256" -o -name "*.sha256.gpg" -o -name "*.sha256.asc" \)
	for file in "${FILES[@]}"; do
		echo "$file"
		rm -f "$file"
	done
elif [[ -n "$GPG_KEY" ]]; then
	require rpm "sign packages"
	require debsigs "sign packages"
	require gpg "sign packages"

	echo "INFO: RPM signing"
	for_each_file "$BASE_DIR" "*.rpm" rpm --define "_gpg_name $GPG_KEY" --addsign

	# Legacy targets have some issues with more recent GPG keys: https://superuser.com/a/977804
	# This must come before the checksums as it changes the packages too.
	# The folders of other architectures have a suffix, e.g. package-almalinux-8.arm64v8
	excludePackages=("package-centos-6" "package-centos-7" "package-centos-8" "package-almalinux-8" "package-rockylinux-8")
	for i in "${excludePackages[@]}"; do
		for dir in "$BASE_DIR"/"$i" "$BASE_DIR"/"$i".*; do
			if [[ -d "$dir" ]]; then
				echo "Removing GPG key from legacy package: $dir"
				for_each_file "$dir" "*.rpm" rpm --delsign
			fi
		done
	done

	echo "INFO: Signing DEBs"
	for_each_file "$BASE_DIR" "*.deb" debsigs --sign=origin -k "$GPG_KEY"
else
	echo "WARNING: no GPG_KEY defined so skipping signing"
fi

# Generate checksums for all packages, after they are signed
require sha256sum "generate checksums"
echo "INFO: Generating checksums"
find_files "$BASE_DIR" \( -name "*.exe" -o -name "*.zip" -o -name "*.msi" -o -name "*.pkg" -o -name "*.rpm" -o -name "*.deb" \) -type f
for package in "${FILES[@]}"; do
	echo "$package"
	(cd "$(dirname "$package")" && sha256sum "$(basename "$package")" > "$(basename "$package").sha256")
done

if [[ -n "$GPG_KEY" ]]; then
	require gpg "sign checksums"
	echo "INFO: Signing checksums"
	for_each_file "$BASE_DIR" "*.sha256" gpg --default-key "$GPG_KEY" --sign
	for_each_file "$BASE_DIR" "*.sha256" gpg --default-key "$GPG_KEY" --clear-sign
fi

# Check every checksum matches its package, so a release fails rather than publish wrong checksums
echo "INFO: Verifying checksums"
find_files "$BASE_DIR" -type f -name "*.sha256"
for checksum in "${FILES[@]}"; do
	if ! (cd "$(dirname "$checksum")" && sha256sum --quiet -c "$(basename "$checksum")"); then
		echo "ERROR: checksum does not match: $checksum" >&2
		exit 1
	fi
done
