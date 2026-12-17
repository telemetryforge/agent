#!/bin/bash
set -euo pipefail

# Parse a /build comment on a pull request, see .github/workflows/pr-comment-build.yaml for the syntax.
# Only the first line of the comment is read. Keywords and container platforms are case-insensitive.
#
# Environment:
#   BODY           the comment
#   GITHUB_OUTPUT  the file to write the outputs to, standard output if unset
#
# Outputs:
#   requested                 true if the first line starts with /build
#   should_run                true if at least one build was asked for and there is no error
#   container, windows, macos, linux     true for each build that was asked for
#   container_platforms_json  JSON array of container platforms
#   linux_targets_json        JSON array of Linux targets, ["all"] for linux=all
#   use_full_linux_targets    true for linux=all
#   error                     a message for the comment author, empty when the comment is valid

VALID_PLATFORMS=(amd64 arm64 s390x)

OUTPUT_FILE=${GITHUB_OUTPUT:-/dev/stdout}

contains() {
	local item=$1
	shift
	local x
	for x in "$@"; do
		[[ "$x" == "$item" ]] && return 0
	done
	return 1
}

to_json() {
	if [[ $# -eq 0 ]]; then
		echo '[]'
	else
		printf '%s\n' "$@" | jq -R . | jq -cs .
	fi
}

write_outputs() {
	{
		echo "requested=$requested"
		echo "should_run=$should_run"
		echo "container=$container"
		echo "windows=$windows"
		echo "macos=$macos"
		echo "linux=$linux"
		echo "container_platforms_json=$(to_json ${platforms[@]+"${platforms[@]}"})"
		echo "linux_targets_json=$(to_json ${linux_targets[@]+"${linux_targets[@]}"})"
		echo "use_full_linux_targets=$use_full_linux_targets"
		echo "error=$error"
	} >>"$OUTPUT_FILE"
}

requested=false
should_run=false
container=false
windows=false
macos=false
linux=false
use_full_linux_targets=false
error=""
platforms=()
linux_targets=()

body=${BODY:-}
first_line=${body%%$'\n'*}
first_line=${first_line//$'\r'/}
# Trim the whitespace around it
first_line="${first_line#"${first_line%%[![:space:]]*}"}"
first_line="${first_line%"${first_line##*[![:space:]]}"}"

shopt -s nocasematch
if [[ ! "$first_line" =~ ^/build($|[^[:alnum:]_]) ]]; then
	write_outputs
	exit 0
fi
shopt -u nocasematch
requested=true

tail=${first_line:6}
invalid=()
read -r -a tokens <<<"$tail"
for raw in ${tokens[@]+"${tokens[@]}"}; do
	lower=${raw,,}
	case "$lower" in
	windows)
		windows=true
		;;
	macos | macosx | osx)
		macos=true
		;;
	container=*)
		IFS=',' read -r -a values <<<"${lower#container=}"
		for p in ${values[@]+"${values[@]}"}; do
			[[ -z "$p" ]] && continue
			if [[ "$p" == "all" ]]; then
				for v in "${VALID_PLATFORMS[@]}"; do
					contains "$v" ${platforms[@]+"${platforms[@]}"} || platforms+=("$v")
				done
			elif contains "$p" "${VALID_PLATFORMS[@]}"; then
				contains "$p" ${platforms[@]+"${platforms[@]}"} || platforms+=("$p")
			else
				invalid+=("$p")
			fi
		done
		;;
	linux=*)
		IFS=',' read -r -a values <<<"${raw#*=}"
		targets=()
		for t in ${values[@]+"${values[@]}"}; do
			[[ -n "$t" ]] && targets+=("$t")
		done
		if [[ ${#targets[@]} -eq 1 && "${targets[0],,}" == "all" ]]; then
			# linux=all means use the full targets from build-config.json
			use_full_linux_targets=true
			linux_targets=(all)
		else
			linux_targets+=(${targets[@]+"${targets[@]}"})
			# Package tests always need ubuntu/24.04 for the integration tests
			found=false
			for t in ${linux_targets[@]+"${linux_targets[@]}"}; do
				[[ "${t,,}" == "ubuntu/24.04" ]] && found=true
			done
			[[ "$found" == "true" ]] || linux_targets+=("ubuntu/24.04")
		fi
		;;
	esac
done

if [[ ${#invalid[@]} -gt 0 ]]; then
	error="Unknown container platform: ${invalid[*]}. Valid values are ${VALID_PLATFORMS[*]} and all."
	platforms=()
	linux_targets=()
	windows=false
	macos=false
	use_full_linux_targets=false
else
	[[ ${#platforms[@]} -gt 0 ]] && container=true
	[[ ${#linux_targets[@]} -gt 0 ]] && linux=true
	if [[ "$container" == "true" || "$windows" == "true" || "$macos" == "true" || "$linux" == "true" ]]; then
		should_run=true
	fi
fi

write_outputs
