// Android implementation of require("action_sound_player") for Action Sound FX.
// Adapted from mhrise-recomp v1.0.138 (GPL-3.0-or-later). See THIRD_PARTY_NOTICES.md.
#include "mod_sound.h"
#include "audio.h"
#include "voice_zip.h"
#include "loader/lua_data.h"
#include <cctype>
#include <fstream>
#include <lua.hpp>
#include <map>
#include <memory>
#include <mutex>

namespace fs = std::filesystem;
namespace rise_sound {
namespace {
struct Voice {
  std::shared_ptr<const Pcm> pcm;
  size_t at;
  float volume;
  bool playing() const { return pcm && at < pcm->size(); }
};
struct SoundFile {
  fs::path path;
  fs::file_time_type modified;
  uintmax_t size;
  bool operator==(const SoundFile &) const = default;
};
struct CachedSound {
  SoundFile source;
  std::shared_ptr<const Pcm> pcm;
};

// Only the resident Lua state reads the roots and decodes files. The audio thread
// just advances cursors. Retire finished sample buffers outside the callback.
std::vector<fs::path> roots;
std::mutex mutex;
std::vector<Voice> voices;
std::map<std::string, CachedSound> cache;
size_t cached_bytes = 0;
float master = 1;
std::string last_file, error;
bool paused = false;
bool output_open = false;

bool playing() {
  return std::ranges::any_of(voices, &Voice::playing);
}
void stop_stream() {
  if (output_open) close_output();
  output_open = false;
  voices.clear();
}

std::string relative(lua_State *L, int index) {
  size_t length = 0;
  auto *text = lua_tolstring(L, index, &length);
  if (!text || length > 4096) throw std::runtime_error("Invalid sound path");
  std::string name(text, length);
  std::replace(name.begin(), name.end(), '\\', '/');
  fs::path path(name);
  mod_lua::check_relative(path);
  name = path.lexically_normal().generic_string();
  constexpr std::string_view prefix = "reframework/data/";
  if (name.starts_with(prefix)) name.erase(0, prefix.size());
  else if (name.starts_with("data/")) name.erase(0, 5);
  if (!name.empty() && name.back() == '/') name.pop_back();
  if (name.empty() || name == "." || name == "data" || name == "reframework/data")
    throw std::runtime_error("Expected a path below the data folder");
  return name;
}

fs::path data_path(const std::string &name, bool read) {
  const auto rel = fs::path("data") / name;
  for (const auto &root : roots) {
    const auto status = mod_lua::checked_status(root, rel);
    if (!read || fs::is_regular_file(status)) return root / rel;
  }
  throw std::runtime_error("Missing sound file: " + name);
}

Pcm decode(const fs::path &path, uintmax_t size) {
  if (!size || size > (32u << 20)) throw std::runtime_error("Invalid sound file size");
  auto ext = path.extension().string();
  for (auto &c : ext) c = std::tolower(static_cast<unsigned char>(c));
  if (ext == ".wav") {
    std::vector<uint8_t> bytes(size);
    std::ifstream file(path, std::ios::binary);
    if (!file.read(reinterpret_cast<char *>(bytes.data()), size)) throw std::runtime_error("Cannot read WAV");
    auto pcm = read_wav(bytes);
    if (!pcm.empty()) return pcm;
  }
  return decode_android(path);
}

void invalidate(const std::string &name) {
  const auto prefix = name + "/";
  std::lock_guard lock(mutex);
  for (auto it = cache.begin(); it != cache.end();) {
    if (it->first == name || it->first.starts_with(prefix)) {
      std::erase_if(voices, [&](const Voice &v) { return v.pcm == it->second.pcm; });
      cached_bytes -= it->second.pcm->capacity() * sizeof(float);
      it = cache.erase(it);
    } else ++it;
  }
}

int play(lua_State *L) {
  // -1 means use only the mod's master volume, including rules with no own volume.
  double volume = luaL_optnumber(L, 2, 1.0);
  if (!std::isfinite(volume)) throw std::runtime_error("Invalid volume");
  if (volume < 0) volume = 1;
  const bool overlap = lua_toboolean(L, 3);
  const auto name = relative(L, 1);
  // Scripts may copy or replace an effect through Lua I/O between two plays.
  const auto path = data_path(name, true);
  const SoundFile source{path, fs::last_write_time(path), fs::file_size(path)};
  std::shared_ptr<const Pcm> pcm;
  {
    std::lock_guard lock(mutex);
    if (paused) throw std::runtime_error("Audio paused");
    if (auto it = cache.find(name); it != cache.end() && it->second.source == source) pcm = it->second.pcm;
  }
  const bool missing = !pcm;
  if (missing) {
    pcm = std::make_shared<Pcm>(decode(path, source.size));
    if (cache.contains(name)) invalidate(name);
  }
  {
    std::lock_guard lock(mutex);
    if (paused) throw std::runtime_error("Audio paused");
    start_output();
    output_open = true;
    if (!overlap) voices.clear();
    std::erase_if(voices, [](const Voice &v) { return !v.playing(); });
    if (voices.size() == 16) voices.erase(voices.begin());
    if (missing) {
      const size_t bytes = pcm->capacity() * sizeof(float);
      while (cached_bytes + bytes > (64u << 20) || cache.size() >= 1024) {
        auto it = std::find_if(cache.begin(), cache.end(), [](const auto &e) { return e.second.pcm.use_count() == 1; });
        if (it == cache.end()) {
          if (voices.empty()) throw std::runtime_error("Sound cache full");
          voices.erase(voices.begin()); // Release the oldest overlapping sound before exceeding the budget.
          continue;
        }
        cached_bytes -= it->second.pcm->capacity() * sizeof(float);
        cache.erase(it);
      }
      cache.emplace(name, CachedSound{source, pcm});
      cached_bytes += bytes;
    }
    voices.push_back({pcm, 0, float(std::min(volume, 4.0))});
    last_file = name;
    error.clear();
  }
  lua_pushboolean(L, 1);
  return 1;
}

int stop(lua_State *) {
  std::lock_guard lock(mutex);
  voices.clear();
  return 0;
}
int set_volume(lua_State *L) {
  auto value = luaL_optnumber(L, 1, 1.0);
  if (!std::isfinite(value)) return luaL_argerror(L, 1, "Invalid volume");
  std::lock_guard lock(mutex);
  master = float(std::clamp(value, 0.0, 4.0));
  return 0;
}
int is_playing(lua_State *L) {
  bool active;
  {
    std::lock_guard lock(mutex);
    active = playing();
  }
  lua_pushboolean(L, active);
  return 1;
}
int get_status(lua_State *L) {
  lua_createtable(L, 0, 4);
  is_playing(L);
  lua_setfield(L, -2, "playing");
  lua_pushstring(L, last_file.c_str());
  lua_setfield(L, -2, "file");
  lua_pushstring(L, error.c_str());
  lua_setfield(L, -2, "error");
  lua_pushnumber(L, master);
  lua_setfield(L, -2, "volume");
  return 1;
}
int get_data_dir(lua_State *L) {
  lua_pushstring(L, (roots.front() / "data").string().c_str());
  return 1;
}
int remove_path(lua_State *L) {
  const auto name = relative(L, 1);
  bool ok = fs::remove_all(data_path(name, false)) != 0;
  if (ok) invalidate(name);
  lua_pushboolean(L, ok);
  return 1;
}
int extract(lua_State *L) {
  const auto source = data_path(relative(L, 1), true);
  const auto dest = relative(L, 2);
  voice_zip::extract(source, roots.front(), dest);
  invalidate(dest);
  lua_pushboolean(L, 1);
  return 1;
}

// File errors follow the plugin's boolean API and are visible in get_status().
template<int (*fn)(lua_State *)> int checked(lua_State *L) {
  try {
    return fn(L);
  } catch (const std::exception &e) {
    error = e.what();
  }
  lua_pushboolean(L, 0);
  return 1;
}
int nothing_picked(lua_State *L) { lua_pushliteral(L, ""); return 1; }
int unavailable(lua_State *L) { lua_pushboolean(L, 0); return 1; }
int open_module(lua_State *L) {
  static const luaL_Reg functions[] = {
      {"play", checked<play>}, {"stop", stop}, {"set_volume", set_volume},
      {"is_playing", is_playing}, {"get_status", get_status}, {"get_data_dir", checked<get_data_dir>},
      {"remove_path", checked<remove_path>}, {"extract_zip", checked<extract>},
      {"create_zip", unavailable}, {"convert_audio", unavailable}, {"pick_zip", nothing_picked},
      {"pick_audio", nothing_picked}, {"import_folder", nothing_picked}, {nullptr, nullptr}};
  luaL_newlib(L, functions);
  lua_pushboolean(L, 1);
  lua_setfield(L, -2, "android");
  return 1;
}
} // namespace

void mix(float *out, int32_t frames) {
  std::fill_n(out, frames * 2, 0.0f);
  std::unique_lock lock(mutex, std::try_to_lock);
  if (!lock.owns_lock()) return;
  for (auto &v : voices) {
    const auto &samples = *v.pcm;
    const float gain = master * v.volume;
    const auto n = std::min(size_t(frames) * 2, samples.size() - v.at);
    for (size_t i = 0; i < n; ++i) out[i] += samples[v.at + i] * gain;
    v.at += n;
  }
  for (int i = 0; i < frames * 2; ++i) out[i] = std::clamp(out[i], -1.0f, 1.0f);
}
} // namespace rise_sound

namespace mod_lua {
using namespace rise_sound;
void add_sound_player(lua_State *L, const std::vector<fs::path> &frameworks) {
  if (frameworks.empty()) throw std::runtime_error("Missing sound data root");
  roots = frameworks;
  luaL_getsubtable(L, LUA_REGISTRYINDEX, LUA_PRELOAD_TABLE);
  lua_pushcfunction(L, open_module);
  lua_setfield(L, -2, "action_sound_player");
  lua_pop(L, 1);
}
void pause_sound_player(bool background) {
  std::lock_guard lock(mutex);
  paused = background;
  if (paused) stop_stream();
}
void service_sound_player() {
  std::lock_guard lock(mutex);
  if (output_open && !playing()) stop_stream();
}
void reset_sound_player() {
  std::lock_guard lock(mutex);
  stop_stream();
  cache.clear();
  cached_bytes = 0;
  master = 1;
  error.clear();
  last_file.clear();
  roots.clear();
}
} // namespace mod_lua
