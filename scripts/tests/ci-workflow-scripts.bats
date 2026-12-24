#!/usr/bin/env bats
# Tests for the scripts that the workflows run. They need jq.

setup() {
	SCRIPTS=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
	cd "$BATS_TEST_TMPDIR" || exit
	unset GITHUB_OUTPUT
}

# Parse a comment and print the outputs
parse() {
	BODY="$1" run "$SCRIPTS/ci-parse-build-comment.sh"
	echo "$output"
}

@test "container platforms of a /build comment are case-insensitive" {
	parse '/build container=AMD64,Arm64'
	[ "$status" -eq 0 ]
	[[ "$output" == *"should_run=true"* ]]
	[[ "$output" == *"container=true"* ]]
	[[ "$output" == *'container_platforms_json=["amd64","arm64"]'* ]]
	grep -qx 'error=' <<<"$output"
}

@test "an unknown container platform is reported and nothing is built" {
	parse '/build container=amd64,ppc64le windows'
	[ "$status" -eq 0 ]
	[[ "$output" == *"requested=true"* ]]
	[[ "$output" == *"should_run=false"* ]]
	[[ "$output" == *"error=Unknown container platform: ppc64le."* ]]
}

@test "container=all builds every platform once" {
	parse '/build container=amd64,all macos WINDOWS'
	[[ "$output" == *'container_platforms_json=["amd64","arm64","s390x"]'* ]]
	[[ "$output" == *"macos=true"* ]]
	[[ "$output" == *"windows=true"* ]]
}

@test "only the first line of a /build comment is read" {
	parse $'/build windows\r\ncontainer=amd64'
	[[ "$output" == *"windows=true"* ]]
	[[ "$output" == *"container=false"* ]]
}

@test "Linux targets always include ubuntu/24.04 unless all are built" {
	parse '/build linux=centos/7'
	[[ "$output" == *'linux_targets_json=["centos/7","ubuntu/24.04"]'* ]]
	[[ "$output" == *"use_full_linux_targets=false"* ]]
	parse '/build linux=All'
	[[ "$output" == *'linux_targets_json=["all"]'* ]]
	[[ "$output" == *"use_full_linux_targets=true"* ]]
}

@test "a Linux target that is asked for twice is built once" {
	parse '/build linux=centos/7,centos/7 linux=CentOS/7,ubuntu/24.04'
	[[ "$output" == *'linux_targets_json=["centos/7","ubuntu/24.04"]'* ]]
}

@test "linux=all builds every target wherever it is in the comment" {
	for comment in '/build linux=all,centos/7' '/build linux=centos/7,ALL' '/build linux=centos/7 linux=all' '/build linux=all linux=centos/7'; do
		parse "$comment"
		[[ "$output" == *'linux_targets_json=["all"]'* ]]
		[[ "$output" == *"use_full_linux_targets=true"* ]]
		[[ "$output" == *"should_run=true"* ]]
	done
}

@test "an unknown keyword is reported and nothing is built" {
	parse '/build windws container=amd64'
	[ "$status" -eq 0 ]
	[[ "$output" == *"requested=true"* ]]
	[[ "$output" == *"should_run=false"* ]]
	[[ "$output" == *"container=false"* ]]
	[[ "$output" == *"error=Unknown keyword: windws."* ]]
	# Every keyword that the parser accepts is named
	[[ "$output" == *"windows, macos, macosx and osx."* ]]
}

@test "linux= or container= without a value is reported and nothing is built" {
	for comment in '/build linux=' '/build linux=, windows' '/build container= windows'; do
		parse "$comment"
		[[ "$output" == *"should_run=false"* ]]
		[[ "$output" == *"linux_targets_json=[]"* ]]
		[[ "$output" == *"windows=false"* ]]
		[[ "$output" == *"needs at least one"* ]]
	done
}

@test "comments that do not start with /build are ignored" {
	parse 'please /build container=amd64'
	[[ "$output" == *"requested=false"* ]]
	[[ "$output" == *"should_run=false"* ]]
	parse '/buildx container=amd64'
	[[ "$output" == *"requested=false"* ]]
	parse '/build'
	[[ "$output" == *"requested=true"* ]]
	[[ "$output" == *"should_run=false"* ]]
}

