#!/usr/bin/env bats
# Tests for the maintenance scripts and the shared test helpers. They need git and patch, and stub the other tools.

setup() {
	SCRIPTS=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
	ROOT=$(cd "$SCRIPTS/.." && pwd)
	STUBS=$BATS_TEST_TMPDIR/bin
	mkdir -p "$STUBS"
	REPO=$BATS_TEST_TMPDIR/repo
	new_repo "$REPO"
	cd "$REPO" || exit
	git commit -q --allow-empty -m first
}

# Create a git repository that commits without signing or hooks
new_repo() {
	git init -q -b main "$1"
	git -C "$1" config user.name Test
	git -C "$1" config user.email test@example.com
	git -C "$1" config commit.gpgsign false
	git -C "$1" config tag.gpgsign false
	git -C "$1" config core.hooksPath /dev/null
}

# Write an executable stub to the stub folder
stub() {
	printf '#!/bin/bash\n%s\n' "$2" >"$STUBS/$1"
	chmod +x "$STUBS/$1"
}

@test "format-yaml-files checks the folder it formats when YAML_DIR is relative" {
	mkdir -p wf sub/wf
	echo 'a: 1' >wf/a.yaml
	echo 'a: 1' >sub/wf/a.yaml
	git add .
	git commit -q -m yaml
	stub prettier 'echo "# formatted" >>"${@: -1}"'

	cd sub
	PATH="$STUBS:$PATH" REPO_ROOT="$REPO" YAML_DIR=wf run "$SCRIPTS/format-yaml-files.sh"
	echo "$output"
	[ "$status" -eq 1 ]
	[[ "$output" == *"sub/wf/a.yaml"* ]]

	git checkout -q -- .
	stub prettier 'true'
	PATH="$STUBS:$PATH" REPO_ROOT="$REPO" YAML_DIR=wf run "$SCRIPTS/format-yaml-files.sh"
	[ "$status" -eq 0 ]
}

@test "update-docs-workflow-pin updates the workflow and leaves .pinact.yaml alone" {
	mkdir -p scripts .github/workflows
	cp "$SCRIPTS/update-docs-workflow-pin.sh" "$SCRIPTS/common.sh" scripts/
	cp "$ROOT/.pinact.yaml" .
	printf '    uses: telemetryforge/documentation/.github/workflows/call-add-mapping-version.yaml@%s # main\n' \
		1111111111111111111111111111111111111111 >.github/workflows/release-build.yaml
	stub gh 'echo 2222222222222222222222222222222222222222'

	GH_TOKEN=test PATH="$STUBS:$PATH" run scripts/update-docs-workflow-pin.sh
	echo "$output"
	[ "$status" -eq 0 ]
	grep -q 'call-add-mapping-version.yaml@2222222222222222222222222222222222222222 # main' .github/workflows/release-build.yaml
	cmp "$ROOT/.pinact.yaml" .pinact.yaml
}

@test ".pinact.yaml ignores any commit of our own repositories, not only one" {
	run grep -nE 'ActionVersion == "[0-9a-f]{40}"' "$ROOT/.pinact.yaml"
	[ "$status" -eq 1 ]
	grep -q 'ActionRepoOwner == "telemetryforge" && ActionVersion matches "^\[0-9a-f\]{40}\$"' "$ROOT/.pinact.yaml"
}

