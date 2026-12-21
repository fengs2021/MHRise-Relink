#include "loader/rise_menu_pointer.h"
#include "loader/application_lua.h"
#include "loader/live_read.h"
#include "loader/lua_values.h"
// Platform-neutral logging: hilog on the OHOS port (MHRISE_OHOS), Android log otherwise.
#ifdef MHRISE_OHOS
#include <hilog/log.h>
#define MHRISE_LOADER_LOG_DOMAIN 0x4D485249  // "MHRi"
#else
#include <android/log.h>
#endif
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <deque>
#include <lua.hpp>
#include <memory>
#include <mutex>
#include <stdexcept>
#include <string>

namespace rise_menu_pointer {
namespace {
using Clock = std::chrono::steady_clock;
struct Point { bool pouch; int action; float x, y; Clock::time_point at; };
std::mutex mutex;
std::deque<Point> events;
std::atomic<bool> pending{false};
std::atomic<void (*)(bool)> output{nullptr};
constexpr char script[] =
#include "rise_menu_pointer.lua.h"
;
struct Runtime {
    rise::ReadFrame frame;
    std::unique_ptr<lua_State, decltype(&lua_close)> vm{luaL_newstate(), lua_close};
    int menu = LUA_NOREF, pouch = LUA_NOREF;
    Clock::time_point confirm_at{}, release_at{};
    bool confirm_pouch = false;
    std::string error;
    Runtime(const Module &m, rise::Tdb &db, uintptr_t context, uintptr_t manager, uintptr_t base)
        : frame{m, db, context, manager, base} {
        if (!vm) throw std::runtime_error("Menu pointer allocation failed");
        auto *L = vm.get();
        luaL_requiref(L, "_G", luaopen_base, 1); lua_pop(L, 1);
        luaL_requiref(L, "string", luaopen_string, 1); lua_pop(L, 1);
        mod_lua::open_values(L);
        rise::open_live_read(L, frame);
        if (luaL_loadstring(L, script) || lua_pcall(L, 0, 1, 0))
            throw std::runtime_error(lua_tostring(L, -1));
        if (!lua_istable(L, -1)) throw std::runtime_error("Touch pointer modules did not return a table");
        lua_getfield(L, -1, "menu");
        if (!lua_isfunction(L, -1)) throw std::runtime_error("Menu pointer module missing");
        menu = luaL_ref(L, LUA_REGISTRYINDEX);
        lua_getfield(L, -1, "pouch");
        if (!lua_isfunction(L, -1)) throw std::runtime_error("Item-pouch pointer module missing");
        pouch = luaL_ref(L, LUA_REGISTRYINDEX);
        lua_pop(L, 1);
    }
    bool call(bool item_pouch, int action, float x = 0, float y = 0) {
        auto *L = vm.get();
        lua_rawgeti(L, LUA_REGISTRYINDEX, item_pouch ? pouch : menu);
        lua_pushinteger(L, action); lua_pushnumber(L, x); lua_pushnumber(L, y);
        bool ok = false;
        if (lua_pcall(L, 3, 1, 0)) {
            const char *text = lua_tostring(L, -1);
            const std::string message = text ? text : "Menu pointer error";
            if (message != error) {
#ifdef MHRISE_OHOS
                OH_LOG_Print(LOG_APP, LOG_ERROR, MHRISE_LOADER_LOG_DOMAIN, "RiseMenuPointer", "%{public}s", message.c_str());
#else
                __android_log_print(ANDROID_LOG_ERROR, "RiseMenuPointer", "%s", message.c_str());
#endif
                error = message;
            }
        } else ok = lua_toboolean(L, -1);
        lua_pop(L, 1);
        return ok;
    }
};
void confirm(bool down) { if (auto fn = output.load()) fn(down); }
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
void item_pouch_point(int action, float x, float y, void (*send)(bool)) {
    enqueue(true, action, x, y, send);
}
void update(const Module &m, rise::Tdb &db, uintptr_t context, uintptr_t manager, uintptr_t base) {
    static thread_local bool updating = false;
    if (updating || !pending.load() || !context || !manager) return;
    std::unique_lock lua_lock(mod_lua::lua_mutex(), std::try_to_lock);
    if (!lua_lock.owns_lock()) return;
    struct Guard { bool &v; Guard(bool &v) : v(v) { v = true; } ~Guard() { v = false; } } guard(updating);
    // Serializes cancellation with both selection and confirmation; no game object survives this call.
    std::lock_guard lock(mutex);
    static std::unique_ptr<Runtime> runtime;
    try {
        if (!runtime && events.size() == 1 && events.front().action == 2) {
            events.clear(); pending.store(false); return;
        }
        if (!runtime) runtime = std::make_unique<Runtime>(m, db, context, manager, base);
        auto &r = *runtime;
        r.frame.context = context; r.frame.manager = manager;
        const auto now = Clock::now();
        for (const auto &e : events) {
            r.confirm_at = r.release_at = {};
            r.confirm_pouch = false;
            confirm(false);
            if (now - e.at > std::chrono::milliseconds(400)) { r.call(e.pouch, 2); continue; }
            if (r.call(e.pouch, e.action, e.x, e.y) && (e.pouch ? e.action == 3 : e.action == 1)) {
                r.confirm_pouch = e.pouch;
                r.confirm_at = now + std::chrono::milliseconds(80);
            }
        }
        events.clear();
        if (r.confirm_at != Clock::time_point{} && now >= r.confirm_at) {
            r.confirm_at = {};
            if (r.call(r.confirm_pouch, r.confirm_pouch ? 5 : 3)) {
                confirm(true); r.release_at = now + std::chrono::milliseconds(80);
            }
        }
        if (r.release_at != Clock::time_point{} && now >= r.release_at) {
            confirm(false); r.release_at = {};
        }
        pending.store(r.confirm_at != Clock::time_point{} || r.release_at != Clock::time_point{});
        lua_gc(r.vm.get(), LUA_GCSTEP, 16);
    } catch (const std::exception &e) {
        confirm(false); events.clear(); pending.store(false); runtime.reset();
#ifdef MHRISE_OHOS
        OH_LOG_Print(LOG_APP, LOG_ERROR, MHRISE_LOADER_LOG_DOMAIN, "RiseMenuPointer", "%{public}s", e.what());
#else
        __android_log_print(ANDROID_LOG_ERROR, "RiseMenuPointer", "%s", e.what());
#endif
    }
}
}
