#!/usr/bin/env bash
# Stage MHRise HAP into a temp dir, copy prebuilt runtime .so files, run hvigor assembleHap.
# Usage: bash ohos/scripts/build-hap.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deps.env
. "$HERE/deps.env"

SRC="$HAP_SOURCE"
BUILD_ROOT="${BUILD_ROOT:-/root/build/mhrise-ohos}"
WORK="${HAP_BUILD_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/mhrise-hap.XXXXXX")}"
HAP_OUT_DIR="${HAP_OUT_DIR:-$BUILD_ROOT/hap}"
HAP_NAME="${HAP_NAME:-mhrise-relink-unsigned.hap}"
LIB_SOURCE_DIR="${LIB_SOURCE_DIR:-$RUNTIME_OUT_DIR}"

die() { echo "ERROR: $*" >&2; exit 1; }

command -v rsync >/dev/null 2>&1 || die "rsync not in PATH"
[ -d "$SRC" ] || die "missing HAP source: $SRC"
mkdir -p "$WORK/proj" "$WORK/proj/entry/libs/arm64-v8a" "$HAP_OUT_DIR"

echo "temp build dir: $WORK"
echo "HAP source    : $SRC"

rsync -a --delete \
  --exclude node_modules --exclude entry/build --exclude .hvigor --exclude oh_modules \
  "$SRC/" "$WORK/proj/"

# hvigor resolves @ohos/hvigor-ohos-plugin from ./node_modules; the temp dir has none.
NODE_MODULES_CACHE="${NODE_MODULES_CACHE:-/root/mhgu-hap-cache/node_modules}"
[ -d "$NODE_MODULES_CACHE" ] || die "missing hvigor node_modules cache: $NODE_MODULES_CACHE"
ln -sfn "$NODE_MODULES_CACHE" "$WORK/proj/node_modules"

copied=()
for so in "${RUNTIME_SO[@]}" libc++_shared.so; do
  if [ -f "$LIB_SOURCE_DIR/$so" ]; then
    cp -f "$LIB_SOURCE_DIR/$so" "$WORK/proj/entry/libs/arm64-v8a/$so"
    copied+=("$so")
  else
    echo "skip $so (not present in $LIB_SOURCE_DIR)"
  fi
done
# Android-soname stubs that libnier.so/libnnsdk.so still NEEDED (adrenotools + movie.cpp).
# Without these on-device, the dynamic loader rejects libnier.so with
# "Error loading shared library libandroid.so" and the whole NAPI module fails to load.
STUB_LIB_DIR="${STUB_LIB_DIR:-$WS/ohos/compat-stubs/lib}"
for stub in libandroid.so libmediandk.so libaaudio.so liblog.so; do
  if [ -f "$STUB_LIB_DIR/$stub" ]; then
    cp -f "$STUB_LIB_DIR/$stub" "$WORK/proj/entry/libs/arm64-v8a/$stub"
    copied+=("$stub(stub)")
  fi
done
# libz.so: OHOS ndk namespace does not inherit the system zlib ("load libz.so failed,
# namespace=ndk no inherits"); ship the SDK's aarch64 libz.so in the HAP.
SYS_LIB_DIR="${SYS_LIB_DIR:-$SDK/sysroot/usr/lib/aarch64-linux-ohos}"
if [ -f "$SYS_LIB_DIR/libz.so" ]; then
  cp -f "$SYS_LIB_DIR/libz.so" "$WORK/proj/entry/libs/arm64-v8a/libz.so"
  copied+=("libz.so(sys)")
fi
echo "runtime libs staged: ${copied[*]:-none}"

# hvigor resolution: PATH first, then explicit HVIGOR_CMD, then known cache with a clear hint.
read -r -a HVIGOR_CMD_ARR <<< "${HVIGOR_CMD:-}"
if [ "${#HVIGOR_CMD_ARR[@]}" -eq 0 ]; then
  if command -v hvigor >/dev/null 2>&1; then
    HVIGOR_CMD_ARR=(hvigor)
  else
    echo "ERROR: hvigor 不在 PATH，assembleHap 未执行。" >&2
    echo "  可先执行: export PATH=\"/root/mhgu-hap-cache/node_modules/.bin:\$PATH\"" >&2
    echo "  或设置:   HVIGOR_CMD='node /root/mhgu-hap-cache/node_modules/@ohos/hvigor/bin/hvigor.js'" >&2
    exit 2
  fi
fi

export HVIGOR_USER_HOME="${HVIGOR_USER_HOME:-/root/ohos-sdk-build/hvigor-home}"
export OHOS_BASE_SDK_HOME="${OHOS_BASE_SDK_HOME:-/root/ohos-hms/sdk-hms-4052b12129c566db2033}"
if [ -d /mnt/e/tools/ohbuild/jdk/bin ]; then
  export PATH="/mnt/e/tools/ohbuild/jdk/bin:$PATH"
fi

cd "$WORK/proj"
set +e
"${HVIGOR_CMD_ARR[@]}" --mode module -p product=default -p module=entry@default \
  assembleHap --no-daemon 2>&1 | tee "$WORK/assembleHap.log"
hvigor_rc=${PIPESTATUS[0]}
set -e
[ "$hvigor_rc" -eq 0 ] || die "assembleHap failed (rc=$hvigor_rc); log: $WORK/assembleHap.log"

NEW_HAP="$(find "$WORK/proj" -type f -name '*.hap' -print -quit)"
[ -n "$NEW_HAP" ] || die "assembleHap exited 0 but no .hap found under $WORK/proj"
cp -f "$NEW_HAP" "$HAP_OUT_DIR/$HAP_NAME"
echo "OK: $HAP_OUT_DIR/$HAP_NAME ($(stat -c%s "$HAP_OUT_DIR/$HAP_NAME") bytes)"
echo "NOTE: scaffold packaging path only; full runtime compatibility is not claimed."
