// Launcher-stage shader pack builder for OHOS (port of Android's GameShaderPackBuilder
// + ShaderPackBuildDialog): reads the game's own RomFS/DLC PAK files, finds the SDF
// shader programs inside them, and writes <data>/rise_shaders.pack in the runtime's
// RSPK format. Built variant-aware (all stages, deduplicated by variant) so the runtime's
// shader_warmup module can translate every shader ahead of time; resume checkpoints
// (.building + .building.state) let an interrupted scan continue next time.

#include "shader_pack_scan.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <zlib.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <map>
#include <mutex>
#include <stdexcept>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

// zstd 1.5.6 single-file decoder (zstddeclib.c, compiled beside this file): only the
// streaming decompression API is used. The game's PAK entries are zstd (codec 2).
extern "C" {
struct ZSTD_DStream;
typedef struct {
    const void* src;
    size_t size;
    size_t pos;
} ZSTD_inBuffer;
typedef struct {
    void* dst;
    size_t size;
    size_t pos;
} ZSTD_outBuffer;
ZSTD_DStream* ZSTD_createDStream(void);
size_t ZSTD_freeDStream(ZSTD_DStream*);
size_t ZSTD_initDStream(ZSTD_DStream*);
size_t ZSTD_decompressStream(ZSTD_DStream*, ZSTD_outBuffer*, ZSTD_inBuffer*);
unsigned ZSTD_isError(size_t);
const char* ZSTD_getErrorName(size_t);
}

