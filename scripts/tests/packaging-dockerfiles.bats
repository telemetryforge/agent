#!/usr/bin/env bats
# Checks of the package build Dockerfiles that a build alone would not catch.

setup() {
	DISTROS=$(cd "$BATS_TEST_DIRNAME/../../source/packaging/distros" && pwd)
}

# The commit and the source change on every build, so any step after them is never taken from the cache.
@test "the commit and the source are added after the static libgit2 build" {
	local checked=0 dockerfile libgit2 commit source
	while IFS= read -r dockerfile; do
		libgit2=$(grep -n 'RUN .*build-static-git2.sh' "$dockerfile" | head -1 | cut -d: -f1)
		[ -n "$libgit2" ] || continue
		commit=$(grep -n '^ARG FLB_GIT_HASH' "$dockerfile" | head -1 | cut -d: -f1)
		source=$(grep -n '^COPY \. ' "$dockerfile" | head -1 | cut -d: -f1)
		if [ -z "$commit" ] || [ "$commit" -lt "$libgit2" ]; then
			echo "$dockerfile: ARG FLB_GIT_HASH (line ${commit:-none}) must come after the libgit2 build (line $libgit2)"
			return 1
		fi
		if [ -z "$source" ] || [ "$source" -lt "$libgit2" ]; then
			echo "$dockerfile: COPY of the source (line ${source:-none}) must come after the libgit2 build (line $libgit2)"
			return 1
		fi
		checked=$((checked + 1))
	done < <(find "$DISTROS" -name Dockerfile | sort)
	[ "$checked" -gt 0 ]
}
