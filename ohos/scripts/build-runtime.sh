#!/usr/bin/env bash
# Cross-build MHRise runtime with the OHOS arm64 toolchain. Scaffold: failure is expected and reported.
# Usage: bash ohos/scripts/build-runtime.sh [cmake args...]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deps.env
. "$HERE/deps.env"

BUILD_DIR="${BUILD_DIR:-$BUILD_ROOT/runtime}"
LOG_DIR="${LOG_DIR:-$BUILD_ROOT/logs}"
JOBS="${JOBS:-4}"
# Lua MOD stack (lua54 + imgui + freetype + Lua loaders). OFF restores the old
# lean runtime; Android release builds are unaffected by this script.
LUA_DEBUG="${LUA_DEBUG:-ON}"

die() { echo "ERROR: $*" >&2; exit 1; }
print_missing() {
  echo "----- MISSING DEPENDENCY CHECKLIST (configure/build failed; no hacks) -----" >&2
  deps_env_check || true
  print_mhrise_gaps >&2
  echo "Details: ohos/docs/BUILD-SETUP.zh.md ; audit: ohos/docs/android-deps-audit.zh.md (pending)" >&2
}

command -v cmake >/dev/null 2>&1 || die "cmake not in PATH (install CMake >= 3.22)"
[ -f "$RUNTIME_SOURCE/CMakeLists.txt" ] || die "missing runtime CMakeLists.txt: $RUNTIME_SOURCE/CMakeLists.txt"
[ -f "$RUNTIME_TOOLCHAIN" ] || die "missing toolchain: $RUNTIME_TOOLCHAIN"
[ -x "$CC" ] || die "missing C compiler: $CC"
[ -x "$CXX" ] || die "missing C++ compiler: $CXX"
[ -e "$SYSROOT" ] || die "missing sysroot: $SYSROOT"

mkdir -p "$BUILD_DIR" "$LOG_DIR" "$RUNTIME_OUT_DIR"

echo "source   : $RUNTIME_SOURCE"
echo "toolchain: $RUNTIME_TOOLCHAIN"
echo "build dir: $BUILD_DIR"
echo "sdk      : $SDK"

set +e
cmake -S "$RUNTIME_SOURCE" -B "$BUILD_DIR" \
  -DCMAKE_TOOLCHAIN_FILE="$RUNTIME_TOOLCHAIN" \
  -DCMAKE_BUILD_TYPE="${CMAKE_BUILD_TYPE:-Debug}" \
  -DOHOS_SDK_NATIVE="$SDK" -DOHOS_ARCH=arm64-v8a \
  -DCMAKE_C_COMPILER="$CC" -DCMAKE_CXX_COMPILER="$CXX" \
  -DCMAKE_C_FLAGS="$CFLAGS_TARGET" -DCMAKE_CXX_FLAGS="$CFLAGS_TARGET" \
  -DCMAKE_EXE_LINKER_FLAGS="$LDFLAGS_TARGET -Wl,--no-fatal-warnings" \
  -DCMAKE_SHARED_LINKER_FLAGS="$LDFLAGS_TARGET -Wl,--no-fatal-warnings" \
  -DSPIRV_TOOLS_DIR="$SPIRV_TOOLS_DIR" -DANDROID_NDK="$FAKE_NDK" \
  -DCMAKE_C_FLAGS_DEBUG="-O3 -DNDEBUG -g0" \
  -DCMAKE_CXX_FLAGS_DEBUG="-O3 -DNDEBUG -g0" \
  -DMHRISE_OS_AUDIO_SRC="$WS/ohos/audio/ohos_audio.cpp" -DMHRISE_OHOS_AUDIO=1 \
  -DMHRISE_LUA_DEBUG="$LUA_DEBUG" \
  "$@" 2>&1 | tee "$LOG_DIR/runtime-configure.log"
configure_rc=${PIPESTATUS[0]}
set -e
if [ "$configure_rc" -ne 0 ]; then
  print_missing
  exit "$configure_rc"
fi

set +e
cmake --build "$BUILD_DIR" --parallel "$JOBS" 2>&1 | tee "$LOG_DIR/runtime-build.log"
build_rc=${PIPESTATUS[0]}
set -e
if [ "$build_rc" -ne 0 ]; then
  print_missing
  exit "$build_rc"
fi

found=0
for so in "${RUNTIME_SO[@]}"; do
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    cp -f "$path" "$RUNTIME_OUT_DIR/$so"
    echo "staged $so -> $RUNTIME_OUT_DIR/$so"
    found=1
    break
  done < <(find "$BUILD_DIR" -type f -name "$so" -print)
  if [ "$found" -eq 0 ]; then
    echo "WARNING: $so not produced by build" >&2
  fi
  found=0
done

echo "OK: runtime build completed; out dir = $RUNTIME_OUT_DIR"
echo "NOTE: scaffold verification only; full OHOS runtime build is not claimed."
