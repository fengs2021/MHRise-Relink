#include "loader/rise_hud_layout.h"
#include "loader/application_lua.h"
#include "loader/live_read.h"
#include "loader/lua_values.h"
#include "loader/rise_touch.h"
#include "loader/lua_mod_hooks.h"
#include <cstring>
#include "nnsdk/ini.h"
#include <cstdio>
#include <ctime>
#include <filesystem>
// Platform-neutral logging: hilog on the OHOS port (MHRISE_OHOS), Android log otherwise.
#ifdef MHRISE_OHOS
#include <hilog/log.h>
#define MHRISE_LOADER_LOG_DOMAIN 0x4D485249  // "MHRi"
#else
#include <android/log.h>
#endif
#include <array>
#include <atomic>
#include <bit>
#include <chrono>
#include <cmath>
#include <lua.hpp>
#include <memory>
#include <mutex>
#include <string>

namespace rise_hud_layout {
namespace {
#if __has_include("ammo_hud_layout/ammo_layout.lua.h")
constexpr int part_count = 7;
constexpr char ammo_script[] =
#include "ammo_hud_layout/ammo_layout.lua.h"
;
#else
constexpr int part_count = 6;
#endif
std::array<std::atomic<uint64_t>, part_count> positions{};
std::atomic<uint64_t> revision{0}, applied_revision{0};
std::atomic<int64_t> next_check{0};
std::atomic<bool> started{false};
constexpr char transform[] =
#include "rise_hud_transform.lua.h"
;
constexpr char map_script[] =
#include "rise_map_layout.lua.h"
;
constexpr char item_script[] =
#include "rise_item_layout.lua.h"
;
constexpr char wirebug_script[] =
#include "rise_wirebug_layout.lua.h"
;
constexpr char weapon_scroll_script[] =
#include "rise_weapon_scroll_layout.lua.h"
;
constexpr char radial_script[] =
#include "rise_radial_layout.lua.h"
;
constexpr char shortcut_script[] =
#include "rise_shortcut_layout.lua.h"
;
constexpr char item_probe_script[] =
#include "loader/rise_item_probe.lua.h"
;

// write_probe_file(name, text): writes <data>/<name> for the shell / the user (recovered whole, atomically).
static int write_probe_file(lua_State *L) {
    const char *name = luaL_checkstring(L, 1);
    size_t size = 0;
    const char *text = luaL_checklstring(L, 2, &size);
    if (!name || !text || strstr(name, "..") || name[0] == '/') return 0;
    std::string dir;
    if (const char *priv = std::getenv("NIER_INTERNO")) dir = priv;
    if (dir.empty()) dir = nnsdk::ini::data_dir();
    if (dir.empty()) return 0;
    const std::string path = dir + "/" + name;
    if (FILE *f = fopen((path + ".tmp").c_str(), "wb")) {
        fwrite(text, 1, size, f);
        fclose(f);
        std::rename((path + ".tmp").c_str(), path.c_str());
    }
    return 0;
}
struct Runtime {
    rise::ReadFrame frame;
    std::unique_ptr<lua_State, decltype(&lua_close)> vm{luaL_newstate(), lua_close};
    int functions[part_count];
    bool active[part_count]{};
    std::string errors[part_count];
    int probe = LUA_NOREF;
    int64_t last_probe = 0;
    Runtime(const Module &main, rise::Tdb &db, uintptr_t context, uintptr_t manager, uintptr_t base)
        : frame{main, db, context, manager, base} {
        if (!vm) throw std::runtime_error("HUD layout runtime allocation failed");
        auto *L = vm.get();
        luaL_requiref(L, "_G", luaopen_base, 1); lua_pop(L, 1);
        luaL_requiref(L, "string", luaopen_string, 1); lua_pop(L, 1);
        luaL_requiref(L, "table", luaopen_table, 1); lua_pop(L, 1);
        luaL_requiref(L, "math", luaopen_math, 1); lua_pop(L, 1);
        mod_lua::open_values(L);
        rise::open_live_read(L, frame);
        lua_pushcfunction(L, write_probe_file);
        lua_setglobal(L, "write_probe_file");
        auto load = [&](const char *source) {
            if (luaL_loadstring(L, source) || lua_pcall(L, 0, 1, 0))
                throw std::runtime_error(lua_tostring(L, -1) ? lua_tostring(L, -1) : "HUD layout script failed");
        };
        load(item_probe_script); probe = luaL_ref(L, LUA_REGISTRYINDEX);
        load(transform); lua_setglobal(L, "create_hud_transform");
        load(map_script); functions[0] = luaL_ref(L, LUA_REGISTRYINDEX);
        load(item_script); functions[1] = luaL_ref(L, LUA_REGISTRYINDEX);
        load(wirebug_script); functions[2] = luaL_ref(L, LUA_REGISTRYINDEX);
        load(weapon_scroll_script); functions[3] = luaL_ref(L, LUA_REGISTRYINDEX);
        load(radial_script); functions[4] = luaL_ref(L, LUA_REGISTRYINDEX);
        load(shortcut_script); functions[5] = luaL_ref(L, LUA_REGISTRYINDEX);
#if __has_include("ammo_hud_layout/ammo_layout.lua.h")
        load(ammo_script); functions[6] = luaL_ref(L, LUA_REGISTRYINDEX);
#endif
    }
};
}
void position(int part, float x, float y) {
    if (part < 0 || part >= part_count || !std::isfinite(x) || !std::isfinite(y) ||
        x < -1 || x > 1 || y < -1 || y > 1) return;
    const std::array<float, 2> pair{x == 0 ? 0.f : x, y == 0 ? 0.f : y};
    const auto value = std::bit_cast<uint64_t>(pair);
    if (positions[part].exchange(value) != value) revision.fetch_add(1);
}
void update(const Module &main, rise::Tdb &db, uintptr_t context, uintptr_t manager, uintptr_t base) {
    static thread_local bool updating = false;
    if (updating || !context || !manager) return;
    static std::unique_ptr<Runtime> runtime;
    using Clock = std::chrono::steady_clock;
    const auto now = std::chrono::duration_cast<std::chrono::milliseconds>(Clock::now().time_since_epoch()).count();
    const bool follow_map = positions[0].load() &&
        (rise_touch::state() & (rise_touch::HuntHud | rise_touch::Menu | rise_touch::ItemPouch | rise_touch::Loading)) == rise_touch::HuntHud;
    if (!follow_map && now < next_check.load() && revision.load() == applied_revision.load()) return;
    std::unique_lock lock(mod_lua::lua_mutex(), std::try_to_lock);
    if (!lock.owns_lock()) return;
    struct Guard { bool &flag; Guard(bool &v) : flag(v) { flag = true; } ~Guard() { flag = false; } } entered(updating);
    const auto version = revision.load();
    std::array<uint64_t, part_count> requested{};
    for (int i = 0; i < part_count; ++i) requested[i] = positions[i].load();
    const bool regular_update = now >= next_check.load() || version != applied_revision.load();
    if (!regular_update && !(follow_map && runtime && runtime->active[0])) return;
    if (regular_update) {
        next_check.store(now + 250);
        applied_revision.store(version);
    }
    try {
        if (!runtime) runtime = std::make_unique<Runtime>(main, db, context, manager, base);
        started.store(true);
        auto &r = *runtime;
        r.frame.context = context; r.frame.manager = manager;
        auto *L = r.vm.get();
        for (int i = 0; i < part_count; ++i) {
            if (!regular_update && i != 0) continue;
            if (!requested[i] && !r.active[i]) continue;
            const auto pair = std::bit_cast<std::array<float, 2>>(requested[i]);
            lua_rawgeti(L, LUA_REGISTRYINDEX, r.functions[i]);
            lua_pushnumber(L, pair[0]); lua_pushnumber(L, pair[1]);
            if (lua_pcall(L, 2, 1, 0)) {
                if (i == 0) r.active[i] = false;
                const char *text = lua_tostring(L, -1);
                const std::string message = text ? text : "Non-string HUD layout error";
                if (message != r.errors[i]) {
                    static constexpr const char *names[] = {"map", "items", "wirebug", "weapon scroll", "radial", "shortcut", "ammo"};
#ifdef MHRISE_OHOS
                    OH_LOG_Print(LOG_APP, LOG_ERROR, MHRISE_LOADER_LOG_DOMAIN, "RiseHudLayout", "%{public}s: %{public}s", names[i], message.c_str());
#else
                    __android_log_print(ANDROID_LOG_ERROR, "RiseHudLayout", "%s: %s", names[i], message.c_str());
#endif
                    r.errors[i] = message;
                }
            } else r.active[i] = lua_toboolean(L, -1);
            lua_pop(L, 1);
        }
        if (now - r.last_probe >= 800) {
            r.last_probe = now;
            lua_rawgeti(L, LUA_REGISTRYINDEX, r.probe);
            if (lua_pcall(L, 0, 1, 0)) {
                const char *e = lua_tostring(L, -1);
                std::string msg = std::string("ITEM_BAR_PROBE_ERROR: ") + (e ? e : "non-string");
                lua_pushcfunction(L, write_probe_file);
                lua_pushstring(L, "item_probe.txt");
                lua_pushlstring(L, msg.data(), msg.size());
                lua_pcall(L, 2, 0, 0);
                mod_lua::log_message(5, msg.c_str());
            } else if (lua_type(L, -1) == LUA_TSTRING) {
                size_t sz = 0;
                const char *txt = lua_tolstring(L, -1, &sz);
                lua_pushcfunction(L, write_probe_file);
                lua_pushstring(L, "item_probe.txt");
                lua_pushlstring(L, txt, sz);
                lua_pcall(L, 2, 0, 0);
                char hb[64];
                int n = snprintf(hb, sizeof hb, "ok %lld %zu\n", (long long)now, sz);
                lua_pushcfunction(L, write_probe_file);
                lua_pushstring(L, "item_probe_status.txt");
                lua_pushlstring(L, hb, (size_t)(n > 0 ? n : 0));
                lua_pcall(L, 2, 0, 0);
            }
            lua_pop(L, 1);
        }
        lua_gc(L, LUA_GCSTEP, 32);
    } catch (const std::exception &e) {
#ifdef MHRISE_OHOS
        OH_LOG_Print(LOG_APP, LOG_ERROR, MHRISE_LOADER_LOG_DOMAIN, "RiseHudLayout", "%{public}s", e.what());
#else
        __android_log_print(ANDROID_LOG_ERROR, "RiseHudLayout", "%s", e.what());
#endif
        runtime.reset(); next_check.store(now + 1000);
    }
}
}
