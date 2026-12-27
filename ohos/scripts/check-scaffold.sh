#!/usr/bin/env bash
# Static scaffold gate: required files, JSON5 brackets, bash -n, required path existence.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WS="$(cd "$HERE/../.." && pwd)"
PASS=0
FAIL=0

ok() { echo "PASS $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL $1"; FAIL=$((FAIL + 1)); }
check_file() { [ -f "$WS/$1" ] && ok "file $1" || bad "file $1"; }
check_dir() { [ -d "$WS/$1" ] && ok "dir $1" || bad "dir $1"; }
check_contains() {
  if grep -Fq -- "$2" "$WS/$1"; then ok "contains $1 :: $2"; else bad "contains $1 :: $2"; fi
}

json5_balanced() {
  python3 - "$1" <<'PY'
import sys
path = sys.argv[1]
s = open(path, encoding='utf-8').read()
stack = []
in_str = False
esc = False
comment = None
pairs = {'[': ']', '{': '}', '(': ')'}
i = 0
try:
    while i < len(s):
        c = s[i]
        n = s[i + 1] if i + 1 < len(s) else ''
        if comment == 'line':
            if c == '\n': comment = None
            i += 1; continue
        if comment == 'block':
            if c == '*' and n == '/': comment = None; i += 2; continue
            i += 1; continue
        if in_str:
            if esc: esc = False
            elif c == '\\': esc = True
            elif c == '"': in_str = False
            i += 1; continue
        if c == '/' and n == '/': comment = 'line'; i += 2; continue
        if c == '/' and n == '*': comment = 'block'; i += 2; continue
        if c == '"': in_str = True; i += 1; continue
        if c in pairs: stack.append(c)
        elif c in ']})':
            if not stack or pairs[stack.pop()] != c: raise ValueError('mismatch at %d' % i)
        i += 1
    if in_str or comment == 'block' or stack: raise ValueError('unclosed token')
    print('OK')
except Exception as e:
    print('BAD: %s' % e)
PY
}

echo "=== check-scaffold: $WS ==="

for d in ohos/mhrise-hap ohos/mhrise-hap/AppScope ohos/mhrise-hap/entry \
         ohos/mhrise-hap/entry/libs/arm64-v8a ohos/mhrise-hap/entry/src/main/cpp \
         ohos/mhrise-hap/entry/src/main/ets ohos/mhrise-hap/entry/src/main/resources \
         ohos/scripts ohos/cmake ohos/docs; do
  check_dir "$d"
done

for f in \
  ohos/mhrise-hap/.gitignore \
  ohos/mhrise-hap/AppScope/app.json5 \
  ohos/mhrise-hap/AppScope/resources/base/element/string.json \
  ohos/mhrise-hap/AppScope/resources/base/media/app_icon.png \
  ohos/mhrise-hap/build-profile.json5 \
  ohos/mhrise-hap/entry/build-profile.json5 \
  ohos/mhrise-hap/entry/hvigorfile.ts \
  ohos/mhrise-hap/entry/oh-package.json5 \
  ohos/mhrise-hap/entry/libs/arm64-v8a/.gitkeep \
  ohos/mhrise-hap/entry/src/main/cpp/CMakeLists.txt \
  ohos/mhrise-hap/entry/src/main/cpp/napi_init.cpp \
  ohos/mhrise-hap/entry/src/main/cpp/types/libmhrise/index.d.ts \
  ohos/mhrise-hap/entry/src/main/cpp/types/libmhrise/oh-package.json5 \
  ohos/mhrise-hap/entry/src/main/ets/entryability/EntryAbility.ets \
  ohos/mhrise-hap/entry/src/main/ets/pages/Index.ets \
  ohos/mhrise-hap/entry/src/main/module.json5 \
  ohos/mhrise-hap/entry/src/main/resources/base/element/color.json \
  ohos/mhrise-hap/entry/src/main/resources/base/element/string.json \
  ohos/mhrise-hap/entry/src/main/resources/base/media/app_icon.png \
  ohos/mhrise-hap/entry/src/main/resources/base/profile/main_pages.json \
  ohos/mhrise-hap/hvigor/hvigor-config.json5 \
  ohos/mhrise-hap/hvigorfile.ts \
  ohos/mhrise-hap/oh-package.json5 \
  ohos/scripts/deps.env \
  ohos/scripts/build-runtime.sh \
  ohos/scripts/build-hap.sh \
  ohos/scripts/check-scaffold.sh \
  ohos/cmake/ohos-arm64.cmake \
  ohos/docs/BUILD-SETUP.zh.md; do
  check_file "$f"
