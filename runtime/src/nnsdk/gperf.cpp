// See gperf.h. OHOS only, and only when the device's game service library is present:
// every entry point is resolved by name so the port links and runs without it.
#include "nnsdk/gperf.h"

#if defined(MHRISE_OHOS)

#include <dlfcn.h>
#include <unistd.h>

#include <atomic>
#include <cstdio>
#include <mutex>

#include "nnsdk/diag.h"

namespace {

// The library name HMS documents for the C API. Some images expose it without the .z
// suffix, so both are tried.
constexpr const char* kLibs[] = {"libgame_performance.z.so", "libgame_performance.so"};

// The concrete struct layouts belong to the SDK header the port doesn't ship. These
// mirrors keep the calls honest; every pointer goes straight back to the vendor code
// and is never dereferenced here.
struct MirrorInit {
    const char* bundle_name = nullptr;
    const char* app_version = nullptr;
    int reserved[8] = {};
};

struct MirrorConfig {
    int width = 0;
    int height = 0;
    int current_fps = 0;
    int max_fps = 0;
    int reserved[8] = {};
};

struct MirrorScene {
    int frame_rate = 0;
    int draws = 0;
    int vertices = 0;
    int triangles = 0;
    long long render_thread_id = 0;
    int heavy = 0;
    int reserved[8] = {};
};

struct MirrorThermal {
    int level = -1;
    int headroom = -1;
    int trend = -1;
};

struct MirrorLoad {
    int level = -1;
    int frequency_khz = -1;
};

using InitFn = int (*)(const void*);
using UpdateConfigFn = int (*)(const void*);
using UpdateSceneFn = int (*)(const void*);
using QueryFn = int (*)(void*);

struct Api {
    void* lib = nullptr;
    InitFn init = nullptr;
    UpdateConfigFn update_config = nullptr;
    UpdateSceneFn update_scene = nullptr;
    QueryFn query_thermal = nullptr;
    QueryFn query_cpu = nullptr;
    QueryFn query_gpu = nullptr;
    bool probed = false;
    bool present = false;
};

Api g_api;
std::mutex g_mutex;
std::atomic<bool> g_inited{false};
// Read without the lock on the per-frame path: the frame loop asks whether the library is
// there on every present, and taking a mutex for a value that never changes after the first
// probe only adds contention against the presenting thread.
std::atomic<int> g_present{-1};  // -1 unknown, 0 absent, 1 present

template <class T>
void resolve(const char* name, T* slot) {
    *slot = reinterpret_cast<T>(dlsym(g_api.lib, name));
}

// Callers hold g_mutex; see the note in frame_rate.cpp.
bool probe() {
    if (!g_api.probed) {
        g_api.probed = true;
        for (const char* name : kLibs) {
            if (void* lib = dlopen(name, RTLD_NOW | RTLD_LOCAL)) {
                g_api.lib = lib;
                break;
            }
        }
        if (g_api.lib != nullptr) {
            resolve("HMS_GamePerformance_Init", &g_api.init);
            resolve("HMS_GamePerformance_UpdateConfigInfo", &g_api.update_config);
            resolve("HMS_GamePerformance_UpdateSceneInfo", &g_api.update_scene);
            resolve("HMS_GamePerformance_QueryThermalInfo", &g_api.query_thermal);
            resolve("HMS_GamePerformance_QueryCpuInfo", &g_api.query_cpu);
            resolve("HMS_GamePerformance_QueryGpuInfo", &g_api.query_gpu);
            g_api.present = g_api.init != nullptr;
        }
        fprintf(stdout, "[gperf] libgame_performance %s: init %s, scene %s, thermal %s, cpu %s, gpu %s\n",
                g_api.lib ? "loaded" : "absent (scene reporting off)", g_api.init ? "yes" : "no",
                g_api.update_scene ? "yes" : "no", g_api.query_thermal ? "yes" : "no",
                g_api.query_cpu ? "yes" : "no", g_api.query_gpu ? "yes" : "no");
        g_present.store(g_api.present ? 1 : 0, std::memory_order_release);
    }
    return g_api.present;
}

}  // namespace