namespace shaderpack {
static int aoc_index_from_name(const char* name) {
    const size_t len = strlen(name);
    bool all_hex = (len == 16);
    for (size_t i = 0; i < len && all_hex; i++) {
        const char c = name[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) all_hex = false;
    }
    if (all_hex) {
        const unsigned long id = strtoul(name, nullptr, 16);
        return static_cast<int>((id & 0xFFFFul) - 0x3000ul);
    }
    char* end = nullptr;
    const long n = strtol(name, &end, 10);
    return (end != name && *end == '\0') ? static_cast<int>(n) : -1;
}

namespace {

constexpr uint32_t kPakMagic = 0x414b504bu;     // "KPKA"
constexpr uint32_t kControlMagic = 0x98761234u;
constexpr uint32_t kControl = 0x880;
constexpr uint32_t kSdfTag = 0x00464453u;       // "SDF\0"
constexpr uint64_t kMaxBytes = 1ull << 30;      // the runtime's pack limit (1 GiB)
constexpr uint32_t kMaxCode = 16u << 20;        // code size limit per shader (16 MiB)
constexpr uint64_t kMaxSdf = 64ull << 20;       // an SDF file is read whole, up to 64 MiB
constexpr size_t kMaxEntries = 600000;
constexpr uint64_t kFnvSeed = 0xcbf29ce484222325ull;
constexpr uint64_t kFnvPrime = 0x100000001b3ull;

enum Phase { kIdle = 0, kIndex = 1, kScan = 2, kCommit = 3, kDone = 4, kFailed = 5, kCancelled = 6 };

struct Global {
    std::atomic<int> phase{kIdle};
    std::atomic<bool> cancel{false};
    std::atomic<bool> running{false};
    std::atomic<uint64_t> rows{0}, total{0}, shaders{0}, computes{0}, skipped{0}, bytes{0};
    std::atomic<uint64_t> skip_unsupported{0}, skip_zstd{0}, skip_trunc{0}, skip_inflate{0}, skip_open{0},
        skip_other{0};
    std::mutex err_mu;
    std::string error;
    std::string last_err;
    std::string data_dir;
};
Global g;

// Buckets for why entries were unreadable (mirrors Android's "Skipped entries or DLC" count).
void note_skip(const std::string& err) {
    if (err.rfind("Unsupported PAK entry", 0) == 0 || err.rfind("Invalid stored", 0) == 0 ||
        err.rfind("SDF entry exceeds", 0) == 0)
        g.skip_unsupported++;
    else if (err.rfind("Zstandard", 0) == 0) g.skip_zstd++;
    else if (err.rfind("Truncated", 0) == 0) g.skip_trunc++;
    else if (err.rfind("Cannot open", 0) == 0 || err.rfind("Cannot stat", 0) == 0) g.skip_open++;
    else if (err.find("nflate") != std::string::npos || err.find("declared size") != std::string::npos)
        g.skip_inflate++;
    else g.skip_other++;
    std::lock_guard<std::mutex> lock(g.err_mu);
    g.last_err = err;
}

const char* phase_name(int p) {
    switch (p) {
        case kIdle: return "idle";
        case kIndex: return "index";
        case kScan: return "scan";
        case kCommit: return "commit";
        case kDone: return "done";
        case kFailed: return "failed";
        case kCancelled: return "cancelled";
    }
    return "idle";
}

struct Cancelled {};
inline void check_cancel() {
    if (g.cancel.load(std::memory_order_relaxed)) throw Cancelled{};
}

inline uint32_t ld32(const uint8_t* p) {
    return uint32_t(p[0]) | (uint32_t(p[1]) << 8) | (uint32_t(p[2]) << 16) | (uint32_t(p[3]) << 24);
}
inline uint64_t ld64(const uint8_t* p) { return uint64_t(ld32(p)) | (uint64_t(ld32(p + 4)) << 32); }
inline void put32(uint8_t* p, uint32_t v) {
    p[0] = uint8_t(v); p[1] = uint8_t(v >> 8); p[2] = uint8_t(v >> 16); p[3] = uint8_t(v >> 24);
}
inline void put64(uint8_t* p, uint64_t v) { put32(p, uint32_t(v)); put32(p + 4, uint32_t(v >> 32)); }

bool write_all(int fd, const void* data, size_t n) {
    const uint8_t* p = static_cast<const uint8_t*>(data);
    while (n) {
        ssize_t r = write(fd, p, n);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        p += r; n -= size_t(r);
    }
    return true;
}

bool pwrite_full(int fd, const void* data, size_t n, uint64_t off) {
    const uint8_t* p = static_cast<const uint8_t*>(data);
    while (n) {
        ssize_t r = pwrite(fd, p, n, off_t(off));
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        p += r; n -= size_t(r); off += uint64_t(r);
    }
    return true;
}

bool pread_full(int fd, void* data, size_t n, uint64_t off) {
    uint8_t* p = static_cast<uint8_t*>(data);
    while (n) {
        ssize_t r = pread(fd, p, n, off_t(off));
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        p += r; n -= size_t(r); off += uint64_t(r);
    }
    return true;
}

bool is_regular_file(const std::string& path) {
    struct stat st{};
    return stat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

void append_log(const std::string& data_dir, const std::string& message) {
    if (data_dir.empty()) return;
    int fd = open((data_dir + "/shader_pack_build.log").c_str(), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0666);
    if (fd < 0) return;
    std::string line = message + "\n";
    (void)write_all(fd, line.data(), line.size());
    close(fd);
}

// ---- SHA-256 (fingerprint of the PAK set, as Android's MessageDigest does) -------------------
struct Sha256 {
    uint32_t h[8] = {0x6a09e667u, 0xbb67ae85u, 0x3c6ef372u, 0xa54ff53au,
                     0x510e527fu, 0x9b05688cu, 0x1f83d9abu, 0x5be0cd19u};
    uint64_t total = 0;
    uint8_t buf[64] = {};
    size_t fill = 0;

    static uint32_t rotr(uint32_t x, int n) { return (x >> n) | (x << (32 - n)); }

    void block(const uint8_t* p) {
        static const uint32_t k[64] = {
            0x428a2f98u, 0x71374491u, 0xb5c0fbcfu, 0xe9b5dba5u, 0x3956c25bu, 0x59f111f1u, 0x923f82a4u, 0xab1c5ed5u,
            0xd807aa98u, 0x12835b01u, 0x243185beu, 0x550c7dc3u, 0x72be5d74u, 0x80deb1feu, 0x9bdc06a7u, 0xc19bf174u,
            0xe49b69c1u, 0xefbe4786u, 0x0fc19dc6u, 0x240ca1ccu, 0x2de92c6fu, 0x4a7484aau, 0x5cb0a9dcu, 0x76f988dau,
            0x983e5152u, 0xa831c66du, 0xb00327c8u, 0xbf597fc7u, 0xc6e00bf3u, 0xd5a79147u, 0x06ca6351u, 0x14292967u,
            0x27b70a85u, 0x2e1b2138u, 0x4d2c6dfcu, 0x53380d13u, 0x650a7354u, 0x766a0abbu, 0x81c2c92eu, 0x92722c85u,
            0xa2bfe8a1u, 0xa81a664bu, 0xc24b8b70u, 0xc76c51a3u, 0xd192e819u, 0xd6990624u, 0xf40e3585u, 0x106aa070u,
            0x19a4c116u, 0x1e376c08u, 0x2748774cu, 0x34b0bcb5u, 0x391c0cb3u, 0x4ed8aa4au, 0x5b9cca4fu, 0x682e6ff3u,
            0x748f82eeu, 0x78a5636fu, 0x84c87814u, 0x8cc70208u, 0x90befffaU, 0xa4506cebu, 0xbef9a3f7u, 0xc67178f2u};
        uint32_t w[64];
        for (int i = 0; i < 16; ++i) w[i] = uint32_t(p[i * 4]) << 24 | uint32_t(p[i * 4 + 1]) << 16 |
                                             uint32_t(p[i * 4 + 2]) << 8 | uint32_t(p[i * 4 + 3]);
        for (int i = 16; i < 64; ++i) {
            uint32_t s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
            uint32_t s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16] + s0 + w[i - 7] + s1;
        }
        uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g0 = h[6], hh = h[7];
        for (int i = 0; i < 64; ++i) {
            uint32_t S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
            uint32_t ch = (e & f) ^ (~e & g0);
            uint32_t t1 = hh + S1 + ch + k[i] + w[i];
            uint32_t S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
            uint32_t maj = (a & b) ^ (a & c) ^ (b & c);
            uint32_t t2 = S0 + maj;
            hh = g0; g0 = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
        }
        h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g0; h[7] += hh;
    }

    void update(const uint8_t* p, size_t n) {
        total += n;
        if (fill) {
            size_t take = std::min(n, sizeof buf - fill);
            memcpy(buf + fill, p, take);
            fill += take; p += take; n -= take;
            if (fill == sizeof buf) { block(buf); fill = 0; }
        }
        while (n >= sizeof buf) { block(p); p += sizeof buf; n -= sizeof buf; }
        if (n) { memcpy(buf, p, n); fill = n; }
    }

    std::string hex() {
        uint64_t bits = total * 8;
        uint8_t pad = 0x80;
        update(&pad, 1);
        uint8_t zero[64] = {};
        while (fill != 56) update(zero, 1);
        uint8_t len[8];
        for (int i = 0; i < 8; ++i) len[i] = uint8_t(bits >> (56 - i * 8));
        update(len, 8);
        static const char* digits = "0123456789abcdef";
        std::string out;
        out.reserve(64);
        for (uint32_t v : h)
            for (int i = 0; i < 8; ++i) out.push_back(digits[(v >> (28 - i * 4)) & 15]);
        return out;
    }
};

std::string sha256_hex(const std::string& data) {
    Sha256 s;
    s.update(reinterpret_cast<const uint8_t*>(data.data()), data.size());
    return s.hex();
}

std::string json_escape(const std::string& s) {
    std::string o;
    o.reserve(s.size() + 8);
    for (unsigned char c : s) {
        if (c == '"') o += "\\\"";
        else if (c == '\\') o += "\\\\";
        else if (c == '\n') o += "\\n";
        else if (c == '\r') o += "\\r";
        else if (c == '\t') o += "\\t";
        else if (c < 0x20) { char b[8]; snprintf(b, sizeof b, "\\u%04x", c); o += b; }
        else o.push_back(char(c));
    }
    return o;
}

// ---- PAK index -------------------------------------------------------------------------------
struct Entry {
    uint64_t key = 0, offset = 0, packed = 0, size = 0, flags = 0;
    std::string pak;
};

bool read_index(const std::string& pak, std::vector<Entry>& out, std::string& err) {
    out.clear();
    int fd = open(pak.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) { err = "Cannot open " + pak; return false; }
    struct stat st{};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) { close(fd); err = "Not a PAK file: " + pak; return false; }
    const uint64_t size = uint64_t(st.st_size);
    uint8_t head[16];
    if (!pread_full(fd, head, 16, 0) || ld32(head) != kPakMagic) { close(fd); err = "Not a PAK file: " + pak; return false; }
    const uint32_t count = ld32(head + 8);
    if (count > kMaxEntries || 16ull + 48ull * count > size) {
        close(fd); err = "Invalid PAK index: " + pak; return false;
    }
    out.reserve(count);
    std::vector<uint8_t> buf;
    const uint32_t kChunk = 4096;
    buf.resize(size_t(std::min<uint32_t>(count, kChunk)) * 48);
    uint32_t done = 0;
    while (done < count) {
        uint32_t n = std::min<uint32_t>(count - done, kChunk);
        size_t want = size_t(n) * 48;
        if (!pread_full(fd, buf.data(), want, 16ull + 48ull * done)) {
            close(fd); err = "Truncated PAK index: " + pak; return false;
        }
        for (uint32_t i = 0; i < n; ++i) {
            const uint8_t* r = buf.data() + size_t(i) * 48;
            Entry e;
            e.key = ld64(r);
            e.offset = ld64(r + 8);
            e.packed = ld64(r + 16);
            e.size = ld64(r + 24);
            e.flags = ld64(r + 32);
            e.pak = pak;
            if (e.offset > size || e.packed > size - e.offset) {
                close(fd); err = "PAK entry out of range: " + pak; return false;
            }
            out.push_back(std::move(e));
        }
        done += n;
    }
    close(fd);
    return true;
}

bool match_patch_name(const std::string& n, const std::string& base) {
    const std::string pre = base + ".patch_";
    const std::string tail = ".pak";
    if (n.size() != pre.size() + 3 + tail.size()) return false;
    if (n.compare(0, pre.size(), pre) != 0) return false;
    if (n.compare(n.size() - tail.size(), tail.size(), tail) != 0) return false;
    for (size_t i = 0; i < 3; ++i) {
        char c = n[pre.size() + i];
        if (c < '0' || c > '9') return false;
    }
    return true;
}

bool find_paks(const std::string& folder, bool dlc, std::vector<std::string>& names, std::string& err) {
    const std::string base = dlc ? "re_dlc_000.pak" : "re_chunk_000.pak";
    DIR* d = opendir(folder.c_str());
    if (!d) { err = "Cannot find " + base; return false; }
    std::vector<std::string> found;
    while (const dirent* e = readdir(d)) {
        const std::string n = e->d_name;
        if (n != base && !match_patch_name(n, base)) continue;
        struct stat st{};
        if (stat((folder + "/" + n).c_str(), &st) == 0 && S_ISREG(st.st_mode)) found.push_back(n);
    }
    closedir(d);
    if (found.empty()) { err = "Cannot find " + base; return false; }
    std::sort(found.begin(), found.end());
    if (found[0] != base) { err = "Missing " + base; return false; }
    names.swap(found);
    return true;
}

// Indexes one folder's PAKs into files (later rows override earlier ones). For DLC folders
// the whole folder is indexed into a local map first so a broken DLC never half-merges.
void index_folder(const std::string& folder, bool dlc, std::unordered_map<uint64_t, Entry>& files,
                  std::string& identity_out) {
    std::vector<std::string> names;
    std::string err;
    if (!find_paks(folder, dlc, names, err)) throw std::runtime_error(err);
    const std::string base = dlc ? "re_dlc_000.pak" : "re_chunk_000.pak";
    std::unordered_map<uint64_t, Entry> local;
    std::string ident;
    for (const std::string& n : names) {
        check_cancel();
        const std::string pak = folder + "/" + n;
        std::vector<Entry> rows;
        if (!read_index(pak, rows, err)) throw std::runtime_error(err);
        if (rows.empty() && n == base) throw std::runtime_error("Empty index in " + base);
        struct stat st{};
        if (stat(pak.c_str(), &st) != 0) throw std::runtime_error("Cannot stat " + pak);
        char rp[PATH_MAX];
        const std::string canon = realpath(pak.c_str(), rp) ? std::string(rp) : pak;
        const long long ms = (long long)st.st_mtim.tv_sec * 1000 + st.st_mtim.tv_nsec / 1000000;
        ident += canon;
        ident.push_back('\0');
        ident += std::to_string((long long)st.st_size);
        ident.push_back('\0');
        ident += std::to_string(ms);
        ident.push_back('\n');
        auto& idx = dlc ? local : files;
        for (Entry& e : rows) idx[e.key] = std::move(e);
        if (!dlc && files.size() > kMaxEntries) throw std::runtime_error("Too many Rise PAK entries");
    }
    if (dlc) {
        for (auto& kv : local) files[kv.first] = std::move(kv.second);
        if (files.size() > kMaxEntries) throw std::runtime_error("Too many Rise PAK entries");
    }
    identity_out = std::move(ident);
}

// ---- folders ---------------------------------------------------------------------------------
struct Folders {
    std::string romfs;
    std::vector<std::string> dlcs;
};

void collect_folders(const std::string& game_root, const std::string& data_dir, Folders& f) {
    std::map<int, std::string> aoc;
    bool have_rutas = false;
    FILE* fp = fopen((data_dir + "/rutas.txt").c_str(), "r");
    if (fp) {
        have_rutas = true;
        char line[4096];
        while (fgets(line, sizeof line, fp)) {
            line[strcspn(line, "\r\n")] = '\0';
            if (line[0] == '#' || !line[0]) continue;
            const char* eq = strchr(line, '=');
            if (!eq) continue;
            const std::string key(line, size_t(eq - line)), val(eq + 1);
            if (key == "romfs") f.romfs = val;
            else if (key.rfind("aoc ", 0) == 0) {
                const int idx = atoi(key.c_str() + 4);
                if (idx > 0 && idx < 4096) aoc[idx] = val;
            }
        }
        fclose(fp);
    }
    if (f.romfs.empty()) {
        const std::string r = game_root + "/romfs";
        struct stat st{};
        if (stat(r.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) f.romfs = r;
        else throw std::runtime_error("Game RomFS not found");
    }
    if (!aoc.empty()) {
        for (auto& kv : aoc) f.dlcs.push_back(kv.second);
    } else if (!have_rutas) {
        const std::string dir = game_root + "/aoc";
        DIR* d = opendir(dir.c_str());
        if (d) {
            std::vector<std::pair<int, std::string>> v;
            while (const dirent* e = readdir(d)) {
                if (e->d_name[0] == '.') continue;
                const std::string p = dir + "/" + e->d_name;
                struct stat st{};
                if (stat(p.c_str(), &st) != 0 || !S_ISDIR(st.st_mode)) continue;
                const int idx = aoc_index_from_name(e->d_name);
                v.emplace_back(idx, p);
            }
            closedir(d);
            std::sort(v.begin(), v.end());
            for (auto& p : v) f.dlcs.push_back(p.second);
        }
    }
}

// ---- shader data -----------------------------------------------------------------------------
enum class SdfRead { not_sdf, data, error };

SdfRead inflate_entry(int fd, const Entry& e, std::vector<uint8_t>& out, std::string& err) {
    out.clear();
    z_stream zs{};
    if (inflateInit2(&zs, -15) != Z_OK) { err = "Inflate init failed"; return SdfRead::error; }
    struct Cleanup {
        z_stream* z;
        ~Cleanup() { inflateEnd(z); }
    } cleanup{&zs};

    uint8_t inbuf[32768];
    uint64_t fed = 0;
    auto refill = [&]() -> bool {
        if (zs.avail_in != 0) return true;
        if (fed >= e.packed) return false;
        const size_t want = size_t(std::min<uint64_t>(sizeof inbuf, e.packed - fed));
        if (!pread_full(fd, inbuf, want, e.offset + fed)) return false;
        fed += want;
        zs.next_in = inbuf;
        zs.avail_in = (uInt)want;
        return true;
    };
    bool ended = false;
    int zr = Z_OK;

    uint8_t first[4];
    size_t have = 0;
    while (have < 4) {
        if (zs.avail_in == 0 && !refill()) { err = "Truncated PAK entry"; return SdfRead::error; }
        zs.next_out = first + have;
        zs.avail_out = (uInt)(4 - have);
        zr = inflate(&zs, Z_NO_FLUSH);
        have += (4 - have) - zs.avail_out;
        if (zr != Z_OK && zr != Z_STREAM_END && zr != Z_BUF_ERROR) {
            err = "Inflate error"; return SdfRead::error;
        }
        if (zr == Z_STREAM_END) { ended = true; break; }
        if (zr == Z_BUF_ERROR && zs.avail_in == 0 && fed >= e.packed) break;
    }
    if (have < 4) { err = "Truncated PAK entry"; return SdfRead::error; }
    if (ld32(first) != kSdfTag) return SdfRead::not_sdf;
    if (e.size > kMaxSdf) { err = "SDF entry exceeds scan limit"; return SdfRead::error; }

    out.resize(size_t(e.size));
    memcpy(out.data(), first, 4);
    size_t got_out = 4;
    while (got_out < e.size && !ended) {
        if (zs.avail_in == 0 && !refill()) { err = "Truncated PAK entry"; return SdfRead::error; }
        const size_t room = size_t(e.size) - got_out;
        const size_t chunk = std::min<size_t>(room, 1u << 20);
        zs.next_out = out.data() + got_out;
        zs.avail_out = (uInt)chunk;
        zr = inflate(&zs, Z_NO_FLUSH);
        got_out += chunk - zs.avail_out;
        if (zr != Z_OK && zr != Z_STREAM_END && zr != Z_BUF_ERROR) {
            err = "Inflate error"; return SdfRead::error;
        }
        if (zr == Z_STREAM_END) { ended = true; break; }
        if (zr == Z_BUF_ERROR && zs.avail_in == 0 && fed >= e.packed) break;
    }
    if (got_out < e.size) { err = "Truncated PAK entry"; return SdfRead::error; }

    if (!ended) {  // (a byte more than declared is an invalid entry, like Android's check)
        uint8_t extra;
        for (int tries = 0; tries < 8; ++tries) {
            if (zs.avail_in == 0 && fed < e.packed) refill();
            zs.next_out = &extra;
            zs.avail_out = 1;
            zr = inflate(&zs, Z_NO_FLUSH);
            if (zs.avail_out == 0) { err = "PAK entry exceeds its declared size"; return SdfRead::error; }
            if (zr != Z_OK && zr != Z_STREAM_END && zr != Z_BUF_ERROR) {
                err = "Inflate error"; return SdfRead::error;
            }
            if (zr == Z_STREAM_END) break;
            if (zs.avail_in == 0 && fed >= e.packed) break;
            if (zr == Z_BUF_ERROR && zs.avail_in == 0) break;
        }
    }
    return SdfRead::data;
}

// zstd entry (codec 2): stream-decode only 4 bytes to tell whether it is an SDF, then the
// whole declared size when it is. Mirror of inflate_entry's shape/extra-bytes checks.
SdfRead zstd_entry(int fd, const Entry& e, std::vector<uint8_t>& out, std::string& err) {
    ZSTD_DStream* ds = ZSTD_createDStream();
    if (!ds) { err = "Zstandard init failed"; return SdfRead::error; }
    struct Cleanup {
        ZSTD_DStream* d;
        ~Cleanup() { ZSTD_freeDStream(d); }
    } cleanup{ds};
    size_t zr = ZSTD_initDStream(ds);
    if (ZSTD_isError(zr)) {
        err = std::string("Zstandard init failed: ") + ZSTD_getErrorName(zr);
        return SdfRead::error;
    }
    uint8_t inbuf[32768];
    uint64_t fed = 0;
    ZSTD_inBuffer zin{inbuf, 0, 0};
    auto refill = [&]() -> bool {
        if (zin.pos < zin.size) return true;
        if (fed >= e.packed) return false;
        const size_t want = size_t(std::min<uint64_t>(sizeof inbuf, e.packed - fed));
        if (!pread_full(fd, inbuf, want, e.offset + fed)) return false;
        fed += want;
        zin.src = inbuf;
        zin.size = want;
        zin.pos = 0;
        return true;
    };

    uint8_t first[4];
    ZSTD_outBuffer zo{first, 4, 0};
    bool frame_end = false;
    while (zo.pos < 4 && !frame_end) {
        if (!refill()) break;
        zr = ZSTD_decompressStream(ds, &zo, &zin);
        if (ZSTD_isError(zr)) {
            err = std::string("Zstandard decompress error: ") + ZSTD_getErrorName(zr);
            return SdfRead::error;
        }
        if (zr == 0) frame_end = true;
    }
    if (zo.pos < 4) { err = "Truncated PAK entry"; return SdfRead::error; }
    if (ld32(first) != kSdfTag) return SdfRead::not_sdf;
    if (e.size > kMaxSdf) { err = "SDF entry exceeds scan limit"; return SdfRead::error; }

    out.resize(size_t(e.size));
    memcpy(out.data(), first, 4);
    size_t got = 4;
    while (got < e.size && !frame_end) {
        if (!refill()) { err = "Truncated PAK entry"; return SdfRead::error; }
        const size_t chunk = std::min<size_t>(size_t(e.size) - got, 1u << 20);
        ZSTD_outBuffer zo2{out.data() + got, chunk, 0};
        zr = ZSTD_decompressStream(ds, &zo2, &zin);
        if (ZSTD_isError(zr)) {
            err = std::string("Zstandard decompress error: ") + ZSTD_getErrorName(zr);
            return SdfRead::error;
        }
        got += zo2.pos;
        if (zr == 0) frame_end = true;
    }
    if (got < e.size) { err = "Truncated PAK entry"; return SdfRead::error; }

    if (!frame_end) {  // one more byte from the frame means the entry is larger than declared
        uint8_t extra;
        ZSTD_outBuffer zo3{&extra, 1, 0};
        for (int tries = 0; tries < 8; ++tries) {
            if (!refill()) break;
            zr = ZSTD_decompressStream(ds, &zo3, &zin);
            if (ZSTD_isError(zr)) {
                err = std::string("Zstandard decompress error: ") + ZSTD_getErrorName(zr);
                return SdfRead::error;
            }
            if (zo3.pos > 0) { err = "PAK entry exceeds its declared size"; return SdfRead::error; }
            if (zr == 0) break;
            if (zin.pos == zin.size && fed >= e.packed) break;
        }
    }
    return SdfRead::data;
}

SdfRead read_sdf(int fd, const Entry& e, std::vector<uint8_t>& out, std::string& err) {
    out.clear();
    if (e.size < 4) return SdfRead::not_sdf;
    const uint32_t codec = uint32_t(e.flags & 15);
    if ((e.flags & 0x00ff0070ull) != 0 || codec > 2) {
        err = "Unsupported PAK entry"; return SdfRead::error;
    }
    if (codec == 0) {
        if (e.size != e.packed) { err = "Invalid stored PAK entry size"; return SdfRead::error; }
        uint8_t tag[4];
        if (!pread_full(fd, tag, 4, e.offset)) { err = "Truncated PAK entry"; return SdfRead::error; }
        if (ld32(tag) != kSdfTag) return SdfRead::not_sdf;
        if (e.size > kMaxSdf) { err = "SDF entry exceeds scan limit"; return SdfRead::error; }
        out.resize(size_t(e.size));
        if (!pread_full(fd, out.data(), size_t(e.size), e.offset)) {
            err = "Truncated PAK entry"; return SdfRead::error;
        }
        return SdfRead::data;
    }
    if (codec == 2) return zstd_entry(fd, e, out, err);
    return inflate_entry(fd, e, out, err);
}

// Writes every new shader variant found in one SDF. Same walk as Android's writePrograms
// with variant support: all stages, deduplicated by fnv(fnv(print, constants), control).
void write_programs(const std::vector<uint8_t>& data, int out, uint64_t& out_pos,
                    std::unordered_set<uint64_t>& seen, uint64_t& computes) {
    const uint8_t* d = data.data();
    const uint64_t n = data.size();
    uint64_t at = 8;
    while (at + kControl <= n) {
        if ((at & 0xffff) == 8) check_cancel();
        if (ld32(d + at) == kControlMagic && ld32(d + at - 8) == kControl) {
            const uint32_t stage = ld32(d + at + 0x714);
            if (stage <= 5) {
                const uint32_t size = ld32(d + at - 4);
                const uint32_t begin = ld32(d + at + 0x700);
                const uint32_t end = ld32(d + at + 0x704);
                const bool ok = !(size < 1 || size > kMaxCode || uint64_t(size) > n - at - kControl ||
                                  begin == 0 || begin > size || (end != 0 && (end < begin || end > size)));
                if (ok) {
                    uint64_t print = kFnvSeed;
                    for (uint64_t i = at + kControl; i < at + kControl + begin; ++i) {
                        if ((i & 0xffff) == 0) check_cancel();
                        print = (print ^ d[i]) * kFnvPrime;
                    }
                    if (print != 0) {
                        uint64_t variant = print;
                        if (end > begin) {
                            for (uint64_t i = begin; i < end; ++i)
                                variant = (variant ^ d[at + kControl + i]) * kFnvPrime;
                        }
                        for (uint32_t i = 0; i < kControl; ++i) variant = (variant ^ d[at + i]) * kFnvPrime;
                        if (seen.find(variant) == seen.end()) {
                            if (seen.size() >= kMaxEntries || out_pos > kMaxBytes - (16ull + kControl + size))
                                throw std::runtime_error("Shader pack exceeds the size limit");
                            uint8_t head[16];
                            put64(head, print);
                            put32(head + 8, stage);
                            put32(head + 12, size);
                            if (!pwrite_full(out, head, 16, out_pos) ||
                                !pwrite_full(out, d + at, kControl, out_pos + 16) ||
                                !pwrite_full(out, d + at + kControl, size, out_pos + 16 + kControl))
                                throw std::runtime_error("Cannot write the shader pack");
                            out_pos += 16ull + kControl + size;
                            seen.insert(variant);
                            if (stage == 5) computes++;
                            at += kControl + ((uint64_t(size) + 3) & ~3ull) - 4;
                        }
                    }
                }
            }
        }
        at += 4;
    }
}

// ---- checkpoints -----------------------------------------------------------------------------
struct Checkpoint {
    std::string source;
    uint64_t rows = 0, shaders = 0, skipped = 0;
};

bool parse_u64(const std::string& s, uint64_t& out) {
    if (s.empty() || (s.size() > 1 && s[0] == '0')) return false;
    uint64_t v = 0;
    for (char c : s) {
        if (c < '0' || c > '9') return false;
        v = v * 10 + uint64_t(c - '0');
        if (v > 0xffffffffull) return false;
    }
    out = v;
    return true;
}

bool read_checkpoint(const std::string& state, Checkpoint& out) {
    int fd = open(state.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    struct stat st{};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 || st.st_size > 128) {
        close(fd); return false;
    }
    char buf[129];
    size_t n = 0;
    while (n < size_t(st.st_size)) {
        ssize_t r = read(fd, buf + n, size_t(st.st_size) - n);
        if (r <= 0) break;
        n += size_t(r);
    }
    close(fd);
    if (n != size_t(st.st_size) || buf[n - 1] != '\n') return false;
    const std::string text(buf, n);
    std::vector<std::string> lines;
    size_t start = 0;
    for (size_t i = 0; i < text.size(); ++i) {
        if (text[i] == '\n') { lines.push_back(text.substr(start, i - start)); start = i + 1; }
    }
    if (lines.size() != 5 || lines[0] != "v3") return false;
    if (lines[1].rfind("source=", 0) != 0) return false;
    const std::string source = lines[1].substr(7);
    if (source.size() != 64) return false;
    for (char c : source) if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    if (lines[2].rfind("rows=", 0) != 0 || lines[3].rfind("shaders=", 0) != 0 || lines[4].rfind("skipped=", 0) != 0)
        return false;
    uint64_t rows, shaders, skipped;
    if (!parse_u64(lines[2].substr(5), rows) || !parse_u64(lines[3].substr(8), shaders) ||
        !parse_u64(lines[4].substr(8), skipped))
        return false;
    const uint64_t max_shaders = (kMaxBytes - 12) / (16ull + kControl + 1ull);
    if (rows > kMaxEntries || skipped > rows || shaders > kMaxEntries || shaders > max_shaders ||
        (rows == 0 && (shaders != 0 || skipped != 0)))
        return false;
    char again[256];
    const int len = snprintf(again, sizeof again, "v3\nsource=%s\nrows=%llu\nshaders=%llu\nskipped=%llu\n",
                             source.c_str(), (unsigned long long)rows, (unsigned long long)shaders,
                             (unsigned long long)skipped);
    if (len <= 0 || size_t(len) != text.size() || memcmp(again, text.data(), text.size()) != 0) return false;
    out.source = source;
    out.rows = rows;
    out.shaders = shaders;
    out.skipped = skipped;
    return true;
}

void write_checkpoint(const std::string& state, const Checkpoint& c) {
    char buf[256];
    const int len = snprintf(buf, sizeof buf, "v3\nsource=%s\nrows=%llu\nshaders=%llu\nskipped=%llu\n",
                             c.source.c_str(), (unsigned long long)c.rows, (unsigned long long)c.shaders,
                             (unsigned long long)c.skipped);
    if (len <= 0 || size_t(len) >= sizeof buf) throw std::runtime_error("Invalid shader checkpoint");
    const std::string tmp = state + ".tmp";
    int fd = open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
    if (fd < 0) throw std::runtime_error("Cannot save shader checkpoint");
    bool ok = write_all(fd, buf, size_t(len));
    if (ok && fsync(fd) != 0) ok = false;
    if (close(fd) != 0) ok = false;
    if (!ok || rename(tmp.c_str(), state.c_str()) != 0) {
        unlink(tmp.c_str());
        throw std::runtime_error("Cannot save shader checkpoint");
    }
}

// ---- pack inspection -------------------------------------------------------------------------
struct PackInfo {
    bool valid = false;
    std::string error;
    uint64_t shaders = 0, computes = 0, warm = 0, bytes = 0;
    uint64_t stages[6] = {0, 0, 0, 0, 0, 0};
};

bool parse_record(int fd, uint64_t at, uint64_t file_len, uint64_t& next, uint64_t& print, uint32_t& stage,
                  uint32_t& size, uint64_t& variant, std::string& err) {
    if (at > file_len || file_len - at < 16ull + kControl) { err = "Truncated shader record"; return false; }
    uint8_t head[16];
    if (!pread_full(fd, head, 16, at)) { err = "Cannot read shader record"; return false; }
    print = ld64(head);
    stage = ld32(head + 8);
    size = ld32(head + 12);
    const uint64_t code_at = at + 16ull + kControl;
    if (print == 0 || stage > 5 || size == 0 || size > kMaxCode || uint64_t(size) > file_len - code_at) {
        err = "Invalid shader record (nonzero print, stage 0-5, code at most 16 MiB)"; return false;
    }
    uint8_t control[kControl];
    if (!pread_full(fd, control, kControl, at + 16)) { err = "Cannot read shader control section"; return false; }
    const uint32_t c_magic = ld32(control);
    const uint32_t c_stage = ld32(control + 0x714);
    const uint32_t begin = ld32(control + 0x700);
    const uint32_t end = ld32(control + 0x704);
    if (c_magic != kControlMagic || c_stage != stage || begin == 0 || begin > size ||
        (end != 0 && (end < begin || end > size))) {
        err = "Invalid shader control section or code/constant bounds"; return false;
    }
    uint64_t hash = print;
    if (end > begin) {
        uint8_t chunk[65536];
        uint64_t remaining = end - begin, off = code_at + begin;
        while (remaining > 0) {
            const size_t want = size_t(std::min<uint64_t>(sizeof chunk, remaining));
            if (!pread_full(fd, chunk, want, off)) { err = "Cannot read shader code"; return false; }
            for (size_t i = 0; i < want; ++i) hash = (hash ^ chunk[i]) * kFnvPrime;
            remaining -= want;
            off += want;
        }
    }
    for (uint32_t i = 0; i < kControl; ++i) hash = (hash ^ control[i]) * kFnvPrime;
    variant = hash;
    next = code_at + size;
    return true;
}

PackInfo inspect_full(const std::string& path) {
    PackInfo info;
    int fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) { info.error = "No shader pack"; return info; }
    struct stat st{};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) { close(fd); info.error = "Not a file"; return info; }
    const uint64_t length = uint64_t(st.st_size);
    if (length < 12 || length > kMaxBytes) { close(fd); info.error = "Invalid shader pack size"; return info; }
    uint8_t head[12];
    if (!pread_full(fd, head, 12, 0) || memcmp(head, "RSPK", 4) != 0 || ld32(head + 4) != 1) {
        close(fd); info.error = "Not a supported RSPK version 1 shader pack"; return info;
    }
    const uint64_t declared = ld32(head + 8);
    if (declared == 0 || declared > (length - 12) / (16ull + kControl)) {
        close(fd); info.error = "Invalid shader count"; return info;
    }
    uint64_t at = 12;
    for (uint64_t k = 0; k < declared; ++k) {
        uint64_t next, print, variant;
        uint32_t stage, size;
        std::string err;
        if (!parse_record(fd, at, length, next, print, stage, size, variant, err)) {
            close(fd); info.error = err; return info;
        }
        info.shaders++;
        info.stages[stage]++;
        if (stage == 5) {
            info.computes++;
            if (size >= 8192) info.warm++;
        }
        at = next;
    }
    if (at != length) { close(fd); info.error = "Extra bytes after the last shader record"; return info; }
    close(fd);
    info.bytes = length;
    info.valid = true;
    return info;
}

