#!/usr/bin/env bash
# Compiles the APK (start screen in Java + NativeActivity with libnier.so and libnnsdk.so) into build/mhriseport.apk.
# Needs: Android SDK with NDK 28.2.13676358, build-tools 35.0.0 and platform android-33; a JDK (11+); cmake; python3;
# zip. Run tools/setup.sh once first (third-party sources).
#
# Signing: by default the Android debug keystore (~/.android/debug.keystore, created if missing). For your own release
# key: KEYSTORE=<file> KS_PASS=<password> [KEY_ALIAS=<alias>] tools/build_apk.sh
# RELEASE=1: the build for players (the release workflow): -O3 without debug info, unused code and duplicate functions
# dropped, symbols stripped, and an APK that isn't debuggable (ART runs a debuggable app's Java slower). Without it,
# RelWithDebInfo and a debuggable APK, for testing.
# PACKAGE=<name>: the same app under another package name (with LABEL=<name on the home screen>). Some phones give a
# benchmark's package the most CPU and GPU clock (com.antutu.ABenchMark, com.ludashi.benchmark), so the release has
# those too. The Java classes keep their own package, only what Android sees changes; each one installs next to the
# others with its own settings and drivers.
# Compila la APK. Firma con la clave de depuración de Android salvo que se pase KEYSTORE.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
NDK="${NDK_DIR:-$SDK/ndk/28.2.13676358}"  # this exact NDK (ANDROID_NDK_HOME often points to another)
BT="$SDK/build-tools/35.0.0"
JAR="$SDK/platforms/android-33/android.jar"
RELEASE="${RELEASE:-0}"
BUILD_ROOT="${BUILD_ROOT:-$ROOT/build}"
if [ "$RELEASE" = 1 ]; then
  BUILD_TYPE=Release BUILD="$BUILD_ROOT/android-release" DEBUG_FLAG=""
else
  BUILD_TYPE=RelWithDebInfo BUILD="$BUILD_ROOT/android" DEBUG_FLAG="--debug-mode"
fi
STAGE="${APK_STAGE:-$BUILD_ROOT/apk}"
APK="${APK_OUT:-$BUILD_ROOT/mhriseport.apk}"
PACKAGE="${PACKAGE:-}"
# LUA_LAB=1: with the Lua runtime for mods (Lua, Dear ImGui, FreeType and JSON fetched by CMake; the releases have it)
LUA_LAB="${LUA_LAB:-0}"
FFMPEG="${FFMPEG:-1}"  # the game stalls on videos when Android reports an MP4 with zero tracks
JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN 2> /dev/null || echo 4)}"

# Git Bash otherwise lets CMake default to Visual Studio instead of a shell-friendly build backend.
if [ -z "${CMAKE_GENERATOR:-}" ]; then
  case "$(uname -s 2>/dev/null || true)" in
    MINGW*|MSYS*|CYGWIN*) CMAKE_GENERATOR=Ninja; export CMAKE_GENERATOR ;;
  esac
fi
if [ -n "${CMAKE_GENERATOR:-}" ] && [ -f "$BUILD/CMakeCache.txt" ]; then
  CACHED_GENERATOR="$(sed -n 's/^CMAKE_GENERATOR:INTERNAL=//p' "$BUILD/CMakeCache.txt" | head -n 1)"
  if [ -n "$CACHED_GENERATOR" ] && [ "$CACHED_GENERATOR" != "$CMAKE_GENERATOR" ]; then
    BUILD="${BUILD}-$(printf '%s' "$CMAKE_GENERATOR" | tr -cd '[:alnum:]')"
  fi
fi

source "$ROOT/tools/build_apk_display.sh"
mkdir -p "$BUILD"
build_apk_display_init "$BUILD/build.log"

run_d8() {
  if [ -x "$BT/d8" ]; then
    "$BT/d8" "$@"
  elif [ -f "$BT/lib/d8.jar" ]; then
    java -Xmx1024M -Xss1m -cp "$BT/lib/d8.jar" com.android.tools.r8.D8 "$@"
  else
    echo "d8 not found in $BT" >&2
    return 1
  fi
}

