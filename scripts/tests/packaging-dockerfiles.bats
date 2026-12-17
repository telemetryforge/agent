#!/usr/bin/env bats
# Checks of the package build Dockerfiles that a build alone would not catch.

setup() {
	DISTROS=$(cd "$BATS_TEST_DIRNAME/../../source/packaging/distros" && pwd)
}

# The commit changes on every build, so any step after it is never taken from the cache.
@test "the commit being built is passed in after the static libgit2 build" {
	local checked=0 dockerfile libgit2 commit
	while IFS= read -r dockerfile; do
		libgit2=$(grep -n 'RUN .*build-static-git2.sh' "$dockerfile" | head -1 | cut -d: -f1)
		[ -n "$libgit2" ] || continue
		commit=$(grep -n '^ARG FLB_GIT_HASH' "$dockerfile" | head -1 | cut -d: -f1)
		if [ -z "$commit" ] || [ "$commit" -lt "$libgit2" ]; then
			echo "$dockerfile: ARG FLB_GIT_HASH (line ${commit:-none}) must come after the libgit2 build (line $libgit2)"
			return 1
		fi
		checked=$((checked + 1))
	done < <(find "$DISTROS" -name Dockerfile | sort)
	[ "$checked" -gt 0 ]
}
