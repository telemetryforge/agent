#!/usr/bin/env bats
# Tests for regenerate-release-checksums.sh. The bucket is a folder and gcloud and gpg are stubs.

setup() {
	SCRIPTS=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
	STUBS=$BATS_TEST_TMPDIR/stubs
	export BUCKETS=$BATS_TEST_TMPDIR/buckets
	export GCS_BUCKET=releases
	export GPG_KEY=test-key
	export DRY_RUN=false
	unset WORK_DIR FAIL_UPLOAD SLICED_DOWNLOAD_FAILS CLOUDSDK_STORAGE_SLICED_OBJECT_DOWNLOAD_THRESHOLD
	mkdir -p "$STUBS" "$BUCKETS"

	# gcloud storage ls URL, and gcloud storage rsync --recursive [--no-clobber] [--exclude=REGEX] SRC DST,
	# on folders under $BUCKETS
	cat >"$STUBS/gcloud" <<-'EOF'
		#!/bin/bash
		path() { [[ "$1" == gs://* ]] && echo "$BUCKETS/${1#gs://}" || echo "$1"; }
		[[ "$1" == "storage" ]] || exit 2
		case "$2" in
		ls)
			[[ -d "$(path "$3")" ]] && [[ -n "$(ls -A "$(path "$3")")" ]]
			;;
		rsync)
			shift 2
			exclude='^$'
			no_clobber=false
			args=()
			for arg in "$@"; do
				case "$arg" in
				--exclude=*) exclude=${arg#--exclude=} ;;
				--recursive) ;;
				--no-clobber) no_clobber=true ;;
				*) args+=("$arg") ;;
				esac
			done
			src=$(path "${args[0]}")
			dst=$(path "${args[1]}")
			[[ "${args[1]}" == gs://* && -n "${FAIL_UPLOAD:-}" ]] && exit 1
			# Like gcloud with a gzip-encoded object, a sliced download fails
			[[ "${args[0]}" == gs://* && -n "${SLICED_DOWNLOAD_FAILS:-}" &&
				"${CLOUDSDK_STORAGE_SLICED_OBJECT_DOWNLOAD_THRESHOLD:-}" != 0 ]] && exit 1
			[[ -d "$src" ]] || exit 1
			cd "$src" && find . -type f | sed 's#^\./##' | python3 -c '
		import re, sys
		x = re.compile(sys.argv[1])
		for line in sys.stdin:
		    name = line.rstrip("\n")
		    if not x.match(name):
		        print(name)
		' "$exclude" | while IFS= read -r file; do
				$no_clobber && [[ -e "$dst/$file" ]] && continue
				mkdir -p "$dst/$(dirname "$file")"
				cp "$src/$file" "$dst/$file"
			done
			;;
		*) exit 2 ;;
		esac
	EOF
	cat >"$STUBS/gpg" <<-'EOF'
		#!/bin/bash
		file=${!#}
		case "$*" in
		*--clear-sign*) cp "$file" "$file.asc" ;;
		*) cp "$file" "$file.gpg" ;;
		esac
	EOF
	chmod +x "$STUBS"/*
	export PATH=$STUBS:$PATH
}

# A release whose checksums were written before its packages were signed
publish() {
	local dir=$BUCKETS/releases/$1/output
	mkdir -p "$dir/package-debian-bookworm" "$dir/package-almalinux-9"
	echo deb >"$dir/package-debian-bookworm/agent_$1_amd64.deb"
	echo rpm >"$dir/package-almalinux-9/agent-$1.x86_64.rpm"
	echo '{}' >"$dir/release.json"
	for package in "$dir"/package-*/*; do
		(cd "$(dirname "$package")" && sha256sum "$(basename "$package")" >"$package.sha256")
		echo "old signature" >"$package.sha256.asc"
		echo "old signature" >"$package.sha256.gpg"
		# Signing the package after its checksum was written
		echo signed >>"$package"
	done
}

package_sums() {
	find "$BUCKETS" -type f \( -name '*.deb' -o -name '*.rpm' \) -exec sha256sum {} + | sort
}

checksums_match() {
	local checksum count=0
	while IFS= read -r -d '' checksum; do
		(cd "$(dirname "$checksum")" && sha256sum -c "$(basename "$checksum")") || return 1
		count=$((count + 1))
	done < <(find "$BUCKETS/releases/$1/output" -name '*.sha256' -print0)
	[ "$count" -eq 2 ]
}

@test "the checksums of a release are replaced with ones that match its packages" {
	publish 26.12.3
	publish 26.11.5
	packages_before=$(package_sums)
	run "$SCRIPTS/regenerate-release-checksums.sh" 26.12.3 26.11.5
	echo "$output"
	[ "$status" -eq 0 ]
	[[ "$output" == *"26.12.3: 2 of 2 published checksums are wrong"* ]]
	checksums_match 26.12.3
	checksums_match 26.11.5
	# The signatures are of the new checksums
	asc=$BUCKETS/releases/26.12.3/output/package-debian-bookworm/agent_26.12.3_amd64.deb.sha256.asc
	[ "$(cat "$asc")" == "$(cat "${asc%.asc}")" ]
	# The packages and other files are not changed
	[ "$(package_sums)" == "$packages_before" ]
	[ "$(cat "$BUCKETS/releases/26.12.3/output/release.json")" == "{}" ]
}

