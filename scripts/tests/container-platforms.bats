#!/usr/bin/env bats
# Tests for get-container-platforms.sh, which picks the container platforms a branch builds.

setup() {
	SCRIPT="$BATS_TEST_DIRNAME/../get-container-platforms.sh"
	CONFIG="$BATS_TEST_TMPDIR/build-config.json"
	export CONFIG
	unset REQUESTED GITHUB_OUTPUT
}

@test "a branch without a list builds every platform" {
	echo '{"linux_targets": []}' >"$CONFIG"
	run "$SCRIPT"
	[ "$status" -eq 0 ]
	[ "$output" = '["amd64","arm64","s390x"]' ]
}

@test "a branch builds the platforms in its list" {
	echo '{"container_platforms": ["amd64", "arm64"]}' >"$CONFIG"
	run "$SCRIPT"
	[ "$status" -eq 0 ]
	[ "$output" = '["amd64","arm64"]' ]
}

@test "a requested platform the branch does not build is left out" {
	echo '{"container_platforms": ["amd64", "arm64"]}' >"$CONFIG"
	REQUESTED='["arm64", "s390x"]' run "$SCRIPT"
	[ "$status" -eq 0 ]
	[ "${lines[-1]}" = '["arm64"]' ]
	[[ "$output" == *'does not build ["s390x"]'* ]]
}

@test "a request for only platforms the branch does not build fails" {
	echo '{"container_platforms": ["amd64", "arm64"]}' >"$CONFIG"
	REQUESTED='["s390x"]' run "$SCRIPT"
	[ "$status" -ne 0 ]
	[[ "$output" == *"none of"* ]]
}

@test "a platform requested twice is built once" {
	echo '{"container_platforms": ["amd64", "arm64"]}' >"$CONFIG"
	REQUESTED='["arm64", "amd64", "arm64"]' run "$SCRIPT"
	[ "$status" -eq 0 ]
	[ "$output" = '["arm64","amd64"]' ]
}

@test "an empty request builds every platform of the branch" {
	echo '{"container_platforms": ["amd64"]}' >"$CONFIG"
	REQUESTED='' run "$SCRIPT"
	[ "$status" -eq 0 ]
	[ "$output" = '["amd64"]' ]
}

@test "an explicit empty request is refused" {
	echo '{"container_platforms": ["amd64", "arm64"]}' >"$CONFIG"
	REQUESTED='[]' run "$SCRIPT"
	[ "$status" -ne 0 ]
	[[ "$output" == *"none of []"* ]]
}

@test "an empty or malformed list is refused" {
	echo '{"container_platforms": []}' >"$CONFIG"
	run "$SCRIPT"
	[ "$status" -ne 0 ]
	echo '{"container_platforms": "amd64"}' >"$CONFIG"
	run "$SCRIPT"
	[ "$status" -ne 0 ]
}

@test "a list that is not missing or null is never taken as all platforms" {
	echo '{"container_platforms": false}' >"$CONFIG"
	run "$SCRIPT"
	[ "$status" -ne 0 ]
	echo '{"container_platforms": null}' >"$CONFIG"
	run "$SCRIPT"
	[ "$status" -eq 0 ]
	[ "$output" = '["amd64","arm64","s390x"]' ]
}

@test "an unknown platform is refused" {
	echo '{"container_platforms": ["amd64", "riscv64"]}' >"$CONFIG"
	run "$SCRIPT"
	[ "$status" -ne 0 ]
	[[ "$output" == *"riscv64"* ]]
}

@test "a platform listed twice is refused" {
	echo '{"container_platforms": ["amd64", "amd64"]}' >"$CONFIG"
	run "$SCRIPT"
	[ "$status" -ne 0 ]
}

@test "a missing configuration is refused" {
	rm -f "$CONFIG"
	run "$SCRIPT"
	[ "$status" -ne 0 ]
}

@test "the platforms are written to the step output" {
	echo '{"container_platforms": ["amd64", "arm64"]}' >"$CONFIG"
	GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" run "$SCRIPT"
	[ "$status" -eq 0 ]
	grep -qx 'platforms=\["amd64","arm64"\]' "$BATS_TEST_TMPDIR/output"
}

@test "the repository configuration lists only known platforms" {
	run env CONFIG="$BATS_TEST_DIRNAME/../../build-config.json" "$SCRIPT"
	[ "$status" -eq 0 ]
	jq -e 'all(. == "amd64" or . == "arm64" or . == "s390x")' <<<"$output"
}
