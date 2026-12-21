#!/bin/bash
# Shared by the upstream sync scripts. Source it: it only defines functions.

# Print the branch of a sync: sync/upstream-<base branch, with / as ->-<version>.
# With an empty version, print the prefix shared by every sync branch of that base branch.
sync_branch_name() {
	printf 'sync/upstream-%s-%s\n' "${1//\//-}" "$2"
}
