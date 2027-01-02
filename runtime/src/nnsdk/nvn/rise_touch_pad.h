// The port's own on-screen controls (rise_touch_pad.cpp): fingers in from the shell, buttons and stick axes into
// NnsdkInput, and a frame of drawing over the swapchain image.
#pragma once

#include <cstdint>

#include "nnsdk/host.h"

namespace nvn::touchpad {

// The ArkTS shell's fingers, normalized to the component (0..1, y down) exactly like SDL's touch events, so the
// runtime's own scaling stays the only place that decides where a control is.
// state: 0 up, 1 down, 2 cancel, 3 move (napi_init.cpp's setTouchEx order).
// Returns true when a control took the finger: the shell then keeps it off the game's own touch channel, so a
// thumb on a button never also turns the camera (MHGU-XX's touch_event returning "consumed").
bool finger(int32_t id, float x, float y, int state);

// Called once per game frame on the present thread, before the ImGui frame is built: samples the pad into
// `input` (the buttons this frame's fingers hold are ORed in, the axes written while a touch stick is held).
void pump(NnsdkInput* input);

// Draws this frame's controls into the current ImGui frame (guivk::begin_frame() must have run).
void draw(float w, float h);

// The layout editor: opened from Settings -> Touch (or a long press on the gear), closed by Save/Cancel.
void edit_begin();
void edit_cancel();
bool editing();
bool visible();
void set_visible(bool on);
// Latest rise_touch::state() bits from the Lua sampler (pushed by the shell): CanRun (4) = weapon sheathed.
void set_game_state(unsigned state);
void set_hud_offset(float dx, float dy);
bool poll_hud_offset(float* dx, float* dy);
// The game's HUD canvas (1920x1080 at 16:9) and the item slider's rect normalized to the window, so the shell can
// hit-test the item bar where the game really draws it (the canvas is fitted and centred inside the window).
void set_canvas(float width, float height);
bool item_rect(float out[4]);
// A real gamepad is in the player's hands: the whole pad (gear included) stays off the screen, and its
// fingers all go to the game. Set from the shell's gamepad watchdog (napi_init.cpp), MHGU-XX's TOUCH_AUTO.
void set_gamepad_hidden(bool on);
// The editor's own panel buttons and the drag: consumed here, so the game gets nothing while editing.
bool editor_finger(int32_t id, float x, float y, int state);

// A quick tap on the (hidden-by-default) gear asked for the shell's settings; consumed by the NAPI poll.
bool consume_settings_request();

// A button press asked for the shell's touch vibration; consumed by the NAPI poll (touchOverlay('pollVibrate')).
bool consume_vibrate_request();

// Where the controls are drawn and the layout's size step (Settings -> Touch): the same numbers the editor edits.
float opacity();
void set_opacity(float a);

}  // namespace nvn::touchpad