@test "update-copyright updates our headers and leaves the vendored libraries" {
	local year
	year=$(date +%Y)
	mkdir -p source/src source/include source/plugins/in_x source/tests source/lib/vendored/src
	echo '*  Copyright (C) 2015-2024 The Fluent Bit Authors' >source/src/a.c
	echo '*  Copyright (C) 2021      The Fluent Bit Authors' >source/include/b.h
	echo "*  Copyright (C) $year The Fluent Bit Authors" >source/plugins/in_x/c.c
	echo '#  Copyright (c) 2019 The Fluent Bit Authors' >source/tests/d.py
	echo '*  Copyright (C) 2015-2024 The Fluent Bit Authors' >source/lib/vendored/src/e.c

	SOURCE_ROOT="$REPO/source" run "$SCRIPTS/update-copyright.sh"
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$(cat source/src/a.c)" = "*  Copyright (C) 2015-$year The Fluent Bit Authors" ]
	[ "$(cat source/include/b.h)" = "*  Copyright (C) 2021-$year The Fluent Bit Authors" ]
	[ "$(cat source/plugins/in_x/c.c)" = "*  Copyright (C) $year The Fluent Bit Authors" ]
	[ "$(cat source/tests/d.py)" = "#  Copyright (c) 2019-$year The Fluent Bit Authors" ]
	[ "$(cat source/lib/vendored/src/e.c)" = '*  Copyright (C) 2015-2024 The Fluent Bit Authors' ]
}

@test "update-copyright does not rewrite files whose header is already up to date" {
	local year
	year=$(date +%Y)
	mkdir -p source/src
	echo "*  Copyright (C) 2015-$year The Fluent Bit Authors" >source/src/a.c
	echo "*  Copyright (C) $year The Fluent Bit Authors" >source/src/b.c
	touch -d '2020-01-01' source/src/a.c source/src/b.c
	SOURCE_ROOT="$REPO/source" run "$SCRIPTS/update-copyright.sh"
	[ "$status" -eq 0 ]
	[ -z "$(find source/src -type f -newermt '2020-01-02')" ]
}

# Run update-version.sh on a copy of the files it changes, with the given Debian base image tag
update_version_with_debian() {
	update_version_with_debian_line "FROM debian:$1 AS base-builder"
}

# The same with the given FROM line of the Debian image
update_version_with_debian_line() {
	local root=$BATS_TEST_TMPDIR/version
	rm -rf "$root"
	mkdir -p "$root/scripts" "$root/testing/bats"
	printf '#!/bin/bash\n' >"$root/scripts/setup-code.sh"
	chmod +x "$root/scripts/setup-code.sh"
	printf 'FROM registry.access.redhat.com/ubi10:10.3 AS base-builder\nARG TELEMETRY_FORGE_AGENT_DISTRO=ubi/old\n' >"$root/Dockerfile.ubi"
	printf '%s\nARG TELEMETRY_FORGE_AGENT_DISTRO=debian/old\n' "$1" >"$root/Dockerfile.debian"
	touch "$root/install.sh" "$root/testing/bats/run-bats.sh" "$root/testing/bats/run-package-functional-tests.sh"

	REPO_ROOT="$root" NEW_TELEMETRY_FORGE_AGENT_VERSION=v4.5.6 run "$SCRIPTS/update-version.sh"
	echo "$output"
	DISTRO=$(sed -n 's/^ARG TELEMETRY_FORGE_AGENT_DISTRO=//p' "$root/Dockerfile.debian")
}

@test "update-version accepts Debian image tags with a date or a number" {
	update_version_with_debian trixie-slim
	[ "$status" -eq 0 ]
	[ "$DISTRO" = debian/trixie ]
	update_version_with_debian bookworm-20261201-slim
	[ "$status" -eq 0 ]
	[ "$DISTRO" = debian/bookworm ]
	update_version_with_debian 13-slim
	[ "$status" -eq 0 ]
	[ "$DISTRO" = debian/13 ]
	update_version_with_debian 13.2-slim@sha256:0000000000000000000000000000000000000000000000000000000000000000
	[ "$status" -eq 0 ]
	[ "$DISTRO" = debian/13.2 ]
	update_version_with_debian trixie
	[ "$status" -ne 0 ]
}

@test "update-version accepts any whitespace in the FROM line of the Debian image" {
	for line in $'FROM debian:trixie-slim\tAS base-builder' 'FROM  debian:trixie-slim   AS base-builder' \
		$'FROM\tdebian:trixie-slim AS base-builder' '  FROM debian:trixie-slim AS base-builder' 'FROM debian:trixie-slim'; do
		update_version_with_debian_line "$line"
		[ "$status" -eq 0 ]
		[ "$DISTRO" = debian/trixie ]
	done
}

