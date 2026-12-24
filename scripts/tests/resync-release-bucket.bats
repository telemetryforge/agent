#!/usr/bin/env bats
# Tests for resync-release-bucket.sh, with stubs of gh, gcloud and gsutil on PATH.
# The bucket is a folder, and the release assets are files in a folder per tag.

setup() {
	SCRIPT=$(cd "$BATS_TEST_DIRNAME/.." && pwd)/resync-release-bucket.sh
	export BUCKET_ROOT=$BATS_TEST_TMPDIR/bucket ASSETS=$BATS_TEST_TMPDIR/assets
	export TMPDIR=$BATS_TEST_TMPDIR/tmp CALLS=$BATS_TEST_TMPDIR/calls
	mkdir -p "$BUCKET_ROOT/test-bucket" "$ASSETS" "$TMPDIR"
	: >"$CALLS"
	unset GITHUB_REPO MAX_RELEASES DRY_RUN DEBUG KEEP_TEMP KEEP_TEMP_ON_FAILURE TEMP_DIR
	export GCS_BUCKET=test-bucket GCLOUD_ACCOUNTS=1

	BIN=$BATS_TEST_TMPDIR/bin
	mkdir -p "$BIN"
	cat >"$BIN/gh" <<'EOF'
#!/bin/bash
echo "gh $*" >>"$CALLS"
case "$1 $2" in
"auth status") exit 0 ;;
"api user") echo tester ;;
"release list")
	[ -n "${GH_LIST_FAILS:-}" ] && exit 1
	first=true
	printf '['
	for tag in $(ls "$ASSETS"); do
		$first || printf ','
		first=false
		printf '{"tagName":"%s","isDraft":false,"isPrerelease":false}' "$tag"
	done
	echo ']'
	;;
"release view") ls "$ASSETS/$3" ;;
"release download")
	tag=$3
	shift 3
	while [ $# -gt 0 ]; do
		case $1 in
		--pattern) pattern=$2; shift 2 ;;
		--dir) dir=$2; shift 2 ;;
		*) shift ;;
		esac
	done
	[ -f "$ASSETS/$tag/$pattern" ] || exit 1
	[[ -n "${GH_DOWNLOAD_FAILS:-}" && "$pattern" == "$GH_DOWNLOAD_FAILS" ]] && exit 1
	cp "$ASSETS/$tag/$pattern" "$dir/"
	;;
*) exit 1 ;;
esac
EOF
	cat >"$BIN/gcloud" <<'EOF'
#!/bin/bash
echo "gcloud $*" >>"$CALLS"
if [ "$1 $2" = "auth list" ]; then
	# Many accounts, more than fit into a pipe
	for i in $(seq 1 "$GCLOUD_ACCOUNTS"); do
		echo "account$i@example.com"
	done
	exit 0
fi
exit 1
EOF
	cat >"$BIN/gsutil" <<'EOF'
#!/bin/bash
echo "gsutil $*" >>"$CALLS"
args=()
for arg in "$@"; do
	case $arg in
	-q | -m | -r) ;;
	*) args+=("$arg") ;;
	esac
