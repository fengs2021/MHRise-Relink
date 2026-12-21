#include "loader/rise_touch.h"
#include "loader/application_lua.h"
#include "loader/live_read.h"
#include "loader/lua_values.h"
// Logging is platform-neutral: hilog on the OHOS port (MHRISE_OHOS, set by runtime/CMakeLists.txt),
// the classic Android log otherwise. Everything else in this file is shared by both loaders.
#ifdef MHRISE_OHOS
#include <hilog/log.h>
#define MHRISE_LOADER_LOG_DOMAIN 0x4D485249  // "MHRi"
#else
#include <android/log.h>
#endif
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <lua.hpp>
#include <memory>
#include <mutex>
#include <string>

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
constexpr char game_state[] =
#include "rise_game_state.lua.h"
;
constexpr char radial_script[] =
#include "rise_radial_touch.lua.h"
;
#if __has_include("auto_run/run_mode.lua.h")
constexpr char run_mode_script[] =
#include "auto_run/run_mode.lua.h"
;
#endif
#if __has_include("wirebug_mode/wirebug_mode.h")
constexpr char wirebug_mode_script[] =
#include "rise_wirebug_mode.lua.h"
;
#endif
struct Runtime {
    rise::ReadFrame frame;
    std::unique_ptr<lua_State, decltype(&lua_close)> vm{luaL_newstate(), lua_close};
    int state = LUA_NOREF;
    int radial_geometry = LUA_NOREF;
    int run_mode = LUA_NOREF;
    int wirebug_mode = LUA_NOREF;
    std::string last_error;
    Runtime(const Module &main, rise::Tdb &db, uintptr_t context, uintptr_t manager, uintptr_t base)
        : frame{main, db, context, manager, base} {
        if (!vm) throw std::runtime_error("Touch runtime allocation failed");
        auto *L = vm.get();
        luaL_requiref(L, "_G", luaopen_base, 1);
        lua_pop(L, 1);
        mod_lua::open_values(L);
        rise::open_live_read(L, frame);
        state = load(game_state);
        radial_geometry = load(radial_script);
#if __has_include("auto_run/run_mode.lua.h")
        run_mode = load(run_mode_script);
#endif
#if __has_include("wirebug_mode/wirebug_mode.h")
        wirebug_mode = load(wirebug_mode_script);
#endif
    }
    int load(const char *code) {
        auto *L = vm.get();
        if (luaL_loadstring(L, code) || lua_pcall(L, 0, 1, 0)) { error(); return LUA_NOREF; }
        return luaL_ref(L, LUA_REGISTRYINDEX);
    }
    void error() {
        const char *text = lua_tostring(vm.get(), -1);
        std::string message = text ? text : "Non-string touch module error";
        if (message != last_error) {
#ifdef MHRISE_OHOS
            OH_LOG_Print(LOG_APP, LOG_ERROR, MHRISE_LOADER_LOG_DOMAIN, "RiseTouch", "%{public}s", message.c_str());
#else
            __android_log_print(ANDROID_LOG_ERROR, "RiseTouch", "%s", message.c_str());
#endif
            last_error = std::move(message);
        }
        lua_pop(vm.get(), 1);
    }
};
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
void update(const Module &main, rise::Tdb &db, uintptr_t context, uintptr_t manager, uintptr_t base) {
    static thread_local bool updating = false;
    if (updating) return;
    static std::unique_ptr<Runtime> runtime;
    const auto now = now_ms();
    const int interval = interacting_now.load(std::memory_order_relaxed) ? 45 : 100;
    if (!context || !manager || now < retry_after.load() || now - last_sample.load() < interval) return;
    std::unique_lock guard(mod_lua::lua_mutex(), std::try_to_lock);
    if (!guard.owns_lock()) return;
    struct Guard { bool &flag; Guard(bool &v) : flag(v) { flag = true; } ~Guard() { flag = false; } } entered(updating);
    if (now < retry_after.load() || now - last_sample.load() < interval) return;
    last_sample.store(now);
    try {
        if (!runtime) runtime = std::make_unique<Runtime>(main, db, context, manager, base);
        auto &r = *runtime;
        auto *L = r.vm.get();
        r.frame.context = context; r.frame.manager = manager;
        unsigned result = Menu;
        if (r.state != LUA_NOREF) {
            lua_rawgeti(L, LUA_REGISTRYINDEX, r.state);
            if (lua_pcall(L, 0, 1, 0)) r.error();
            else { result = unsigned(lua_tointeger(L, -1)); lua_pop(L, 1); }
        }
        if ((result & CanRun) && !(result & (Menu | ItemPouch)) && r.run_mode != LUA_NOREF) {
            lua_rawgeti(L, LUA_REGISTRYINDEX, r.run_mode);
            if (lua_pcall(L, 0, 1, 0)) r.error();
            else {
                const auto mode = lua_tointeger(L, -1);
                if (mode == RunR || mode == RunZr) result |= unsigned(mode);
                lua_pop(L, 1);
            }
        }
        if (wirebug_state_active(result) && r.wirebug_mode != LUA_NOREF) {
            lua_rawgeti(L, LUA_REGISTRYINDEX, r.wirebug_mode);
            if (lua_pcall(L, 0, 1, 0)) r.error();
            else {
                const auto mode = lua_isinteger(L, -1) ? lua_tointeger(L, -1) : 0;
                if (mode == WirebugL || mode == WirebugZl || mode == WirebugR || mode == WirebugZr)
                    result |= unsigned(mode);
                lua_pop(L, 1);
            }
        }
        std::array<float, 6> geometry{};
        if ((result & HuntHud) && !(result & (Menu | ItemPouch)) && r.radial_geometry != LUA_NOREF) {
            lua_rawgeti(L, LUA_REGISTRYINDEX, r.radial_geometry);
            if (lua_pcall(L, 0, 6, 0)) r.error();
            else {
                bool valid = true;
                for (int i = 0; i < 6; ++i) {
                    geometry[i] = float(lua_tonumber(L, -6 + i));
                    valid &= lua_isnumber(L, -6 + i) && std::isfinite(geometry[i]);
                }
                lua_pop(L, 6);
                if (!valid || geometry[0] < 0 || geometry[0] > 1 || geometry[1] < 0 || geometry[1] > 1 ||
                        geometry[2] <= 0 || geometry[2] > 1 || geometry[3] <= 0 || geometry[3] > 1 ||
                        (geometry[4] != 0 && geometry[4] != 1) || geometry[5] <= 0 || geometry[5] > 10) geometry = {};
            }
        }
        { std::lock_guard lock(radial_mutex); radial = geometry; }
        lua_gc(L, LUA_GCSTEP, 32);
        flags.store(result);
        sampled.store(now, std::memory_order_release);
    } catch (const std::exception &e) {
#ifdef MHRISE_OHOS
        OH_LOG_Print(LOG_APP, LOG_ERROR, MHRISE_LOADER_LOG_DOMAIN, "RiseTouch", "%{public}s", e.what());
#else
        __android_log_print(ANDROID_LOG_ERROR, "RiseTouch", "%s", e.what());
#endif
        flags.store(Menu); sampled.store(0); runtime.reset(); retry_after.store(now + 1000);
    }
}
}
