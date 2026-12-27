#pragma once

#include "loader/application_lua.h"
#include "loader/lua_mod_hooks.h"
#include "loader/mod_ui.h"
// ANDROID_LOG_* 常量由 compat-stubs 的 android/log.h 或 loader_log.h 提供（mod_lua::log_message
// 的两个实现各自处理平台输出），这里与其他 loader 头文件保持同一套守卫。
#if defined(MHRISE_OHOS)
#include "loader/loader_log.h"
#else
#include <android/log.h>
#endif
#include <lua.hpp>
#include <exception>
#include <string>
#include <string_view>

// Called only with lua_mutex held, on BeginRendering after open_live_read.
// Each embedded chunk is its own registration transaction. An optional module
// never removes another module's hooks/events and never replaces the VM's re/sdk.
namespace optional_gameplay_lua {
template <class PushArgs>
bool load(lua_State* L, const char* name, std::string_view source, PushArgs push_args) {
    const int top = lua_gettop(L);
    const auto hooks = mod_lua::checkpoint();
    const auto events = mod_lua::event_checkpoint(L);
    std::string error;
    mod_lua::set_loading_script(name);
    try {
        int status = luaL_loadbufferx(L, source.data(), source.size(), name, "t");
        if (status == LUA_OK) status = lua_pcall(L, push_args(L), 0, 0);
        if (status != LUA_OK) {
            const char* message = lua_tostring(L, -1);
            error = message ? message : "non-string Lua error";
        }
    } catch (const std::exception& e) {
        error = e.what();
    }
    mod_lua::set_loading_script({});
    if (!error.empty()) {
        mod_lua::rollback(L, hooks);
        mod_lua::rollback_events(L, events);
        const auto message = std::string(name) + ": " + error;
        mod_lua::log_message(ANDROID_LOG_ERROR, message.c_str());
        mod_lua::script_error(message);
    }
    lua_settop(L, top);
    return error.empty();
}
} // namespace optional_gameplay_lua
