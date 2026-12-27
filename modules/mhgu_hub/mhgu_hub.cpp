#include "mhgu_hub/mhgu_hub.h"

#include <cstddef>
#include <cstring>
#include <utility>

namespace nnsdk::mhgu_hub {
namespace {

constexpr size_t kHeaderSize = 4;
constexpr size_t kRecordHeaderSize = 8 + 2 + 8;
constexpr size_t kRecordSize = kRecordHeaderSize + kNetworkInfoSize;

uint16_t get16(const uint8_t* p) { return uint16_t{p[0]} | uint16_t{p[1]} << 8; }
uint32_t get32(const uint8_t* p) { return uint32_t{get16(p)} | uint32_t{get16(p + 2)} << 16; }
uint64_t get64(const uint8_t* p) { return uint64_t{get32(p)} | uint64_t{get32(p + 4)} << 32; }

}  // namespace

bool parse_hubs4(const std::vector<uint8_t>& payload, std::vector<HubRecord>* hubs) {
    if (!hubs || payload.size() < kHeaderSize) return false;

    const uint32_t count = get32(payload.data());
    const size_t available = payload.size() - kHeaderSize;
    if (available % kRecordSize != 0 || count != available / kRecordSize) return false;

    std::vector<HubRecord> parsed;
    parsed.reserve(count);
    for (uint32_t i = 0; i < count; ++i) {
        const uint8_t* record = payload.data() + kHeaderSize + size_t{i} * kRecordSize;
        HubRecord hub{};
        hub.id = get64(record);
        hub.link_protocol = get16(record + 8);
        std::memcpy(hub.code.data(), record + 10, hub.code.size());
        std::memcpy(hub.info.data(), record + kRecordHeaderSize, hub.info.size());
        parsed.push_back(hub);
    }
    *hubs = std::move(parsed);
    return true;
}

}  // namespace nnsdk::mhgu_hub
