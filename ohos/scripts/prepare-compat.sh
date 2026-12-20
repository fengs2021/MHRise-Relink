#!/usr/bin/env bash
# Generate OHOS compile-only compatibility stubs from the local Android NDK.
# Needed only to COMPILE upstream Android-dependent sources; the resulting HAP
# still needs stage-C runtime replacement (AAudio/ANativeWindow/MediaCodec).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WS="$(cd "$HERE/../.." && pwd)"
# shellcheck source=deps.env
. "$HERE/deps.env"
NDK="${ANDROID_NDK_HOME:-/mnt/d/Android/Sdk/ndk/28.2.13676358}"
STUB="$WS/ohos/compat-stubs"
SDKINC="$STUB/include"
mkdir -p "$STUB/lib" "$SDKINC/sys" "$SDKINC/vulkan"
[ -f "$NDK/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/aaudio/AAudio.h" ] || { echo "missing NDK headers: $NDK" >&2; exit 1; }
# Android-only headers (no bionic core headers, to avoid libc++ conflicts).
NI="$NDK/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include"
for d in aaudio android media; do
  cp -a "$NI/$d" "$SDKINC/"
done
cp -a "$NI/jni.h" "$SDKINC/jni.h"
cp -a "$NI/vulkan/vulkan_android.h" "$SDKINC/vulkan/vulkan_android.h" 2>/dev/null || true
cp -a "$SDKINC/vulkan/vulkan_android.h" "$SDKINC/vulkan_android.h" 2>/dev/null || true
cp -a "$NDK/sources/android/native_app_glue/android_native_app_glue.h" "$SDKINC/"
# Minimal OHOS stubs replacing bionic-specific headers.
# Replace NDK dlext.h with a minimal OHOS-compatible one (NDK version uses off64_t).
cat > "$SDKINC/android/dlext.h" <<'STUBH'
#ifndef _ANDROID_DLEXT_H
#define _ANDROID_DLEXT_H
#include <dlfcn.h>
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
struct android_namespace_t;
struct android_dlextinfo {
    uint64_t flags;
    void* reserved_addr;
    size_t reserved_size;
    int relro_fd;
    int library_fd;
    struct android_namespace_t* library_namespace;
};
typedef struct android_dlextinfo android_dlextinfo;
#define ANDROID_DLEXT_USE_NAMESPACE 0x2000
#define ANDROID_DLEXT_USE_LIBRARY_FD 0x04
struct android_namespace_t* android_create_namespace(const char*, const char*, const char*, uint64_t, const char*, struct android_namespace_t*);
void* android_dlopen_ext(const char*, int, const struct android_dlextinfo*);
#ifdef __cplusplus
}
#endif
#endif
STUBH
cat > "$SDKINC/android/log.h" <<'STUBH'
#ifndef ANDROID_LOG_H
#define ANDROID_LOG_H
#include <stdio.h>
#define ANDROID_LOG_VERBOSE 2
#define ANDROID_LOG_DEBUG 3
#define ANDROID_LOG_INFO 4
#define ANDROID_LOG_WARN 5
#define ANDROID_LOG_ERROR 6
#define __android_log_print(p,t,f,...) fprintf(stderr,f,##__VA_ARGS__)
#define __android_log_vprint(p,t,f,ap) vfprintf(stderr,f,ap)
#endif
STUBH
cat > "$SDKINC/android/api-level.h" <<'STUBH'
#ifndef ANDROID_API_LEVEL_H
#define ANDROID_API_LEVEL_H
#define __ANDROID_API__ 33
static inline int android_get_device_api_level(void){return __ANDROID_API__;}
#endif
STUBH
cat > "$SDKINC/sys/system_properties.h" <<'STUBH'
#ifndef _SYS_SYSTEM_PROPERTIES_H
#define _SYS_SYSTEM_PROPERTIES_H
#define PROP_VALUE_MAX 92
#ifdef __cplusplus
extern "C" {
#endif
int __system_property_get(const char* name, char* value);
#ifdef __cplusplus
}
#endif
#endif
STUBH
# Link-only stubs: all Android/AAudio/Media symbols as no-ops, built as shared libs
# under the same sonames so upstream CMake links; they are NOT shipped on device.
python3 - "$SDKINC" "$STUB/android_stubs.c" <<'PY'
import re, glob, sys
inc, out = sys.argv[1], sys.argv[2]
names=set()
for h in glob.glob(inc+'/aaudio/*.h')+glob.glob(inc+'/media/*.h')+glob.glob(inc+'/android/*.h'):
    s=open(h,errors='ignore').read()
    for m in re.finditer(r'\b(A(?:Native|Looper|Input|Key|Motion|Asset|Window|Configuration|Media)[A-Za-z0-9_]*|AAudio[A-Za-z0-9_]*|AMedia[A-Za-z0-9_]*)\s*\(', s):
        names.add(m.group(1))
with open(out,'w') as f:
    f.write('#include <stdint.h>\n#include <stddef.h>\n')
    f.write('int __system_property_get(const char* n,char* v){(void)n;if(v)v[0]=0;return 0;}\n')
    f.write('int* __errno(void){static int e;return &e;}\n')
    f.write('void* android_dlopen_ext(const char* fn,int fl,const void* e){(void)e;return (void*)0;}\n')
    f.write('struct android_namespace_t;\n')
    f.write('struct android_namespace_t* android_create_namespace(const char* a,const char* b,const char* c,unsigned long d,const char* e,struct android_namespace_t* f){(void)a;(void)b;(void)c;(void)d;(void)e;(void)f;return (struct android_namespace_t*)0;}\n')
    seen=set()
    # AMediaFormat_* no va como stub: movie_ff construye el formato de pista con
    # AMediaFormat_new() y el juego lo consume. Un stub que devuelve 0 le da un puntero
    # nulo y se cae en la intro. La implementación real está en media_format_impl.c.
    skip = lambda n: n.startswith('AMediaFormat_')
    for n in sorted(names):
        if n in seen: continue
        seen.add(n)
        if skip(n): continue
        f.write(f'long {n}(){{return 0;}}\n')
    # Las claves se comparan por igualdad de cadena en la implementación, así que el
    # nombre tiene que ser el de Android; "stub" para todas las volvería indistinguibles.
    for k in ['WIDTH','HEIGHT','STRIDE','SLICE_HEIGHT','COLOR_FORMAT','DURATION','MIME',
              'FRAME_RATE','MAX_INPUT_SIZE','SAMPLE_RATE','CHANNEL_COUNT','ROTATION',
              'BIT_RATE','CROP_LEFT','CROP_RIGHT','CROP_TOP','CROP_BOTTOM','IS_SYNC_FRAME']:
        f.write(f'const char* AMEDIAFORMAT_KEY_{k}="{k.lower().replace("_", "-")}";\n')
PY
SDKC="${CC:-$SDK/llvm/bin/clang}"
for lib in android log mediandk aaudio; do
  extra=""
  [ "$lib" = mediandk ] && extra="$STUB/media_format_impl.c"
  "$SDKC" --target=aarch64-linux-ohos --sysroot="$SYSROOT" -fPIC -shared "$STUB/android_stubs.c" $extra -o "$STUB/lib/lib$lib.so" -ldl
done
echo "compat stubs ready at $STUB (headers=$SDKINC, libs=$STUB/lib)"
