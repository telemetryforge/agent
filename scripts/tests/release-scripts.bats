#!/usr/bin/env bats
# Tests for the scripts that the release workflows run. They need GNU date, git and bsdtar.

setup() {
	SCRIPTS=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
	REPO=$BATS_TEST_TMPDIR/repo
	git init -q "$REPO"
	cd "$REPO" || exit
	git config user.name Test
	git config user.email test@example.com
	git config commit.gpgsign false
	git config tag.gpgsign false
	git config core.hooksPath /dev/null
	git commit -q --allow-empty -m first
	unset GITHUB_OUTPUT ALLOW_REPEAT TAG_PREFIX GIT_COMMIT MARKER PACKAGE_DIR
	export BRANCH=main RELEASE_DATE=2026-12-21
}

next_tag() {
	SHA=$(git rev-parse HEAD) run "$SCRIPTS/get-next-release-tag.sh"
	echo "$output"
}

@test "main is released as the week of the month" {
	next_tag
	[ "$status" -eq 0 ]
	[[ "$output" == *" is v26.12.3" ]]
}

@test "a release that starts a day late keeps the number of its week" {
	RELEASE_DATE=2026-12-22 next_tag
	[[ "$output" == *" is v26.12.3" ]]
	# The Monday of this week is in the previous month
	RELEASE_DATE=2026-12-01 next_tag
	[[ "$output" == *" is v26.11.5" ]]
}

@test "a number that is in use is skipped" {
	git tag v26.12.3
	git commit -q --allow-empty -m second
	next_tag
	[ "$status" -eq 0 ]
	[[ "$output" == *" is v26.12.4" ]]
}

@test "the same commit of main is not released twice" {
	git tag v26.12.2
	next_tag
	[ "$status" -ne 0 ]
	[[ "$output" == *"already released as: v26.12.2"* ]]
	ALLOW_REPEAT=true next_tag
	[ "$status" -eq 0 ]
}

@test "the head of an LTS branch can be released again" {
	git branch release/26.4-lts
	git tag v26.4.9
	git tag v26.4.10
	BRANCH=release/26.4-lts TAG_PREFIX='v26.4*' next_tag
	[ "$status" -eq 0 ]
	[[ "$output" == *"::warning::"*"still the head of the branch"* ]]
	[[ "$output" == *" is v26.4.11" ]]
}

@test "an LTS commit is released again with a louder warning when its branch has newer commits" {
	git tag v26.4.10
	released=$(git rev-parse HEAD)
	git commit -q --allow-empty -m second
	git branch release/26.4-lts
	export BRANCH=release/26.4-lts TAG_PREFIX='v26.4*'
	SHA=$released run "$SCRIPTS/get-next-release-tag.sh"
	echo "$output"
	[ "$status" -eq 0 ]
	[[ "$output" == *"::warning::"*"already released as: v26.4.10"*"release/26.4-lts has newer commits and none of them has passed its tests"* ]]
	[[ "$output" != *"::error::"* ]]
	[[ "$output" != *"still the head of the branch"* ]]
	[[ "$output" == *" is v26.4.11" ]]
	# A newer commit that has not been released gets no warning
	next_tag
	[ "$status" -eq 0 ]
	[[ "$output" != *"already released"* ]]
}

@test "the remote LTS branch decides whether there are newer commits" {
	git tag v26.4.10
	released=$(git rev-parse HEAD)
	git branch release/26.4-lts
	git commit -q --allow-empty -m second
	git update-ref refs/remotes/origin/release/26.4-lts HEAD
	BRANCH=release/26.4-lts TAG_PREFIX='v26.4*' SHA=$released run "$SCRIPTS/get-next-release-tag.sh"
	echo "$output"
	[ "$status" -eq 0 ]
	[[ "$output" == *"::warning::"*"has newer commits and none of them has passed its tests"* ]]
}

