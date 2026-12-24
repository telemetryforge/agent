# Record the FLB_* options given on the command line (-D), so that
# platform defaults such as windows-setup.cmake do not override them.
#
# Until option() or set(CACHE) defines an entry, CMake gives a -D value this
# help string. Include this file before any FLB_* option is defined. The list
# is kept in the cache, so a later reconfigure without the flags keeps it.

set(_flb_explicit_options ${FLB_EXPLICIT_OPTIONS})
get_cmake_property(_flb_cache_vars CACHE_VARIABLES)
foreach(_flb_var IN LISTS _flb_cache_vars)
  if(_flb_var MATCHES "^FLB_")
    get_property(_flb_help CACHE ${_flb_var} PROPERTY HELPSTRING)
    if(_flb_help STREQUAL "No help, variable specified on the command line.")
      list(APPEND _flb_explicit_options ${_flb_var})
    endif()
  endif()
endforeach()

if(_flb_explicit_options)
  list(REMOVE_DUPLICATES _flb_explicit_options)
endif()
set(FLB_EXPLICIT_OPTIONS "${_flb_explicit_options}" CACHE INTERNAL
    "FLB_* options set on the command line")

unset(_flb_explicit_options)
unset(_flb_cache_vars)
unset(_flb_var)
unset(_flb_help)
