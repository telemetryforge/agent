#!/usr/bin/env bats
# Checks that options given on the command line survive the Windows defaults in
# source/cmake/windows-setup.cmake, which the Windows package build relies on to
# disable plugins (telemetryforge/agent#55). The CMake files are run on Linux in
# a small project that follows the include order of source/CMakeLists.txt.

setup() {
	command -v cmake >/dev/null || skip "cmake is not installed"
	SOURCE=$(cd "$BATS_TEST_DIRNAME/../../source" && pwd)
	PROJECT="$BATS_TEST_TMPDIR/project"
	BUILD="$BATS_TEST_TMPDIR/build"
	mkdir -p "$PROJECT"
	cat >"$PROJECT/CMakeLists.txt" <<EOF
cmake_minimum_required(VERSION 3.12)
project(windows_defaults NONE)
include("$SOURCE/cmake/explicit-options.cmake")
option(FLB_WINDOWS_DEFAULTS "Build with predefined Windows settings" Yes)
option(FLB_EXAMPLES "Build examples" No)
include("$SOURCE/cmake/plugins_options.cmake")
# The test does not build parsers: stub only the tool discovery.
function(find_package name)
  set(\${name}_FOUND TRUE PARENT_SCOPE)
endfunction()
set(CMAKE_SIZEOF_VOID_P 8)
set(CMAKE_CURRENT_SOURCE_DIR "$SOURCE")
file(MAKE_DIRECTORY "\${CMAKE_CURRENT_BINARY_DIR}/src")
include("$SOURCE/cmake/windows-setup.cmake")
foreach(option FLB_FILTER_GEOIP2 FLB_FILTER_WASM FLB_EXAMPLES FLB_IN_WINLOG FLB_IN_MQTT)
  message(STATUS "RESULT \${option}=\${\${option}}")
endforeach()
EOF
}

# Prints the value an option has after configuring with the given arguments.
configure() {
	local option=$1
	shift
	cmake -S "$PROJECT" -B "$BUILD" "$@" >"$BATS_TEST_TMPDIR/out.log" 2>&1 || {
		cat "$BATS_TEST_TMPDIR/out.log"
		return 1
	}
	sed -n "s/^-- RESULT $option=//p" "$BATS_TEST_TMPDIR/out.log"
}

@test "Windows defaults apply when no option is given" {
	[ "$(configure FLB_FILTER_GEOIP2)" = "Yes" ]
	[ "$(configure FLB_IN_WINLOG)" = "Yes" ]
}

@test "an option disabled on the command line stays disabled" {
	[ "$(configure FLB_FILTER_GEOIP2 -DFLB_FILTER_GEOIP2=Off -DFLB_FILTER_WASM:BOOL=Off -DFLB_EXAMPLES=Off)" = "Off" ]
	[ "$(configure FLB_FILTER_WASM)" = "Off" ]
	[ "$(configure FLB_EXAMPLES)" = "Off" ]
	# Options not given keep their Windows default.
	[ "$(configure FLB_IN_WINLOG)" = "Yes" ]
}

@test "an option enabled on the command line stays enabled" {
	[ "$(configure FLB_IN_MQTT -DFLB_IN_MQTT=On)" = "On" ]
}

@test "a reconfigure without the option keeps the command line value" {
	configure FLB_FILTER_GEOIP2 -DFLB_FILTER_GEOIP2=Off >/dev/null
	[ "$(configure FLB_FILTER_GEOIP2 -DFLB_TESTS_RUNTIME=On)" = "Off" ]
	[ "$(configure FLB_IN_WINLOG)" = "Yes" ]
}

@test "an option given on a reconfigure overrides the Windows default" {
	configure FLB_IN_WINLOG >/dev/null
	[ "$(configure FLB_IN_WINLOG -DFLB_IN_WINLOG=Off)" = "Off" ]
}

@test "the plugin defaults apply when Windows defaults are disabled" {
	[ "$(configure FLB_FILTER_GEOIP2 -DFLB_WINDOWS_DEFAULTS=Off)" = "OFF" ]
}
