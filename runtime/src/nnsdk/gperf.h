// GamePerformance reporting for the OHOS port (HMS game scene awareness).
//
// The device's game service schedules by what the running game tells it: which scene it
// is in, how heavy that scene is, what frame rate it wants, and which threads the frame
// depends on. Without that, a ported engine looks like a generic app to the scheduler.
//
// Everything here is resolved with dlopen at first use, so:
//   - the same .so runs on devices that ship the library and on those that don't;
//   - a changed symbol set on a newer image degrades one feature at a time instead of
//     failing to load the whole runtime.
//
// Wired from the executor/window side through the small API below; every call is cheap
// after the first and a no-op when the library is missing.
#pragma once

#include <cstdint>

#ifdef __cplusplus
extern "C" {
#endif

// Plain C names so the NAPI shell can resolve them as weak symbols without guessing at
// C++ mangling; the implementation keeps them inside nnsdk::gperf via wrappers below.


// One-time setup: needs the bundle name and version the system should attribute this to.
// Safe to call more than once; later calls only update the config.
int nnsdk_gperf_init(const char* bundle_name, const char* app_version);

// True when the device actually provided the library (logged once).
int nnsdk_gperf_available(void);

// Frame display config: resolution and the frame rate the game is running at.
void nnsdk_gperf_update_config(int width, int height, int current_fps, int max_fps);

// Scene heartbeat: called a few times a second while the game runs.
//   frame_rate  measured frame rate
//   draws, vertices, triangles  per-frame counts (0 when unknown)
//   render_thread_id  the thread the frame is gated on
//   heavy  1 when the current scene is the demanding one (a quest), 0 for town/menus
void nnsdk_gperf_update_scene(int frame_rate, int draws, int vertices, int triangles,
                              long long render_thread_id, int heavy);

// Thermal / load readback, for the performance HUD. Each returns false when the value
// isn't available on this device.
int nnsdk_gperf_query_thermal(int* level, int* headroom, int* trend);
int nnsdk_gperf_query_cpu(int* level, int* frequency_khz);
int nnsdk_gperf_query_gpu(int* level, int* frequency_khz);

#ifdef __cplusplus
}
#endif

namespace nnsdk::gperf {
inline void init(const char* b, const char* v) { nnsdk_gperf_init(b, v); }
inline bool available() { return nnsdk_gperf_available() != 0; }
inline void update_config(int w, int h, int c, int m) { nnsdk_gperf_update_config(w, h, c, m); }
inline void update_scene(int f, int d, int v, int t, int64_t tid, int heavy) {
    nnsdk_gperf_update_scene(f, d, v, t, tid, heavy);
}
inline bool query_thermal(int* l, int* hr, int* tr) { return nnsdk_gperf_query_thermal(l, hr, tr) != 0; }
inline bool query_cpu(int* l, int* k) { return nnsdk_gperf_query_cpu(l, k) != 0; }
inline bool query_gpu(int* l, int* k) { return nnsdk_gperf_query_gpu(l, k) != 0; }
}  // namespace nnsdk::gperf
