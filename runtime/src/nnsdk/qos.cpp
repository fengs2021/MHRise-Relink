// See qos.h. OHOS only. Resolved with dlopen on first use so the runtime links and runs
// on images that don't ship libqos, and so a device with the library gets the QoS
// buckets the scheduler actually uses.
#include "nnsdk/qos.h"

#if defined(MHRISE_OHOS)

#include <dlfcn.h>
#include <unistd.h>

#include <atomic>
#include <cstdio>

#include "nnsdk/diag.h"

namespace nnsdk::qos {
namespace {

// KernelEnhanceKit: OH_QoS_SetThreadQoS / OH_QoS_ResetThreadQoS (qos/qos.h).
// Levels, same order as the enum in the SDK header.
constexpr int kQosBackground = 0;
constexpr int kQosUtility = 1;
constexpr int kQosUserInteractive = 5;

using SetLevelFn = int (*)(int level);
using ResetFn = int (*)();

struct Api {
    void* lib = nullptr;
    SetLevelFn set_level = nullptr;
    ResetFn reset = nullptr;
    bool probed = false;
};

Api g_api;
std::atomic<int> g_state{0};  // 0 unchecked, 1 present, -1 absent

// Not thread safe on purpose: two threads racing the first probe both just resolve the
// same symbols, and the result is idempotent.
bool probe() {
    const int seen = g_state.load(std::memory_order_acquire);
    if (seen != 0) return seen > 0;
    if (!g_api.probed) {
        g_api.lib = dlopen("libqos.so", RTLD_NOW | RTLD_LOCAL);
        if (g_api.lib != nullptr) {
            g_api.set_level = reinterpret_cast<SetLevelFn>(dlsym(g_api.lib, "OH_QoS_SetThreadQoS"));
            g_api.reset = reinterpret_cast<ResetFn>(dlsym(g_api.lib, "OH_QoS_ResetThreadQoS"));
        }
        g_api.probed = true;
        const bool ok = g_api.set_level != nullptr;
        fprintf(stdout, "[qos] libqos %s\n", ok ? "available" : "absent (nice only)");
        g_state.store(ok ? 1 : -1, std::memory_order_release);
        return ok;
    }
    return g_api.set_level != nullptr;
}

void set_level(int level, const char* what) {
    if (!probe()) {
        nnsdk::diag::qos(what, "unavailable", -1);
        return;
    }
    const int rc = g_api.set_level(level);
    nnsdk::diag::qos(what, what, rc);
    if (rc != 0) {
        static std::atomic<int> warned{0};
        if (warned.fetch_add(1) < 4)
            fprintf(stdout, "[qos] %s refused for tid %d\n", what, static_cast<int>(gettid()));
    }
}

}  // namespace

bool available() { return probe(); }

void foreground() { set_level(kQosUserInteractive, "QOS_USER_INTERACTIVE"); }

void background() { set_level(kQosUtility, "QOS_UTILITY"); }

void reset() {
    if (!probe() || g_api.reset == nullptr) return;
    g_api.reset();
}

}  // namespace nnsdk::qos

#else  // !MHRISE_OHOS

namespace nnsdk::qos {
bool available() { return false; }
void foreground() {}
void background() {}
void reset() {}
}  // namespace nnsdk::qos

#endif
