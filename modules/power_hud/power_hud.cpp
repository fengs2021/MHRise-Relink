#include "power_hud/power_hud.h"

#if defined(MHRISE_OHOS)
// OHOS: the Android JNI module never runs here, so the read is done natively —
//   charging: OH_BatteryInfo_GetPluggedType (libohbattery_info, the supported API), reported as PLUG;
//   draw: /sys/class/power_supply/battery/{voltage_now,current_now}, which this device may or may not
//         expose to apps (SELinux) — when both refuse, the line stays N/A. Sampled at most every 2 s
//         from the caller's thread (the present thread; two small sysfs reads).
#include <dlfcn.h>
#include <cstdio>
#include <time.h>

#include <atomic>
#include <cmath>

namespace power_hud_ns {

std::atomic<int> g_mw{power_hud::kUnavailable};
std::atomic<long> g_at{0};
// The shell's poll: batteryInfo.voltage (µV) and nowCurrent (mA; negative while charging), seconds-stamped.
std::atomic<int> g_uv{0};
std::atomic<int> g_ma{0};
std::atomic<long> g_uv_at{0};

long now_s() {
    timespec ts{};
    return clock_gettime(CLOCK_MONOTONIC, &ts) == 0 ? ts.tv_sec : 0;
}

bool read_long(const char* path, long& v) {
    FILE* f = std::fopen(path, "r");
    if (!f) return false;
    const bool ok = std::fscanf(f, "%ld", &v) == 1;
    std::fclose(f);
    return ok;
}

// OH_BatteryInfo_GetPluggedType: PLUGGED_TYPE_NONE == 0 means no power supply. dlopen, not link: the library is
// not in every image and the port keeps its system dependencies resolvable-by-name.
using PluggedFn = int (*)();
PluggedFn plugged_fn() {
    static PluggedFn fn = nullptr;
    static bool tried = false;
    if (!tried) {
        tried = true;
        for (const char* lib : {"libohbattery_info.z.so", "libohbattery_info.so"}) {
            void* h = dlopen(lib, RTLD_NOW | RTLD_LOCAL);
            if (!h) continue;
            fn = reinterpret_cast<PluggedFn>(dlsym(h, "OH_BatteryInfo_GetPluggedType"));
            if (fn) break;
        }
    }
    return fn;
}

}  // namespace

using namespace power_hud_ns;

int power_hud::milliwatts() {
    // 1) the shell's batteryInfo poll (the supported source; sysfs is SELinux-blocked here)
    const long uv_at = g_uv_at.load(std::memory_order_relaxed);
    if (uv_at && now_s() - uv_at < 15) {
        const int uv = g_uv.load(std::memory_order_relaxed);
        const int ma = g_ma.load(std::memory_order_relaxed);
        if (uv > 0 && ma != 0) {
            // Live current first: OH_BatteryInfo_GetPluggedType turned out to be a stale cache on this phone
            // (it kept saying PLUG minutes after the charger came out), while nowCurrent tracks the wire.
            // This device: charging positive, discharging negative (the reverse of many Androids — abs for W).
            constexpr int MA_NOISE = 100;  // ±100 mA is trickle/idle noise around a full battery
            if (ma >= MA_NOISE) {
                g_mw.store(-2, std::memory_order_relaxed);  // hud.cpp's "PWR PLUG" marker
                return g_mw.load(std::memory_order_relaxed);
            }
            if (ma <= -MA_NOISE) {
                const long mw = static_cast<long>(std::fabs(static_cast<double>(uv) * static_cast<double>(ma)) / 1e6);
                if (mw > 0 && mw < 100000) g_mw.store(static_cast<int>(mw), std::memory_order_relaxed);
                return g_mw.load(std::memory_order_relaxed);
            }
            // |current| below the noise floor: plugged-full or idle — the stale API settles this band.
            const PluggedFn fn = plugged_fn();
            if (fn != nullptr && fn() != 0) g_mw.store(-2, std::memory_order_relaxed);
            else g_mw.store(0, std::memory_order_relaxed);
            return g_mw.load(std::memory_order_relaxed);
        }
        return power_hud::kUnavailable;
    }
    // 2) fallback: the plugged-type API + sysfs (most images refuse the sysfs files)
    const long now = now_s();
    const long at = g_at.load(std::memory_order_relaxed);
    if (!at || now - at >= 2) {
        g_at.store(now, std::memory_order_relaxed);
        const PluggedFn fn = plugged_fn();
        if (fn && fn() != 0) {  // anything but NONE: AC / USB / wireless is feeding the battery
            g_mw.store(-2, std::memory_order_relaxed);  // -2: hud.cpp's "PWR PLUG" marker
            return g_mw.load(std::memory_order_relaxed);
        }
        long uv = 0, ua = 0;
        if (read_long("/sys/class/power_supply/battery/voltage_now", uv) &&
            read_long("/sys/class/power_supply/battery/current_now", ua)) {
            // uV * uA / 1e9 = mW; the discharge sign convention differs per kernel, take the magnitude.
            long mw = static_cast<long>(static_cast<double>(uv) * static_cast<double>(ua) / 1e9);
            if (mw < 0) mw = -mw;
            if (mw > 0 && mw < 100000) g_mw.store(static_cast<int>(mw), std::memory_order_relaxed);
            else g_mw.store(power_hud::kUnavailable, std::memory_order_relaxed);
        } else {
            g_mw.store(power_hud::kUnavailable, std::memory_order_relaxed);
        }
    }
    return g_mw.load(std::memory_order_relaxed);
}

#else  // Android: RisePowerHudModule's JNI callback feeds the estimate
#include <atomic>
#include <jni.h>

namespace {
std::atomic<int> g_mw{power_hud::kUnavailable};
}

int power_hud::milliwatts() {
    return g_mw.load(std::memory_order_relaxed);
}

extern "C" JNIEXPORT void JNICALL
Java_io_github_iamwilmar_mhriseport_RisePowerHudModule_nativeSample(JNIEnv*, jclass, jint milliwatts) {
    g_mw.store(milliwatts, std::memory_order_relaxed);
}
#endif

#if defined(MHRISE_OHOS)
extern "C" void nnsdk_power_set(int voltage_uv, int current_ma) {
    timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    power_hud_ns::g_uv.store(voltage_uv, std::memory_order_relaxed);
    power_hud_ns::g_ma.store(current_ma, std::memory_order_relaxed);
    power_hud_ns::g_uv_at.store(static_cast<long>(ts.tv_sec), std::memory_order_relaxed);
}
#endif  // MHRISE_OHOS