// Validates the first `count` records of a staging pack, keeps exactly that prefix and
// reports whether its variants are already present (a resumed checkpoint).
bool load_prefix(const std::string& path, uint64_t count, std::unordered_set<uint64_t>& seen, uint64_t& computes) {
    int fd = open(path.c_str(), O_RDWR | O_CLOEXEC);
    if (fd < 0) return false;
    struct stat st{};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) { close(fd); return false; }
    const uint64_t length = uint64_t(st.st_size);
    if (length < 12 || length > kMaxBytes) { close(fd); return false; }
    uint8_t head[12];
    if (!pread_full(fd, head, 12, 0) || memcmp(head, "RSPK", 4) != 0 || ld32(head + 4) != 1) { close(fd); return false; }
    const uint64_t declared = ld32(head + 8);
    if (count > declared || count > (length - 12) / (16ull + kControl)) { close(fd); return false; }
    uint64_t at = 12, computes_n = 0;
    for (uint64_t k = 0; k < count; ++k) {
        uint64_t next, print, variant;
        uint32_t stage, size;
        std::string err;
        if (!parse_record(fd, at, length, next, print, stage, size, variant, err)) { close(fd); return false; }
        if (!seen.insert(variant).second) { close(fd); return false; }
        if (stage == 5) computes_n++;
        at = next;
    }
    const bool ok = ftruncate(fd, off_t(at)) == 0;
    uint8_t cb[4];
    put32(cb, uint32_t(count));
    if (ok && pwrite_full(fd, cb, 4, 8) && fsync(fd) == 0) {
        computes = computes_n;
        close(fd);
        return true;
    }
    close(fd);
    return false;
}

