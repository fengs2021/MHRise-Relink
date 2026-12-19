cmake_minimum_required(VERSION 3.5.0)
project(mhrise_loader_ohos)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

if(DEFINED PACKAGE_FIND_FILE)
  include(${PACKAGE_FIND_FILE})
endif()

# OHOS NDK include paths (sysroot from the SDK); NAPI/hilog/native_window headers.
# NAPI is provided by libace_napi.z.so at runtime; no find_package(napi) needed in NDK build.
add_library(mhrise_loader SHARED ohos_entry.cpp)
target_include_directories(mhrise_loader PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../../runtime/src
  $ENV{OHOS_NDK_HOME}/sysroot/usr/include)
target_compile_definitions(mhrise_loader PRIVATE OHOS_LOADER_ENTRY)

target_link_libraries(mhrise_loader PUBLIC
  libace_napi.z.so
  libhilog_ndk.z.so
  libnative_window.so)

# loader_core is optional: this directory does not build runtime/ nor link it.
# When the NSO loader core is built separately, pass -DLOADER_CORE=/path/to/libloader_core.so
# and this CMake will add it as IMPORTED and link it in.
set(LOADER_CORE "" CACHE FILEPATH "Path to prebuilt libloader_core.so")
if(LOADER_CORE AND EXISTS "${LOADER_CORE}")
  add_library(loader_core SHARED IMPORTED)
  set_target_properties(loader_core PROPERTIES IMPORTED_LOCATION "${LOADER_CORE}")
  target_link_libraries(mhrise_loader PRIVATE loader_core)
else()
  message(WARNING "libloader_core.so not provided: NAPI shell builds but linking nier_run is deferred; pass -DLOADER_CORE=<path>")
endif()

# Probe target: standalone dlopen/dlsym check for libnnsdk.so.
add_executable(linker_probe linker_probe.cpp)
target_link_libraries(linker_probe PUBLIC libdl.so)