run_apksigner() {
  if [ -x "$BT/apksigner" ]; then
    "$BT/apksigner" "$@"
  elif [ -f "$BT/lib/apksigner.jar" ]; then
    java -Xmx1024M -Xss1m -jar "$BT/lib/apksigner.jar" "$@"
  else
    echo "apksigner not found in $BT" >&2
    return 1
  fi
}

build_apk_display_stage "1/7" "Check Android SDK/NDK and native dependencies"
for need in "$NDK/build/cmake/android.toolchain.cmake" "$BT/aapt2" "$JAR"; do
  if [ ! -e "$need" ]; then
    build_apk_display_abort "missing: $need (see README: Building)"
  fi
done
if [ ! -d "$ROOT/third_party/sirit" ]; then
  build_apk_display_abort "run tools/setup.sh first"
fi
if [ "$FFMPEG" = 1 ]; then
  ANDROID_HOME="$SDK" NDK_DIR="$NDK" bash "$ROOT/tools/build_ffmpeg.sh"
fi
build_apk_display_done "Prerequisites and video fallback"

build_apk_display_stage "2/7" "Configure native runtime (CMake)"
cmake -S "$ROOT/runtime" -B "$BUILD" -DCMAKE_BUILD_TYPE="$BUILD_TYPE" \
  -DMHRISE_LUA_DEBUG="$LUA_LAB" \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" -DANDROID_NDK="$NDK" \
  -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-30 -DANDROID_STL=c++_static
build_apk_display_done "CMake configuration"
if [ -f "$ROOT/tools/tests/mod_ui_script_lifecycle_test.py" ]; then
  python3 "$ROOT/tools/tests/mod_ui_script_lifecycle_test.py"
fi

build_apk_display_stage "3/7" "Build native runtime"
cmake --build "$BUILD" -j"$JOBS"
build_apk_display_done "Native runtime"

build_apk_display_stage "4/7" "Compile Android Java classes and DEX"

rm -rf "$STAGE"
mkdir -p "$STAGE/lib/arm64-v8a" "$STAGE/classes"
# Start screen (SetupActivity: find the user's game files, then start): javac + d8 into classes.dex.
python3 "$ROOT/tools/mod_archive_dependency.py" "$STAGE"
JAVA_CLASSPATH="$JAR:$STAGE/mod-archive.jar"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) JAVA_CLASSPATH="$(cygpath -m "$JAR");$(cygpath -m "$STAGE/mod-archive.jar")" ;;
esac
javac -Xlint:-options --release 11 -encoding UTF-8 -classpath "$JAVA_CLASSPATH" -d "$STAGE/classes" $(find "$ROOT/android/java" "$ROOT/modules" -name '*.java' ! -path '*/tests/*')
run_d8 --release --min-api 30 --lib "$JAR" --output "$STAGE" "$STAGE/mod-archive.jar" $(find "$STAGE/classes" -name '*.class')
build_apk_display_done "Java classes and DEX"

