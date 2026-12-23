// Probe lines for the batch of changes that has not been verified on a device yet.
//
// Everything here writes one line prefixed with "[probe]" so a single grep over
// loader_stdout.log collects the whole picture:
//
//     grep '\[probe\]' loader_stdout.log
//
// Rules this file follows, because these lines run in the frame loop:
//   - one line per subsystem per window, never per frame (a counter plus a first-hit flag);
//   - the first occurrence always prints, so a crash or an early exit still shows what was
//     tried before it;
//   - a value that never changes prints once, not every window;
//   - anything that only matters while it is failing says so in the line.
#pragma once

#include <cstdint>

namespace nnsdk::diag {

// The teardown: prints every counter that accumulated, once, with a summary header. Safe to
// call when nothing was probed (prints nothing).
void dump(const char* reason);

// --- dynamic resolution -------------------------------------------------------------
// level: the step in use, rate: the scale written to the game (relative to its own base).
void dynres(int level, int levels, float rate, float base_rate, bool extreme, bool wide);
// Why a step didn't happen when the samples said it should have.
void dynres_blocked(const char* why);

// --- frame rate declaration (displaySoloist) ----------------------------------------
void frame_rate(int min_fps, int max_fps, int expected, int result);

// --- thread QoS ---------------------------------------------------------------------
void qos(const char* who, const char* level, int result);

// --- game scene reporting (GamePerformance) -----------------------------------------
void gperf_scene(int frame_rate, int draws, int clamp_fps, int heavy);

// --- touch arbitration (called from the shell, which owns the touch stream) ----------
// Which subsystem claimed a touch that landed on the game surface. Exactly one of these
// fires per touch, so a stuck or misrouted touch shows up as the wrong counter winning.
enum class TouchOwner { Game, ItemBar, Radial, BlankA };
void touch(TouchOwner owner, float x, float y, float w, float h);

// --- item bar bounds probe ----------------------------------------------------------
// state: what the Lua probe's file currently says (missing / none / ok / stale).
void item_bar(const char* state, float x0, float y0, float x1, float y1);

}  // namespace nnsdk::diag

#ifdef __cplusplus
extern "C" {
#endif

// C entry points for the ArkTS shell (napi_init.cpp resolves these weakly). owner:
// 0 game, 1 item bar, 2 radial, 3 blank-A.
void nnsdk_diag_touch(int owner, float x, float y, float w, float h);
void nnsdk_diag_item_bar(const char* state, float x0, float y0, float x1, float y1);
void nnsdk_diag_summary(const char* reason);

#ifdef __cplusplus
}
#endif
