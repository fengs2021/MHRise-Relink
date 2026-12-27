# MHRise Relink OHOS arm64 toolchain entry.
# Usage: cmake -S runtime -B build -DCMAKE_TOOLCHAIN_FILE=ohos/cmake/ohos-arm64.cmake \
#          -DOHOS_SDK_NATIVE=/root/ohos-hms/sdk-hms-4052b12129c566db2033/26.0.0/native -DOHOS_ARCH=arm64-v8a
# Based on MHGU-Relink-OHOS-038/ohos/cmake/ohos-arm64.cmake; no Android NDK variables.
set(OHOS_SDK_NATIVE "/root/ohos-hms/sdk-hms-4052b12129c566db2033/26.0.0/native" CACHE PATH "OpenHarmony/HarmonyOS native SDK")
set(OHOS_ARCH "arm64-v8a" CACHE STRING "OHOS ABI target (arm64-v8a only in this scaffold)")
if(NOT OHOS_ARCH STREQUAL "arm64-v8a")
  message(FATAL_ERROR "Only arm64-v8a is supported by this scaffold; got ${OHOS_ARCH}")
endif()
if(NOT EXISTS "${OHOS_SDK_NATIVE}/build/cmake/ohos.toolchain.cmake")
  message(FATAL_ERROR "OHOS toolchain config missing: ${OHOS_SDK_NATIVE}/build/cmake/ohos.toolchain.cmake")
endif()
include("${OHOS_SDK_NATIVE}/build/cmake/ohos.toolchain.cmake")
set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
