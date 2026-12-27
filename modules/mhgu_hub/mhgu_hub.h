#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <vector>

namespace nnsdk::mhgu_hub {

constexpr uint16_t kMhguLinkProtocolV4 = 4;  // Server directory pool tag; Rise link frames stay unchanged.
constexpr uint16_t kHubs4MinLinkProtocol = 4;
constexpr uint8_t kHubs4Message = 21;
constexpr size_t kNetworkInfoSize = 0x480;

struct HubRecord {
    uint64_t id;
    uint16_t link_protocol;
    std::array<uint8_t, 8> code;
    std::array<uint8_t, kNetworkInfoSize> info;
};

bool parse_hubs4(const std::vector<uint8_t>& payload, std::vector<HubRecord>* hubs);

}  // namespace nnsdk::mhgu_hub
