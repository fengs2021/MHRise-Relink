// NnsdkInput ABI mirror (reference copy).
// 必须与 runtime/src/nnsdk/host.h 同步。
// The HAP build (build-hap.sh) stages only ohos/mhrise-hap, so this header cannot be
// #included from the HAP cpp tree; napi_init.cpp carries an identical inline mirror.
// This file exists as the canonical reference/documentation of that mirror.
#pragma once

#include <stddef.h>
#include <stdint.h>
#include <atomic>

struct NnsdkInput {
    std::atomic<uint64_t> buttons{0};          // nn::hid::NpadButton bits (A 0, B 1, X 2, Y 3 ...)
    std::atomic<int32_t> sticks[4] = {};       // left x,y; right x,y; -32767..32767, y positive up
    std::atomic<uint64_t> latched{0};
    std::atomic<int64_t> latched_until_ns{0};  // CLOCK_MONOTONIC
    std::atomic<uint64_t> touch_start{0}, touch_last{0};  // x low32 | y<<32, window pixels
    std::atomic<uint32_t> touch_state{0}, touch_serial{0}; // state: 1 down, 0 up, 2 cancel
    std::atomic<uint64_t> hud_gesture{0};
};
