#!/bin/bash
set -euo pipefail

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
SOURCE_ROOT=${SOURCE_ROOT:-$REPO_ROOT/source}

# shellcheck disable=SC1091
source "$SCRIPT_DIR"/common.sh

# Update the copyright year in all files in the SOURCE_ROOT directory

# Iterate over all files in the "include", "src", "tests" and "plugins" folders of SOURCE_ROOT.
# The vendored libraries under "lib" keep their own headers.
# For each file, check that the copyright statement includes the current year, and if not, update it to include the current year.
# The format will be "Copyright (C) 20XX-20XX The Fluent Bit Authors"
# where the first year is the year of the first commit and the second year is the current year.
# If the copyright statement only has one year, add the current year as the end of a range.
# If the copyright statement is for the current year only, leave it as it is.
CURRENT_YEAR=$(date +"%Y")
HEADER_PATTERN='Copyright \([Cc]\)[[:space:]]+[0-9]{4}(-[0-9]{4})?[[:space:]]+The Fluent Bit Authors'
DIRS=()
for dir in include src tests plugins; do
    if [[ -d "$SOURCE_ROOT/$dir" ]]; then
        DIRS+=("$SOURCE_ROOT/$dir")
    fi
done
if [[ ${#DIRS[@]} -eq 0 ]]; then
    echo "ERROR: No include, src, tests or plugins folder in $SOURCE_ROOT"
    exit 1
fi

# Only the files with a header that does not end in the current year yet
FILES=""
while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    headers=$(grep -E "$HEADER_PATTERN" "$file")
    if grep -vE "(^|[^0-9])${CURRENT_YEAR}[[:space:]]+The Fluent Bit Authors" <<< "$headers" >/dev/null; then
        FILES+="$file"$'\n'
    fi
done < <(grep -rlE "$HEADER_PATTERN" "${DIRS[@]}" || true)
while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    sed_wrapper -i -E \
        -e "s/(Copyright \([Cc]\)[[:space:]]+[0-9]{4})(-[0-9]{4})?[[:space:]]+The Fluent Bit Authors/\1-$CURRENT_YEAR The Fluent Bit Authors/g" \
        -e "s/(Copyright \([Cc]\)[[:space:]]+)$CURRENT_YEAR-$CURRENT_YEAR /\1$CURRENT_YEAR /g" \
        "$file"
done <<< "$FILES"

# List the headers that were not updated
grep -R "The Fluent Bit Authors" "${DIRS[@]}" | grep -v "$CURRENT_YEAR The Fluent Bit Authors" || true