done
path() { echo "$BUCKET_ROOT/${1#gs://}"; }
case ${args[0]} in
ls)
	if [[ "${args[1]}" == *'**' ]]; then
		# Every object under the prefix
		prefix=${args[1]%'**'}
		dir=$(path "$prefix")
		[ -d "$dir" ] || exit 1
		(cd "$dir" && find . -type f | sed "s#^\./#${prefix}#")
		exit 0
	fi
	dir=$(path "${args[1]}")
	[ -d "$dir" ] || exit 1
	for entry in "$dir"/*; do
		[ -e "$entry" ] || continue
		if [ -d "$entry" ]; then
			echo "${args[1]%/}/$(basename "$entry")/"
		else
			echo "${args[1]%/}/$(basename "$entry")"
		fi
	done
	;;
rsync)
	mkdir -p "$(path "${args[2]}")"
	cp -r "${args[1]}/." "$(path "${args[2]}")"
	;;
cp) mkdir -p "$(dirname "$(path "${args[2]}")")" && cp "${args[1]}" "$(path "${args[2]}")" ;;
*) exit 1 ;;
esac
EOF
	chmod +x "$BIN"/*
	PATH=$BIN:$PATH
}

# Create a release with deliverables.tar.gz, the JSON files and, unless "no-container", the
# container archive as assets. With "separate-container" the deliverables do not have the archive.
release() {
	local tag=$1 content=$BATS_TEST_TMPDIR/content/$1
	mkdir -p "$content/package-debian-bookworm" "$ASSETS/$tag"
	echo deb >"$content/package-debian-bookworm/agent.deb"
	(cd "$content/package-debian-bookworm" && sha256sum agent.deb >agent.deb.sha256)
	echo '{}' >"$content/release.json"
	cp "$content/release.json" "$ASSETS/$tag/"
	if [ "${2:-}" != "no-container" ]; then
		echo image >"$content/telemetryforge-agent-container.tar.gz"
		cp "$content/telemetryforge-agent-container.tar.gz" "$ASSETS/$tag/"
	fi
	if [ "${2:-}" = "separate-container" ]; then
		mv "$content/telemetryforge-agent-container.tar.gz" "$BATS_TEST_TMPDIR/"
	fi
	tar -czf "$ASSETS/$tag/deliverables.tar.gz" -C "$content" .
}

resync() {
	run "$SCRIPT" "$@"
	echo "$output"
}

@test "a missing release is uploaded with the files at its top" {
	release v26.12.4
	resync
	[ "$status" -eq 0 ]
	[ -f "$BUCKET_ROOT/test-bucket/26.12.4/output/package-debian-bookworm/agent.deb" ]
	[ -f "$BUCKET_ROOT/test-bucket/26.12.4/output/release.json" ]
	[ -f "$BUCKET_ROOT/test-bucket/26.12.4/output/telemetryforge-agent-container.tar.gz" ]
}

@test "a complete release is skipped" {
	release v26.12.4
	resync
	[ "$status" -eq 0 ]
	: >"$CALLS"
	resync
	[ "$status" -eq 0 ]
	run grep -c 'release download' "$CALLS"
	[ "$output" -eq 0 ]
}

@test "a partly uploaded release is uploaded again" {
	release v26.12.4
	mkdir -p "$BUCKET_ROOT/test-bucket/26.12.4/output/package-debian-bookworm"
	resync
	[ "$status" -eq 0 ]
	[ -f "$BUCKET_ROOT/test-bucket/26.12.4/output/release.json" ]
	[ -f "$BUCKET_ROOT/test-bucket/26.12.4/output/package-debian-bookworm/agent.deb" ]
}

@test "a release with a package or checksum missing in the bucket is uploaded again" {
	release v26.12.4
	resync
	[ "$status" -eq 0 ]
	bucket=$BUCKET_ROOT/test-bucket/26.12.4/output
	for missing in agent.deb.sha256 agent.deb; do
		rm "$bucket/package-debian-bookworm/$missing"
		resync
		[ "$status" -eq 0 ]
		[[ "$output" == *"Version 26.12.4 is missing or incomplete in bucket - will sync"* ]]
		[ -f "$bucket/package-debian-bookworm/$missing" ]
	done
	# A package folder without any package is incomplete too
	mkdir -p "$bucket/package-ubuntu-24.04"
	resync
	[[ "$output" == *"will sync"* ]]
}

@test "a package in a folder with a similar name does not count" {
	release v26.12.4
	resync
	[ "$status" -eq 0 ]
	bucket=$BUCKET_ROOT/test-bucket/26.12.4/output
	# "." in the folder name must not match "x"
	mkdir -p "$bucket/package-ubuntu-24.04" "$bucket/package-ubuntu-24x04"
	echo deb >"$bucket/package-ubuntu-24x04/agent.deb"
	(cd "$bucket/package-ubuntu-24x04" && sha256sum agent.deb >agent.deb.sha256)
	resync --dry-run
	[[ "$output" == *"has no package in package-ubuntu-24.04/"* ]]
}

@test "a temporary folder whose name starts with a hyphen is accepted" {
	release v26.12.4
	mkdir -p "$TMPDIR/-keep"
	cd "$TMPDIR"
	resync --temp-dir -keep --dry-run
	[ "$status" -eq 0 ]
	[[ "$output" == *"Using existing temporary directory: $TMPDIR/-keep"* ]]
}

@test "a stale file in a kept temporary folder is not uploaded" {
	release v26.12.4
	mkdir -p "$TMPDIR/keep/26.12.4/extracted/package-debian-bookworm"
	echo old >"$TMPDIR/keep/26.12.4/extracted/package-debian-bookworm/agent.deb"
	echo old >"$TMPDIR/keep/26.12.4/extracted/package-debian-bookworm/stale.deb"
	resync --temp-dir "$TMPDIR/keep"
	[ "$status" -eq 0 ]
	bucket=$BUCKET_ROOT/test-bucket/26.12.4/output
	[ "$(cat "$bucket/package-debian-bookworm/agent.deb")" = deb ]
	[ ! -e "$bucket/package-debian-bookworm/stale.deb" ]
}

@test "a release without a container archive is still uploaded" {
	release v26.12.3 no-container
	release v26.12.4
	resync
	[ "$status" -eq 0 ]
	[ -f "$BUCKET_ROOT/test-bucket/26.12.3/output/package-debian-bookworm/agent.deb" ]
	[ -f "$BUCKET_ROOT/test-bucket/26.12.4/output/package-debian-bookworm/agent.deb" ]
}

@test "a container archive that the release has but cannot be downloaded is a failure" {
	release v26.12.4 separate-container
	GH_DOWNLOAD_FAILS=telemetryforge-agent-container.tar.gz resync
	[ "$status" -ne 0 ]
	[[ "$output" == *"Failed to download telemetryforge-agent-container.tar.gz"* ]]
}

@test "a container archive that is only a release asset is uploaded" {
	release v26.12.4 separate-container
	resync
	[ "$status" -eq 0 ]
	[ -f "$BUCKET_ROOT/test-bucket/26.12.4/output/telemetryforge-agent-container.tar.gz" ]
}

@test "a broken deliverables archive is a failure" {
	release v26.12.4
	echo broken >"$ASSETS/v26.12.4/deliverables.tar.gz"
	# A folder kept from an earlier run must not make it look extracted
	mkdir -p "$TMPDIR/keep/26.12.4/extracted/package-debian-bookworm"
	echo old >"$TMPDIR/keep/26.12.4/extracted/package-debian-bookworm/agent.deb"
	resync --temp-dir "$TMPDIR/keep"
	[ "$status" -ne 0 ]
	[[ "$output" == *"Resync completed with 1 failure(s)"* ]]
	[ ! -e "$BUCKET_ROOT/test-bucket/26.12.4" ]
}

@test "the temporary folder is removed when the script fails" {
	release v26.12.4
	GH_LIST_FAILS=1 resync
	[ "$status" -ne 0 ]
	[ -z "$(ls -A "$TMPDIR")" ]
}

@test "an option without its value is a usage error" {
	for option in --repo --bucket --max-releases --temp-dir; do
		resync "$option"
		[ "$status" -eq 1 ]
		[[ "$output" == *"Option $option needs a value"* ]]
		[[ "$output" != *"unbound variable"* ]]
		# An option is not taken as the value
		resync "$option" --dry-run
		[ "$status" -eq 1 ]
		[[ "$output" == *"Option $option needs a value"* ]]
	done
}

@test "many active gcloud accounts do not start a new login" {
	release v26.12.4
	GCLOUD_ACCOUNTS=50000 resync --dry-run
	[ "$status" -eq 0 ]
	run grep -c 'gcloud auth login' "$CALLS"
	[ "$output" -eq 0 ]
}