// ---- the build -------------------------------------------------------------------------------
void run_build(const std::string& game_root, const std::string& data_dir) {
    Folders folders;
    collect_folders(game_root, data_dir, folders);

    std::vector<std::string> list;
    list.push_back(folders.romfs);
    for (const std::string& d : folders.dlcs) list.push_back(d);

    g.phase = kIndex;
    std::unordered_map<uint64_t, Entry> files;
    std::string sources;
    size_t skipped_dlc = 0;
    for (size_t i = 0; i < list.size(); ++i) {
        check_cancel();
        try {
            std::string ident;
            index_folder(list[i], i > 0, files, ident);
            sources += ident;
        } catch (const Cancelled&) {
            throw;
        } catch (const std::exception& e) {
            if (i == 0) throw;
            skipped_dlc++;
            append_log(data_dir, std::string("Skipped DLC folder #") + std::to_string(i) + ": " + e.what());
        }
    }

    std::vector<Entry> rows;
    rows.reserve(files.size());
    for (auto& kv : files) rows.push_back(std::move(kv.second));
    files.clear();
    std::sort(rows.begin(), rows.end(), [](const Entry& a, const Entry& b) {
        if (a.pak != b.pak) return a.pak < b.pak;
        return a.offset < b.offset;
    });

    const std::string source = sha256_hex(sources);
    const std::string stage = data_dir + "/rise_shaders.pack.building";
    const std::string state = stage + ".state";

    Checkpoint cp;
    bool resumed = false;
    std::unordered_set<uint64_t> seen;
    uint64_t computes = 0;
    if (read_checkpoint(state, cp) && cp.source == source && is_regular_file(stage) && cp.rows <= rows.size()) {
        if (load_prefix(stage, cp.shaders, seen, computes)) resumed = true;
    }
    // A previous run that reached the end with nothing eligible leaves rows == total and shaders == 0:
    // restart instead of failing again at once on the same empty checkpoint.
    if (resumed && cp.rows == rows.size() && seen.empty()) resumed = false;
    if (!resumed) {
        seen.clear();
        computes = 0;
        unlink(stage.c_str());
        unlink(state.c_str());
        int fd = open(stage.c_str(), O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
        if (fd < 0) throw std::runtime_error("Cannot create the shader staging file");
        uint8_t head[12];
        memcpy(head, "RSPK", 4);
        put32(head + 4, 1);
        put32(head + 8, 0);
        const bool ok = write_all(fd, head, 12) && fsync(fd) == 0;
        close(fd);
        if (!ok) throw std::runtime_error("Cannot write the shader staging file");
        cp = Checkpoint{source, 0, 0, 0};
        write_checkpoint(state, cp);
    }
    append_log(data_dir, std::string(resumed ? "Resuming from checkpoint" : "Starting fresh scan") +
                             ": rows=" + std::to_string(cp.rows) + " shaders=" + std::to_string(cp.shaders));

    g.total = rows.size();
    g.rows = cp.rows;
    g.shaders = seen.size();
    g.computes = computes;
    g.skipped = cp.skipped + skipped_dlc;
    g.phase = kScan;

    int out = open(stage.c_str(), O_RDWR | O_CLOEXEC);
    if (out < 0) throw std::runtime_error("Cannot open the shader staging file");
    const off_t end = lseek(out, 0, SEEK_END);
    if (end < 0) { close(out); throw std::runtime_error("Cannot seek the shader staging file"); }
    uint64_t out_pos = uint64_t(end);
    uint64_t index = cp.rows;
    uint64_t skipped = cp.skipped;
    size_t ck_shaders = seen.size();

    int pak_fd = -1;
    std::string pak_path;
    auto close_pak = [&]() { if (pak_fd >= 0) { close(pak_fd); pak_fd = -1; pak_path.clear(); } };
    auto pak_for = [&](const std::string& path) -> int {
        if (pak_fd >= 0 && pak_path == path) return pak_fd;
        close_pak();
        pak_fd = open(path.c_str(), O_RDONLY | O_CLOEXEC);
        if (pak_fd < 0) return -1;
        pak_path = path;
        return pak_fd;
    };
    auto save_checkpoint = [&](uint64_t rows_done, uint64_t shaders_now, uint64_t skipped_now) {
        if (rows_done == cp.rows) return;   // nothing advanced since the last checkpoint
        if (shaders_now != cp.shaders) {
            uint8_t b[4];
            put32(b, uint32_t(shaders_now));
            if (pwrite_full(out, b, 4, 8)) fsync(out);
        }
        cp.rows = rows_done;
        cp.shaders = shaders_now;
        cp.skipped = skipped_now;
        write_checkpoint(state, cp);
    };

    auto saved_at = std::chrono::steady_clock::now();
    try {
        while (index < rows.size()) {
            check_cancel();
            const Entry& e = rows[index];
            const size_t before = seen.size();
            const uint64_t row_start = out_pos;
            std::vector<uint8_t> data;
            bool have = false;
            std::string err;
            try {
                const int fd = pak_for(e.pak);
                if (fd < 0) throw std::runtime_error("Cannot open " + e.pak);
                const SdfRead r = read_sdf(fd, e, data, err);
                if (r == SdfRead::data) have = true;
                else if (r == SdfRead::error) {
                    skipped++;
                    note_skip(err);
                    if (skipped <= 30) append_log(data_dir, "Skipped PAK entry: " + err);
                }
            } catch (const Cancelled&) {
                throw;
            } catch (const std::exception& ex) {
                skipped++;
                note_skip(ex.what());
                if (skipped <= 30) append_log(data_dir, std::string("Skipped PAK entry: ") + ex.what());
            }
            if (have) {
                try {
                    write_programs(data, out, out_pos, seen, computes);
                } catch (const Cancelled&) {
                    if (ftruncate(out, off_t(row_start)) == 0) out_pos = row_start;
                    ck_shaders = before;
                    throw;
                }
            }
            index++;
            ck_shaders = seen.size();
            g.rows = index;
            g.shaders = seen.size();
            g.computes = computes;
            g.skipped = skipped + skipped_dlc;
            if (index == rows.size() || index - cp.rows >= 1024 ||
                std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now() - saved_at).count() >=
                    2000000000ll) {
                save_checkpoint(index, seen.size(), skipped);
                saved_at = std::chrono::steady_clock::now();
            }
        }
        save_checkpoint(index, seen.size(), skipped);
    } catch (const Cancelled&) {
        try {
            save_checkpoint(index, ck_shaders, skipped);
        } catch (...) { /* the run is stopping anyway */ }
        close_pak();
        if (out >= 0) close(out);
        throw;
    }
    close_pak();
    close(out);

    if (seen.empty())
        throw std::runtime_error("No eligible shaders found (" + std::to_string(skipped) + " unreadable entries)");

    g.phase = kCommit;
    const PackInfo info = inspect_full(stage);
    if (!info.valid) throw std::runtime_error("Invalid built shader pack: " + info.error);
    if (rename(stage.c_str(), (data_dir + "/rise_shaders.pack").c_str()) != 0)
        throw std::runtime_error("Cannot install the shader pack");
    unlink(state.c_str());
    unlink((data_dir + "/spirv_warm.done").c_str());
    g.shaders = info.shaders;
    g.computes = info.computes;
    g.bytes = info.bytes;
    g.skipped = skipped + skipped_dlc;
    append_log(data_dir, "Pack activated: " + std::to_string(info.shaders) + " shaders, " +
                             std::to_string(info.bytes) + " bytes, skipped=" + std::to_string(skipped + skipped_dlc));
}