run_k8s_tests_with_docker() {
	stub docker 'case "$1" in version) echo "$DOCKER_VERSION" ;; *) exit 1 ;; esac'
	DOCKER_VERSION="$1" PATH="$STUBS:$PATH" TELEMETRY_FORGE_AGENT_TAG=main run "$ROOT/testing/bats/run-k8s-integration-tests.sh"
	echo "$output"
}

@test "run-k8s-integration-tests asks for Docker 28 or later" {
	run_k8s_tests_with_docker 27.5.1
	[ "$status" -eq 1 ]
	[[ "$output" == *"Docker 28 or later is required"* ]]
	[[ "$output" != *"Remote image"* ]]

	run_k8s_tests_with_docker 28.0.1
	[[ "$output" != *"Docker 28 or later is required"* ]]
	[[ "$output" == *"Remote image does not exist"* ]]
}

@test "the BATS image installs Git with tdnf" {
	stub tdnf 'echo "tdnf $*"'
	# The shell command of the RUN instruction that installs Git
	sed -n '/^RUN if ! command -v git/,/^    fi$/p' "$ROOT/testing/Dockerfile.bats" | sed '1s/^RUN //' >install-git.sh
	PATH="$STUBS" run /bin/bash install-git.sh
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$output" = "tdnf install -y git" ]
}

@test "the git config plugin test runs on macOS and has no trailing spaces" {
	local test_file=$ROOT/testing/bats/tests/functional/plugins/git_config/verify-git-config-plugin.bats
	run grep -nE 'sed -i|[[:space:]]$' "$test_file"
	echo "$output"
	[ "$status" -eq 1 ]
}

@test "grep -q does not read from a pipe under pipefail" {
	run grep -nE '\|[[:space:]]*grep[[:space:]]+-[a-zA-Z]*q' "$SCRIPTS/sync-upstream.sh" \
		"$SCRIPTS/publish-upstream-sync.sh" "$SCRIPTS/upstream-series-issue.sh" \
		"$ROOT/testing/bats/helpers/test-helpers.bash"
	echo "$output"
	[ "$status" -eq 1 ]
}

load_test_helpers() {
	# shellcheck disable=SC1091
	source "$ROOT/testing/bats/helpers/test-helpers.bash"
	fail() {
		echo "$*"
		return 1
	}
}

@test "stopFluentBit copes with a process that ends before it is killed" {
	load_test_helpers
	# The process is still there when checked, but gone when killed
	kill() { [[ "$1" == -0 ]]; }
	FB_PID=999999
	FB_LOG=$BATS_TEST_TMPDIR/fb.log
	touch "$FB_LOG"
	stopFluentBit
	[ ! -e "$BATS_TEST_TMPDIR/fb.log" ]
	[ -z "${FB_PID:-}" ]
	[ -z "${FB_LOG:-}" ]
}

@test "startFluentBit fails clearly without FLUENT_BIT_BINARY" {
	load_test_helpers
	unset FLUENT_BIT_BINARY
	run startFluentBit -c config.yaml
	[ "$status" -ne 0 ]
	[[ "$output" == *"FLUENT_BIT_BINARY not set"* ]]
}

@test "startFluentBit writes its log to a named temporary file" {
	load_test_helpers
	FLUENT_BIT_BINARY=true TMPDIR=$BATS_TEST_TMPDIR startFluentBit
	[[ "$FB_LOG" == "$BATS_TEST_TMPDIR/fluent-bit-log."* ]]
	stopFluentBit
}

@test "waitForOutput finds a match at the start of a long log" {
	load_test_helpers
	FB_LOG=$BATS_TEST_TMPDIR/fb.log
	FB_PID=$$
	{
		echo ready
		seq 1 200000
	} >"$FB_LOG"
	run waitForOutput ready 3
	echo "$output"
	[ "$status" -eq 0 ]
}
