// Frame-rate tiers (see power_tier.h).
//
// Kept deliberately small: the port already knows how to pace itself, this only decides the number to pace at.
// Everything is read live from mhr.ini (nnsdk::ini), so a settings change lands on the next presented frame.

#include "nnsdk/nvn/power_tier.h"

#include <algorithm>
#include <atomic>
#include <chrono>

#include "nnsdk/ini.h"

namespace nnsdk::powertier {
namespace {

using clock_t_ = std::chrono::steady_clock;

constexpr int kLowFps = 30;
std::atomic<int> g_fps{0};

// Seconds without input before a tier engages. Overridable (mhr.ini: idle_quiet / menu_quiet) because a hunt has
// long stretches with no finger on the screen and the player may want a slower drop than a menu needs.
float quiet_seconds(const char* name, float fallback) {
    const float v = ini::number(name);
    return v > 0.f ? v : fallback;
}

}  // namespace

int current_fps() { return g_fps.load(std::memory_order_relaxed); }

int tick(bool menu_open, bool input) {
    // Off: the base rate is the menu's own cap (window.cpp's fps_cap), passed in as `base`.
    const bool enabled = !ini::on("no_idle_fps");
    static clock_t_::time_point last_input = clock_t_::now();
    static bool was_menu = false;

    if (input) last_input = clock_t_::now();
    if (menu_open != was_menu) {  // opening a menu counts as activity: it must not inherit a stale quiet timer
        was_menu = menu_open;
        last_input = clock_t_::now();
    }
    if (!enabled) {
        g_fps.store(0, std::memory_order_relaxed);  // 0: no opinion, window.cpp keeps the base
        return 0;
    }

    const float quiet = std::chrono::duration<float>(clock_t_::now() - last_input).count();
    const float need = menu_open ? quiet_seconds("menu_quiet", 2.f) : quiet_seconds("idle_quiet", 8.f);
    const int fps = quiet >= need ? kLowFps : 0;
    g_fps.store(fps, std::memory_order_relaxed);
    return fps;
}

}  // namespace nnsdk::powertier
