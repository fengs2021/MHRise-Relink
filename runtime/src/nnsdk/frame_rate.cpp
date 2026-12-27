// See frame_rate.h. OHOS only; resolved with dlopen so the runtime links without the
// ArkGraphics2D library and behaves exactly as before when it is missing.
#include "nnsdk/frame_rate.h"

#if defined(MHRISE_OHOS)

#include <dlfcn.h>

#include <algorithm>
#include <atomic>
#include <cstdio>
#include <mutex>

#include "nnsdk/diag.h"

namespace {

constexpr const char* kLib = "libnative_display_soloist.so";

// Mirrors DisplaySoloist_ExpectedRateRange from native_display_soloist.h. Kept local so
// this file compiles against native SDKs that predate the header.
struct RateRange {
    int32_t min;
    int32_t max;
    int32_t expected;
};

struct DisplaySoloist;  // opaque in the vendor header too

using CreateFn = DisplaySoloist* (*)(bool);
using DestroyFn = int32_t (*)(DisplaySoloist*);
using StartFn = int32_t (*)(DisplaySoloist*, void (*)(long long, long long, void*), void*);
using StopFn = int32_t (*)(DisplaySoloist*);
using SetRangeFn = int32_t (*)(DisplaySoloist*, RateRange*);

struct Api {
    void* lib = nullptr;
    CreateFn create = nullptr;
    DestroyFn destroy = nullptr;
    StartFn start = nullptr;
    StopFn stop = nullptr;
    SetRangeFn set_range = nullptr;
    bool probed = false;
    bool present = false;
};

Api g_api;
std::mutex g_mutex;
DisplaySoloist* g_soloist = nullptr;
std::atomic<bool> g_running{false};
std::atomic<long long> g_frames{0};

// The callback only proves vsyncs arrive; the pacing stays where it was, in
// window.cpp's present loop, so this thread never touches the game.
void on_frame(long long /*timestamp*/, long long /*target*/, void* /*data*/) {
    g_frames.fetch_add(1, std::memory_order_relaxed);
}

// Callers already hold g_mutex: taking it here again would deadlock the presenting thread
// (std::mutex is not recursive), which is exactly what the first frame did.
bool probe() {
    if (!g_api.probed) {
        g_api.probed = true;
        g_api.lib = dlopen(kLib, RTLD_NOW | RTLD_LOCAL);
        if (g_api.lib != nullptr) {
            g_api.create = reinterpret_cast<CreateFn>(dlsym(g_api.lib, "OH_DisplaySoloist_Create"));
            g_api.destroy = reinterpret_cast<DestroyFn>(dlsym(g_api.lib, "OH_DisplaySoloist_Destroy"));
            g_api.start = reinterpret_cast<StartFn>(dlsym(g_api.lib, "OH_DisplaySoloist_Start"));
            g_api.stop = reinterpret_cast<StopFn>(dlsym(g_api.lib, "OH_DisplaySoloist_Stop"));
            g_api.set_range =
                reinterpret_cast<SetRangeFn>(dlsym(g_api.lib, "OH_DisplaySoloist_SetExpectedFrameRateRange"));
            g_api.present = g_api.create && g_api.destroy && g_api.start && g_api.set_range;
        }
        fprintf(stdout, "[frame_rate] displaySoloist %s: create %s, range %s\n",
                g_api.lib ? "loaded" : "absent (system cadence untouched)",
                g_api.create ? "yes" : "no", g_api.set_range ? "yes" : "no");
    }
    return g_api.present;
}

}  // namespace

extern "C" int nnsdk_frame_rate_available(void) {
    std::lock_guard lock(g_mutex);
    return probe() ? 1 : 0;
}

extern "C" void nnsdk_frame_rate_start(void) {
    std::lock_guard lock(g_mutex);
    if (!probe() || g_soloist != nullptr) return;
    // Exclusive thread: the vendor runs the callback on its own thread, which keeps the
    // game's render thread out of it.
    DisplaySoloist* s = g_api.create(true);
    if (s == nullptr) {
        fprintf(stdout, "[frame_rate] create failed\n");
        return;
    }
    if (g_api.start(s, on_frame, nullptr) != 0) {
        fprintf(stdout, "[frame_rate] start failed\n");
        g_api.destroy(s);
        return;
    }
    g_soloist = s;
    g_running.store(true, std::memory_order_release);
    fprintf(stdout, "[frame_rate] expecting 60 Hz until told otherwise\n");
}

extern "C" void nnsdk_frame_rate_set(int min_fps, int max_fps, int expected_fps) {
    std::lock_guard lock(g_mutex);
    if (!probe()) return;
    if (g_soloist == nullptr) {
        // First call sets it up; callers don't have to remember to start.
        DisplaySoloist* s = g_api.create(true);
        if (s == nullptr) return;
        if (g_api.start(s, on_frame, nullptr) != 0) {
            g_api.destroy(s);
            return;
        }
        g_soloist = s;
        g_running.store(true, std::memory_order_release);
    }
    // The API takes 0..120; a reversed range would be rejected by the system anyway.
    RateRange range;
    range.min = std::clamp(min_fps, 0, 120);
    range.max = std::clamp(max_fps, 0, 120);
    range.expected = std::clamp(expected_fps, 0, 120);
    if (range.min > range.max) std::swap(range.min, range.max);
    if (range.expected < range.min) range.expected = range.min;
    if (range.expected > range.max) range.expected = range.max;
    if (range.min == 0 && range.max == 0) return;  // nothing sensible to declare
    static int logged_min = -1, logged_max = -1, logged_expected = -1;
    const int rc = g_api.set_range(g_soloist, &range);
    nnsdk::diag::frame_rate(range.min, range.max, range.expected, rc);
    if (rc != 0) {
        static std::atomic<int> warned{0};
        if (warned.fetch_add(1) < 3)
            fprintf(stdout, "[frame_rate] SetExpectedFrameRateRange(%d,%d,%d) -> %d\n", range.min, range.max,
                    range.expected, rc);
        return;
    }
    if (range.min != logged_min || range.max != logged_max || range.expected != logged_expected) {
        fprintf(stdout, "[frame_rate] expecting %d-%d Hz (target %d)\n", range.min, range.max, range.expected);
        logged_min = range.min;
        logged_max = range.max;
        logged_expected = range.expected;
    }
}

extern "C" void nnsdk_frame_rate_stop(void) {
    std::lock_guard lock(g_mutex);
    if (g_soloist == nullptr) return;
    if (g_api.stop != nullptr) g_api.stop(g_soloist);
    g_api.destroy(g_soloist);
    g_soloist = nullptr;
    g_running.store(false, std::memory_order_release);
    fprintf(stdout, "[frame_rate] stopped after %lld vsyncs\n", static_cast<long long>(g_frames.load()));
}

#else  // !MHRISE_OHOS

extern "C" int nnsdk_frame_rate_available(void) { return 0; }
extern "C" void nnsdk_frame_rate_start(void) {}
extern "C" void nnsdk_frame_rate_set(int, int, int) {}
extern "C" void nnsdk_frame_rate_stop(void) {}

#endif
