#!/bin/bash
set -euo pipefail

# This script formats all yaml files in the YAML_DIR directory using the "prettier" npm package.

# This does not work with a symlink to this script
# SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
# See https://stackoverflow.com/a/246128/24637657
SOURCE=${BASH_SOURCE[0]}
while [ -L "$SOURCE" ]; do # resolve $SOURCE until the file is no longer a symlink
  SCRIPT_DIR=$( cd -P "$( dirname "$SOURCE" )" >/dev/null 2>&1 && pwd )
  SOURCE=$(readlink "$SOURCE")
  # if $SOURCE was a relative symlink, we need to resolve it relative to the path where the symlink file was located
  [[ $SOURCE != /* ]] && SOURCE=$SCRIPT_DIR/$SOURCE
done
SCRIPT_DIR=$( cd -P "$( dirname "$SOURCE" )" >/dev/null 2>&1 && pwd )

REPO_ROOT=${REPO_ROOT:-${SCRIPT_DIR}/..}

YAML_DIR=${YAML_DIR:-$REPO_ROOT/.github/workflows}
# Use an absolute path: find resolves a relative one against the current folder but git against REPO_ROOT
YAML_DIR=$(cd "$YAML_DIR" && pwd)

if command -v prettier &> /dev/null; then
    PRETTIER_CMD=(prettier)
elif command -v npx &> /dev/null; then
    PRETTIER_CMD=(npx --yes prettier)
else
    echo "prettier is not available and npx is not installed."
    echo "Please install prettier or npm/npx."
    exit 1
fi

# Format all yaml files in the directory
find "$YAML_DIR" -type f \( -name "*.yaml" -o -name "*.yml" \) | while read -r file; do
    echo "Formatting $file"
    "${PRETTIER_CMD[@]}" --write "$file"
done

# Check if there are any changes after formatting
if [[ -n $(git -C "$REPO_ROOT" status --porcelain -- "$YAML_DIR") ]]; then
    echo "The following files were modified after formatting:"
    git -C "$REPO_ROOT" status --porcelain -- "$YAML_DIR"
    echo "Please review the changes and commit them."
    exit 1
else
    echo "All yaml files are properly formatted."
fi
