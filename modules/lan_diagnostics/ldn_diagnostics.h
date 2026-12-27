#pragma once

// Platform-neutral: the caller decides what to do with the text (Android returns it to Java
// through JNI; OHOS writes it to the loader log). No JNIEnv here any more.
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <string>
#include <mutex>

namespace nn::ldn::diagnostics {

struct Activity {
    uint64_t tx_packets = 0, tx_bytes = 0, rx_packets = 0, rx_bytes = 0;
    unsigned hosted = 0, connected = 0, joined = 0, left = 0;
    const char* disconnect = nullptr;
};

inline std::atomic<unsigned> epoch{0};  // Odd while recording. A stale producer cannot update a new session.
inline std::mutex mutex;
inline Activity pending;

template <typename Update>
inline void collect(Update update) {
    const unsigned current = epoch.load(std::memory_order_relaxed);
    if (!(current & 1)) return;
    std::lock_guard lock(mutex);
    if (current == epoch.load(std::memory_order_relaxed)) update(pending);
}

inline void sent(size_t bytes) {
    collect([bytes](Activity& a) { ++a.tx_packets; a.tx_bytes += bytes; });
}

inline void received(size_t bytes) {
    collect([bytes](Activity& a) { ++a.rx_packets; a.rx_bytes += bytes; });
}

inline std::string record(bool active, const char* state, size_t links) {
    static const char* last_state = nullptr;
    static size_t last_links = 0;
    Activity a;
    bool started;
    {
        std::lock_guard lock(mutex);
        started = (epoch.load(std::memory_order_relaxed) & 1) != 0;
        if (!active && !started) return {};
        if (active != started) epoch.fetch_add(1, std::memory_order_relaxed);
        a = pending;
        pending = {};
        if (active && started && state == last_state && links == last_links && !a.tx_packets && !a.rx_packets &&
            !a.hosted && !a.connected && !a.joined && !a.left && !a.disconnect) return {};
        last_state = state;
        last_links = links;
    }
    char line[384];
    std::snprintf(line, sizeof line,
                  "ldn phase=%s state=%s links=%zu hosted=%u connected=%u peer_joins=%u peer_leaves=%u "
                  "last_disconnect=%s tx_packets=%llu tx_bytes=%llu rx_packets=%llu rx_bytes=%llu",
                  !active ? "stop" : started ? "sample" : "start", state, links, a.hosted, a.connected, a.joined,
                  a.left, a.disconnect ? a.disconnect : "none", static_cast<unsigned long long>(a.tx_packets),
                  static_cast<unsigned long long>(a.tx_bytes), static_cast<unsigned long long>(a.rx_packets),
                  static_cast<unsigned long long>(a.rx_bytes));
    return std::string(line);
}

}  // namespace nn::ldn::diagnostics
