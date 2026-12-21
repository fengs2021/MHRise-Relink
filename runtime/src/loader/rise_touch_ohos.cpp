// OHOS port of the rise_touch deep-touch base (runtime/src/loader/rise_touch.cpp,
// rise_hud_layout.cpp, rise_menu_pointer.cpp). Built into libnier.so by the OHOS-only
// block in runtime/CMakeLists.txt; the Android build never compiles this file.
//
// What travels over unchanged: the touch-state stack data path — state bits, radial
// geometry cache, HUD-part position cache and the menu/item-pouch pointer event queue,
// all with the same types, atomics and function signatures as Android, so the Lua
// sampling stack (live_read/tdb_lua) can consume them here without adaptation once it
// is ported. What is degraded: update() — Android's Lua runtimes that sample game
// memory and drain these queues are not part of the OHOS build yet, so state() holds
// Menu and queued pointer events wait until that stack lands.
#include "loader/rise_touch.h"
#include "loader/rise_hud_layout.h"
#include "loader/rise_menu_pointer.h"
#include <hilog/log.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <deque>
#include <mutex>

#define MHRISE_LOADER_LOG_DOMAIN 0x4D485249  // "MHRi", same domain as napi_init.cpp

namespace rise_touch {
namespace {
using Clock = std::chrono::steady_clock;
std::atomic<unsigned> flags{Menu};
std::atomic<int64_t> sampled{0};
std::atomic<bool> interacting_now{false};
std::atomic<int64_t> last_sample{0}, retry_after{0};
std::mutex radial_mutex;
std::array<float, 6> radial{};
int64_t now_ms() { return std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now().time_since_epoch()).count(); }
}

unsigned state() {
    return now_ms() - sampled.load(std::memory_order_acquire) < 300 ? flags.load() : Menu;
}

bool radial_geometry(float out[6]) {
    const auto current = state();
    if (!(current & HuntHud) || (current & (Menu | ItemPouch))) return false;
    std::lock_guard lock(radial_mutex);
    if (radial[2] <= 0 || radial[3] <= 0) return false;
    std::copy(radial.begin(), radial.end(), out);
    return true;
}

void interacting(bool active) { interacting_now.store(active, std::memory_order_relaxed); }

// Android signature (tdb_lua.cpp drives this each frame with a live_read Lua runtime).
// The OHOS runtime does not build the Lua sampling stack yet; the atomics above already
// degrade exactly as Android does on a sampling timeout (state() -> Menu after 300ms
// without a sample), so this stays a no-op until live_read/tdb_lua land here.
void update(const Module &, rise::Tdb &, uintptr_t context, uintptr_t manager, uintptr_t encoded_base) {
    static std::atomic<bool> warned{false};
    if (!warned.exchange(true) && context && manager)
        OH_LOG_Print(LOG_APP, LOG_WARN, MHRISE_LOADER_LOG_DOMAIN, "RiseTouch",
                     "touch-state sampling stack not ported yet; state stays Menu");
}

}  // namespace rise_touch

namespace rise_hud_layout {

namespace {
#if __has_include("ammo_hud_layout/ammo_layout.lua.h")
constexpr int part_count = 7;
#else
constexpr int part_count = 6;
#endif
std::array<std::atomic<uint64_t>, part_count> positions{};
std::atomic<uint64_t> revision{0}, applied_revision{0};
std::atomic<int64_t> next_check{0};
std::atomic<bool> started{false};
}

// Verbatim from rise_hud_layout.cpp: screen-normalized part positions and the revision
// counter its Lua runtime polls. Positions accumulate until the sampling stack lands.
void position(int part, float x, float y) {
    if (part < 0 || part >= part_count || !std::isfinite(x) || !std::isfinite(y) ||
        x < -1 || x > 1 || y < -1 || y > 1) return;
    const std::array<float, 2> pair{x == 0 ? 0.f : x, y == 0 ? 0.f : y};
    const auto value = std::bit_cast<uint64_t>(pair);
    if (positions[part].exchange(value) != value) revision.fetch_add(1);
}

// Android signature; consumer is the rise_hud_layout Lua runtime (not ported yet).
void update(const Module &, rise::Tdb &, uintptr_t, uintptr_t, uintptr_t) {}

}  // namespace rise_hud_layout

namespace rise_menu_pointer {

namespace {
using Clock = std::chrono::steady_clock;
struct Point { bool pouch; int action; float x, y; Clock::time_point at; };
std::mutex mutex;
std::deque<Point> events;
std::atomic<bool> pending{false};
std::atomic<void (*)(bool)> output{nullptr};
void confirm(bool down) { if (auto fn = output.load()) fn(down); }
// Verbatim from rise_menu_pointer.cpp: validation, move debouncing, the 16-event cap
// and the cancel path, so NAPI-fed taps behave exactly as GameActivity's do on Android.
void enqueue(bool pouch, int action, float x, float y, void (*send)(bool)) {
    const bool valid_action = pouch ? (action >= 0 && action <= 4)
            : (action == 0 || action == 1 || action == 2 || action == 4 || action == 5);
    if (!valid_action || (action != 2 && (!std::isfinite(x) || !std::isfinite(y)
            || x < 0 || x > 1 || y < 0 || y > 1))) return;
    output.store(send);
    std::lock_guard lock(mutex);
    const auto now = Clock::now();
    const bool move = pouch ? action == 1 : action == 4;
    if (action == 2) {
        events.clear();
        confirm(false);
        events.push_back({pouch, action, 0, 0, now});
    } else if (move && !events.empty() && events.back().pouch == pouch && events.back().action == action) {
        events.back() = {pouch, action, x, y, now};
    } else {
        if (events.size() >= 16) {
            if (move) {
                auto old_move = std::find_if(events.begin(), events.end(), [](const Point &e) {
                    return e.pouch ? e.action == 1 : e.action == 4;
                });
                if (old_move == events.end()) return;
                events.erase(old_move);
            } else {
                events.clear();
                confirm(false);
                events.push_back({pouch, 2, 0, 0, now});
            }
        }
        events.push_back({pouch, action, x, y, now});
    }
    pending.store(true);
}
}

void point(int action, float x, float y, void (*send)(bool)) {
    enqueue(false, action, x, y, send);
}

// Task item-pouch drag selects its live grid item; a short tap separately confirms it.
void item_pouch_point(int action, float x, float y, void (*send)(bool)) {
    enqueue(true, action, x, y, send);
}

// Android signature; consumer is the rise_menu_pointer Lua runtime (not ported yet).
// Queued taps stay in the bounded deque above (move debouncing keeps it small) until
// that stack drains them, exactly the pending=true state Android sits in between
// enqueue and the next update tick.
void update(const Module &, rise::Tdb &, uintptr_t, uintptr_t, uintptr_t) {}

}  // namespace rise_menu_pointer