extern "C" int nnsdk_gperf_available(void) {
    const int cached = g_present.load(std::memory_order_acquire);
    if (cached >= 0) return cached;
    std::lock_guard lock(g_mutex);
    return probe() ? 1 : 0;
}

extern "C" int nnsdk_gperf_init(const char* bundle_name, const char* app_version) {
    std::lock_guard lock(g_mutex);
    if (!probe() || g_api.init == nullptr) return -1;
    if (g_inited.exchange(true)) return 0;
    MirrorInit params;
    params.bundle_name = bundle_name;
    params.app_version = app_version;
    const int rc = g_api.init(&params);
    fprintf(stdout, "[gperf] init(%s, %s) -> %d\n", bundle_name ? bundle_name : "?",
            app_version ? app_version : "?", rc);
    return rc;
}

extern "C" void nnsdk_gperf_update_config(int width, int height, int current_fps, int max_fps) {
    std::lock_guard lock(g_mutex);
    if (!probe() || g_api.update_config == nullptr) return;
    MirrorConfig cfg;
    cfg.width = width;
    cfg.height = height;
    cfg.current_fps = current_fps;
    cfg.max_fps = max_fps;
    g_api.update_config(&cfg);
}

extern "C" void nnsdk_gperf_update_scene(int frame_rate, int draws, int vertices, int triangles,
                                         long long render_thread_id, int heavy) {
    std::lock_guard lock(g_mutex);
    if (!probe() || g_api.update_scene == nullptr) return;
    MirrorScene scene;
    scene.frame_rate = frame_rate;
    scene.draws = draws;
    scene.vertices = vertices;
    scene.triangles = triangles;
    scene.render_thread_id = render_thread_id;
    scene.heavy = heavy;
    g_api.update_scene(&scene);
    nnsdk::diag::gperf_scene(frame_rate, draws, 0, heavy);
}

extern "C" int nnsdk_gperf_query_thermal(int* level, int* headroom, int* trend) {
    std::lock_guard lock(g_mutex);
    if (!probe() || g_api.query_thermal == nullptr) return 0;
    MirrorThermal out;
    if (g_api.query_thermal(&out) != 0 || out.level < 0) return 0;
    if (level) *level = out.level;
    if (headroom) *headroom = out.headroom;
    if (trend) *trend = out.trend;
    return 1;
}

extern "C" int nnsdk_gperf_query_cpu(int* level, int* frequency_khz) {
    std::lock_guard lock(g_mutex);
    if (!probe() || g_api.query_cpu == nullptr) return 0;
    MirrorLoad out;
    if (g_api.query_cpu(&out) != 0 || out.level < 0) return 0;
    if (level) *level = out.level;
    if (frequency_khz) *frequency_khz = out.frequency_khz;
    return 1;
}

extern "C" int nnsdk_gperf_query_gpu(int* level, int* frequency_khz) {
    std::lock_guard lock(g_mutex);
    if (!probe() || g_api.query_gpu == nullptr) return 0;
    MirrorLoad out;
    if (g_api.query_gpu(&out) != 0 || out.level < 0) return 0;
    if (level) *level = out.level;
    if (frequency_khz) *frequency_khz = out.frequency_khz;
    return 1;
}

#else  // !MHRISE_OHOS

extern "C" int nnsdk_gperf_available(void) { return 0; }
extern "C" int nnsdk_gperf_init(const char*, const char*) { return -1; }
extern "C" void nnsdk_gperf_update_config(int, int, int, int) {}
extern "C" void nnsdk_gperf_update_scene(int, int, int, int, long long, int) {}
extern "C" int nnsdk_gperf_query_thermal(int*, int*, int*) { return 0; }
extern "C" int nnsdk_gperf_query_cpu(int*, int*) { return 0; }
extern "C" int nnsdk_gperf_query_gpu(int*, int*) { return 0; }

#endif
