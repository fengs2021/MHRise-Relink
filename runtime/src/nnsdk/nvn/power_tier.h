// Frame-rate tiers for the port: the game's own MaxFps is the base, and while nothing is happening the port asks
// for less. MHGU-XX-Relink measured the shape of the win on the same hardware family: ~7.3 W at 60 fps versus
// ~3.8 W at 30, so this is the single largest lever the runtime has.
//
// Three things have to happen together for the panel to actually drop (the OHOS LTPO guide is explicit about it):
//   1. the port paces presentation at the low rate (window.cpp's period, from fps_cap below);
//   2. the panel is TOLD that range (frame_rate::set, whose max must not be pinned to 60);
//   3. the buffer queue's submit rate follows, which it does because (1) gates the present call.
// Doing only (2) leaves the compositor voting 60 because frames keep arriving at 60.
//
// The tiers, all live (a settings toggle writes the ini flag and this reads it per frame):
//   base    the game's MaxFps, or the menu's cap (60fps / fps_45 / fps_40 / fps_25 / fps_20)
//   menu    after kMenuQuiet without a finger while the touch-state stack says a menu is open  -> 30
//   idle    after kIdleQuiet without a finger anywhere else                                    -> 30
// Any real input leaves the low tier on the same frame (a press must never feel late).
#pragma once

namespace nnsdk::powertier {

// Read once per present. `menu_open` comes from the touch-state stack; `input` is true on frames whose pad state
// changed (a finger down, a stick moved, a physical button). Returns the frame rate to pace at.
int tick(bool menu_open, bool input);

// Frames per second this frame is paced at (for the HUD and the diagnostics).
int current_fps();

}  // namespace nnsdk::powertier