void worker(std::string game_root, std::string data_dir) {
    try {
        run_build(game_root, data_dir);
        g.phase = kDone;
    } catch (const Cancelled&) {
        g.phase = kCancelled;
        append_log(data_dir, "Scan cancelled");
    } catch (const std::exception& e) {
        {
            std::lock_guard<std::mutex> lock(g.err_mu);
            g.error = e.what();
        }
        append_log(data_dir, std::string("Build failed: ") + e.what());
        g.phase = kFailed;
    } catch (...) {
        {
            std::lock_guard<std::mutex> lock(g.err_mu);
            g.error = "Unknown error";
        }
        g.phase = kFailed;
    }
    g.running = false;
}

}  // namespace

std::string start(const std::string& game_root, const std::string& data_dir) {
    bool expected = false;
    if (!g.running.compare_exchange_strong(expected, true)) return "busy";
    g.cancel = false;
    g.phase = kIndex;
    g.rows = 0;
    g.total = 0;
    g.shaders = 0;
    g.computes = 0;
    g.skipped = 0;
    g.bytes = 0;
    g.skip_unsupported = 0;
    g.skip_zstd = 0;
    g.skip_trunc = 0;
    g.skip_inflate = 0;
    g.skip_open = 0;
    g.skip_other = 0;
    {
        std::lock_guard<std::mutex> lock(g.err_mu);
        g.error.clear();
        g.last_err.clear();
    }
    try {
        std::thread([game_root, data_dir]() { worker(game_root, data_dir); }).detach();
    } catch (...) {
        {
            std::lock_guard<std::mutex> lock(g.err_mu);
            g.error = "Cannot start the scan thread";
        }
        g.running = false;
        g.phase = kFailed;
        return "Cannot start the scan thread";
    }
    return "";
}

