#include "loader/application_lua.h"
#include "loader/application_entries.h"
#include "nnsdk/game_profile.h"
#include "loader/lua_mod_hooks.h"
#include "loader/lua_frame_gc.h"
#include "loader/mod_ui.h"
#include "loader/nso.h"
#include "loader/tdb71.h"
#if defined(MHRISE_OHOS)
#include "loader/loader_log.h"
#else
#include <android/log.h>
#endif
#include <array>
#include <atomic>
#include <cstring>
#include <lua.hpp>
#include <string>
#include <string_view>
#include <vector>
#if __has_include("widescreen_fov/native.h")
#define RISE_NATIVE_CAMERA 1
#endif

namespace mod_lua {
namespace {
enum class Phase { Before, After, Ui, Reset, Frame, Config };
using Fn = void (*)(void *);
struct Entry {
  std::string_view name;
  Fn *slot{};
  Fn original{};
  bool observed = false;
  bool before = false, after = false;
#ifdef RISE_NATIVE_CAMERA
  void (*native_after)() = nullptr;
#endif
};
constexpr size_t slot_count = 269;
std::array<Entry, slot_count> entries;
int begin_rendering = -1, end_rendering = -1;
FrameGc *frame_gc{};
int entry_index(std::string_view name) {
  for (size_t i = 0; i < entries.size(); ++i)
    if (entries[i].name == name)
      return static_cast<int>(i);
  return -1;
}
void observe(int index);
char callbacks_key, save_config_key;
std::atomic<lua_State *> active{};
std::recursive_mutex mutex;
bool attached = false;
std::string loading_script;
// Each state owns its registry references. Failed loads can discard just their
// registrations.
void list(lua_State *L) { lua_rawgetp(L, LUA_REGISTRYINDEX, &callbacks_key); }
int add_callback(lua_State *L) {
  auto phase = static_cast<Phase>(lua_tointeger(L, lua_upvalueindex(1)));
  int index = -1, fn = 1;
  if (phase == Phase::Before || phase == Phase::After) {
    const char *name = luaL_checkstring(L, 1);
    index = entry_index(name);
    if (index < 0)
      return luaL_error(L, "Unknown application entry: %s", name);
    fn = 2;
  }
  luaL_checktype(L, fn, LUA_TFUNCTION);
  if (index >= 0) {
    observe(index);
    (phase == Phase::Before ? entries[index].before : entries[index].after) = true;
  }
  list(L);
  auto pos = lua_rawlen(L, -1) + 1;
  lua_createtable(L, 3, 0);
  lua_pushinteger(L, static_cast<int>(phase));
  lua_rawseti(L, -2, 1);
  lua_pushinteger(L, index);
  lua_rawseti(L, -2, 2);
  lua_pushvalue(L, fn);
  lua_rawseti(L, -2, 3);
  if (!loading_script.empty()) {
    lua_pushstring(L, loading_script.c_str());
    lua_rawseti(L, -2, 5);
  }
  lua_rawseti(L, -2, pos);
  return 0;
}
void fire(lua_State *L, Phase phase, int index) {
  if (!L)
    return;
  const int top = lua_gettop(L);
  list(L);
  const int table = lua_gettop(L);
  const size_t count = lua_rawlen(L, table);
  // The MOD UI puts each script's controls under a header with its name (a script that draws its own header too
  // just gets nested in it); a closed header skips that script's drawing
  std::string section;
  bool section_open = true;
  for (size_t k = 1; k <= count; ++k) {
    lua_rawgeti(L, table, k);
    const int record = lua_gettop(L);
    lua_rawgeti(L, record, 1);
    lua_rawgeti(L, record, 2);
    bool match = lua_tointeger(L, -2) == static_cast<int>(phase) &&
                 lua_tointeger(L, -1) == index;
    lua_pop(L, 2);
    if (match) {
      const char *script = nullptr;
      if (phase == Phase::Ui) {
        lua_rawgeti(L, record, 5);
        script = lua_tostring(L, -1);  // (stays valid: the record holds it)
        lua_pop(L, 1);
        if (script && section != script) {
          section = script;
          section_open = script_section(script);
        }
        if (script && !section_open) {
          lua_pop(L, 1);
          continue;
        }
      }
      lua_rawgeti(L, record, 3);
      if (lua_isfunction(L, -1)) {
        if ((phase == Phase::Ui || phase == Phase::Frame ? call_ui_callback(L, script)
                                : lua_pcall(L, 0, 0, 0)) != LUA_OK) {
          lua_rawgeti(L, record, 4);
          bool repeated = lua_rawequal(L, -1, -2);
          lua_pop(L, 1);
          const char *msg = lua_tostring(L, -1);
          if (!repeated) {
            log_message(ANDROID_LOG_ERROR,
                        msg ? msg : "Lua event callback failed");
            mod_lua::script_error(msg ? msg : "Lua event callback failed");
          }
          lua_rawseti(L, record, 4);
        } else {
          lua_rawgeti(L, record, 4);
          if (const char *was = lua_tostring(L, -1))
            script_error_over(was);  // (it ran clean this time)
          lua_pop(L, 1);
          lua_pushnil(L);
          lua_rawseti(L, record, 4);
        }
      } else
        lua_pop(L, 1);
    }
    lua_pop(L, 1);
  }
  lua_settop(L, top);
}
void dispatch_index(size_t index, void *instance) {
  {
    std::lock_guard lock(mutex);
    if (entries[index].before) fire(active.load(), Phase::Before, index);
  }
  entries[index].original(instance);
  std::lock_guard lock(mutex);
  auto *L = active.load();
  if (entries[index].after) fire(L, Phase::After, index);
#ifdef RISE_NATIVE_CAMERA
  if (entries[index].native_after) entries[index].native_after();
#endif
  if (int(index) == end_rendering && L && frame_gc) frame_gc->end_frame(L);
  if (int(index) == begin_rendering && L)
    service_ui_frame();
}
template <size_t Index> void dispatch(void *instance) {
  dispatch_index(Index, instance);
}
template <size_t... I> constexpr auto make_wrappers(std::index_sequence<I...>) {
  return std::array<Fn, sizeof...(I)>{dispatch<I>...};
}
constexpr auto wrappers = make_wrappers(std::make_index_sequence<slot_count>{});
void observe(int index) {
  auto &entry = entries.at(index);
  if (!entry.observed) {
    __atomic_store_n(entry.slot, wrappers[index], __ATOMIC_RELEASE);
    entry.observed = true;
  }
}
} // namespace
std::recursive_mutex &lua_mutex() { return mutex; }
void set_loading_script(const std::string &name) { loading_script = name; }
void select_event_state(lua_State *L, FrameGc *gc) {
  std::lock_guard lock(mutex);
  for (auto &entry : entries) entry.before = entry.after = false;
  frame_gc = gc;
  if (L && gc && attached && end_rendering >= 0) gc->start(L);
  active.store(L);
}
void open_events(lua_State *L) {
  list(L);
  bool first = lua_isnil(L, -1);
  lua_pop(L, 1);
  if (first) {
    lua_newtable(L);
    lua_rawsetp(L, LUA_REGISTRYINDEX, &callbacks_key);
  }
  lua_newtable(L);
  for (auto [name, phase] :
       {std::pair{"on_pre_application_entry", Phase::Before},
        {"on_application_entry", Phase::After},
        {"on_draw_ui", Phase::Ui},
        {"on_script_reset", Phase::Reset},
        {"on_frame", Phase::Frame},
        {"on_config_save", Phase::Config}}) {
    lua_pushinteger(L, static_cast<int>(phase));
    lua_pushcclosure(L, add_callback, 1);
    lua_setfield(L, -2, name);
  }
  lua_setglobal(L, "re");
  lua_newtable(L);
  lua_pushcfunction(L, [](lua_State *s) {
    lua_pushboolean(s, true);
    lua_rawsetp(s, LUA_REGISTRYINDEX, &save_config_key);
    return 0;
  });
  lua_setfield(L, -2, "save_config");
  lua_pushcfunction(L, [](lua_State *s) {
    lua_pushboolean(s, ui_visible());
    return 1;
  });
  lua_setfield(L, -2, "is_drawing_ui");
  lua_pushcfunction(L, [](lua_State *s) {
    lua_pushliteral(s, "mhrise");
    return 1;
  });
  lua_setfield(L, -2, "get_game_name");
  lua_setglobal(L, "reframework");
}
size_t event_checkpoint(lua_State *L) {
  list(L);
  auto n = lua_rawlen(L, -1);
  lua_pop(L, 1);
  return n;
}
void rollback_events(lua_State *L, size_t n) {
  list(L);
  for (auto k = lua_rawlen(L, -1); k > n; --k) {
    lua_pushnil(L);
    lua_rawseti(L, -2, k);
  }
  lua_pop(L, 1);
}
void fire_reset(lua_State *L) { fire(L, Phase::Reset, -1); }
void reset_callbacks() {
  std::lock_guard lock(mutex);
  if (auto *L = active.load())
    fire_reset(L);
}
void save_config() {
  std::lock_guard lock(mutex);
  auto *L = active.load();
  if (!L) return;
  lua_pushnil(L);
  lua_rawsetp(L, LUA_REGISTRYINDEX, &save_config_key);
  fire(L, Phase::Config, -1);
}
void draw_ui() {
  fire(active.load(), Phase::Ui, -1);
}
void draw_frame() {
  auto *L = active.load();
  fire(L, Phase::Frame, -1);
  if (!L) return;
  lua_rawgetp(L, LUA_REGISTRYINDEX, &save_config_key);
  const bool requested = lua_toboolean(L, -1);
  lua_pop(L, 1);
  if (requested) save_config();
}
bool install_app_entries(const Module &m, rise::Tdb &db) {
  std::lock_guard lock(mutex);
  if (attached)
    return true;
  const auto *profile = game_profile::for_build_id(m.build_id);
  if (!profile || !profile->application_entries.app_pointer ||
      !profile->application_entries.pointer_dereferences) {
    log_message(ANDROID_LOG_WARN,
                "Application frame hooks are unavailable for this game profile");
    return false;
  }
  application_entries::Table table;
  if (!application_entries::resolve(m, db, table)) return false;
  static_assert(entries.size() == table.rows.size());
  for (size_t i = 0; i < entries.size(); ++i) {
    const auto &row = table.rows[i];
    entries[i] = {row.name, row.slot, row.original};
  }
  begin_rendering = table.begin;
  end_rendering = table.end;
  observe(begin_rendering);
  if (end_rendering >= 0) {
    observe(end_rendering);
    if (auto *L = active.load(); L && frame_gc) frame_gc->start(L);
  } else {
    log_message(ANDROID_LOG_WARN, "EndRendering missing; using Lua automatic GC");
  }
  attached = true;
  log_message(
      ANDROID_LOG_INFO,
      "via.Application: 269 named entries verified against via.ModuleEntry");
  return true;
}
#ifdef RISE_NATIVE_CAMERA
// Keep a single owner of each application slot, including when JP attached
// from present first. Resetting a script state only resets the Lua observers.
bool observe_native_after(std::string_view name, void (*callback)()) {
  std::lock_guard lock(mutex);
  const int i = entry_index(name);
  if (!attached || i < 0) return false;
  entries[i].native_after = callback;
  observe(i);
  return true;
}
#endif
} // namespace mod_lua
