// Standalone OHOS loader probe: verify dlopen("libnnsdk.so") + dlsym works.
// Usage: linker_probe [libnnsdk.so] [symbol]  (defaults: libnnsdk.so, nnMain)
#include <dlfcn.h>
#include <cstdio>
#include <cstring>

static void print_dlerror(const char* what) {
    const char* e = dlerror();
    std::printf("%s: dlerror=%s\n", what, e ? e : "(null)");
}

int main(int argc, char** argv) {
    const char* soname = argc > 1 ? argv[1] : "libnnsdk.so";
    const char* symbol = argc > 2 ? argv[2] : "nnMain";
    void* h = dlopen(soname, RTLD_NOW | RTLD_LOCAL);
    std::printf("dlopen(%s) = %p\n", soname, h);
    if (!h) {
        print_dlerror("dlopen");
        return 1;
    }
    dlerror();
    void* sym = dlsym(h, symbol);
    std::printf("dlsym(%s) = %p\n", symbol, sym);
    if (!sym) {
        print_dlerror("dlsym");
        dlclose(h);
        return 2;
    }
    std::printf("PROBE_OK soname=%s symbol=%s\n", soname, symbol);
    dlclose(h);
    return 0;
}
