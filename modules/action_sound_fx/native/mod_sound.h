#pragma once
#include <filesystem>
#include <vector>
struct lua_State;

namespace mod_lua {
void add_sound_player(lua_State *L, const std::vector<std::filesystem::path> &roots);
void reset_sound_player();
void service_sound_player();
void pause_sound_player(bool paused);
}
