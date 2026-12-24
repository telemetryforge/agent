#!/usr/bin/env bats
# Tests for check-release-packages.sh. They need bsdtar.

setup() {
	SCRIPTS=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
	cd "$BATS_TEST_TMPDIR" || exit 1
	unset GIT_COMMIT MARKER PACKAGE_DIR
	mkdir -p root/opt/agent/bin packages packaging
	echo 'commit abc123' >root/opt/agent/bin/fluent-bit
	echo 'ARG FLB_GIT_HASH' >packaging/Dockerfile
}

check_packages() {
	run "$SCRIPTS/check-release-packages.sh" packages
	echo "$output"
}

@test "a missing packaging folder fails instead of skipping the commit check" {
	bsdtar -a -cf packages/agent.zip -C root opt
	PACKAGING_DIR=missing GIT_COMMIT=abc123 check_packages
	[ "$status" -ne 0 ]
	[[ "$output" == *"packaging folder missing not found"* ]]
	[[ "$output" != *"WARNING"* ]]
}

@test "a package whose nested archive cannot be extracted is named and the others are checked" {
	bsdtar -a -cf packages/good.zip -C root opt
	mkdir -p broken
	echo 'not an archive' >broken/data.tar.gz
	bsdtar -a -cf packages/broken.zip -C broken data.tar.gz
	PACKAGING_DIR=packaging GIT_COMMIT=abc123 check_packages
	[ "$status" -ne 0 ]
	[[ "$output" == *"cannot extract data.tar.gz from packages/broken.zip"* ]]
	[[ "$output" == *"OK packages/good.zip"* ]]
	[[ "$output" == *"1 of 2 packages failed"* ]]
}
