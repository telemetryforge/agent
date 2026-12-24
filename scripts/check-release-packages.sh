#!/bin/bash
# Fail if any package was built as a nightly, which makes the agent report
# "NIGHTLY_BUILD=... DO NOT USE IN PRODUCTION!" as its version.
#
# Also fail if a package does not contain the commit in GIT_COMMIT, when that is set.
#
# The binaries are searched rather than run so packages for any platform can be checked.
# Requires bsdtar (libarchive-tools on Debian and Ubuntu).
#
# Usage: ./scripts/check-release-packages.sh [directory]
set -euo pipefail

PACKAGE_DIR=${1:-${PACKAGE_DIR:-output}}
# Only compiled into the agent when FLB_NIGHTLY_BUILD is set
MARKER=${MARKER:-NIGHTLY_BUILD=}
# The full hash of the commit the packages must report
GIT_COMMIT=${GIT_COMMIT:-}
# The packaging files of the branch being released, which is the one checked out
PACKAGING_DIR=${PACKAGING_DIR:-$(dirname "${BASH_SOURCE[0]}")/../source/packaging}

# A missing folder would otherwise look like a branch that cannot report the commit
if [[ -n "$GIT_COMMIT" ]] && [[ ! -d "$PACKAGING_DIR" ]]; then
	echo "ERROR: packaging folder $PACKAGING_DIR not found, so the commit cannot be checked" >&2
	exit 1
fi
# LTS branches get this script from main, but their packages may not support reporting the commit
if [[ -n "$GIT_COMMIT" ]] && ! grep -rqs 'ARG FLB_GIT_HASH' "$PACKAGING_DIR"; then
	echo "WARNING: packages of this branch do not report their commit, so it is not checked" >&2
	GIT_COMMIT=
fi

if ! command -v bsdtar >/dev/null 2>&1; then
	echo "ERROR: bsdtar is required, install libarchive-tools" >&2
	exit 1
fi

WORK_DIR=$(mktemp -d)
trap 'rm -rf "${WORK_DIR:?}"' EXIT

CHECKED=0
FAILED=0
while IFS= read -r -d '' package; do
	contents=$WORK_DIR/$CHECKED
	mkdir -p "$contents"
	CHECKED=$((CHECKED + 1))

	if ! bsdtar -xf "$package" -C "$contents"; then
		echo "ERROR: cannot extract $package" >&2
		FAILED=$((FAILED + 1))
		continue
	fi
	# DEB and macOS packages hold the files in another archive
	nested_failed=0
	while IFS= read -r -d '' nested; do
		if ! bsdtar -xf "$nested" -C "$(dirname "$nested")"; then
			echo "ERROR: cannot extract ${nested#"$contents"/} from $package" >&2
			nested_failed=1
		fi
	done < <(find "$contents" -type f \( -name 'data.tar*' -o -name Payload \) -print0)
	if [[ $nested_failed -ne 0 ]]; then
		FAILED=$((FAILED + 1))
		rm -rf "${contents:?}"
		continue
	fi

	binaries=0
	nightly=0
	wrong_commit=0
	while IFS= read -r -d '' binary; do
		binaries=$((binaries + 1))
		if grep -qaF "$MARKER" "$binary"; then
			nightly=1
		fi
		if [[ -n "$GIT_COMMIT" ]] && ! grep -qaF "$GIT_COMMIT" "$binary"; then
			wrong_commit=1
		fi
	done < <(find "$contents" -type f \( -name fluent-bit -o -name fluent-bit.exe \) -path '*bin/*' -print0)

	if [[ $binaries -eq 0 ]]; then
		echo "ERROR: no agent binary found in $package" >&2
		FAILED=$((FAILED + 1))
	elif [[ $nightly -ne 0 ]]; then
		echo "ERROR: nightly build found in $package" >&2
		FAILED=$((FAILED + 1))
	elif [[ $wrong_commit -ne 0 ]]; then
		echo "ERROR: commit $GIT_COMMIT not found in $package" >&2
		FAILED=$((FAILED + 1))
	else
		echo "INFO: OK $package"
	fi
	rm -rf "${contents:?}"
done < <(find "$PACKAGE_DIR" -type f \( -name '*.deb' -o -name '*.rpm' -o -name '*.pkg' -o -name '*.zip' \) -print0)

if [[ $CHECKED -eq 0 ]]; then
	echo "ERROR: no packages found in $PACKAGE_DIR" >&2
	exit 1
fi
if [[ $FAILED -gt 0 ]]; then
	echo "ERROR: $FAILED of $CHECKED packages failed the check" >&2
	exit 1
fi
echo "INFO: checked $CHECKED packages"