@test "the old checksums are kept, and a second run does not replace them" {
	publish 26.12.3
	old=$(cat "$BUCKETS/releases/26.12.3/output/package-debian-bookworm/agent_26.12.3_amd64.deb.sha256")
	run "$SCRIPTS/regenerate-release-checksums.sh" 26.12.3
	[ "$status" -eq 0 ]
	run "$SCRIPTS/regenerate-release-checksums.sh" 26.12.3
	[ "$status" -eq 0 ]
	kept=$BUCKETS/releases/26.12.3/checksums-before-regeneration/package-debian-bookworm/agent_26.12.3_amd64.deb.sha256
	[ "$(cat "$kept")" == "$old" ]
	[ -f "$kept.asc" ]
	# Only checksum files are kept
	[ -z "$(find "$BUCKETS/releases/26.12.3/checksums-before-regeneration" -type f ! -name '*.sha256*')" ]
}

@test "a backup that an earlier run left incomplete is completed without overwriting what it has" {
	publish 26.12.3
	output=$BUCKETS/releases/26.12.3/output
	kept=$BUCKETS/releases/26.12.3/checksums-before-regeneration
	mkdir -p "$kept/package-debian-bookworm"
	echo earlier >"$kept/package-debian-bookworm/agent_26.12.3_amd64.deb.sha256"
	rpm_checksum=$(cat "$output/package-almalinux-9/agent-26.12.3.x86_64.rpm.sha256")
	run "$SCRIPTS/regenerate-release-checksums.sh" 26.12.3
	[ "$status" -eq 0 ]
	[ "$(cat "$kept/package-debian-bookworm/agent_26.12.3_amd64.deb.sha256")" == earlier ]
	[ "$(cat "$kept/package-almalinux-9/agent-26.12.3.x86_64.rpm.sha256")" == "$rpm_checksum" ]
}

@test "packages are downloaded whole, as a sliced download of a gzip-encoded package fails" {
	publish 26.12.3
	SLICED_DOWNLOAD_FAILS=1 run "$SCRIPTS/regenerate-release-checksums.sh" 26.12.3
	[ "$status" -eq 0 ]
	checksums_match 26.12.3
}

@test "a dry run reports the wrong checksums and uploads nothing" {
	publish 26.12.3
	before=$(find "$BUCKETS" -type f -exec sha256sum {} + | sort)
	DRY_RUN=true GPG_KEY='' run "$SCRIPTS/regenerate-release-checksums.sh" 26.12.3
	echo "$output"
	[ "$status" -eq 0 ]
	[[ "$output" == *"Wrong: package-debian-bookworm/agent_26.12.3_amd64.deb.sha256"* ]]
	[[ "$output" == *"2 of 2 published checksums are wrong"* ]]
	[ "$(find "$BUCKETS" -type f -exec sha256sum {} + | sort)" == "$before" ]
}

@test "a missing release fails the run but the other releases are still done" {
	publish 26.12.3
	run "$SCRIPTS/regenerate-release-checksums.sh" 26.1.9 26.12.3
	[ "$status" -ne 0 ]
	[[ "$output" == *"failed for 26.1.9"* ]]
	checksums_match 26.12.3
}

@test "a failed upload fails the run" {
	publish 26.12.3
	FAIL_UPLOAD=1 run "$SCRIPTS/regenerate-release-checksums.sh" 26.12.3
	[ "$status" -ne 0 ]
	[[ "$output" == *"cannot upload the checksums of 26.12.3"* ]]
}

@test "versions are checked and a key is needed to upload" {
	run "$SCRIPTS/regenerate-release-checksums.sh" '26.12.3;rm'
	[ "$status" -ne 0 ]
	[[ "$output" == *"is not a version"* ]]
	GPG_KEY='' run "$SCRIPTS/regenerate-release-checksums.sh" 26.12.3
	[ "$status" -ne 0 ]
	[[ "$output" == *"GPG_KEY is required"* ]]
}

@test "DRY_RUN must be true or false so that a typo cannot upload" {
	publish 26.12.3
	before=$(find "$BUCKETS" -type f -exec sha256sum {} + | sort)
	for value in yes 1 TRUE; do
		DRY_RUN=$value run "$SCRIPTS/regenerate-release-checksums.sh" 26.12.3
		echo "$output"
		[ "$status" -ne 0 ]
		[[ "$output" == *"DRY_RUN must be true or false, not $value"* ]]
	done
	[ "$(find "$BUCKETS" -type f -exec sha256sum {} + | sort)" == "$before" ]
}
