# OHAudio replacement for runtime/src/nnsdk/audio.cpp.
#
# Mount instructions for the lead (do NOT edit runtime/ sources):
#   Add to runtime/CMakeLists.txt, inside the `if(NOT MHRISE_LOADER_ONLY)` nnsdk block:
#
#     option(MHRISE_OHOS_AUDIO "Use OHAudio backend instead of AAudio stub" OFF)
#     if(MHRISE_OHOS_AUDIO)
#       list(REMOVE_ITEM ... src/nnsdk/audio.cpp)   # simplest: guard audio.cpp with
#       # `if(NOT MHRISE_OHOS_AUDIO)` around its add_library source list entry
#       add_subdirectory(${CMAKE_CURRENT_LIST_DIR}/../ohos/audio ohos_audio_build)
#       target_sources(nnsdk PRIVATE $<TARGET_OBJECTS:mhrise_ohos_audio_obj>)
#       target_link_libraries(nnsdk PRIVATE ohaudio)
#     endif()
#
# Or, without editing runtime/ at all, pass a CMake overlay at configure time:
#   -C <this-dir>/ohos-audio-cache.cmake (not provided; lead decides the hook).
#
# This file itself only declares an OBJECT library; it does not modify runtime/.
cmake_minimum_required(VERSION 3.22)

add_library(mhrise_ohos_audio_obj OBJECT ohos_audio.cpp)
target_compile_definitions(mhrise_ohos_audio_obj PRIVATE MHRISE_OHOS_AUDIO=1)
target_include_directories(mhrise_ohos_audio_obj PRIVATE
  ${CMAKE_CURRENT_LIST_DIR}/../../runtime/src
)
# libohaudio.so comes from the OHOS NDK sysroot; link it where the object is consumed:
#   target_link_libraries(nnsdk PRIVATE ohaudio)
set_target_properties(mhrise_ohos_audio_obj PROPERTIES POSITION_INDEPENDENT_CODE ON)

# Optional static target if the lead prefers a library over raw objects:
add_library(mhrise_ohos_audio STATIC $<TARGET_OBJECTS:mhrise_ohos_audio_obj>)
set_target_properties(mhrise_ohos_audio PROPERTIES POSITION_INDEPENDENT_CODE ON)