std::string status() {
    const int p = g.phase.load();
    const uint64_t rows = g.rows.load(), total = g.total.load();
    int percent = -1;
    if (p == kScan || p == kCommit || p == kDone) {
        percent = total ? int(100ull * rows / total) : (p == kDone ? 100 : 0);
    }
    std::string error, last_err;
    {
        std::lock_guard<std::mutex> lock(g.err_mu);
        error = g.error;
        last_err = g.last_err;
    }
    char buf[512];
    snprintf(buf, sizeof buf,
             "{\"running\":%s,\"phase\":\"%s\",\"percent\":%d,\"rows\":%llu,\"total\":%llu,"
             "\"shaders\":%llu,\"computes\":%llu,\"skipped\":%llu,\"bytes\":%llu,"
             "\"skip_unsupported\":%llu,\"skip_zstd\":%llu,\"skip_trunc\":%llu,"
             "\"skip_inflate\":%llu,\"skip_open\":%llu,\"skip_other\":%llu,\"last_err\":\"",
             g.running.load() ? "true" : "false", phase_name(p), percent, (unsigned long long)rows,
             (unsigned long long)total, (unsigned long long)g.shaders.load(),
             (unsigned long long)g.computes.load(), (unsigned long long)g.skipped.load(),
             (unsigned long long)g.bytes.load(), (unsigned long long)g.skip_unsupported.load(),
             (unsigned long long)g.skip_zstd.load(), (unsigned long long)g.skip_trunc.load(),
             (unsigned long long)g.skip_inflate.load(), (unsigned long long)g.skip_open.load(),
             (unsigned long long)g.skip_other.load());
    return std::string(buf) + json_escape(last_err) + "\",\"error\":\"" + json_escape(error) + "\"}";
}

void cancel() {
    if (g.running.load()) g.cancel = true;
}

void clear(const std::string& data_dir) {
    if (g.running.load()) return;
    unlink((data_dir + "/rise_shaders.pack.building").c_str());
    unlink((data_dir + "/rise_shaders.pack.building.state").c_str());
}

std::string info(const std::string& data_dir) {
    const PackInfo i = inspect_full(data_dir + "/rise_shaders.pack");
    char buf[256];
    snprintf(buf, sizeof buf, "{\"valid\":%s,\"shaders\":%llu,\"computes\":%llu,\"warm\":%llu,\"bytes\":%llu,\"error\":\"",
             i.valid ? "true" : "false", (unsigned long long)i.shaders, (unsigned long long)i.computes,
             (unsigned long long)i.warm, (unsigned long long)i.bytes);
    return std::string(buf) + json_escape(i.error) + "\"}";
}

}  // namespace shaderpack
