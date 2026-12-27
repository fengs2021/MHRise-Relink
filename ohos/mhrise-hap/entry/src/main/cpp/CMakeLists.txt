cmake_minimum_required(VERSION 3.5.0)
project(mhrise)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(DEFINED PACKAGE_FIND_FILE)
  include(${PACKAGE_FIND_FILE})
endif()

include_directories(${CMAKE_CURRENT_SOURCE_DIR})

# Runtime .so files are staged by build-hap.sh into entry/libs/arm64-v8a/ (not in git).
# Declare imported targets only when present so the NAPI shell builds without the native runtime.
set(MHRISE_NIER "")
foreach(candidate
    "${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/arm64-v8a/libnier.so"
    "${CMAKE_CURRENT_SOURCE_DIR}/../../../../libs/arm64-v8a/libnier.so")
  if(EXISTS "${candidate}")
    set(MHRISE_NIER "${candidate}")
    break()
  endif()
endforeach()

set(MHRISE_NNSDK "")
foreach(candidate
    "${CMAKE_CURRENT_SOURCE_DIR}/../../../libs/arm64-v8a/libnnsdk.so"
    "${CMAKE_CURRENT_SOURCE_DIR}/../../../../libs/arm64-v8a/libnnsdk.so")
  if(EXISTS "${candidate}")
    set(MHRISE_NNSDK "${candidate}")
    break()
  endif()
endforeach()

if(MHRISE_NIER)
  add_library(nier SHARED IMPORTED)
  set_target_properties(nier PROPERTIES IMPORTED_LOCATION "${MHRISE_NIER}")
  message(STATUS "nier <= ${MHRISE_NIER}")
else()
  message(WARNING "libnier.so not staged; building NAPI shell only")
endif()
if(MHRISE_NNSDK)
  add_library(nnsdk SHARED IMPORTED)
  set_target_properties(nnsdk PROPERTIES IMPORTED_LOCATION "${MHRISE_NNSDK}")
endif()

# NAPI module name mhrise (nm_modname in napi_init.cpp), output libmhrise.so.
# The loader bridge is inlined in napi_init.cpp (one implementation only):
# build-hap.sh stages this tree into a temp dir, so ../../../loader is unavailable.
add_library(mhrise SHARED napi_init.cpp shader_pack_scan.cpp zstddeclib.c)
target_link_libraries(mhrise PUBLIC libace_napi.z.so libhilog_ndk.z.so libnative_window.so libdl.so z)
if(TARGET nier)
  target_link_libraries(mhrise PUBLIC nier)
else()
  message(FATAL_ERROR "libnier.so not staged; libmhrise.so requires nier_run")
endif()