@test "an LTS commit that is no longer on its branch is not said to have newer commits" {
	git tag v26.4.10
	released=$(git rev-parse HEAD)
	git checkout -q --orphan rewritten
	git commit -q --allow-empty -m unrelated
	git branch release/26.4-lts
	BRANCH=release/26.4-lts TAG_PREFIX='v26.4*' SHA=$released run "$SCRIPTS/get-next-release-tag.sh"
	echo "$output"
	[ "$status" -eq 0 ]
	[[ "$output" == *"::warning::"*"It is not in the history of release/26.4-lts any more"* ]]
	[[ "$output" != *"has newer commits"* ]]
	[[ "$output" == *" is v26.4.11" ]]
}

@test "an LTS commit is released again when its branch cannot be found" {
	git tag v26.4.10
	BRANCH=release/26.4-lts TAG_PREFIX='v26.4*' next_tag
	[ "$status" -eq 0 ]
	[[ "$output" == *"::warning::"*"Cannot find branch release/26.4-lts to check for newer commits"* ]]
	[[ "$output" != *"still the head of the branch"* ]]
	[[ "$output" == *" is v26.4.11" ]]
}

@test "an LTS series does not take the tags of a longer one" {
	git branch release/25.10-lts
	git tag v25.10.31
	git tag v25.100.1
	git tag v25.10.32-rc1
	BRANCH=release/25.10-lts TAG_PREFIX='v25.10*' next_tag
	[ "$status" -eq 0 ]
	[[ "$output" == *" is v25.10.32" ]]
}

@test "the next LTS tag is found among many tags" {
	# More tags than fit into a pipe, so a reader that stops early makes git fail with SIGPIPE
	sha=$(git rev-parse HEAD)
	for number in $(seq 1 20000); do
		echo "$sha refs/tags/v26.4.$number"
	done >.git/packed-refs
	git commit -q --allow-empty -m second
	BRANCH=release/26.4-lts TAG_PREFIX='v26.4*' next_tag
	[ "$status" -eq 0 ]
	[[ "$output" == *" is v26.4.20001" ]]
}

@test "an LTS tag on the same commit does not block a release of main" {
	git branch release/26.4-lts
	git tag v26.4.12
	next_tag
	[ "$status" -eq 0 ]
	[[ "$output" == *" is v26.12.3" ]]
}

@test "the version after a release of main is the next Monday, which can be the fifth of a month" {
	git tag v26.11.4
	SHA=none RELEASE_DATE="2026-11-23 +7 days" run "$SCRIPTS/get-next-release-tag.sh"
	echo "$output"
	[ "$status" -eq 0 ]
	[[ "$output" == *" is v26.11.5" ]]
	# The workflow that sets that version must use the same scheme as the releases
	run grep -c 'scripts/get-next-release-tag.sh' "$SCRIPTS/../.github/workflows/release-update-version.yaml"
	[ "$output" -ge 1 ]
}

@test "the version after a release is newer than every release of main" {
	# v26.12.4 was released ahead of its week, and v26.12.2 was never released. The version
	# to bump main to must not go back to the free number of an earlier week, or stay put.
	git tag v26.12.1
	git tag v26.12.3
	git tag v26.12.4
	git branch release/26.4-lts
	git tag v26.4.20
	SHA=none RELEASE_DATE="2026-12-08 +7 days" run "$SCRIPTS/get-next-release-tag.sh"
	echo "$output"
	[ "$status" -eq 0 ]
	[[ "$output" == *" is v26.12.5" ]]
}

@test "a release of main after a later series keeps going up" {
	git tag v27.1.1
	git commit -q --allow-empty -m second
	next_tag
	[ "$status" -eq 0 ]
	[[ "$output" == *" is v27.1.2" ]]
}

# Create a package whose agent contains the given text
package() {
	mkdir -p root/opt/agent/bin packages packaging
	echo "$1" >root/opt/agent/bin/fluent-bit
	bsdtar -a -cf packages/agent.zip -C root opt
	echo 'ARG FLB_GIT_HASH' >packaging/Dockerfile
}

check_packages() {
	PACKAGING_DIR=packaging run "$SCRIPTS/check-release-packages.sh" packages
	echo "$output"
}