done

for f in ohos/mhrise-hap/AppScope/app.json5 ohos/mhrise-hap/build-profile.json5 \
         ohos/mhrise-hap/entry/build-profile.json5 ohos/mhrise-hap/entry/oh-package.json5 \
         ohos/mhrise-hap/entry/src/main/module.json5 \
         ohos/mhrise-hap/entry/src/main/cpp/types/libmhrise/oh-package.json5 \
         ohos/mhrise-hap/entry/src/main/resources/base/element/color.json \
         ohos/mhrise-hap/entry/src/main/resources/base/element/string.json \
         ohos/mhrise-hap/entry/src/main/resources/base/profile/main_pages.json \
         ohos/mhrise-hap/hvigor/hvigor-config.json5 ohos/mhrise-hap/oh-package.json5; do
  [ -f "$WS/$f" ] || { bad "json5-brackets $f (file missing)"; continue; }
  if [ "$(json5_balanced "$WS/$f")" = OK ]; then ok "json5-brackets $f"; else bad "json5-brackets $f"; fi
done

for f in ohos/scripts/deps.env ohos/scripts/build-runtime.sh ohos/scripts/build-hap.sh ohos/scripts/check-scaffold.sh; do
  if bash -n "$WS/$f" 2>/dev/null; then ok "bash -n $f"; else bad "bash -n $f"; fi
done

check_contains ohos/mhrise-hap/AppScope/app.json5 '"bundleName": "com.mhrise.relink.ohos"'
check_contains ohos/mhrise-hap/AppScope/resources/base/element/string.json 'MHRise Relink OHOS'
check_contains ohos/mhrise-hap/entry/src/main/ets/pages/Index.ets 'XComponentType.SURFACE'
check_contains ohos/mhrise-hap/entry/src/main/module.json5 'ohos.permission.FILE_ACCESS_PERSIST'
check_contains ohos/mhrise-hap/entry/src/main/module.json5 'ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY'
check_contains ohos/mhrise-hap/entry/src/main/cpp/napi_init.cpp '"getNativeWindow"'
check_contains ohos/mhrise-hap/entry/src/main/cpp/napi_init.cpp '"startRuntime"'
check_contains ohos/cmake/ohos-arm64.cmake 'OHOS_SDK_NATIVE'

for p in runtime/CMakeLists.txt ohos/cmake/ohos-arm64.cmake ohos/mhrise-hap; do
  [ -e "$WS/$p" ] && ok "path $p" || bad "path $p"
done
SDK_PATH="${SDK:-/root/ohos-hms/sdk-hms-4052b12129c566db2033/26.0.0/native}"
[ -e "$SDK_PATH/build/cmake/ohos.toolchain.cmake" ] && ok "sdk toolchain $SDK_PATH" || bad "sdk toolchain $SDK_PATH"

if grep -Fq 'ANDROID_NDK' "$WS/ohos/cmake/ohos-arm64.cmake"; then bad "toolchain has no Android NDK vars"; else ok "toolchain has no Android NDK vars"; fi

echo "=== SUMMARY: PASS=$PASS FAIL=$FAIL ==="
[ "$FAIL" -eq 0 ]
