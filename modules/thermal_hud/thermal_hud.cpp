#include "thermal_hud/thermal_hud.h"

#include <dlfcn.h>
#include <pthread.h>
#include <time.h>

#include <atomic>
#include <cerrno>
#include <cctype>
#include <cstdint>
#include <climits>
#include <cstdlib>
#include <cstring>

#if defined(MHRISE_OHOS)
#include "nnsdk/diag.h"
#include "nnsdk/gperf.h"
#endif
#include "nnsdk/nvn/flags.h"

namespace nvn::thermal_hud {
// The shell's poll (batteryInfo.batteryTemperature in tenths of °C, thermal.getLevel() 0..6) pushed over NAPI —
// XTH's design: the only permission-free temperature source on OHOS. Seconds-stamped; file-scope so the
// extern "C" setter at the bottom can reach them.
#if defined(MHRISE_OHOS)
std::atomic<int> g_shell_temp{INT_MIN};
std::atomic<int> g_shell_level{-1};
std::atomic<long> g_shell_at{0};
#endif  // MHRISE_OHOS

namespace {
constexpr int kMaxThermalZones = 200;
constexpr int kMaxCpuGpuZones = 64;
constexpr int kHeadroomSampleEvery = 6;  // Six 2-second cycles stay above Android's 10-second API interval.
constexpr size_t kSensorLineBytes = 64;
constexpr uint64_t kIdleTimeoutSeconds = 15;

struct AThermalManager;
using AcquireThermalManager = AThermalManager* (*)();
using GetThermalHeadroom = float (*)(AThermalManager*, int);
using ReleaseThermalManager = void (*)(AThermalManager*);

std::atomic<int> g_cpu_gpu_celsius{INT_MIN};
std::atomic<int> g_battery_celsius{INT_MIN};
std::atomic<int> g_zones_found{0};
std::atomic<float> g_headroom{-1.0f};
std::atomic<uint64_t> g_last_request_seconds{0};
std::atomic<bool> g_sampler_running{false};

uint64_t monotonic_seconds() {
    timespec now{};
    return clock_gettime(CLOCK_MONOTONIC, &now) == 0 ? static_cast<uint64_t>(now.tv_sec) : 0;
}

bool recently_requested() {
    const uint64_t now = monotonic_seconds();
    const uint64_t last = g_last_request_seconds.load(std::memory_order_relaxed);
    return now && last && now >= last && now - last < kIdleTimeoutSeconds;
}

void start_sampler();

bool read_line(const char* path, char (&line)[kSensorLineBytes]) {
    FILE* file = std::fopen(path, "r");
    if (!file) return false;
    bool valid = std::fgets(line, sizeof line, file) != nullptr;
    if (valid && !std::strchr(line, '\n') && std::fgetc(file) != EOF) valid = false;
    std::fclose(file);
    if (!valid) return false;

    size_t length = std::strlen(line);
    while (length && std::isspace(static_cast<unsigned char>(line[length - 1]))) line[--length] = '\0';
    size_t first = 0;
    while (line[first] && std::isspace(static_cast<unsigned char>(line[first]))) ++first;
    if (first) std::memmove(line, line + first, std::strlen(line + first) + 1);
    return line[0] != '\0';
}

bool parse_integer(const char* text, long& value) {
    errno = 0;
    char* end = nullptr;
    value = std::strtol(text, &end, 10);
    if (end == text || errno == ERANGE) return false;
    while (*end && std::isspace(static_cast<unsigned char>(*end))) ++end;
    return *end == '\0';
}

int zone_celsius(const char* path) {
    char line[kSensorLineBytes]{};
    long value;
    if (!read_line(path, line) || !parse_integer(line, value)) return INT_MIN;
    if (value > 1000 || value < -1000) value /= 1000;
    return value > -40 && value < 200 ? static_cast<int>(value) : INT_MIN;
}

int battery_reading() {
    for (const char* path : {"/sys/class/power_supply/battery/temp", "/sys/class/power_supply/Battery/temp"}) {
        char line[kSensorLineBytes]{};
        long value;
        if (!read_line(path, line) || !parse_integer(line, value)) continue;
        const long celsius = value / 10;
        if (celsius > -40 && celsius < 100) return static_cast<int>(celsius);
    }
    return INT_MIN;
}

bool cpu_or_gpu_zone(const char* type) {
    char lower[kSensorLineBytes];
    size_t length = std::strlen(type);
    if (length >= sizeof lower) return false;
    for (size_t i = 0; i <= length; ++i) lower[i] = static_cast<char>(std::tolower(static_cast<unsigned char>(type[i])));

    for (const char* excluded : {"trip", "skin", "batt", "charg", "usb", "modem", "pa_", "pmic", "xo", "wifi", "camera", "flash"})
        if (std::strstr(lower, excluded)) return false;
    for (const char* included : {"cpu", "gpu", "g3d", "soc", "big", "mid", "little", "tsens", "apc", "cluster"})
        if (std::strstr(lower, included)) return true;
    return false;
}

void sample() {
    char zones[kMaxCpuGpuZones][96]{};
    int zone_count = 0;
    for (int i = 0; i < kMaxThermalZones && zone_count < kMaxCpuGpuZones; ++i) {
        char type_path[96], temp_path[96], mode_path[96];
        std::snprintf(type_path, sizeof type_path, "/sys/class/thermal/thermal_zone%d/type", i);
        std::snprintf(temp_path, sizeof temp_path, "/sys/class/thermal/thermal_zone%d/temp", i);
        std::snprintf(mode_path, sizeof mode_path, "/sys/class/thermal/thermal_zone%d/mode", i);

        char type[kSensorLineBytes]{};
        if (!read_line(type_path, type) || !cpu_or_gpu_zone(type)) continue;
        char mode[kSensorLineBytes]{};
        if (read_line(mode_path, mode) && std::strncmp(mode, "disabled", 8) == 0) continue;
        if (zone_celsius(temp_path) == INT_MIN) continue;
        std::snprintf(zones[zone_count++], sizeof zones[0], "%s", temp_path);
    }
    g_zones_found.store(zone_count, std::memory_order_relaxed);

    void* android = dlopen("libandroid.so", RTLD_NOW | RTLD_LOCAL);
    const auto acquire = android ? reinterpret_cast<AcquireThermalManager>(dlsym(android, "AThermal_acquireManager")) : nullptr;
    const auto get_headroom = android ? reinterpret_cast<GetThermalHeadroom>(dlsym(android, "AThermal_getThermalHeadroom")) : nullptr;
    const auto release = android ? reinterpret_cast<ReleaseThermalManager>(dlsym(android, "AThermal_releaseManager")) : nullptr;
    AThermalManager* manager = acquire && get_headroom && release ? acquire() : nullptr;
    NVN_LOG("thermal HUD: %d CPU/GPU zones, Android headroom %s\n", zone_count, manager ? "available" : "unavailable");

    int headroom_cycle = 0;
    while (recently_requested()) {
        int hottest = INT_MIN;
        for (int i = 0; i < zone_count; ++i) hottest = std::max(hottest, zone_celsius(zones[i]));
        g_cpu_gpu_celsius.store(hottest, std::memory_order_relaxed);
        g_battery_celsius.store(battery_reading(), std::memory_order_relaxed);

        if (headroom_cycle == 0) {
            const float value = manager ? get_headroom(manager, 0) : -1.0f;
            g_headroom.store(value >= 0.0f ? value : -1.0f, std::memory_order_relaxed);
        }
        headroom_cycle = (headroom_cycle + 1) % kHeadroomSampleEvery;

        timespec delay{2, 0};
        while (nanosleep(&delay, &delay) < 0 && errno == EINTR) {}
    }

    if (manager) release(manager);
    if (android) dlclose(android);
    g_cpu_gpu_celsius.store(INT_MIN, std::memory_order_relaxed);
    g_battery_celsius.store(INT_MIN, std::memory_order_relaxed);
    g_headroom.store(-1.0f, std::memory_order_relaxed);
    g_sampler_running.store(false, std::memory_order_release);
    if (recently_requested()) start_sampler();
}

void start_sampler() {
    bool expected = false;
    if (!g_sampler_running.compare_exchange_strong(expected, true, std::memory_order_acq_rel)) return;
    pthread_t thread;
    const int result = pthread_create(&thread, nullptr, [](void*) -> void* {
        pthread_setname_np(pthread_self(), "Thermal");
        sample();
        return nullptr;
    }, nullptr);
    if (result != 0) {
        g_sampler_running.store(false, std::memory_order_release);
        NVN_LOG("thermal HUD: sampler thread failed (%d)\n", result);
    } else {
        pthread_detach(thread);
    }
}
}  // namespace

bool enabled() {
    return !NVN_FLAG("no_hud_heat");
}

Reading current() {
    g_last_request_seconds.store(monotonic_seconds(), std::memory_order_relaxed);
#if defined(MHRISE_OHOS)
    // 1) the shell's poll: battery temperature (exact) and the system's thermal level
    const long now_s2 = monotonic_seconds();
    const long at2 = g_shell_at.load(std::memory_order_relaxed);
    if (at2 && now_s2 - at2 < 15) {
        const int t = g_shell_temp.load(std::memory_order_relaxed);
        const int lv = g_shell_level.load(std::memory_order_relaxed);
        if (t != INT_MIN) {
            Reading r{};
            std::snprintf(r.text, sizeof r.text, "TEMP %.1f^C", t / 10.0);
            r.tone = t >= 460 ? Tone::critical : t >= 420 ? Tone::warning : Tone::text;
            return r;
        }
        if (lv >= 0) {
            Reading r{};
            std::snprintf(r.text, sizeof r.text, "HEAT L%d", lv);
            r.tone = lv >= 5 ? Tone::critical : lv >= 3 ? Tone::warning : Tone::text;
            return r;
        }
    }
    // 2) HMS GamePerformance's thermal read (when the vendor library provides it)
    // OHOS: sysfs thermal_zone* is SELinux-blocked for apps and libandroid.so does not exist, so the sampler
    // below finds nothing here. HMS GamePerformance (libgame_performance, already live on devices that have it —
    // the scene heartbeat proves it) carries the vendor's thermal read. Queried at most every 2 s; the level /
    // headroom semantics are HMS's, the percent thresholds are ours.
    static std::atomic<int> g_kind{0};      // 0 unknown, 1 headroom percent, 2 thermal level
    static std::atomic<int> g_value{-1};
    static std::atomic<long> g_queried_at{0};
    const long now_s = monotonic_seconds();
    const long at_s = g_queried_at.load(std::memory_order_relaxed);
    if (!at_s || now_s - at_s >= 2) {
        g_queried_at.store(now_s, std::memory_order_relaxed);
        int level = -1, headroom = -1, trend = -1;
        if (nnsdk::gperf::query_thermal(&level, &headroom, &trend)) {
            if (headroom >= 0) { g_kind.store(1); g_value.store(headroom > 100 ? 100 : headroom); }
            else if (level >= 0) { g_kind.store(2); g_value.store(level); }
            else g_kind.store(0);
        }
    }
    const int kind = g_kind.load(std::memory_order_relaxed);
    const int value = g_value.load(std::memory_order_relaxed);
    {
        static int probes = 0;
        if (++probes == 3) {
            nnsdk::diag::heat("ohos", nnsdk::gperf::available() ? 1 : 0, kind, value,
                              g_zones_found.load(std::memory_order_relaxed),
                              g_cpu_gpu_celsius.load(std::memory_order_relaxed));
        }
    }
    Reading gperf_reading{};
    if (kind == 1) {
        std::snprintf(gperf_reading.text, sizeof gperf_reading.text, "HEAT %d%%", value);
        gperf_reading.tone = value >= 90 ? Tone::critical : value >= 70 ? Tone::warning : Tone::text;
        return gperf_reading;
    }
    if (kind == 2) {
        std::snprintf(gperf_reading.text, sizeof gperf_reading.text, "HEAT L%d", value);
        gperf_reading.tone = value >= 5 ? Tone::critical : value >= 3 ? Tone::warning : Tone::text;
        return gperf_reading;
    }
#endif
    start_sampler();
    const int chip = g_cpu_gpu_celsius.load(std::memory_order_relaxed);
    if (chip != INT_MIN) return format_temperature(chip, TemperatureSource::cpu_gpu);
    const int battery = g_battery_celsius.load(std::memory_order_relaxed);
    if (battery != INT_MIN) return format_temperature(battery, TemperatureSource::battery);
    return format(g_headroom.load(std::memory_order_relaxed));
}

}  // namespace nvn::thermal_hud

#if defined(MHRISE_OHOS)
extern "C" void nnsdk_thermal_set(int temp_tenths, int thermal_level) {
    timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    nvn::thermal_hud::g_shell_temp.store(temp_tenths, std::memory_order_relaxed);
    nvn::thermal_hud::g_shell_level.store(thermal_level, std::memory_order_relaxed);
    nvn::thermal_hud::g_shell_at.store(static_cast<long>(ts.tv_sec), std::memory_order_relaxed);
}
#endif  // MHRISE_OHOS
