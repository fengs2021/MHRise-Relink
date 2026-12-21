#pragma once
#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>
struct Module;
bool run_tdb_autorun(const Module &main,
                     const std::filesystem::path &directory);
size_t prepare_player_probe(const Module &main,
                            const std::filesystem::path &directory);
void poll_player_request();
void on_player_update(uintptr_t context, uintptr_t manager);
void service_resident_mod_ui_frame(const Module &main);
bool resident_scripts_pending();
void service_resident_scripts();

// MOD UI / Lua report text for the shell (Android SettingsMenu.nativeLuaReport and the
// OHOS NAPI luaReport share one implementation): reframework reference + Lua GC stats +
// the log lines report() collected.
std::string rise_lua_report_text();
#if defined(MHRISE_OHOS)
// Files loaded from the autorun directory (relative to it, e.g. "a.lua", "sub/b.lua").
std::vector<std::string> rise_lua_scripts();
#endif