build_apk_display_stage "5/7" "Assemble APK libraries, assets and Android resources"
cp "$BUILD/libnier.so" "$BUILD/libnnsdk.so" "$STAGE/lib/arm64-v8a/"
# libadrenotools' hooks (a driver of the user's own, runtime/src/nnsdk/nvn/driver.h): they must be in nativeLibraryDir.
cp $(find "$BUILD/adrenotools" -name 'lib*hook*.so') "$STAGE/lib/arm64-v8a/"
NOTICE_ARGS=()
if [ "$LUA_LAB" = 1 ]; then NOTICE_ARGS+=("$BUILD/_deps"); fi
python3 "$ROOT/tools/apk_notices.py" "$STAGE/assets/licenses" "${NOTICE_ARGS[@]}"
# How the app knows it has the Lua runtime (GameActivity.luaBuild)
if [ "$LUA_LAB" = 1 ]; then echo 1 > "$STAGE/assets/lua_build"; fi
# The Citrus curves for Steam saves (SaveData.java)
cp "$ROOT/android/assets/touch67.lua" "$ROOT/android/assets/layout1219.json" "$STAGE/assets/"
cp "$ROOT/android/assets/citrus_curves.bin" "$STAGE/assets/"
for assets in "$ROOT"/modules/*/assets; do
  [ ! -d "$assets" ] || cp -R "$assets/." "$STAGE/assets/"
done
"$BT/aapt2" compile --dir "$ROOT/android/res" -o "$STAGE/res.zip"
MANIFEST="$ROOT/android/AndroidManifest.xml" RENAME=()
if [ -n "$PACKAGE" ]; then
  MANIFEST="$STAGE/AndroidManifest.xml"
  sed "s|android:label=\"MHRise Relink\"|android:label=\"${LABEL:-MHRise Relink ($PACKAGE)}\"|" \
    "$ROOT/android/AndroidManifest.xml" > "$MANIFEST"
  RENAME=(--rename-manifest-package "$PACKAGE")
fi
# VERSION=1.0.129 (the release's tag, release.yml): the app's version, and a version code that grows with it
VERSION_ARGS=()
if [[ "${VERSION:-}" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
  CODE=1000177
  VERSION=1.0.139-touch6.16
  VERSION_ARGS=(--version-name "$VERSION" --version-code "$CODE" --replace-version)
fi
"$BT/aapt2" link --manifest "$MANIFEST" -I "$JAR" -R "$STAGE/res.zip" --auto-add-overlay \
  "${RENAME[@]}" $DEBUG_FLAG -o "$STAGE/base.apk"
if command -v zip > /dev/null 2>&1; then
  (cd "$STAGE" && zip -q -r base.apk lib classes.dex assets)
else
  python3 - "$STAGE" <<'PYZIP'
import os
import sys
from zipfile import ZIP_DEFLATED, ZipFile

root = sys.argv[1]
with ZipFile(os.path.join(root, "base.apk"), "a", ZIP_DEFLATED) as apk:
    for item in ("lib", "classes.dex", "assets"):
        path = os.path.join(root, item)
        if os.path.isfile(path):
            apk.write(path, item)
            continue
        for current, directories, files in os.walk(path):
            directories.sort()
            files.sort()
            relative = os.path.relpath(current, root).replace(os.sep, "/")
            apk.writestr(relative + "/", "")
            for name in files:
                source = os.path.join(current, name)
                archive_name = os.path.relpath(source, root).replace(os.sep, "/")
                apk.write(source, archive_name)
PYZIP
fi
build_apk_display_done "APK payload and resources"

build_apk_display_stage "6/7" "Align APK"
"$BT/zipalign" -f -p 4 "$STAGE/base.apk" "$STAGE/aligned.apk"
build_apk_display_done "ZIP alignment"

build_apk_display_stage "7/7" "Sign APK"
if [ -n "${KEYSTORE:-}" ]; then
  run_apksigner sign --ks "$KEYSTORE" --ks-pass env:KS_PASS ${KEY_ALIAS:+--ks-key-alias "$KEY_ALIAS"} \
    --out "$APK" "$STAGE/aligned.apk"
else
  DEBUG_KS="$HOME/.android/debug.keystore"
  if [ ! -f "$DEBUG_KS" ]; then
    mkdir -p "$(dirname "$DEBUG_KS")"
    keytool -genkeypair -keystore "$DEBUG_KS" -storepass android -keypass android -alias androiddebugkey \
      -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US" > /dev/null
  fi
  run_apksigner sign --ks "$DEBUG_KS" --ks-pass pass:android --key-pass pass:android --out "$APK" "$STAGE/aligned.apk"
fi
build_apk_display_done "APK signing"
if [ "$FFMPEG" = 1 ] && [ -f "$ROOT/tools/tests/movie_fallback_apk_test.py" ]; then
  python3 "$ROOT/tools/tests/movie_fallback_apk_test.py" "$APK"
fi
build_apk_display_complete "$APK"
