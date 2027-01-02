// C entry points for the port's own on-screen controls, resolved by libnier.so with dlsym (that is where the
// ArkTS shell lives) and installed into libnnsdk.so here. Same weak-symbol shape as the rest of the OHOS port: a
// runtime built without MHRISE_TOUCH_OVERLAY exports nothing and the shell keeps its own layer.
#pragma once

#include <cstdint>

extern "C" {
// state: 0 up, 1 down, 2 cancel, 3 move (napi_init.cpp's setTouchEx order); x/y normalized to the surface.
// 1 when a control took the finger (the shell keeps it off the game's touch channel), else 0.
int nnsdk_touch_finger(int32_t id, float x, float y, int state);
// Settings -> Touch: the controls on/off, the layout editor, and its size step.
void nnsdk_touch_set_visible(int on);
int nnsdk_touch_visible(void);
void nnsdk_touch_edit_begin(void);
// 1 once (and clears) when a gear tap requested the shell's settings; the shell polls it.
int nnsdk_touch_poll_settings(void);
int nnsdk_touch_editing(void);
// 1 once (and clears) when a control press should give the shell's touch vibration.
int nnsdk_touch_poll_vibrate(void);
// Latest rise_touch::state() bits (CanRun=4: weapon sheathed). Pushed from the shell's state poll.
void nnsdk_touch_set_game_state(unsigned state);
void nnsdk_touch_set_hud_offset(float dx, float dy);
int nnsdk_touch_poll_hud_offset(float* dx, float* dy);
void nnsdk_touch_set_canvas(float width, float height);
int nnsdk_touch_item_rect(float* out4);
}