@test "a release package is accepted" {
	package "commit abc123"
	GIT_COMMIT=abc123 check_packages
	[ "$status" -eq 0 ]
}

@test "a nightly package is refused" {
	package "NIGHTLY_BUILD=2026-12-15 - DO NOT USE IN PRODUCTION!"
	check_packages
	[ "$status" -ne 0 ]
	[[ "$output" == *"nightly build found"* ]]
}

@test "a package without the released commit is refused" {
	package "commit unknown"
	GIT_COMMIT=abc123 check_packages
	[ "$status" -ne 0 ]
	[[ "$output" == *"commit abc123 not found"* ]]
}

@test "the commit is not checked on branches that do not report it" {
	package "commit unknown"
	echo 'ARG OTHER' >packaging/Dockerfile
	GIT_COMMIT=abc123 check_packages
	[ "$status" -eq 0 ]
	[[ "$output" == *"WARNING"* ]]
}

@test "a release without packages is refused" {
	mkdir -p packages packaging
	check_packages
	[ "$status" -ne 0 ]
}

@test "an LTS branch gets the workflows and scripts of main" {
	mkdir -p .github/workflows scripts source
	for file in .github/workflows/old.yaml .github/workflows/build.yaml scripts/setup-code.sh scripts/other.sh source/code.c; do
		echo lts >"$file"
	done
	git add .
	git commit -q -m lts
	git branch lts
	git mv .github/workflows/old.yaml .github/workflows/new.yaml
	for file in .github/workflows/new.yaml .github/workflows/build.yaml scripts/setup-code.sh scripts/other.sh source/code.c; do
		echo main >"$file"
	done
	git commit -q -a -m main
	git branch -f new-main
	git checkout -q lts

	SOURCE=new-main run "$SCRIPTS/update-lts-from-main.sh"
	echo "$output"
	[ "$status" -eq 0 ]
	[ "$(cat .github/workflows/new.yaml .github/workflows/build.yaml scripts/other.sh | sort -u)" = main ]
	[ ! -e .github/workflows/old.yaml ]
	[ "$(cat scripts/setup-code.sh source/code.c | sort -u)" = lts ]
}

@test "the version is updated with the current and the old names" {
	for name in TELEMETRY_FORGE FLUENTDO; do
		root="$BATS_TEST_TMPDIR/$name"
		mkdir -p "$root/scripts" "$root/testing/bats"
		version="${name}_AGENT_VERSION"
		printf '#!/bin/bash\nexport %s=${%s:-1.2.3}\n' "$version" "$version" >"$root/scripts/setup-code.sh"
		chmod +x "$root/scripts/setup-code.sh"
		printf 'FROM registry.access.redhat.com/ubi9:9.8 AS base-builder\nARG %s=1.2.3\nARG %s_AGENT_DISTRO=ubi/9.5\n' "$version" "$name" >"$root/Dockerfile.ubi"
		printf 'FROM debian:trixie-slim AS base-builder\nARG %s=1.2.3\nARG %s_AGENT_DISTRO=debian/old\n' "$version" "$name" >"$root/Dockerfile.debian"
		printf 'RELEASE_VERSION=${%s:-1.2.3}\n' "$version" >"$root/install.sh"
		for file in run-bats.sh run-package-functional-tests.sh; do
			printf 'export %s=${%s:-1.2.3}\n' "$version" "$version" >"$root/testing/bats/$file"
		done

		REPO_ROOT="$root" NEW_TELEMETRY_FORGE_AGENT_VERSION=v4.5.6 run "$SCRIPTS/update-version.sh"
		echo "$output"
		[ "$status" -eq 0 ]
		run grep -rnE '1\.2\.3|ubi/9\.5|debian/old' "$root"
		echo "$output"
		[ "$status" -eq 1 ]
		[ "$(grep -rhoF 4.5.6 "$root" | wc -l)" -eq 6 ]
		grep -qx "ARG ${name}_AGENT_DISTRO=ubi/9.8" "$root/Dockerfile.ubi"
		grep -qx "ARG ${name}_AGENT_DISTRO=debian/trixie" "$root/Dockerfile.debian"
	done
}