@test "the outputs are written to GITHUB_OUTPUT" {
	GITHUB_OUTPUT=$BATS_TEST_TMPDIR/out BODY='/build macos' run "$SCRIPTS/ci-parse-build-comment.sh"
	[ "$status" -eq 0 ]
	grep -qx 'macos=true' out
	grep -qx 'should_run=true' out
}

# A docker that prints a schema, a partial schema and fails for images named bad, invalid JSON for images named invalid,
# or nothing or null for images named empty or null
stub_docker() {
	mkdir -p bin
	cat >bin/docker <<'EOF'
#!/bin/bash
image=${*: -2:1}
case "$image" in
*bad*) echo '{"partial":'; exit 1 ;;
*invalid*) echo 'not json' ;;
*empty*) ;;
*null*) echo null ;;
*) echo "{\"image\":\"$image\"}" ;;
esac
EOF
	chmod +x bin/docker
	export PATH="$PWD/bin:$PATH"
}

@test "the JSON schemas are written to the output folder" {
	stub_docker
	run "$SCRIPTS/ci-generate-schema.sh" output ubi:1 debian:1
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$(jq -r .image output/telemetry-forge-ubi-schema.json)" = "ubi:1" ]
	[ "$(jq -r .image output/telemetry-forge-debian-schema.json)" = "debian:1" ]
	[ "$(jq -r .image output/telemetry-forge-agent-schema.json)" = "ubi:1" ]
}

@test "a failed schema command leaves no file in the output folder" {
	stub_docker
	mkdir output
	run "$SCRIPTS/ci-generate-schema.sh" output ubi:1 bad:1
	echo "$output"
	[ "$status" -ne 0 ]
	[ -z "$(ls -A output)" ]
	run "$SCRIPTS/ci-generate-schema.sh" output bad:1 debian:1
	[ "$status" -ne 0 ]
	[ -z "$(ls -A output)" ]
}

@test "a schema that is not JSON leaves no file in the output folder" {
	stub_docker
	mkdir output
	run "$SCRIPTS/ci-generate-schema.sh" output invalid:1 debian:1
	echo "$output"
	[ "$status" -ne 0 ]
	[ -z "$(ls -A output)" ]
}

@test "an empty or null schema leaves no file in the output folder" {
	stub_docker
	mkdir output
	run "$SCRIPTS/ci-generate-schema.sh" output empty:1 debian:1
	[ "$status" -ne 0 ]
	[ -z "$(ls -A output)" ]
	run "$SCRIPTS/ci-generate-schema.sh" output ubi:1 null:1
	[ "$status" -ne 0 ]
	[ -z "$(ls -A output)" ]
}

release_body() {
	REF_NAME=v26.12.3 VERSION=26.12.3 OSS_VERSION=4.2.0 LINUX_TARGETS="ubuntu/24.04, centos/7" \
		UBI_IMAGE_NAME=ghcr.io/example/ubi DEBIAN_IMAGE_NAME=ghcr.io/example/debian \
		run "$SCRIPTS/ci-release-body.sh"
	echo "$output"
}

@test "the release lists the images that were built" {
	IMAGE_BUILD_RESULT=success IMAGE_TAG=26.12.3 release_body
	[ "$status" -eq 0 ]
	[ "${lines[0]}" = "Telemetry Forge Agent v26.12.3 release" ]
	[[ "$output" == *"Version: 26.12.3"* ]]
	[[ "$output" == *"Linux: ubuntu/24.04, centos/7"* ]]
	[[ "$output" == *"  - ghcr.io/example/ubi:26.12.3"* ]]
	[[ "$output" == *"  - ghcr.io/example/debian:26.12.3"* ]]
}

@test "the release names no image without a tag when the image build failed" {
	IMAGE_BUILD_RESULT=failure IMAGE_TAG="" release_body
	[ "$status" -eq 0 ]
	[[ "$output" != *"ghcr.io/example/ubi"* ]]
	[[ "$output" == *"Images: none"* ]]
	IMAGE_BUILD_RESULT=success IMAGE_TAG="" release_body
	[ "$status" -eq 0 ]
	[[ "$output" != *"ghcr.io/example/ubi:"* ]]
}
