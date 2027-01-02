// NAPI contract implemented by libmhrise.so (napi_init.cpp + ohos/loader/ohos_entry.cpp).
export const setSurface: (surfaceId: string) => void;
export const getNativeWindow: () => string;
export const startRuntime: (exefsPath: string, surfaceId?: string, internalDir?: string) => Promise<number>;
export const stopRuntime: () => void;
export const appEvent: (state: number) => number;

// Input bridge — writes directly to the NnsdkInput mirror consumed by libnnsdk.so.
// bit: nn::hid::NpadButton index (A=0, B=1, X=2, Y=3, StickL=4, StickR=5, L=6, R=7,
//      ZL=8, ZR=9, Plus=10, Minus=11, Left=12, Up=13, Right=14, Down=15).
export const setInputEnabled: (enabled: boolean) => void; // false -> cfg.input = nullptr
export const setButton: (bit: number, down: boolean) => void; // latch ~60ms on down
export const setStick: (pair: 0 | 1, x: number, y: number) => void; // x,y in [-1,1], y up positive; pair 0=left, 1=right (writes sticks[pair*2], sticks[pair*2+1])
export const setTouch: (x: number, y: number, state: 0 | 1 | 2) => void; // x,y in window pixels; 1=down, 0=move/up, 2=cancel
export const setTouchEx: (id: number, x: number, y: number, state: 0 | 1 | 2 | 3) => void; // per-finger panel touch; 3=move (keeps state 1), 0=up, 2=cancel

// Deep-touch base (Android GameActivity.cameraSwipe/gameTouchState semantics).
export const cameraSwipe: (dx: number, dy: number, eligible: boolean) => number; // normalized drag (screen-height units, y up positive); returns fresh direct-axis mask (bit0 x, bit1 y), 0 when the runtime lacks the module
export const gameTouchState: () => number; // rise_touch::State bits (Menu=1, HuntHud=2, ItemPouch=16, Village=32, Loading=64...); Menu while the Lua sampling stack is unported, 0 when the runtime lacks the stack
export const hudPosition: (part: number, x: number, y: number) => void;
export const touchHudSet: (dx: number, dy: number) => void;
export const touchHudPoll: () => string;
export const touchItemRect: () => number[]; // item slider rect normalized to the surface [x0,y0,x1,y1]; [] when unknown // screen-normalized HUD part drag position (-1..1); matches GameActivity.hudPosition
export const menuPoint: (action: number, x: number, y: number) => void; // tap on the live menu, action codes as GameActivity.menuPoint (2 cancel; 4 move; x,y in [0,1])
export const itemPouchPoint: (action: number, x: number, y: number) => void; // item-pouch drag selects its grid item, action codes as GameActivity.itemPouchPoint (2 cancel; 1 move; x,y in [0,1])

// Text input bridge — hidden ArkTS TextInput <-> NnsdkText (nn::swkbd).
export const isTextInput: () => number; // 1 while nnsdk awaits text (show hidden TextInput), else 0
export const textHeader: () => string;  // prompt header (UTF-8)
export const textGuide: () => string;   // prompt guide/hint (UTF-8)
export const currentText: () => string; // current editing buffer (UTF-8); includes initial text
export const textInput: (text: string, action: 0 | 1 | 2 | 3) => void;
// action: 0 insert/append, 1 submit (result=1), 2 backspace one code unit, 3 cancel (result=0)

// GameControllerKit gamepad — dlopen libohgame_controller.z.so, maps to NpadButton bits.
export const initGamepad: () => void;      // idempotent lazy registration (also called by startRuntime)
export const gamepadStatus: () => number;  // 0 uninitialized, 1 registered, 2 failed (touch fallback)

// Lua state for the ArkTS MOD UI panel / Lua-TDB report page.
export const luaReport: () => string;   // report text: reframework reference + Lua GC stats + runtime log lines
export const luaScripts: () => string;  // JSON array of loaded autorun scripts, e.g. '["a.lua","sub/b.lua"]'
export const luaErrors: () => string;   // JSON array of still-happening Lua script errors

// Game rumble bridge (Android RiseGameRumbleModule): poll ~16 ms while playing.
// Returns "left,right" (each 0..~2, game-set rumble strength); "" when the runtime
// lacks game_rumble (RISE_OPTIONAL_RUMBLE) or no fresh (120 ms) rumble value.
export const rumbleRead: () => string;

// Gyro motion bridge (Android RiseGyroMotionModule): feed sensor samples to
// rise_motion_publish — ts in ns, accel in m/s², gyro in rad/s. No-op when the
// runtime lacks gyro_motion (RISE_OPTIONAL_GYRO).
export const motionSample: (ts: number, ax: number, ay: number, az: number,
  gx: number, gy: number, gz: number, rotation: number, sensitivity: number,
  deadzone: number, smoothing: number, shock: boolean, yaw: boolean, pitch: boolean) => void;
export const motionReset: () => void; // publish(nullptr): reset the motion filter

export const setModUiOpacity: (percent: number) => void; // 0..100, MOD UI window background alpha

export const radialGeometry: () => number[]; // [cx,cy,rx,ry,click,angle] window px; empty when hidden

export const gperfInit: (bundleName: string, versionName: string) => void;
export const gperfQuery: (which: 0 | 1 | 2) => number[]; // 0 thermal [level,headroom,trend], 1 cpu [level,khz], 2 gpu

// Probe entry points: they write [probe] lines to <data folder>/probe_<pid>.log.
export const diagTouch: (owner: number, x: number, y: number, w: number, h: number) => void;
export const diagItemBar: (state: string, x0: number, y0: number, x1: number, y1: number) => void;
export const diagSummary: (reason: string) => void;
