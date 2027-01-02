// The C bridge to rise_touch_pad.cpp (rise_touch_bridge.h).
//
// libnier.so holds the ArkTS shell and resolves these with dlsym; libnnsdk.so owns the drawing (the present
// thread) and the pad state, so the shell never needs ImGui or a Vulkan dependency of its own. Compiled only when
// the touch overlay is (MHRISE_TOUCH_OVERLAY, runtime/CMakeLists.txt).

#include "nnsdk/nvn/rise_touch_bridge.h"

#include "nnsdk/nvn/rise_touch_pad.h"

extern "C" {

int nnsdk_touch_finger(int32_t id, float x, float y, int state) {
    return nvn::touchpad::finger(id, x, y, state) ? 1 : 0;
}

void nnsdk_touch_set_visible(int on) { nvn::touchpad::set_visible(on != 0); }

void nnsdk_touch_set_gamepad(int on) { nvn::touchpad::set_gamepad_hidden(on != 0); }

int nnsdk_touch_visible(void) { return nvn::touchpad::visible() ? 1 : 0; }

void nnsdk_touch_edit_begin(void) { nvn::touchpad::edit_begin(); }

int nnsdk_touch_poll_settings(void) { return nvn::touchpad::consume_settings_request() ? 1 : 0; }

int nnsdk_touch_editing(void) { return nvn::touchpad::editing() ? 1 : 0; }

int nnsdk_touch_poll_vibrate(void) { return nvn::touchpad::consume_vibrate_request() ? 1 : 0; }

void nnsdk_touch_set_game_state(unsigned state) { nvn::touchpad::set_game_state(state); }
void nnsdk_touch_set_hud_offset(float dx, float dy) { nvn::touchpad::set_hud_offset(dx, dy); }
int nnsdk_touch_poll_hud_offset(float* dx, float* dy) { return nvn::touchpad::poll_hud_offset(dx, dy) ? 1 : 0; }
void nnsdk_touch_set_canvas(float width, float height) { nvn::touchpad::set_canvas(width, height); }
int nnsdk_touch_item_rect(float* out4) { return nvn::touchpad::item_rect(out4) ? 1 : 0; }

}  // extern "C"
