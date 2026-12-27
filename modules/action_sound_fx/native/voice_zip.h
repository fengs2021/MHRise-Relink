#pragma once
// Voice pack layout adapted from mhrise-recomp v1.0.138 (GPL-3.0-or-later). See THIRD_PARTY_NOTICES.md.

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <system_error>
#include <vector>
#include <zlib.h>
#ifdef _WIN32
#include <fileapi.h>
#endif

namespace rise_sound::voice_zip {
namespace fs = std::filesystem;
using byte = unsigned char;
constexpr unsigned chunk = 16384;

inline void require(bool ok, const char *message) {
  if (!ok) throw std::runtime_error(message);
}

inline std::uint16_t le16(const byte *p) { return p[0] | (p[1] << 8); }
inline std::uint32_t le32(const byte *p) { return le16(p) | (std::uint32_t(le16(p + 2)) << 16); }

struct Entry {
  std::string name;
  std::uint32_t local, packed, size, crc;
  std::uint16_t flags, method;
  fs::path temp, target;
  bool directory() const { return name.back() == '/'; }
};

// Validate the whole path before removing a shared top folder, including for directory entries.
inline void check_name(std::string_view name) {
  for (unsigned depth = 0; !name.empty(); ++depth) {
    const auto slash = name.find('/');
    const auto part = name.substr(0, slash);
    require(depth < 16 && !part.empty() && part.size() <= 255 && part.back() != '.' && part.back() != ' ' &&
            part.find(':') == part.npos && part.find('\0') == part.npos, "unsafe zip path");
#ifdef _WIN32
    std::string stem(part.substr(0, part.find('.')));
    while (stem.ends_with(' ')) stem.pop_back();
    for (char &c : stem) if (c >= 'a' && c <= 'z') c -= 'a' - 'A';
    const bool port = (stem.starts_with("COM") || stem.starts_with("LPT")) &&
        ((stem.size() == 4 && stem[3] >= '0' && stem[3] <= '9') ||
         (stem.size() == 5 && stem[3] == '\xc2' && stem.find_first_of("\xb9\xb2\xb3", 4) == 4));
    require(!port && stem != "CON" && stem != "NUL" && stem != "AUX" && stem != "PRN" &&
            stem != "CONIN$" && stem != "CONOUT$", "device name in zip");
#endif
    if (slash == name.npos) break;
    name.remove_prefix(slash + 1);
  }
}

inline std::vector<Entry> directory(std::ifstream &in) {
  constexpr unsigned mib = 1024 * 1024;
  const std::uint64_t length = in.tellg();
  require(length >= 22 && length <= 512 * mib, "invalid zip size");
  std::vector<byte> tail(std::min<std::uint64_t>(length, 22 + 65535));
  in.seekg(length - tail.size()).read(reinterpret_cast<char *>(tail.data()), tail.size());
  auto at = tail.size() - 22;
  while (le32(&tail[at]) != 0x06054b50 || at + 22 + le16(&tail[at + 20]) != tail.size()) {
    require(at != 0, "no zip directory");
    --at;
  }
  const auto *end = &tail[at];
  const auto count = le16(end + 10);
  const std::uint64_t start = le32(end + 16), limit = length - tail.size() + at;
  require(count && count <= 4096 && !le32(end + 4) && le16(end + 8) == count &&
          start + le32(end + 12) == limit, "invalid or unsupported zip directory");

  std::vector<Entry> entries(count);
  std::uint64_t pos = start, total = 0;
  for (auto &e : entries) {
    byte c[46];
    require(pos + sizeof c <= limit, "short zip directory");
    in.seekg(pos).read(reinterpret_cast<char *>(c), sizeof c);
    const auto n = le16(c + 28);
    pos += sizeof c + n + le16(c + 30) + le16(c + 32);
    require(le32(c) == 0x02014b50 && !le16(c + 34) && n && n <= 512 && pos <= limit, "bad zip entry");
    e.flags = le16(c + 8);
    e.method = le16(c + 10);
    e.crc = le32(c + 16);
    e.packed = le32(c + 20);
    e.size = le32(c + 24);
    e.local = le32(c + 42);
    require(!(e.flags & ~0x080e) && (e.method == 8 || (!e.method && e.packed == e.size)), "unsupported zip encoding");
    total += e.size;
    require(e.size <= 64 * mib && total <= 256 * mib, "zip output too large");
    e.name.resize(n);
    in.read(e.name.data(), n);
    std::replace(e.name.begin(), e.name.end(), '\\', '/');
    check_name(e.name);
    const auto attr = le32(c + 38), type = attr >> 28;
    require(!(attr & 0x400) && (!type || type == (e.directory() ? 4u : 8u)) &&
            (e.directory() ? !e.size : !(attr & 0x10)), "link or invalid zip entry");
  }
  require(pos == limit, "bad zip directory size");

  // Check each local header against its directory entry and bound its payload by the next record.
  std::sort(entries.begin(), entries.end(), [](const Entry &a, const Entry &b) { return a.local < b.local; });
  std::uint64_t next = start;
  for (auto it = entries.rbegin(); it != entries.rend(); ++it) {
    auto &e = *it;
    byte h[30];
    std::uint64_t data = std::uint64_t(e.local) + sizeof h;
    require(data <= next, "bad zip offset");
    in.seekg(e.local).read(reinterpret_cast<char *>(h), sizeof h);
    data += le16(h + 26) + le16(h + 28);
    require(le32(h) == 0x04034b50 && le16(h + 6) == e.flags && le16(h + 8) == e.method &&
            le16(h + 26) == e.name.size() && data + e.packed <= next, "invalid local zip header");
    std::string name(e.name.size(), '\0');
    in.read(name.data(), name.size());
    std::replace(name.begin(), name.end(), '\\', '/');
    require(name == e.name, "zip names disagree");
    if (!(e.flags & 8))
      require(le32(h + 14) == e.crc && le32(h + 18) == e.packed && le32(h + 22) == e.size, "zip sizes or CRC disagree");
    next = e.local;
    e.local = static_cast<std::uint32_t>(data);
  }
  return entries;
}

inline void unpack(std::ifstream &in, const Entry &e, byte *buffer) {
  std::ofstream out;
  if (!e.directory()) {
    out.exceptions(std::ios::badbit | std::ios::failbit);
    out.open(e.temp, std::ios::binary);
  }
  in.seekg(e.local);
  struct Stream : z_stream {
    ~Stream() { if (state) inflateEnd(this); }
  } z{};
  if (e.method) require(inflateInit2(&z, -MAX_WBITS) == Z_OK, "cannot initialize inflate");
  auto left = e.packed;
  std::uint32_t written = 0;
  uLong crc = 0;
  for (;;) {
    if (!z.avail_in && left) {
      z.next_in = buffer;
      z.avail_in = std::min(left, chunk);
      in.read(reinterpret_cast<char *>(buffer), z.avail_in);
      left -= z.avail_in;
    }
    unsigned n = z.avail_in;
    bool done = !left;
    if (e.method) {
      z.next_out = buffer + chunk;
      z.avail_out = chunk;
      const int r = inflate(&z, Z_NO_FLUSH);
      require(r == Z_OK || r == Z_STREAM_END, "bad deflate stream");
      n = chunk - z.avail_out;
      done = r == Z_STREAM_END;
    } else {
      z.avail_in = 0;
    }
    require(n <= e.size - written, "zip size exceeded");
    const byte *data = e.method ? buffer + chunk : buffer;
    crc = crc32(crc, data, n);
    if (n) out.write(reinterpret_cast<const char *>(data), n);
    written += n;
    if (done) break;
  }
  require(!left && !z.avail_in && written == e.size && crc == e.crc, "bad zip size or CRC");
  if (out.is_open()) out.close();
}

inline fs::file_type kind(const fs::path &p) {
#ifdef _WIN32
  // MinGW's symlink_status can report a directory junction as a plain directory.
  const auto attr = GetFileAttributesW(p.c_str());
  require(attr == INVALID_FILE_ATTRIBUTES || !(attr & FILE_ATTRIBUTE_REPARSE_POINT), "zip path crosses a link");
#endif
  return fs::symlink_status(p).type();
}

inline void make_dirs(fs::path base, const fs::path &relative, const fs::path &work = {}) {
  for (const auto &part : relative) {
    base /= part;
    const auto type = kind(base);
    if (type == fs::file_type::not_found) require(fs::create_directory(base), "cannot create zip directory");
    else require(type == fs::file_type::directory && (work.empty() || !fs::equivalent(base, work)), "unsafe zip directory");
  }
}

// Only numeric, private files in a newly created directory. Never truncate an existing destination.
struct Stage {
  fs::path dir;
  std::vector<Entry> &entries;
  Stage(const fs::path &dest, std::vector<Entry> &files)
      : dir(dest / (".voice-zip-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()))),
        entries(files) {
    require(fs::create_directory(dir), "cannot stage zip");
  }
  ~Stage() {
    std::error_code ec;
    for (const auto &e : entries) if (!e.temp.empty()) fs::remove(e.temp, ec);
    fs::remove(dir, ec);
  }
};

inline void extract(const fs::path &source, const fs::path &framework, const fs::path &folder) {
  require(kind(source) == fs::file_type::regular && kind(framework) == fs::file_type::directory &&
          !folder.empty() && !folder.has_root_path(), "invalid zip source or destination");
  check_name(folder.generic_string());
  std::ifstream in(source, std::ios::binary | std::ios::ate);
  in.exceptions(std::ios::failbit | std::ios::badbit);
  auto entries = directory(in);
  const auto &first = entries.front().name;
  std::string prefix = first.substr(0, first.find('/') + 1);
  for (const auto &e : entries) if (!e.name.starts_with(prefix)) prefix.clear();

  // System aliases above the app's private root are valid. Reject links from that root down.
  const auto relative = "data" / folder;
  make_dirs(framework, relative);
  const auto dest = framework / relative;
  Stage stage(dest, entries);
  std::vector<byte> buffer(2 * chunk);
  bool any = false;
  for (auto &e : entries) {
    if (!e.directory()) {
      any = true;
      e.temp = stage.dir / std::to_string(e.local);
    }
    unpack(in, e, buffer.data());
  }
  require(any, "no files in zip");

  for (auto &e : entries) {
    const auto name = std::string_view(e.name).substr(prefix.size());
    if (name.empty()) continue;
    const fs::path rel(std::u8string(name.begin(), name.end()));
    make_dirs(dest, rel.parent_path(), stage.dir);
    if (!e.directory()) e.target = dest / rel;
  }
  std::sort(entries.begin(), entries.end(), [](const Entry &a, const Entry &b) { return a.target < b.target; });
  const fs::path *previous = nullptr;
  for (const auto &e : entries) {
    if (e.directory()) continue;
    require(!previous || *previous != e.target, "duplicate zip file");
    previous = &e.target;
    const auto type = kind(e.target);
    require(type == fs::file_type::not_found || (type == fs::file_type::regular && !fs::equivalent(e.target, source)),
            "unsafe zip target");
  }
  for (auto &e : entries) {
    if (e.directory()) continue;
    fs::rename(e.temp, e.target);
    e.temp.clear();
  }
}
} // namespace rise_sound::voice_zip
