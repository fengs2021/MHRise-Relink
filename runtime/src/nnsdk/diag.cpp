// nn::diag: aserciones y abortos del SDK. Se imprimen y se aborta, como en la consola. Aquí también los demás
// abortos del SDK (nn::detail, su API en C) y las utilidades en C de nn::Result.

#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstdlib>

#include "nnsdk/types.h"
#include "nnsdk/diag.h"

namespace nn::diag {

enum AssertionType {};

namespace detail {

bool NotNullImpl(uintptr_t value) { return value != 0; }

[[noreturn]] void AbortImpl(const char* condition, const char* function, const char* file, int line) {
    printf("[nn::diag] abort: %s en %s (%s:%d)\n", condition, function, file, line);
    fflush(stdout);
    abort();
}

[[noreturn]] void AbortImpl(const char* condition, const char* function, const char* file, int line,
                            const Result* result, const char* format, ...) {
    printf("[nn::diag] abort: %s en %s (%s:%d), result 0x%x: ", condition, function, file, line,
           result ? result->value : 0);
    va_list args;
    va_start(args, format);
    if (format) vprintf(format, args);
    va_end(args);
    printf("\n");
    fflush(stdout);
    abort();
}

[[noreturn]] void OnAssertionFailure(AssertionType type, const char* condition, const char* function,
                                     const char* file, int line) {
    printf("[nn::diag] aserción %d: %s en %s (%s:%d)\n", type, condition, function, file, line);
    fflush(stdout);
    abort();
}

}  // namespace detail
}  // namespace nn::diag

namespace nn::detail {

// El default de un switch que no debía llegar (NN_UNEXPECTED_DEFAULT).
[[noreturn]] void UnexpectedDefaultImpl(const char* function, const char* file, int line) {
    printf("[nn::detail] default inesperado en %s (%s:%d)\n", function, file, line);
    fflush(stdout);
    abort();
}

}  // namespace nn::detail

extern "C" {

// Como AbortImpl con formato, desde C.
[[noreturn]] void nndetailDiagAbortFormatImpl(const char* condition, const char* function, const char* file, int line,
                                              const char* format, ...) {
    printf("[nn::diag] abort: %s en %s (%s:%d): ", condition, function, file, line);
    va_list args;
    va_start(args, format);
    if (format) vprintf(format, args);
    va_end(args);
    printf("\n");
    fflush(stdout);
    abort();
}

// nn::Result en C: módulo en los 9 bits bajos, descripción en los 13 siguientes; 0 es éxito.
uint32_t nnResultGetModule(uint32_t result) { return result & 0x1FF; }
uint32_t nnResultGetDescription(uint32_t result) { return (result >> 9) & 0x1FFF; }
bool nnResultIsSuccess(uint32_t result) { return result == 0; }
bool nnResultIsFailure(uint32_t result) { return result != 0; }

}  // extern "C"

