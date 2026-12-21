#!/bin/bash
# Replace the workflows and scripts of the checked out LTS branch with those of main.
# The changes are staged but not committed.
#
# Optional environment variables:
#   SOURCE - Take the files from this ref (defaults to origin/main)
set -euo pipefail

SOURCE=${SOURCE:-origin/main}

# Include any extra scripts in case they are needed for the workflow updates.
# This also removes files that main has removed or renamed, so that old workflows do not run as well as their replacements.
git restore --source="$SOURCE" --staged --worktree .github/ scripts/
# Never update scripts that are used to set up the build environment, as those may be different for the LTS branch
# and we don't want to break the build.
git restore --source=HEAD --staged --worktree scripts/setup-code.sh
