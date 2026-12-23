// Frame-rate expectation for OHOS (ArkGraphics2D's displaySoloist).
//
// The runtime paces presentation itself (see window.cpp: fps_cap/game_max_fps set
// g_frame_period_ns, and present_interval decides how many vsyncs a frame waits). The
// system, however, only knows the buffer queue's default cadence, so it schedules
// composition and votes on the panel refresh rate for 60 even when the game deliberately
// runs at 30 or 45. Telling it the real range keeps the panel and the compositor from
// fighting the game's own pacing.
//
// Same treatment as nnsdk/qos: resolved by dlopen on first use, so a system image without
// libnative_display_soloist keeps the old behaviour instead of failing to load.
#pragma once

#include <cstdint>

#ifdef __cplusplus
extern "C" {
#endif

// Creates the instance and starts the expectation loop (idempotent, any thread).
void nnsdk_frame_rate_start(void);

// Declares the range this application will present in. min/max/expected in Hz (0..120);
// values are clamped and a nonsense triple is rejected rather than passed on.
void nnsdk_frame_rate_set(int min_fps, int max_fps, int expected_fps);

// Stops and releases; safe to call without a matching start.
void nnsdk_frame_rate_stop(void);

// 1 when the device provided the library.
int nnsdk_frame_rate_available(void);

#ifdef __cplusplus
}
#endif

namespace nnsdk::frame_rate {
inline void start() { nnsdk_frame_rate_start(); }
inline void set(int lo, int hi, int want) { nnsdk_frame_rate_set(lo, hi, want); }
inline void stop() { nnsdk_frame_rate_stop(); }
inline bool available() { return nnsdk_frame_rate_available() != 0; }
}  // namespace nnsdk::frame_rate