// ---- OHOS diagnostics probe implementation (from ohos diag.cpp) ----
#include <unistd.h>
#include <ctime>
#include <mutex>
#include <string>
namespace nnsdk::diag {
namespace {

std::mutex g_file_mutex;
FILE* g_file = nullptr;
bool g_opened = false;

FILE* file() {
    if (g_opened) return g_file;
    g_opened = true;
    const char* data = getenv("NIER_DATA");
    if (data == nullptr || data[0] == '\0') return nullptr;
    char path[1024];
    snprintf(path, sizeof path, "%s/probe_%d.log", data, static_cast<int>(getpid()));
    g_file = fopen(path, "a");
    if (g_file != nullptr) {
        setvbuf(g_file, nullptr, _IOLBF, 0);
        fprintf(g_file, "# probe log, pid %d\n", static_cast<int>(getpid()));
        fflush(g_file);
    }
    return g_file;
}

// One line, to the probe file and to stdout (which the existing loader log already captures).
void line(const char* fmt, ...) __attribute__((format(printf, 1, 2)));
void line(const char* fmt, ...) {
    char text[512];
    va_list args;
    va_start(args, fmt);
    vsnprintf(text, sizeof text, fmt, args);
    va_end(args);
    printf("[probe] %s\n", text);
    std::lock_guard lock(g_file_mutex);
    if (FILE* f = file()) {
        fprintf(f, "[probe] %s\n", text);
        fflush(f);
    }
}

// --- per-subsystem state: the last line printed, so an unchanged value prints once -----
struct DynresState {
    int level = -1, levels = -1;
    float rate = -1, base = -1;
    bool extreme = false, wide = false;
    int changes = 0;
};
DynresState g_dynres_last;
int g_dynres_total = 0;

struct FrameRateState {
    int min = -1, max = -1, expected = -1, result = -999;
    int changes = 0;
};
FrameRateState g_fr_last;
int g_fr_total = 0;

struct GperfState {
    int clamp = -1, heavy = -1;
    int lines = 0;
};
GperfState g_gperf_last;
int g_gperf_total = 0;

struct TouchCounts {
    int game = 0, item_bar = 0, radial = 0, blank_a = 0;
};
TouchCounts g_touch;
std::mutex g_touch_mutex;

int g_item_bar_first = 1;
char g_item_bar_last[64] = {0};

const char* touch_name(TouchOwner owner) {
    switch (owner) {
        case TouchOwner::ItemBar: return "item_bar";
        case TouchOwner::Radial: return "radial";
        case TouchOwner::BlankA: return "blank_a";
        default: return "game";
    }
}

}  // namespace

void dynres(int level, int levels, float rate, float base_rate, bool extreme, bool wide) {
    __atomic_add_fetch(&g_dynres_total, 1, __ATOMIC_RELAXED);
    DynresState& s = g_dynres_last;
    const bool same = s.level == level && s.levels == levels && s.rate == rate && s.base == base_rate &&
                      s.extreme == extreme && s.wide == wide;
    if (same) return;
    s.level = level;
    s.levels = levels;
    s.rate = rate;
    s.base = base_rate;
    s.extreme = extreme;
    s.wide = wide;
    s.changes++;
    line("dynres level=%d/%d rate=x%.3f base=x%.3f result=x%.3f extreme=%d wide=%d",
         level, levels, rate, base_rate, base_rate * rate, extreme ? 1 : 0, wide ? 1 : 0);
}

void dynres_blocked(const char* why) {
    static const char* logged[8] = {nullptr};
    static int count = 0;
    // Each distinct reason prints once per session; repeating it every frame would bury
    // everything else in the file.
    for (int i = 0; i < count; i++) {
        if (logged[i] != nullptr && strcmp(logged[i], why) == 0) return;
    }
    if (count < 8) logged[count++] = why;
    line("dynres blocked: %s", why);
}

void frame_rate(int min_fps, int max_fps, int expected, int result) {
    __atomic_add_fetch(&g_fr_total, 1, __ATOMIC_RELAXED);
    FrameRateState& s = g_fr_last;
    if (s.min == min_fps && s.max == max_fps && s.expected == expected && s.result == result) return;
    s.min = min_fps;
    s.max = max_fps;
    s.expected = expected;
    s.result = result;
    s.changes++;
    line("frame_rate asked=%d-%d target=%d result=%d%s", min_fps, max_fps, expected, result,
         result != 0 ? " (rejected)" : "");
}

void qos(const char* who, const char* level, int result) {
    // First use per thread name and level only: the callers already dedupe, this is the
    // backstop so a refused level is still visible.
    static std::mutex m;
    static char seen[32][48] = {};
    static int count = 0;
    char key[48];
    snprintf(key, sizeof key, "%s/%s", who ? who : "?", level ? level : "?");
    {
        std::lock_guard lock(m);
        for (int i = 0; i < count; i++) {
            if (strcmp(seen[i], key) == 0) return;
        }
        if (count < 32) snprintf(seen[count++], 48, "%s", key);
    }
    line("qos who=%s level=%s result=%d", who ? who : "?", level ? level : "?", result);
}

void gperf_scene(int frame_rate_hz, int draws, int clamp_fps, int heavy) {
    __atomic_add_fetch(&g_gperf_total, 1, __ATOMIC_RELAXED);
    GperfState& s = g_gperf_last;
    s.lines++;
    // Only the shape of the report matters, not each heartbeat: print when the target or the
    // scene classification changes, plus the first three so the values are on record.
    if (s.clamp == clamp_fps && s.heavy == heavy && s.lines > 3) return;
    s.clamp = clamp_fps;
    s.heavy = heavy;
    line("gperf scene fps=%d draws=%d ceil=%d heavy=%d", frame_rate_hz, draws, clamp_fps, heavy);
}

void touch(TouchOwner owner, float x, float y, float w, float h) {
    int total = 0;
    {
        std::lock_guard lock(g_touch_mutex);
        switch (owner) {
            case TouchOwner::ItemBar: g_touch.item_bar++; break;
            case TouchOwner::Radial: g_touch.radial++; break;
            case TouchOwner::BlankA: g_touch.blank_a++; break;
            default: g_touch.game++; break;
        }
        total = g_touch.game + g_touch.item_bar + g_touch.radial + g_touch.blank_a;
    }
    // The first few touches of each kind are named with their position: that is what tells a
    // misrouted touch (a tap on the buttons treated as a blank one) from a correct one.
    static int printed[4] = {0, 0, 0, 0};
    const int which = static_cast<int>(owner);
    if (which >= 0 && which < 4 && printed[which] < 3) {
        printed[which]++;
        line("touch #%d owner=%s x=%.0f y=%.0f surface=%.0fx%.0f", total, touch_name(owner), x, y, w, h);
    }
}

void item_bar(const char* state, float x0, float y0, float x1, float y1) {
    char key[64];
    snprintf(key, sizeof key, "%s %.0f %.0f %.0f %.0f", state ? state : "?", x0, y0, x1, y1);
    if (!g_item_bar_first && strcmp(g_item_bar_last, key) == 0) return;
    g_item_bar_first = 0;
    snprintf(g_item_bar_last, sizeof g_item_bar_last, "%s", key);
    line("item_bar state=%s box=(%.0f,%.0f)-(%.0f,%.0f)", state ? state : "?", x0, y0, x1, y1);
}

// --- the port's own on-screen controls -------------------------------------------------
// The overlay runs before the game has drawn anything and its failures are silent (the ArkUI layer takes over), so
// these few lines are what says which of the two is on screen and why.
namespace touchpad {
namespace {
int g_init_logged = 0, g_frame_logged = 0, g_pump_logged = 0;
int g_finger_hits = 0, g_finger_misses = 0;
}  // namespace

void init(bool ok, const char* why, int w, int h, int images) {
    if (g_init_logged) return;
    g_init_logged = 1;
    line("touchpad init: %s (%s) swapchain %dx%d, %d images", ok ? "ok" : "OFF", why ? why : "-", w, h, images);
}

void first_frame(int draws, int verts) {
    if (g_frame_logged) return;
    g_frame_logged = 1;
    line("touchpad first frame recorded: %d draw lists, %d verts (the overlay is live)", draws, verts);
}

void finger(bool consumed, int ctl, float nx, float ny, int state) {
    if (consumed) {
        if (g_finger_hits >= 12) return;
        ++g_finger_hits;
    } else {
        if (g_finger_misses >= 12) return;
        ++g_finger_misses;
    }
    line("touchpad finger state=%d at (%.3f,%.3f) -> %s ctl=%d [hits=%d misses=%d]",
         state, nx, ny, consumed ? "CONTROL" : "game", ctl, g_finger_hits, g_finger_misses);
}

void editor(const char* what, const char* detail) {
    line("touchpad editor %s%s%s", what ? what : "?", detail && *detail ? ": " : "", detail ? detail : "");
}

void pump_first(unsigned long long buttons, float lx, float ly) {
    if (g_pump_logged) return;
    g_pump_logged = 1;
    line("touchpad pump: first buttons 0x%llx into the pad, left stick (%.2f, %.2f)", buttons, lx, ly);
}
}  // namespace touchpad

void heat(const char* src, int a, int b, int c, int d, int e) {
    static int done = 0;
    if (done) return;
    done = 1;
    line("heat src=%s gperf_avail=%d gperf_kind=%d gperf_value=%d zones=%d chip=%d",
         src ? src : "?", a, b, c, d, e);
}

void dump(const char* reason) {
    line("=== summary (%s) ===", reason ? reason : "");
    line("dynres: %d observations, %d distinct", g_dynres_total, g_dynres_last.changes);
    line("frame_rate: %d calls, %d distinct", g_fr_total, g_fr_last.changes);
    line("gperf: %d scene reports", g_gperf_total);
    {
        std::lock_guard lock(g_touch_mutex);
        line("touch: game=%d item_bar=%d radial=%d blank_a=%d",
             g_touch.game, g_touch.item_bar, g_touch.radial, g_touch.blank_a);
    }
    line("touchpad: init=%d first_frame=%d pump=%d finger hits=%d misses=%d",
         touchpad::g_init_logged, touchpad::g_frame_logged, touchpad::g_pump_logged,
         touchpad::g_finger_hits, touchpad::g_finger_misses);
    std::lock_guard lock(g_file_mutex);
    if (g_file != nullptr) fflush(g_file);
}

}  // namespace nnsdk::diag

extern "C" void nnsdk_diag_touch(int owner, float x, float y, float w, float h) {
    using nnsdk::diag::TouchOwner;
    TouchOwner who = TouchOwner::Game;
    if (owner == 1) who = TouchOwner::ItemBar;
    else if (owner == 2) who = TouchOwner::Radial;
    else if (owner == 3) who = TouchOwner::BlankA;
    nnsdk::diag::touch(who, x, y, w, h);
}

extern "C" void nnsdk_diag_item_bar(const char* state, float x0, float y0, float x1, float y1) {
    nnsdk::diag::item_bar(state, x0, y0, x1, y1);
}

extern "C" void nnsdk_diag_summary(const char* reason) { nnsdk::diag::dump(reason); }
