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

// --- the port's own on-screen controls (runtime overlay, nvn/rise_touch_pad.cpp) -----
// One line per state change, never per frame: what the overlay decided, and the first finger it saw.
namespace touchpad {
// init: what the swapchain and the backend gave us; why the overlay is off when it is.
void init(bool ok, const char* why, int w, int h, int images);
// The first frame that actually recorded draw data (the pipeline is live).
void first_frame(int draws, int verts);
// A finger the overlay did or did not claim, with where it landed (first N of each).
void finger(bool consumed, int ctl, float nx, float ny, int state);
// The editor and the layout: opened, saved, and the file it used.
void editor(const char* what, const char* detail);
// The first time a control's buttons reach the game (pump).
void pump_first(unsigned long long buttons, float lx, float ly);
}  // namespace touchpad

// --- heat source probe (which temperature source answered, and what it gave) ----------
// One line, first call only: src labels the path; a=gperf avail, b=gperf kind, c=gperf value,
// d=sysfs zones found, e=chip celsius (INT_MIN as-is when nothing).
void heat(const char* src, int a, int b, int c, int d, int e);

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