@test "the default version in the BATS README is updated, and the README is optional" {
	for name in TELEMETRY_FORGE FLUENTDO; do
		root="$BATS_TEST_TMPDIR/readme-$name"
		mkdir -p "$root/scripts" "$root/testing/bats"
		version="${name}_AGENT_VERSION"
		printf '#!/bin/bash\n' >"$root/scripts/setup-code.sh"
		chmod +x "$root/scripts/setup-code.sh"
		printf 'FROM registry.access.redhat.com/ubi10:10.3 AS base-builder\n' >"$root/Dockerfile.ubi"
		printf 'FROM debian:trixie-slim AS base-builder\n' >"$root/Dockerfile.debian"
		touch "$root/install.sh" "$root/testing/bats/run-bats.sh" "$root/testing/bats/run-package-functional-tests.sh"
		readme="$root/testing/bats/README.md"
		printf -- '- `%s` (default: `26.7.2`)\n' "$version" >"$readme"
		printf -- '- `KIND_VERSION` (default: `v1.34.0`)\n' >>"$readme"
		printf -- '- `%s_AGENT_WINDOWS_VERSION` (MSI version to test; default: latest GitHub release)\n' "$name" >>"$readme"
		printf -- '%s_AGENT_WINDOWS_VERSION=26.11.5 \\\n' "$name" >>"$readme"
		printf -- '- `%s` (default: `26.7.2`)\n' "$version" >>"$readme"

		REPO_ROOT="$root" NEW_TELEMETRY_FORGE_AGENT_VERSION=v4.5.6 run "$SCRIPTS/update-version.sh"
		echo "$output"
		[ "$status" -eq 0 ]
		cat "$readme"
		[ "$(grep -cxF -- "- \`$version\` (default: \`4.5.6\`)" "$readme")" -eq 2 ]
		grep -qxF -- '- `KIND_VERSION` (default: `v1.34.0`)' "$readme"
		grep -qxF -- "- \`${name}_AGENT_WINDOWS_VERSION\` (MSI version to test; default: latest GitHub release)" "$readme"
		grep -qxF -- "${name}_AGENT_WINDOWS_VERSION=26.11.5 \\" "$readme"

		# The LTS branches get this script from main but have no such README
		rm "$readme"
		REPO_ROOT="$root" NEW_TELEMETRY_FORGE_AGENT_VERSION=v4.5.6 run "$SCRIPTS/update-version.sh"
		echo "$output"
		[ "$status" -eq 0 ]
		[ ! -e "$readme" ]
	done
}

@test "workflows do not negate inputs as text" {
	# github.event.inputs holds text, so !'false' is false and the option cannot be turned off
	run grep -rnE '![[:space:]]*github\.event\.inputs\.' "$SCRIPTS/../.github/workflows" --include='*.y*ml'
	echo "$output"
	[ "$status" -eq 1 ]
}

@test "a commit that git does not know fails instead of passing the repeat check" {
	git tag v26.12.2
	for sha in 0123456789abcdef0123456789abcdef01234567 deadbeef; do
		SHA=$sha run "$SCRIPTS/get-next-release-tag.sh"
		echo "$output"
		[ "$status" -ne 0 ]
		[[ "$output" == *"$sha is not a commit"* ]]
		[[ "$output" != *"next tag"* ]]
	done
}

@test "a failure to list the tags is not taken as no tags" {
	git tag v26.12.2
	# A git that fails to list the tags at a commit
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	printf '#!/bin/bash
[[ " $* " == *" --points-at "* ]] && exit 1
exec %q "$@"
' "$(command -v git)" >"$BATS_TEST_TMPDIR/bin/git"
	chmod +x "$BATS_TEST_TMPDIR/bin/git"
	PATH=$BATS_TEST_TMPDIR/bin:$PATH next_tag
	[ "$status" -ne 0 ]
	[[ "$output" == *"cannot list the tags"* ]]
	[[ "$output" != *"next tag"* ]]
}
