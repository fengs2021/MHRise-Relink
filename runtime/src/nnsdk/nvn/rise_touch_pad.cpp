// On-screen touch controls, ported from MHGU-XX-Relink's runtime/touch.cpp: bronze-rimmed dark discs with cream
// glyphs, a fixed left stick, the game's buttons around the right thumb, and a layout editor you open with a long
// press on the gear (or Settings -> Touch -> Edit layout).
//
// What travels and what does not:
//   - travels: the Def table (one row per control: key, name, glyph, letter badge, buttons, its default place and
//     radius), the geometry (left/right edge placement, the attack pill's band and its seam, the d-pad's sectors),
//     the layout file, the editor (panel, drag, -, +, defaults, cancel, save, grid), and the drawing.
//   - replaced: MHGU's weapon/HUD/menu-internals. MHRise's runtime offers the virtual pad (NnsdkInput: buttons +
//     four stick axes) and the touch-state stack; the controls feed those, exactly like the ArkUI layer did.
//
// Threads: fingers arrive on the ArkTS main thread (setTouchEx -> touch_pad::finger), drawing happens on the present
// thread (window.cpp -> guivk::record), the game reads the pad through NnsdkInput's atomics. Only the layout and the
// editor state are shared, under g_mu.

#include "nnsdk/nvn/rise_touch_pad.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#include "imgui.h"

#include "nnsdk/diag.h"
#include "nnsdk/host.h"
#include "nnsdk/ini.h"

namespace nvn::touchpad {
namespace {

constexpr float PI = 3.14159265f;
// The game's NpadButton bits (nnsdk/hid.cpp: A 0, B 1, X 2, Y 3, L 4, R 5, ZL 6, ZR 7 …), as the ArkUI layer used.
// This port's virtual-pad bit table (napi SetButton / the old ArkUI layer's NPAD_*), NOT the Switch's
// NpadButton: LSTICK 4, RSTICK 5, L 6, R 7, ZL 8, ZR 9, + 10, - 11, d-left 12, d-up 13, d-right 14, d-down 15.
// The Switch's ordering shipped once by mistake and every shoulder fired the wrong key.
constexpr uint64_t NA = 1ull << 0, NB = 1ull << 1, NX = 1ull << 2, NY = 1ull << 3, NLSTICK = 1ull << 4,
                   NRSTICK = 1ull << 5, NL = 1ull << 6, NR = 1ull << 7, NZL = 1ull << 8, NZR = 1ull << 9,
                   NPLUS = 1ull << 10, NMINUS = 1ull << 11, NLEFT = 1ull << 12, NUP = 1ull << 13,
                   NRIGHT = 1ull << 14, NDOWN = 1ull << 15;

// Settings -> Touch, mirrored into mhr.ini by the shell (touch_*): these used to feed only the ArkUI canvas pad,
// which is gone whenever this overlay draws. Values are refreshed from the ini at most twice a second.
struct PadCfg {
    std::atomic<float> opacity{0.70f};        // touch_opacity   20..100 %
    std::atomic<float> scale{1.0f};           // touch_scale     60..160 %
    std::atomic<float> deadzone{0.08f};       // touch_deadzone  0..30 %
    std::atomic<float> sprint_dist{1.60f};    // touch_sprint_dist 110..240 % -> 1.10..2.40
    std::atomic<float> wire_lead{70.f};       // touch_wire_lead 0..180 ms
    std::atomic<bool> show_dpad{true};        // touch_show_dpad
    std::atomic<bool> floating{false};        // touch_floating
    std::atomic<bool> stick_tap{true};        // touch_stick_tap
    std::atomic<bool> slide{true};            // touch_slide
    std::atomic<bool> sprint{true};           // touch_sprint
    std::atomic<bool> runlock{true};          // touch_runlock
    std::atomic<bool> auto_run{false};        // touch_auto_run
    std::atomic<bool> auto_zr{false};         // touch_auto_zr
    std::atomic<int> button_drag{0};          // touch_button_drag: 0 超范围划动组合键 1 按住拖动转镜头 2 关闭
    std::atomic<int> combo_window_ms{300};    // touch_combo_window: swipe-combo tolerance (strict/standard/lenient)
    std::atomic<int> button_icons{0};         // touch_button_icons: 0 vector glyph, 1 letter badge
    std::atomic<bool> combo_simultaneous{false}; // touch_combo_simultaneous: k1+k2 together (lead ignored)
    std::atomic<bool> combo_ring{true};       // touch_combo_ring: cyan range circle around swipe-bound buttons
    std::atomic<bool> wire{false};            // touch_wire
};
PadCfg g_cfg;
std::atomic<unsigned> g_game_state{0};  // rise_touch::State bits, pushed from the shell
std::atomic<float> g_hud_dx{0.f}, g_hud_dy{0.f};  // item bar HUD offset -> shell hudPosition
std::atomic<bool> g_hud_dirty{false};
float g_alpha = 1.f;  // opacity multiplier used by fade() while drawing the controls

enum Ctl {
    C_LSTICK, C_A, C_X, C_DODGE, C_GUARD, C_ZR, C_ZL, C_L, C_MENU, C_MAP, C_SETTINGS, C_SHEATHE, C_CAMUP,
    C_RSTICK, C_DPAD, C_HMINUS, C_COUNT
};

enum Icon { I_STICK, I_ATTACK, I_DODGE, I_SHIELD, I_BURST, I_TARGET, I_CAMERA, I_MENU, I_MAP, I_GEAR, I_SHEATHE };

struct Def {
    const char* key;
    const char* name;
    Icon icon;
    const char* letter;
    uint64_t buttons;
    bool right;   // placed from the screen's right edge, else from the left
    float x, y, r;
};

// MHGU-XX's places, with MHRise's control set: the stick bottom-left, the right thumb's arc of A/X/B, guard and
// triggers around it, the menus in a column at the left edge.
const Def DEFS[C_COUNT] = {
    // MHGU-Xth's universal-layout defaults (runtime/touch.cpp DEFS + config.c defaults), mapped to MHRise's
    // control set. Default visible: attacks, dodge, guard, sheathe, +, D-pad, stick, settings; ZL/ZR/L/L3/R3/-/
    // right stick are hidden by default, exactly like [Touch] Show* in XTH.
    {"stick", "Left stick", I_STICK, "", 0, false, .290f, .27f, .115f},  // MHGU-XX-Relink default stick
    {"a", "Heavy attack  A", I_ATTACK, "A", NA, true, .160f, .33f, .078f},
    {"x", "Light attack  X", I_ATTACK, "X", NX, true, .340f, .17f, .078f},
    {"dodge", "Dodge  B", I_DODGE, "B", NB, true, .100f, .12f, .056f},
    {"guard", "Aim  R", I_SHIELD, "R", NR, true, .505f, .095f, .058f},
    {"zr", "Special  ZR", I_BURST, "ZR", NZR, true, .075f, .68f, .045f},
    {"zl", "Target  ZL", I_TARGET, "ZL", NZL, true, .190f, .70f, .045f},
    {"l", "Camera  L", I_CAMERA, "L", NL, true, .310f, .64f, .045f},
    {"menu", "Menu  +", I_MENU, "+", NPLUS, false, .065f, .55f, .046f},
    {"map", "Left stick click", I_MAP, "L3", NLSTICK, false, .065f, .43f, .046f},
    {"settings", "Settings", I_GEAR, "SET", 0, false, .065f, .67f, .040f},
    {"sheathe", "Sheathe  Y", I_SHEATHE, "Y", NY, true, .440f, .44f, .046f},
    {"camup", "Right stick click", I_CAMERA, "R3", NRSTICK, true, .075f, .56f, .045f},
    {"rstick", "Right stick", I_STICK, "", 0, true, .155f, .62f, .120f},
    {"dpad", "D-pad", I_MAP, "", 0, false, .330f, .60f, .105f},
    {"minus", "Minus  -", I_MENU, "-", NMINUS, false, .180f, .67f, .046f},
    // No macro/combo keys: MHGU's charge-blade X+A is not an MHRise input, and four unexplained buttons on the
    // pad only confuse. Multi-button presses stay possible via the editor's codes field later if ever needed.
};

// ---- Swipe combos (Settings -> Touch -> 滑动组合): 8 directions per control, several profiles in a file ----
struct ComboBinding {
    int src = -1;        // control index (Ctl) the swipe starts on
    int dir = 0;         // 0 up, 1 up-right, 2 right ... clockwise
    uint64_t k1 = 0, k2 = 0;  // virtual-pad bit masks pressed by the macro
    int lead = 70;       // ms before k2 joins
    int hold = 100;      // ms k1/k2 are held after k2 joins
    bool keep = false;   // keep the base control held (default: release it once the swipe is recognized)
};
struct ComboMacro {
    long start = 0;
    uint64_t k1 = 0, k2 = 0;
    int lead = 70;
    int hold = 100;
    int src = -1;   // control that started the swipe (for the on-pad effect)
    int dir = 0;    // 0 up / 1 right / 2 down / 3 left
};
std::vector<ComboBinding> g_bindings;  // active profile (g_mu)
unsigned char g_dir_mask[C_COUNT] = {}; // bound directions per control (g_mu)
std::vector<ComboMacro> g_macros;       // running macros (g_macro_mu)
std::mutex g_macro_mu;
int g_combo_profile = 0;
// swipe-combo tolerance: touch_combo_window ini (strict 250 / standard 300 / lenient 400 ms)
int swipe_window_ms() { return g_cfg.combo_window_ms.load(); }
constexpr float SWIPE_THRESHOLD_VP = 24.f;

int ctl_of_key(const char* key) {
    for (int i = 0; i < C_COUNT; i++)
        if (strcmp(DEFS[i].key, key) == 0) return i;
    return -1;
}
uint64_t key_mask(const char* key) {
    const int i = ctl_of_key(key);
    return i >= 0 ? DEFS[i].buttons : 0;
}
int ctl_of_buttons(uint64_t buttons) {
    for (int i = 0; i < C_COUNT; i++)
        if (DEFS[i].buttons == buttons) return i;
    return C_A;
}

// ---- shared state -------------------------------------------------------------------------------------------
std::mutex g_mu;
struct Layout {
    float x[C_COUNT], y[C_COUNT], scale[C_COUNT];
    bool shown[C_COUNT];
};
struct PadState {
    Layout layout{};
    bool loaded = false;
    bool visible = true;
    bool editing = false;
    int sel = -1;
    bool grid = true;
    int drag = -1;         // the finger's control being dragged
    float drag_dx = 0, drag_dy = 0;
    bool weapon_menu = false;  // the W: button's list of Town + 14 weapon profiles is open
    bool hud_drag = false;     // the editor's ITEM BAR box is being dragged
    float hud_gx = 0, hud_gy = 0;              // where inside the box the finger took it (px)
    float hud_px = 0, hud_py = 0;              // the finger now
    float hud_box[4] = {0, 0, 0, 0};           // the box (px) when the drag started
    float hud_cx0 = 0, hud_cy0 = 0;            // its centre then
    float hud_dx0 = 0, hud_dy0 = 0;            // the HUD offset then
    float hud_cw = 0, hud_ch = 0, hud_s = 1;   // the HUD canvas size and window px per canvas px
    float hud_off0[2] = {0, 0};                // the HUD offset when the editor opened (Cancel goes back to it)
};
PadState g_pad;
int g_layout_weapon = 0;        // 0 = common/town layout, 1..14 = weapon type+1 (Lua state bits 20..24)
bool g_gamepad_hidden = false;  // a real controller is in hand: draw nothing, take no fingers

// XTH weapon profiles: in a quest the game state carries the weapon type (Lua _playerWeaponType in bits
// 20..24, index 1..14); the touch layout then comes from that weapon's profile file, else the common one.
int active_weapon_profile() {
    const unsigned gs = g_game_state.load(std::memory_order_relaxed);
    const int wt = static_cast<int>((gs >> 20) & 0x1Fu);
    const bool quest_hud = (gs & 2u) != 0;  // HuntHud
    return (quest_hud && wt > 0 && wt <= 14) ? wt : 0;
}
const char* weapon_short(int profile) {
    static const char* const names[15] = {"Town", "GS", "SA", "LS", "LBG", "HBG", "Ham", "GL", "Lnc",
                                          "SnS", "DB", "HH", "CB", "IG", "Bow"};
    return profile > 0 && profile <= 14 ? names[profile] : names[0];
}
const char* const WEAPON_LIST_LABEL[15] = {"Town", "Great Sword", "Switch Axe", "Long Sword", "Light Bowgun",
    "Heavy Bowgun", "Hammer", "Gunlance", "Lance", "Sword&Shield", "Dual Blades", "Hunting Horn",
    "Charge Axe", "Insect Glaive", "Bow"};
constexpr int WEAPON_PROFILES = 15;

std::atomic<uint64_t> g_fingers_down{0};  // bit per control, for the pressed look

// Where a control sits: centre in canvas units (the swapchain's pixels, y down) and its radius.
struct Geo {
    ImVec2 c;
    float r;
};

float g_w = 0, g_h = 0;  // the last drawn extent
// ---- The item bar's position: recorded, not computed ------------------------------------------------------------
// The HUD-layout Lua reads the item slider where the game draws it (canvas units, canvas = the HUD's own size)
// and rewrites <data>/item_bar_pos.txt about four times a second. The editor's ITEM BAR box, its drag and the
// rect the shell hit-tests all go by that record; nothing here knows where the bar is by itself.
std::atomic<float> g_item_x0{0}, g_item_y0{0}, g_item_x1{0}, g_item_y1{0}, g_item_cw{0}, g_item_ch{0};
std::atomic<int64_t> g_item_at{0};    // ms of the last successful read
std::atomic<int64_t> g_item_read{0};  // ms of the last read attempt
int64_t wall_ms() {
    timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}
void refresh_item_box() {
    const int64_t now = wall_ms();
    if (now - g_item_read.load() < 100) return;
    g_item_read.store(now);
    const char* dir = getenv("NIER_INTERNO");
    if (!dir || !*dir) dir = getenv("NIER_DATA");
    if (!dir || !*dir) return;
    const std::string path = std::string(dir) + "/item_bar_pos.txt";
    FILE* f = fopen(path.c_str(), "r");
    if (!f) return;
    char line[160];
    if (fgets(line, sizeof line, f) && strncmp(line, "v1", 2) == 0) {
        float x0, y0, x1, y1, cw, ch;
        if (sscanf(line + 2, "%f %f %f %f %f %f", &x0, &y0, &x1, &y1, &cw, &ch) == 6 &&
            x1 > x0 && y1 > y0 && cw > 0 && ch > 0) {
            g_item_x0.store(x0); g_item_y0.store(y0); g_item_x1.store(x1); g_item_y1.store(y1);
            g_item_cw.store(cw); g_item_ch.store(ch);
            g_item_at.store(now);
        }
    }
    fclose(f);
}
// The record mapped into the window: normalized to the window (0..1), or false while the HUD is not being drawn.
// cw/ch/s optionally return the HUD canvas size and the window pixels per canvas pixel (the drag's units).
bool item_rect_locked(float out[4], float* cw_out = nullptr, float* ch_out = nullptr, float* s_out = nullptr) {
    if (!out || g_w <= 0 || g_h <= 0) return false;
    if (g_pad.hud_drag) {  // while the finger owns the box it rides the finger, not the record
        const float sx = g_pad.hud_px - g_pad.hud_gx - g_pad.hud_cx0;
        const float sy = g_pad.hud_py - g_pad.hud_gy - g_pad.hud_cy0;
        out[0] = (g_pad.hud_box[0] + sx) / g_w; out[1] = (g_pad.hud_box[1] + sy) / g_h;
        out[2] = (g_pad.hud_box[2] + sx) / g_w; out[3] = (g_pad.hud_box[3] + sy) / g_h;
        if (cw_out) *cw_out = g_pad.hud_cw;
        if (ch_out) *ch_out = g_pad.hud_ch;
        if (s_out) *s_out = g_pad.hud_s;
        return true;
    }
    refresh_item_box();
    if (wall_ms() - g_item_at.load() > 3000) return false;  // no fresh record: menus, loading, HUD hidden
    const float cw = g_item_cw.load(), ch = g_item_ch.load();
    if (cw <= 0 || ch <= 0) return false;
    const float sc = std::min(g_w / cw, g_h / ch);
    const float ox = (g_w - cw * sc) * .5f, oy = (g_h - ch * sc) * .5f;
    out[0] = (ox + g_item_x0.load() * sc) / g_w; out[1] = (oy + g_item_y0.load() * sc) / g_h;
    out[2] = (ox + g_item_x1.load() * sc) / g_w; out[3] = (oy + g_item_y1.load() * sc) / g_h;
    if (cw_out) *cw_out = cw;
    if (ch_out) *ch_out = ch;
    if (s_out) *s_out = sc;
    return true;
}
float g_h_ref() { return g_h; }  // swipe reach uses the canvas height (24vp unit)

Layout defaults() {
    Layout l{};
    for (int i = 0; i < C_COUNT; i++) {
        l.x[i] = DEFS[i].x;
        l.y[i] = DEFS[i].y;
        l.scale[i] = 1.f;
        l.shown[i] = true;
    }
    // The gear is this layer's settings entry now (the ArkUI hotzone was removed): tap = shell settings,
    // long press = this layout editor. Drawn with a letter badge; the drawn gear glyph comes later.
    // All controls are visible by default (user request): ZL / ZR / L / L3 / R3 / minus / right stick included.
    return l;
}

std::string layout_path() {
    // The app's working folder, beside mhr.ini (NIER_DATA). Common layout: touch_layout_pad.txt; weapon
    // profiles: touch_layout_pad_w<type>.txt (same # touchpad2 format).
    const char* env = getenv("NIER_DATA");
    std::string dir = (env && *env) ? env : ".";
    if (g_layout_weapon <= 0) return dir + "/touch_layout_pad.txt";
    return dir + "/touch_layout_pad_w" + std::to_string(g_layout_weapon - 1) + ".txt";
}

void load_layout_locked() {
    Layout& l = g_pad.layout;
    l = defaults();
    g_pad.loaded = true;  // a missing profile file simply means defaults for this profile
    FILE* f = fopen(layout_path().c_str(), "r");
    if (!f) return;
    char line[160];
    // Version gate: the first build saved centres as fractions of WIDTH; the layout's real unit is a fraction of
    // HEIGHT from the control's edge. A file without this header is from that build — ignore it entirely.
    if (!fgets(line, sizeof line, f) || strncmp(line, "# touchpad6", 11) != 0) {
        fclose(f);
        return;
    }
    char key[32];
    float x = 0, y = 0, s = 1, on = 1;
    int n = 0;
    while (fgets(line, sizeof line, f)) {
        if (line[0] == '#') continue;
        n = sscanf(line, "%31s %f %f %f %f", key, &x, &y, &s, &on);
        if (n < 4) continue;
        for (int i = 0; i < C_COUNT; i++) {
            if (strcmp(key, DEFS[i].key) != 0) continue;
            if (x > -0.05f && x < 3.0f && y > -0.05f && y < 1.05f) l.x[i] = x, l.y[i] = y;
            if (s >= 0.4f && s <= 2.5f) l.scale[i] = s;
            if (n >= 5) l.shown[i] = on != 0;
            break;
        }
    }
    fclose(f);
    g_pad.loaded = true;
}

void save_layout_locked() {
    const Layout& l = g_pad.layout;
    FILE* f = fopen(layout_path().c_str(), "w");
    if (!f) {
        fprintf(stderr, "[touch] could not save %s\n", layout_path().c_str());
        return;
    }
    fprintf(f, "# touchpad6: name, x (fraction of HEIGHT from the control's edge), y (from bottom), scale, shown\n");
    for (int i = 0; i < C_COUNT; i++)
        fprintf(f, "%s %.4f %.4f %.3f %d\n", DEFS[i].key, l.x[i], l.y[i], l.scale[i], l.shown[i] ? 1 : 0);
    fclose(f);
    fprintf(stderr, "[touch] layout saved (%s)\n", layout_path().c_str());
    nnsdk::diag::touchpad::editor("saved", layout_path().c_str());
}

// The canvas: fractions of the window, y down. A control is placed from the right edge when Def::right (so a
// wider screen grows the dead space in the middle, not the button's distance from the thumb).
// The layout keeps MHGU-XX's unit: a fraction of the screen's HEIGHT, measured from the edge the control belongs
// to (right-hand controls from the right edge) and from the bottom. Scaling by the height is what keeps the whole
// pad's proportions when the screen's aspect changes; the radius scales the same way.
Geo place(const Layout& l, int i, float w, float h) {
    const Def& d = DEFS[i];
    Geo g{};
    g.r = d.r * l.scale[i] * h * g_cfg.scale.load();
    g.c.x = d.right ? w - l.x[i] * h : l.x[i] * h;
    g.c.y = h - l.y[i] * h;
    // Keep a control on screen even with a wild layout file (the editor clamps too, this is the drawing's guard).
    const float m = g.r * .5f;
    g.c.x = std::clamp(g.c.x, m, w - m);
    g.c.y = std::clamp(g.c.y, m, h - m);
    return g;
}

uint64_t dpad_bit(int part) {
    switch (part) {
    case 1: return NUP;
    case 2: return NRIGHT;
    case 3: return NDOWN;
    case 4: return NLEFT;
    default: return 0;
    }
}

// The d-pad's four sectors, as MHGU-XX's dpad_part: the ring's bands, the middle empty.
int dpad_part(Geo g, float x, float y, bool held) {
    const float dx = x - g.c.x, dy = y - g.c.y;
    const float len = std::sqrt(dx * dx + dy * dy);
    if (len < g.r * (held ? .12f : .17f)) return 0;
    float a = std::atan2(dy, dx) * 180.f / PI;  // screen y down: 0 right, 90 down
    if (a < 0) a += 360.f;
    if (a >= 315.f || a < 45.f) return 2;   // right
    if (a < 135.f) return 3;                // down
    if (a < 225.f) return 4;                // left
    return 1;                               // up
}


// The editor's panel: a row of buttons at the top (MHGU-XX's editor_panel), and this port's own labels.
// XTH editor toolbar layout (two rows): scale -, scale +, opacity -, opacity +, grid / hide, defaults, cancel, save.
enum EditBtn { E_SIZE_DOWN, E_SIZE_UP, E_ALPHA_DOWN, E_ALPHA_UP, E_GRID, E_WEAPON, E_HIDE, E_DEFAULT, E_CANCEL, E_SAVE, E_COUNT };
const char* const EDIT_LABEL[E_COUNT] = {"-Size", "+Size", "-Alpha", "+Alpha", "Grid", "W:Town", "Hide", "Defaults", "Cancel", "Save"};
constexpr int EDIT_COLS = 5;

void edit_panel(float w, float h, ImVec2* panel_org, float* panel_h, ImVec2 btn[E_COUNT], ImVec2* btn_sz) {
    const float bh = std::max(28.f, h * .072f);
    const float pad = bh * .30f;
    const float rowgap = bh * .28f;
    const float bw = std::max(96.f, bh * 1.95f);
    const float total = bw * EDIT_COLS + pad * (EDIT_COLS - 1);
    const float x0 = (w - total) * .5f;
    const float y0 = h * .035f;
    for (int i = 0; i < E_COUNT; i++) {
        const int r = i / EDIT_COLS, c = i % EDIT_COLS;
        btn[i] = ImVec2(x0 + c * (bw + pad), y0 + r * (bh + rowgap));
    }
    *panel_org = ImVec2(x0 - pad, y0 - pad);
    *panel_h = bh * 2 + rowgap + pad * 2;
    *btn_sz = ImVec2(bw, bh);
}

// The W: button opens this list (XTH's 武器种类 list instead of a blind cycle): 15 profiles, 3 columns x 5 rows.
void edit_weapon_panel(float w, float h, ImVec2 out[WEAPON_PROFILES], ImVec2* sz) {
    const float bh = std::max(28.f, h * .072f);
    const float pad = bh * .30f;
    const float rowgap = bh * .28f;
    const float bw = std::max(96.f, bh * 1.95f);
    const float ch = bh * .85f;
    const float cgap = ch * .20f;
    const float total = bw * 3 + pad * 2;
    const float x0 = (w - total) * .5f;
    const float y0 = h * .035f + bh * 2 + rowgap + pad * 2 + bh * .20f;
    for (int i = 0; i < WEAPON_PROFILES; i++) {
        const int r = i / 3, c = i % 3;
        out[i] = ImVec2(x0 + c * (bw + pad), y0 + r * (ch + cgap));
    }
    *sz = ImVec2(bw, ch);
}

// ---- drawing ------------------------------------------------------------------------------------------------
// MHGU-XX-Relink's palette and drawing vocabulary (runtime/touch.cpp): bronze ring with a gold rule and four
// studs, dark face with a top highlight, soft drop shadow, a warm glow while pressed, and vector glyphs.
const ImU32 INK = IM_COL32(244, 232, 200, 255), GOLD = IM_COL32(222, 186, 96, 255), BRONZE = IM_COL32(112, 76, 34, 255),
            DEEP = IM_COL32(28, 20, 15, 255), GLOW = IM_COL32(255, 214, 92, 255), RED = IM_COL32(176, 34, 30, 255);
const ImU32 COL_FACE_LIT = IM_COL32(92, 62, 22, 255);
const ImU32 COL_GRID = IM_COL32(255, 255, 255, 40);
const ImU32 WINE = IM_COL32(50, 25, 24, 255), MOSS = IM_COL32(80, 142, 54, 255);
const ImU32 PANEL_LIT = IM_COL32(96, 52, 30, 255);

ImU32 fade(ImU32 c, float a) {
    return (c & 0x00ffffffu) | ((ImU32)std::clamp(((c >> 24) & 0xff) * a * g_alpha, 0.0f, 255.0f) << 24);
}

ImVec2 P(ImVec2 c, float s, float x, float y) { return ImVec2(c.x + x * s, c.y + y * s); }
ImVec2 add(ImVec2 a, ImVec2 b, float k) { return ImVec2(a.x + b.x * k, a.y + b.y * k); }

// ImGui's default font is always there once NewFrame ran, but a backend that failed to build its atlas leaves
// GetFont() null: the discs still draw, the glyphs are skipped, and the overlay never dereferences null.
ImFont* font_or_null() { return ImGui::GetFont(); }

void edit_label(ImDrawList* dl, Geo g, const char* name, float h) {
    ImFont* f = font_or_null();
    if (!f || !name || !*name) return;
    const float fs = std::max(10.f, h * .022f);
    const ImVec2 ts = f->CalcTextSizeA(fs, FLT_MAX, 0, name);
    dl->AddText(f, fs, ImVec2(g.c.x - ts.x * .5f, g.c.y + g.r + h * .006f), fade(INK, .9f), name);
}


void sword_along(ImDrawList* dl, ImVec2 c, ImVec2 u, float len, float bw, float guard, ImU32 col, ImU32 deep, bool fuller) {
    ImVec2 n(-u.y, u.x), base = add(c, u, -.18f * len), tip = add(c, u, .62f * len), sh = add(tip, u, -bw * 1.1f);
    ImVec2 blade[5] = {add(base, n, bw * .5f), add(sh, n, bw * .5f), tip, add(sh, n, -bw * .5f), add(base, n, -bw * .5f)};
    dl->AddConvexPolyFilled(blade, 5, col);
    if (fuller) dl->AddLine(add(base, u, bw * .3f), add(sh, u, -bw * .2f), deep, bw * .22f);
    dl->AddLine(add(base, n, guard * .5f), add(base, n, -guard * .5f), col, bw * .55f);
    ImVec2 grip = add(base, u, -.2f * len);
    dl->AddLine(base, grip, col, bw * .42f);
    dl->AddCircleFilled(add(grip, u, -bw * .2f), bw * .38f, col, 16);
}

// The game's button names, drawn under/inside a disc as vector glyphs (MHGU-XX's icon()).
void icon(ImDrawList* dl, Icon ic, ImVec2 c, float r, ImU32 col, ImU32 deep) {
    const float s = r * .62f;
    switch (ic) {
    case I_ATTACK:
        sword_along(dl, c, ImVec2(.7071f, -.7071f), r * 1.05f, r * .22f, r * .46f, col, deep, true);
        break;
    case I_DODGE: {
        const float ar = .5f * s;
        dl->PathArcTo(ImVec2(c.x + .08f * s, c.y), ar, PI * .85f, PI * 2.35f, 24);
        dl->PathStroke(col, 0, .16f * s);
        const float a = PI * 2.35f;
        const ImVec2 e(c.x + .08f * s + cosf(a) * ar, c.y + sinf(a) * ar);
        dl->AddTriangleFilled(ImVec2(e.x - .26f * s, e.y - .16f * s), ImVec2(e.x + .12f * s, e.y - .3f * s),
                              ImVec2(e.x + .08f * s, e.y + .12f * s), col);
        for (int i = 0; i < 3; i++)
            dl->AddLine(P(c, s, -.95f, -.25f + .25f * i), P(c, s, -.62f, -.25f + .25f * i), col, .09f * s);
        break;
    }
    case I_SHIELD: {
        ImVec2 sh[5] = {P(c, s, -.55f, -.62f), P(c, s, .55f, -.62f), P(c, s, .55f, .05f), P(c, s, 0, .7f), P(c, s, -.55f, .05f)};
        dl->AddConvexPolyFilled(sh, 5, col);
        dl->AddLine(P(c, s, 0, -.45f), P(c, s, 0, .45f), deep, .1f * s);
        dl->AddLine(P(c, s, -.36f, -.12f), P(c, s, .36f, -.12f), deep, .1f * s);
        break;
    }
    case I_BURST: {
        ImVec2 pts[16];
        for (int i = 0; i < 16; i++) {
            const float a = i * PI / 8 - PI / 2, rr = (i % 2 ? .34f : .82f) * s;
            pts[i] = ImVec2(c.x + cosf(a) * rr, c.y + sinf(a) * rr);
        }
        for (int i = 0; i < 16; i += 2) {
            dl->AddTriangleFilled(c, pts[(i + 15) % 16], pts[i], col);
            dl->AddTriangleFilled(c, pts[i], pts[i + 1], col);
        }
        dl->AddCircleFilled(c, .2f * s, deep, 12);
        break;
    }
    case I_TARGET: {
        dl->AddCircle(c, .38f * s, col, 20, .11f * s);
        dl->AddCircleFilled(c, .1f * s, col);
        for (int i = 0; i < 4; i++) {
            const float a = i * PI * .5f;
            dl->AddLine(ImVec2(c.x + cosf(a) * .26f * s, c.y + sinf(a) * .26f * s),
                        ImVec2(c.x + cosf(a) * .52f * s, c.y + sinf(a) * .52f * s), col, .1f * s);
        }
        for (int d = -1; d <= 1; d += 2)
            dl->AddTriangleFilled(P(c, s, .95f * d, 0), P(c, s, .68f * d, -.24f), P(c, s, .68f * d, .24f), col);
        break;
    }
    case I_CAMERA: {
        dl->AddRectFilled(P(c, s, -.66f, -.36f), P(c, s, .66f, .44f), col, .12f * s);
        dl->AddRectFilled(P(c, s, -.24f, -.54f), P(c, s, .24f, -.3f), col, .06f * s);
        dl->AddCircleFilled(P(c, s, 0, .05f), .27f * s, deep, 18);
        dl->AddCircleFilled(P(c, s, 0, .05f), .15f * s, col, 14);
        break;
    }
    case I_MENU:
        for (int i = -1; i <= 1; i++)
            dl->AddRectFilled(P(c, s, -.55f, i * .38f - .08f), P(c, s, .55f, i * .38f + .08f), col, .05f * s);
        break;
    case I_MAP: {
        ImVec2 m[6] = {P(c, s, -.7f, -.45f), P(c, s, -.24f, -.6f), P(c, s, .24f, -.45f), P(c, s, .7f, -.6f),
                       P(c, s, .7f, .5f), P(c, s, -.7f, .62f)};
        dl->AddConvexPolyFilled(m, 6, col);
        dl->AddLine(P(c, s, -.24f, -.6f), P(c, s, -.24f, .52f), deep, .07f * s);
        dl->AddLine(P(c, s, .24f, -.45f), P(c, s, .24f, .62f), deep, .07f * s);
        dl->AddCircleFilled(P(c, s, .45f, -.05f), .1f * s, RED);
        break;
    }
    case I_SHEATHE: {
        ImVec2 sc[4] = {P(c, s, -.22f, -.08f), P(c, s, .22f, -.08f), P(c, s, .16f, .82f), P(c, s, -.16f, .82f)};
        dl->AddConvexPolyFilled(sc, 4, col);
        dl->AddLine(P(c, s, -.3f, .12f), P(c, s, .3f, .12f), deep, .07f * s);
        dl->AddRectFilled(P(c, s, -.42f, -.26f), P(c, s, .42f, -.14f), col, .04f * s);
        dl->AddRectFilled(P(c, s, -.07f, -.62f), P(c, s, .07f, -.26f), col);
        dl->AddCircleFilled(P(c, s, 0, -.68f), .1f * s, col, 14);
        for (int d = -1; d <= 1; d += 2)
            dl->AddTriangleFilled(P(c, s, .62f * d, .38f), P(c, s, .44f * d, .1f), P(c, s, .8f * d, .1f), col);
        break;
    }
    case I_GEAR:
        dl->AddCircleFilled(c, .5f * s, col, 24);
        for (int i = 0; i < 8; i++) {
            const float a = i * PI * .25f;
            dl->AddLine(ImVec2(c.x + cosf(a) * .4f * s, c.y + sinf(a) * .4f * s),
                        ImVec2(c.x + cosf(a) * .72f * s, c.y + sinf(a) * .72f * s), col, .24f * s);
        }
        dl->AddCircleFilled(c, .22f * s, deep, 16);
        break;
    default:
        break;
    }
}

// MHGU-XX's button badge: a small dark disc with a gold rim and the game's letter.
void badge(ImDrawList* dl, ImVec2 b, float br, const char* letter, float a) {
    if (!letter || !*letter) return;
    dl->AddCircleFilled(b, br, fade(IM_COL32(18, 12, 9, 255), a), 20);
    dl->AddCircle(b, br, fade(GOLD, a), 20, br * .14f);
    ImFont* font = font_or_null();
    if (!font) return;
    const float fs = br * (strlen(letter) > 1 ? 1.0f : 1.3f);
    const ImVec2 ts = font->CalcTextSizeA(fs, FLT_MAX, 0, letter);
    dl->AddText(font, fs, ImVec2(b.x - ts.x * .5f, b.y - ts.y * .52f), fade(INK, a), letter);
}

// MHGU-XX's disc: soft shadow, bronze ring with a gold rule and four studs, dark face, top highlight; lit, it glows.
void disc(ImDrawList* dl, ImVec2 c, float r, bool lit, Icon ic, const char* letter, bool selected, float a = 1.f,
          bool letter_only = false) {
    dl->AddCircleFilled(ImVec2(c.x, c.y + r * .07f), r * 1.05f, fade(IM_COL32(0, 0, 0, 120), a), 40);
    dl->AddCircleFilled(c, r, fade(BRONZE, a * .95f), 40);
    dl->AddCircle(c, r * .91f, fade(GOLD, a), 40, r * .06f);
    dl->AddCircleFilled(c, r * .84f, fade(lit ? COL_FACE_LIT : DEEP, a * (lit ? .92f : .72f)), 40);
    dl->AddCircleFilled(ImVec2(c.x, c.y - r * .2f), r * .6f, fade(IM_COL32(255, 240, 210, 255), a * .05f), 32);
    for (int i = 0; i < 4; i++) {
        const float an = PI * .25f + i * PI * .5f, sr = r * .955f;
        const ImVec2 p(c.x + cosf(an) * sr, c.y + sinf(an) * sr);
        const float d = r * .07f;
        ImVec2 q[4] = {ImVec2(p.x, p.y - d), ImVec2(p.x + d, p.y), ImVec2(p.x, p.y + d), ImVec2(p.x - d, p.y)};
        dl->AddConvexPolyFilled(q, 4, fade(GOLD, a));
    }
    if (lit) {
        dl->AddCircle(c, r * 1.1f, fade(GLOW, a * .7f), 40, r * .08f);
        dl->AddCircle(c, r * 1.2f, fade(GLOW, a * .25f), 40, r * .06f);
    }
    if (letter_only && letter && *letter) {  // 触控按键图标 = 字母: big letter instead of the vector glyph + corner badge
        ImFont* f = font_or_null();
        if (f) {
            const float fs = r * .82f;
            const ImVec2 ts = f->CalcTextSizeA(fs, FLT_MAX, 0, letter);
            dl->AddText(f, fs, ImVec2(c.x - ts.x * .5f, c.y - ts.y * .52f), fade(lit ? GLOW : INK, a), letter);
        }
    } else {
        icon(dl, ic, c, r, fade(lit ? GLOW : INK, a), fade(DEEP, a));
        if (letter && *letter) badge(dl, ImVec2(c.x + r * .66f, c.y + r * .66f), r * .30f, letter, a);
    }
    if (selected) {
        dl->AddCircle(c, r * 1.16f, fade(GLOW, a), 40, r * .05f);
        dl->AddCircle(c, r * 1.3f, fade(GLOW, a * .45f), 40, r * .04f);
    }
}

void stick_body(ImDrawList* dl, ImVec2 base, ImVec2 knob, float r, bool on, bool selected, float a = 1.f) {
    dl->AddCircleFilled(base, r, fade(IM_COL32(10, 7, 5, 255), a * (on ? .42f : .26f)), 48);
    dl->AddCircle(base, r, fade(BRONZE, a), 48, r * .07f);
    dl->AddCircle(base, r * .92f, fade(GOLD, a * .85f), 48, r * .03f);
    dl->AddCircleFilled(base, r * .88f, fade(DEEP, a * .55f), 48);
    const float kr = r * .34f;
    disc(dl, knob, kr, on, I_STICK, "", false, a);
    const float d = kr * .32f;
    ImVec2 q[4] = {ImVec2(knob.x, knob.y - d), ImVec2(knob.x + d, knob.y), ImVec2(knob.x, knob.y + d), ImVec2(knob.x - d, knob.y)};
    dl->AddConvexPolyFilled(q, 4, fade(GOLD, a));
    if (selected) dl->AddCircle(base, r * 1.08f, fade(GLOW, a), 48, r * .04f);
}

void dpad_draw(ImDrawList* dl, Geo g, int part, bool selected) {
    ImVec2 c = g.c;
    const float r = g.r;
    dl->AddCircleFilled(ImVec2(c.x, c.y + r * .07f), r * 1.05f, IM_COL32(0, 0, 0, 120), 40);
    dl->AddCircleFilled(c, r, fade(BRONZE, .95f), 40);
    dl->AddCircle(c, r * .91f, fade(GOLD, 1.f), 40, r * .06f);
    dl->AddCircleFilled(c, r * .84f, fade(DEEP, .72f), 40);
    // MHGU-XX's d-pad (runtime/touch.cpp dpad()): a bronze square seat with four rounded arms out of it,
    // dark arm faces (lit sector pressed), the centre disc with a gold diamond, and direction arrows.
    const float hw = r * .3f, len = r * .8f, edge = r * .045f;
    static const float dir[4][2] = {{1, 0}, {-1, 0}, {0, -1}, {0, 1}};  // (right, left, up, down)
    auto arm_rect = [&](const float* d, float from, float to, float wdt, ImU32 col) {
        ImVec2 p0(c.x + d[0] * from - (d[1] != 0 ? wdt : 0), c.y + d[1] * from - (d[0] != 0 ? wdt : 0));
        ImVec2 p1(c.x + d[0] * to + (d[1] != 0 ? wdt : 0), c.y + d[1] * to + (d[0] != 0 ? wdt : 0));
        ImDrawFlags tip = d[0] > 0 ? ImDrawFlags_RoundCornersRight : d[0] < 0 ? ImDrawFlags_RoundCornersLeft
                        : d[1] < 0 ? ImDrawFlags_RoundCornersTop : ImDrawFlags_RoundCornersBottom;
        dl->AddRectFilled(ImVec2(std::min(p0.x, p1.x), std::min(p0.y, p1.y)),
                          ImVec2(std::max(p0.x, p1.x), std::max(p0.y, p1.y)), col, wdt * .3f, tip);
    };
    const ImU32 face = fade(IM_COL32(60, 43, 28, 255), .95f);
    // MHGU-XX's lit sector: the held arm's face brightens, the sector fills with a warm glow,
    // and two gold halo arcs ring the pad.
    const ImU32 pressed = fade(IM_COL32(128, 88, 32, 255), .95f);
    const ImU32 sector = fade(IM_COL32(92, 62, 22, 255), .9f);
    // dir order is (right, left, up, down); dpad_part numbers 1 up, 2 right, 3 down, 4 left.
    static const int pnum[4] = {2, 4, 1, 3};
    const float out = hw + edge;
    for (int i = 0; i < 4; i++) {
        const bool on = part == pnum[i];
        arm_rect(dir[i], out, len + edge, out, fade(BRONZE, 1.f));
        if (on) {  // the sector fill + halo arcs, drawn with the seat so they sit under the arm face
            const float a0 = i == 0 ? -45.f : i == 1 ? 135.f : i == 2 ? 225.f : 45.f;
            dl->PathArcTo(c, r * 1.05f, a0 * PI / 180.f, (a0 + 90.f) * PI / 180.f, 20);
            dl->PathFillConvex(sector);
            dl->AddCircle(c, r * 1.1f, fade(GLOW, .8f), 40, r * .035f);
            dl->AddCircle(c, r * 1.2f, fade(GLOW, .4f), 40, r * .03f);
        }
    }
    dl->AddRectFilled(ImVec2(c.x - out, c.y - out), ImVec2(c.x + out, c.y + out), fade(BRONZE, 1.f));
    for (int i = 0; i < 4; i++) arm_rect(dir[i], hw, len, hw, part == pnum[i] ? pressed : face);
    dl->AddRectFilled(ImVec2(c.x - hw, c.y - hw), ImVec2(c.x + hw, c.y + hw), face);
    dl->AddCircleFilled(c, hw * .68f, fade(DEEP, 1.f), 20);
    const float dmd = hw * .36f;
    ImVec2 q[4] = {ImVec2(c.x, c.y - dmd), ImVec2(c.x + dmd, c.y), ImVec2(c.x, c.y + dmd), ImVec2(c.x - dmd, c.y)};
    dl->AddConvexPolyFilled(q, 4, fade(GOLD, 1.f));
    for (int i = 0; i < 4; i++) {  // the arrows; the held one turns gold and shifts outward
        const bool on = part == pnum[i];
        const float dx = dir[i][0], dy = dir[i][1], px = -dy, py = dx, sw = hw * .62f, at = on ? r * .75f : r * .72f;
        const ImVec2 tip(c.x + dx * at, c.y + dy * at),
            b0(tip.x - dx * sw * 1.25f + px * sw, tip.y - dy * sw * 1.25f + py * sw),
            b1(tip.x - dx * sw * 1.25f - px * sw, tip.y - dy * sw * 1.25f - py * sw);
        dl->AddTriangleFilled(tip, b0, b1, fade(on ? GLOW : INK, 1.f));
    }
    if (selected) {
        dl->AddCircle(c, r * 1.16f, fade(GLOW, 1.f), 40, r * .05f);
        dl->AddCircle(c, r * 1.3f, fade(GLOW, .45f), 40, r * .04f);
    }
}

// MHGU-XX's plate: dark wine body, black rule, red outer lines and moss inner lines.
void plate(ImDrawList* dl, ImVec2 a, ImVec2 b, float line, float alpha, bool lit) {
    dl->AddRectFilled(a, b, fade(lit ? PANEL_LIT : WINE, alpha * .94f));
    dl->AddRect(a, b, fade(IM_COL32(0, 0, 0, 255), alpha), 0, 0, line);
    dl->AddRectFilled(a, ImVec2(b.x, a.y + line), fade(RED, alpha));
    dl->AddRectFilled(ImVec2(a.x, a.y + line), ImVec2(b.x, a.y + line * 1.7f), fade(MOSS, alpha));
    dl->AddRectFilled(ImVec2(a.x, b.y - line * 1.7f), ImVec2(b.x, b.y - line), fade(MOSS, alpha));
    dl->AddRectFilled(ImVec2(a.x, b.y - line), ImVec2(b.x, b.y), fade(RED, alpha));
}

void draw_weapon_menu(ImDrawList* dl, float w, float h) {
    ImVec2 cell[WEAPON_PROFILES], sz;
    edit_weapon_panel(w, h, cell, &sz);
    const float line = std::max(1.5f, h * .004f);
    const float margin = sz.y * .28f;
    plate(dl, ImVec2(cell[0].x - margin, cell[0].y - margin),
          ImVec2(cell[2].x + sz.x + margin, cell[14].y + sz.y + margin), line, 1.f, false);
    ImFont* font = font_or_null();
    for (int i = 0; i < WEAPON_PROFILES; i++) {
        const bool cur = i == g_layout_weapon;
        plate(dl, cell[i], ImVec2(cell[i].x + sz.x, cell[i].y + sz.y), line * .8f, .95f, cur);
        if (!font) continue;
        const float fs = std::max(10.f, sz.y * .38f);
        const ImVec2 ts = font->CalcTextSizeA(fs, FLT_MAX, 0, WEAPON_LIST_LABEL[i]);
        dl->AddText(font, fs, ImVec2(cell[i].x + (sz.x - ts.x) * .5f, cell[i].y + (sz.y - ts.y) * .5f),
                    cur ? GLOW : INK, WEAPON_LIST_LABEL[i]);
    }
}

void draw_editor_panel(ImDrawList* dl, float w, float h, const PadState& s) {
    ImVec2 org, bsz, btn[E_COUNT];
    float ph = 0;
    edit_panel(w, h, &org, &ph, btn, &bsz);
    const float line = std::max(1.5f, h * .004f);
    const float padx = btn[1].x - btn[0].x - bsz.x;
    plate(dl, org, ImVec2(btn[EDIT_COLS - 1].x + bsz.x + padx, org.y + ph), line, 1.f, false);
    for (int i = 0; i < E_COUNT; i++) {
        const bool save = i == E_SAVE;
        plate(dl, btn[i], ImVec2(btn[i].x + bsz.x, btn[i].y + bsz.y), line * .8f, save ? 1.f : .95f, save);
        const char* t = EDIT_LABEL[i];
        if (i == E_GRID && s.grid) t = "Grid*";
        if (i == E_SIZE_UP || i == E_SIZE_DOWN) {
            // The selected control's size, so the row reads without a tooltip.
            if (s.sel >= 0) {
                static char buf[24];
                snprintf(buf, sizeof buf, "%s %d%%", i == E_SIZE_UP ? "+" : "-",
                         static_cast<int>(s.layout.scale[s.sel] * 100.f));
                t = buf;
            }
        } else if (i == E_WEAPON) {
            static char buf[24];
            snprintf(buf, sizeof buf, "W:%s", weapon_short(g_layout_weapon));
            t = buf;
        } else if (i == E_ALPHA_UP || i == E_ALPHA_DOWN) {
            static char buf[24];
            snprintf(buf, sizeof buf, "%s %d%%", i == E_ALPHA_UP ? "+" : "-",
                     static_cast<int>(g_cfg.opacity.load() * 100.f + .5f));
            t = buf;
        }
        ImFont* font = font_or_null();
        if (!font) continue;
        const float sz = std::max(11.f, bsz.y * .42f);
        const ImVec2 ts = font->CalcTextSizeA(sz, FLT_MAX, 0, t);
        dl->AddText(font, sz, ImVec2(btn[i].x + (bsz.x - ts.x) * .5f, btn[i].y + (bsz.y - ts.y) * .5f),
                    save ? GLOW : INK, t);
    }
    ImFont* font = font_or_null();
    if (s.sel >= 0 && font) {
        const char* name = DEFS[s.sel].name;
        const float sz = std::max(11.f, h * .028f);
        const ImVec2 ts = font->CalcTextSizeA(sz, FLT_MAX, 0, name);
        dl->AddText(font, sz, ImVec2((w - ts.x) * .5f, org.y + ph + h * .012f), GLOW, name);
    }
    if (s.weapon_menu) draw_weapon_menu(dl, w, h);
}

// The editor's panel actions, applied under g_mu (finger()'s editing branch and editor_finger() share this).
// The editor's buttons are hit here, so a finger on the panel never reaches the game (nor starts a drag).
int edit_button_at(float px, float py, float w, float h) {
    ImVec2 org, bsz, btn[E_COUNT];
    float ph = 0;
    edit_panel(w, h, &org, &ph, btn, &bsz);
    for (int i = 0; i < E_COUNT; i++)
        if (px >= btn[i].x && px <= btn[i].x + bsz.x && py >= btn[i].y && py <= btn[i].y + bsz.y) return i;
    return -1;
}

// -1 = the weapon list is closed; -2 = it is open and the finger is outside every cell.
int edit_weapon_at(float px, float py, float w, float h) {
    if (!g_pad.weapon_menu) return -1;
    ImVec2 cell[WEAPON_PROFILES], sz;
    edit_weapon_panel(w, h, cell, &sz);
    for (int i = 0; i < WEAPON_PROFILES; i++)
        if (px >= cell[i].x && px <= cell[i].x + sz.x && py >= cell[i].y && py <= cell[i].y + sz.y) return i;
    return -2;
}

// ---- fingers ------------------------------------------------------------------------------------------------
// One finger per control (the stuck-key bug MHGU-XX's TouchKey documents: iterating `touches` makes the first
// finger look lifted whenever a second lands). Each finger keeps its id, the control it holds, and — for the
// stick — where it last was relative to the centre.
struct Finger {
    int32_t id = -1;
    int ctl = -1;
    int part = 0;       // d-pad sector / pill half
    float ox = 0, oy = 0;  // for the stick: the thumb relative to the centre, at this frame
    long t0 = 0;        // ms clock at down (the gear: tap vs long press)
    bool float_stick = false;  // floating left stick spawned by this finger
    float fcx = 0, fcy = 0;    // its centre (canvas px)
    float sx = 0, sy = 0;      // down position, for the tap / stick-tap test
    float px = 0, py = 0;      // current position (canvas px), for the XTH range pointer
    bool moved = false;
    bool gesture_done = false; // swipe-combo gesture already resolved for this finger
    bool suppress = false;     // the base control's bits are dropped (a swipe combo took over)
    uint64_t slide_buttons = 0; // XTH 超范围划动组合键: buttons picked up by sliding onto other controls
    bool adaptive = false;      // RadiusCombo gesture button: origin press is deferred by 200 ms
    int adaptive_choice = 0;    // 0 undecided, 1 hold (origin pressed), 2 slide combo committed before 200 ms
    long adaptive_t0 = 0;       // ms clock at down
    bool slide_active = false;  // hold-and-slide combo currently held
    long slide_step_at = 0;     // last target contact (released after 180 ms idle)
    // XTH-style button drag (latest MHGU-Xth 0.2.9 touch.cpp): holding a button and dragging turns the
    // camera while the button stays pressed. The drag is an angle gesture: the right-stick deflection is
    // derived from the movement speed and fades out in pump() when the thumb stops.
    bool cam = false;
    float cam_dx = 0, cam_dy = 0;   // drag delta (canvas px) at the previous move event
    float cam_vx = 0, cam_vy = 0;   // smoothed right-stick deflection -1..1
    long cam_t = 0;                 // ms clock at the previous move event
};
long ms_now() {
    timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<long>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

// Settings are written by the shell into mhr.ini (touch_*), which is the one channel both sides already use.
// Re-read at most every 250 ms and only when the file changed (stat on the SD is not free).
void refresh_cfg() {
    static long last_check = -1;
    static long long last_stamp = -1;
    const long now = ms_now();
    if (last_check >= 0 && now - last_check < 250) return;
    last_check = now;
    int prof = g_combo_profile;
    const long long st = nnsdk::ini::stamp();
    if (st != last_stamp) {
        last_stamp = st;
        const nnsdk::ini::Values v = nnsdk::ini::read();
        const auto num = [&](const char* k, float def) {
            const auto it = v.find(k);
            return it != v.end() ? strtof(it->second.c_str(), nullptr) : def;
        };
        const auto on = [&](const char* k, bool def) {
            const auto it = v.find(k);
            return it != v.end() ? nnsdk::ini::truthy(it->second) : def;
        };
        g_cfg.opacity.store(std::clamp(num("touch_opacity", 70.f) / 100.f, .05f, 1.f));
        g_cfg.scale.store(std::clamp(num("touch_scale", 100.f) / 100.f, .5f, 2.f));
        g_cfg.deadzone.store(std::clamp(num("touch_deadzone", 8.f) / 100.f, 0.f, .5f));
        g_cfg.sprint_dist.store(std::clamp(num("touch_sprint_dist", 160.f) / 100.f, 1.1f, 2.4f));
        g_cfg.wire_lead.store(std::clamp(num("touch_wire_lead", 70.f), 0.f, 180.f));
        g_cfg.show_dpad.store(on("touch_show_dpad", true));
        g_cfg.floating.store(on("touch_floating", false));
        g_cfg.stick_tap.store(on("touch_stick_tap", true));
        g_cfg.slide.store(on("touch_slide", true));
        g_cfg.sprint.store(on("touch_sprint", true));
        g_cfg.runlock.store(on("touch_runlock", true));
        g_cfg.auto_run.store(on("touch_auto_run", false));
        g_cfg.auto_zr.store(on("touch_auto_zr", false));
        g_cfg.button_drag.store(std::clamp(static_cast<int>(num("touch_button_drag", 0.f)), 0, 2));
        g_cfg.combo_window_ms.store(std::clamp(static_cast<int>(num("touch_combo_window", 300.f)), 150, 600));
        g_cfg.button_icons.store(static_cast<int>(num("touch_button_icons", 0.f)) == 1 ? 1 : 0);
        g_cfg.combo_simultaneous.store(on("touch_combo_simultaneous", false));
        g_cfg.combo_ring.store(on("touch_combo_ring", true));
        g_cfg.wire.store(on("touch_wire", false));
        const int np = static_cast<int>(num("touch_profile", 0.f));
        if (np >= 0 && np != prof) prof = np;
    }
    if (!g_pad.editing) {
        const int want = active_weapon_profile();
        if (want != g_layout_weapon) {
            g_layout_weapon = want;
            load_layout_locked();
        }
    }
    // Swipe-combo file: <NIER_DATA>/touch_combos.txt (written by the shell). Reload on change or profile switch.
    static long long last_combo_stamp = -1;
    const std::string cpath = nnsdk::ini::data_dir() + "/touch_combos.txt";
    struct stat stc{};
    long long cs = -1;
    if (stat(cpath.c_str(), &stc) == 0)
        cs = static_cast<long long>((static_cast<unsigned long long>(stc.st_mtim.tv_sec) * 1000000000ull +
                                     static_cast<unsigned long long>(stc.st_mtim.tv_nsec)) ^
                                    static_cast<unsigned long long>(stc.st_size));
    if (cs != last_combo_stamp || prof != g_combo_profile) {
        last_combo_stamp = cs;
        g_combo_profile = prof;
        g_bindings.clear();
        memset(g_dir_mask, 0, sizeof g_dir_mask);
        if (FILE* f = fopen(cpath.c_str(), "r")) {
            char line[512];
            while (fgets(line, sizeof line, f)) {
                if (line[0] != 'b' || line[1] != ' ') continue;
                int pnum = 0, dir = 0, lead = 70, hold = 100, keep = 0;
                char src[32], k1[32], k2[32];
                const int n = sscanf(line, "b %d %31s %d %31s %31s %d %d %d",
                                     &pnum, src, &dir, k1, k2, &lead, &hold, &keep);
                if (n < 8) continue;
                if (pnum != g_combo_profile) continue;
                const int si = ctl_of_key(src);
                const uint64_t m1 = key_mask(k1), m2 = key_mask(k2);
                if (si < 0 || dir < 0 || dir > 7 || (m1 == 0 && m2 == 0)) continue;
                ComboBinding b;
                b.src = si;
                b.dir = dir;
                b.k1 = m1;
                b.k2 = m2;
                b.lead = std::clamp(lead, 0, 500);
                b.hold = std::clamp(hold, 20, 1000);
                b.keep = keep != 0;
                g_bindings.push_back(b);
                g_dir_mask[si] |= static_cast<unsigned char>(1u << dir);
            }
            fclose(f);
        }
    }
}

// One-shot requests the pad hands to the shell / the draw loop (finger() runs under g_mu, so it cannot call
// edit_begin directly; pump() and the NAPI poll consume these).
std::atomic<int> g_edit_request{0};
std::atomic<int> g_settings_request{0};
std::atomic<int> g_vibrate_request{0};
std::atomic<uint64_t> g_pulse_bits{0};
std::atomic<long> g_pulse_until{0};
std::atomic<long> g_wire_t0{0};
std::atomic<uint64_t> g_wire_key{0};

Finger g_fingers[10];

// What the pad is sending this frame: the buttons the fingers hold, and the two sticks' axes.
struct Out {
    uint64_t buttons = 0;
    float lx = 0, ly = 0, rx = 0, ry = 0;
    bool lstick_touch = false, rstick_touch = false;
};
Out g_out;
std::mutex g_out_mu;

Finger* finger_slot(int32_t id, bool create) {
    for (Finger& f : g_fingers)
        if (f.id == id) return &f;
    if (!create) return nullptr;
    for (Finger& f : g_fingers)
        if (f.id < 0) {
            f = Finger{};
            f.id = id;
            return &f;
        }
    return nullptr;
}

// The control under a finger, in canvas units. The d-pad and the pill report which part, so their bits differ.
// In the editor every control is grabbable — hidden ones too (otherwise Hide makes one unselectable forever) —
// and the d-pad's centre and the pill's off-axis edges grab as well: play needs precise parts, dragging does not.
int hit(const Layout& l, float px, float py, float w, float h, int* part, bool editing) {
    *part = 0;
    // Front to back: the small controls first, so a thumb on the pill's seam does not also grab B behind it.
    static const int order[] = {C_SETTINGS, C_MENU, C_HMINUS, C_MAP, C_X, C_A, C_DODGE, C_GUARD, C_ZR, C_ZL,
                                C_L, C_SHEATHE, C_CAMUP, C_DPAD, C_LSTICK, C_RSTICK};
    for (int c : order) {
        if (!l.shown[c] && !editing) continue;
        if (c == C_DPAD && !editing && !g_cfg.show_dpad.load()) continue;
        const Geo g = place(l, c, w, h);
        const float dx = px - g.c.x, dy = py - g.c.y;
        const float dist2 = dx * dx + dy * dy;
        if (c == C_DPAD) {
            if (dist2 > g.r * g.r) continue;
            *part = dpad_part(g, px, py, false);
            if (*part == 0 && !editing) continue;
            return c;
        }
        if (dist2 <= g.r * g.r * 1.15f) return c;  // a little slop for fast thumbs
    }
    return -1;
}

uint64_t ctl_buttons(int c, int part) {
    if (c == C_DPAD) return dpad_bit(part);
    return DEFS[c].buttons;
}

void stick_axes(float ox, float oy, float r, float* ax, float* ay) {
    if (r <= 0) {
        *ax = *ay = 0;
        return;
    }
    float x = ox / r, y = -oy / r;  // screen y down, the game's y up
    float len = std::sqrt(x * x + y * y);
    if (len > 1.f) {
        x /= len;
        y /= len;
        len = 1.f;
    }
    // Touch dead zone (Settings -> Touch, touch_deadzone): rescale so the edge still reaches 1.
    const float zone = g_cfg.deadzone.load();
    if (zone > 0.f) {
        if (len <= zone) {
            x = 0;
            y = 0;
        } else {
            const float k = (len - zone) / (1.f - zone) / len;
            x *= k;
            y *= k;
        }
    }
    *ax = x;
    *ay = y;
}

void recompute_locked() {
    const Layout& l = g_pad.layout;
    uint64_t bits = 0;
    float lx = 0, ly = 0, rx = 0, ry = 0;
    bool lt = false, rt = false;
    bool cam_any = false;
    float camx = 0, camy = 0;
    float lraw_x = 0, lraw_y = 0;  // left stick raw (units of the stick's base radius), for XTH AutoR
    bool left_found = false;
    for (const Finger& f : g_fingers) {
        if (f.id < 0 || f.ctl < 0) continue;
        if (f.suppress) continue;  // swipe combo took over this finger
        if (f.cam) { cam_any = true; camx += f.cam_vx; camy += f.cam_vy; }  // XTH button-drag camera (base key released)
        // ZL lead combo (touch_wire): the A/X/B controls drive the timed ZL pulse in pump() instead of their bit.
        if (g_cfg.wire.load() && g_dir_mask[f.ctl] == 0 &&
            (f.ctl == C_A || f.ctl == C_X || f.ctl == C_DODGE)) continue;
        if (f.adaptive && f.adaptive_choice == 0) continue;  // XTH adaptive: no origin bit until 200 ms / second key
        bits |= ctl_buttons(f.ctl, f.part) | f.slide_buttons;  // slide combo stays held with the origin
        if (f.ctl == C_LSTICK || f.ctl == C_RSTICK) {
            float ax = 0, ay = 0;
            const Geo g = place(l, f.ctl, g_w, g_h);
            stick_axes(f.ox, f.oy, g.r * .78f, &ax, &ay);
            if (f.ctl == C_LSTICK) {
                lx = ax, ly = ay, lt = true;
                const float rr = g.r * .8f;
                if (rr > 0) {
                    lraw_x = f.ox / rr;
                    lraw_y = -f.oy / rr;
                }
                left_found = true;
            } else {
                rx = ax, ry = ay, rt = true;
            }
        }
    }
    if (cam_any) {
        rx = std::clamp(rx + camx, -1.f, 1.f);
        ry = std::clamp(ry + camy, -1.f, 1.f);
        rt = true;
    }
    // XTH AutoR (latest MHGU-Xth: past 1.60x the stick radius runs, back under 1.45x stops, only with the
    // weapon sheathed): the CanRun bit (4) comes from rise_touch::state() via the Lua game-state sampler,
    // which is set only while isWeaponOn() is false. ZR is never synthesized from stick travel.
    static bool run_hold = false;
    const unsigned gs = g_game_state.load(std::memory_order_relaxed);
    const bool sheathed = (gs & 4u) != 0;
    if (left_found && g_cfg.sprint.load() && sheathed && (bits & NY) == 0) {
        const float th = g_cfg.sprint_dist.load();
        const float travel = lraw_y * 0.8f;
        run_hold = run_hold ? (travel >= th - 0.15f && std::fabs(lraw_x) < lraw_y * 1.75f)
                            : (travel >= th && std::fabs(lraw_x) < lraw_y * 0.80f);
    } else {
        run_hold = false;
    }
    if (run_hold) bits |= NR;
    // Timed L3 / R3 pulse (stick tap).
    if (ms_now() < g_pulse_until.load()) bits |= g_pulse_bits.load();
    std::lock_guard lock(g_out_mu);
    g_out.buttons = bits;
    g_out.lx = lx, g_out.ly = ly, g_out.rx = rx, g_out.ry = ry;
    g_out.lstick_touch = lt, g_out.rstick_touch = rt;
    g_fingers_down.store(bits, std::memory_order_relaxed);
}

void edit_button_apply(int b) {
    if (b != E_WEAPON) g_pad.weapon_menu = false;
    switch (b) {
    case E_SIZE_DOWN:
    case E_SIZE_UP: {
        if (g_pad.sel < 0) break;
        const float d = b == E_SIZE_UP ? .1f : -.1f;
        g_pad.layout.scale[g_pad.sel] = std::clamp(g_pad.layout.scale[g_pad.sel] + d, .5f, 2.5f);
        break;
    }
    case E_ALPHA_DOWN:
    case E_ALPHA_UP: {
        const int op = std::clamp(static_cast<int>(g_cfg.opacity.load() * 100.f + .5f) +
                                  (b == E_ALPHA_UP ? 5 : -5), 20, 100);
        g_cfg.opacity.store(op / 100.f);
        nnsdk::ini::set("touch_opacity", std::to_string(op));
        break;
    }
    case E_WEAPON:
        g_pad.weapon_menu = !g_pad.weapon_menu;  // open the profile list (pick one with edit_weapon_pick)
        break;
    case E_HIDE:
        if (g_pad.sel >= 0) g_pad.layout.shown[g_pad.sel] = !g_pad.layout.shown[g_pad.sel];
        break;
    case E_GRID:
        g_pad.grid = !g_pad.grid;
        break;
    case E_DEFAULT:
        g_pad.layout = defaults();
        g_pad.sel = -1;
        save_layout_locked();
        break;
    case E_CANCEL:
        load_layout_locked();  // discard the drags since the last save
        if (g_pad.hud_drag || g_hud_dx.load() != g_pad.hud_off0[0] || g_hud_dy.load() != g_pad.hud_off0[1]) {
            g_pad.hud_drag = false;
            g_hud_dx.store(g_pad.hud_off0[0]);
            g_hud_dy.store(g_pad.hud_off0[1]);
            g_hud_dirty.store(true);  // the shell applies it to the game again
        }
        g_pad.editing = false;
        g_pad.drag = -1;
        g_pad.weapon_menu = false;
        for (Finger& f : g_fingers) f = Finger{};
        recompute_locked();
        break;
    case E_SAVE:
        save_layout_locked();
        g_pad.editing = false;
        g_pad.drag = -1;
        g_pad.weapon_menu = false;
        for (Finger& f : g_fingers) f = Finger{};
        recompute_locked();
        break;
    default:
        break;
    }
}

void edit_weapon_pick(int wp) {
    if (wp < 0 || wp >= WEAPON_PROFILES) return;
    save_layout_locked();          // persist the profile being left
    g_layout_weapon = wp;
    load_layout_locked();
    g_pad.sel = -1;
    g_pad.drag = -1;
    g_pad.weapon_menu = false;
}

}  // namespace

// ---- public API ---------------------------------------------------------------------------------------------

void draw_dir_hints(ImDrawList* dl, Geo g, unsigned mask) {
    for (int d = 0; d < 8; d++) {
        if (!(mask & (1u << d))) continue;
        const float a = (d * 45.f - 90.f) * PI / 180.f;
        const float cx = g.c.x + std::cos(a) * g.r * 1.16f;
        const float cy = g.c.y + std::sin(a) * g.r * 1.16f;
        const float s = g.r * 0.11f;
        const float nx = -std::sin(a), ny = std::cos(a);
        dl->AddTriangleFilled(ImVec2(cx + std::cos(a) * s * 1.2f, cy + std::sin(a) * s * 1.2f),
                              ImVec2(cx + nx * s, cy + ny * s), ImVec2(cx - nx * s, cy - ny * s),
                              fade(GOLD, .85f));
    }
}

const char* dir_arrow(int d) {
    static const char* const arrows[8] = {"\xE2\x86\x91", "\xE2\x86\x97", "\xE2\x86\x92", "\xE2\x86\x98", "\xE2\x86\x93", "\xE2\x86\x99", "\xE2\x86\x90", "\xE2\x86\x96"};
    return d >= 0 && d < 8 ? arrows[d] : "+";
}

// The binding for a control's swipe direction (0 up .. 7 up-left), if any.
const ComboBinding* binding_of(int src, int dir) {
    for (const ComboBinding& b : g_bindings)
        if (b.src == src && b.dir == dir) return &b;
    return nullptr;
}

// Ghostly combo button badge: dark translucent rounded pill, coloured rim, soft drop shadow, text inside.
// scale 1 = normal; alpha fades the whole thing (fade() also applies the user's overlay opacity).
void combo_badge(ImDrawList* dl, ImVec2 c, const char* text, ImU32 col, float alpha, float scale) {
    ImFont* font = font_or_null();
    if (!font || !text || !*text || alpha <= 0.01f) return;
    const float h = g_h_ref();
    const float fs = std::max(12.f, h * .030f) * scale;
    const ImVec2 ts = font->CalcTextSizeA(fs, FLT_MAX, 0, text);
    const float padx = fs * .55f, pady = fs * .24f;
    const ImVec2 a(c.x - ts.x * .5f - padx, c.y - ts.y * .5f - pady);
    const ImVec2 b(c.x + ts.x * .5f + padx, c.y + ts.y * .5f + pady);
    const float round = fs * .48f;
    dl->AddRectFilled(ImVec2(a.x + fs * .10f, a.y + fs * .16f), ImVec2(b.x + fs * .10f, b.y + fs * .16f),
                      fade(IM_COL32(0, 0, 0, 170), alpha), round);
    dl->AddRectFilled(a, b, fade(IM_COL32(20, 14, 12, 225), alpha * .92f), round);
    dl->AddRect(a, b, fade(col, alpha), round, 0, std::max(1.5f, fs * .095f));
    dl->AddText(font, fs, ImVec2(c.x - ts.x * .5f, c.y - ts.y * .5f),
                fade(IM_COL32(250, 240, 220, 255), alpha), text);
    // soft outer glow (one faint, slightly larger rim) so it reads as a ghost of the combo key
    dl->AddRect(ImVec2(a.x - fs * .06f, a.y - fs * .06f), ImVec2(b.x + fs * .06f, b.y + fs * .06f),
                fade(col, alpha * .22f), round + fs * .05f, 0, std::max(1.f, fs * .07f));
}

// Text for a swipe binding: "ZL+A ↑" / "ZR ↑".
void combo_binding_label(const ComboBinding& b, int dir, char* out, size_t sz) {
    const char* n1 = b.k1 ? DEFS[ctl_of_buttons(b.k1)].letter : "";
    const char* n2 = b.k2 ? DEFS[ctl_of_buttons(b.k2)].letter : "";
    if (b.k1 && b.k2) snprintf(out, sz, "%s+%s %s", n1, n2, dir_arrow(dir));
    else snprintf(out, sz, "%s %s", (b.k1 ? n1 : n2), dir_arrow(dir));
}

// One colour per direction (8): the fired-combo ring/label reuse it.
ImU32 combo_dir_color(int d) {
    static const ImU32 cols[8] = {
        IM_COL32(86, 224, 255, 255),   // 0 up: cyan
        IM_COL32(120, 255, 190, 255),  // 1 up-right: mint
        IM_COL32(255, 214, 92, 255),   // 2 right: gold
        IM_COL32(255, 150, 80, 255),   // 3 down-right: orange
        IM_COL32(196, 130, 255, 255),  // 4 down: violet
        IM_COL32(255, 110, 160, 255),  // 5 down-left: pink
        IM_COL32(122, 226, 120, 255),  // 6 left: green
        IM_COL32(130, 170, 255, 255),  // 7 up-left: blue
    };
    return cols[d & 7];
}

// XTH's range481_gradient: soft gradient annulus (70%..100% of the radius) + one crisp circle.
void draw_range_gradient(ImDrawList* dl, ImVec2 c, float radius, bool selected, float width) {
    if (radius <= 0) return;
    constexpr int sectors = 96, rings = 20;
    const ImVec2 uv = ImGui::GetFontTexUvWhitePixel();
    const unsigned base = dl->_VtxCurrentIdx;
    dl->PrimReserve(rings * sectors * 6, (rings + 1) * sectors);
    for (int ring = 0; ring <= rings; ring++) {
        const float t = float(ring) / rings;
        const float distance = .70f + .30f * t;
        const float strength = t * t * (3.f - 2.f * t);
        const int alpha = int((selected ? 1.f : .65f) * strength * 96.f);
        const ImU32 col = IM_COL32(int(208 - 122 * strength), int(246 - 22 * strength), 255, alpha);
        for (int j = 0; j < sectors; j++) {
            const float a = 6.28318530718f * j / sectors;
            dl->PrimWriteVtx(ImVec2(c.x + cosf(a) * radius * distance, c.y + sinf(a) * radius * distance), uv, col);
        }
    }
    for (int ring = 0; ring < rings; ring++)
        for (int j = 0; j < sectors; j++) {
            const unsigned a = base + ring * sectors + j, b = base + ring * sectors + (j + 1) % sectors;
            const unsigned d = a + sectors, e = b + sectors;
            dl->PrimWriteIdx(a); dl->PrimWriteIdx(b); dl->PrimWriteIdx(d);
            dl->PrimWriteIdx(b); dl->PrimWriteIdx(e); dl->PrimWriteIdx(d);
        }
    dl->AddCircle(c, radius, IM_COL32(86, 224, 255, selected ? 235 : 150), 96, width);
}

// Holding a swipe-bound control: XTH draws the gradient range ring, plus a gold circle at the finger's
// current distance (the radial gauge), so the player sees how far out the swipe has gone.
void draw_swipe_anim(ImDrawList* dl, Geo g, int ctl, long now) {
    unsigned mask = g_dir_mask[ctl];
    if (!mask || g_pad.editing) return;
    const float reach = std::max(g.r * 1.15f, g_h_ref() * (SWIPE_THRESHOLD_VP / 352.f));
    const float line = std::max(1.5f, g_h_ref() * .004f);
    if (g_cfg.combo_ring.load()) draw_range_gradient(dl, g.c, reach, true, line);
    // Which direction is the finger on this control pointing at right now (if any)?
    int active_dir = -1;
    const Finger* active_f = nullptr;
    for (const Finger& f : g_fingers) {
        if (f.id < 0 || f.ctl != ctl) continue;
        const float fx = f.px - g.c.x, fy = f.py - g.c.y;
        const float d = std::hypot(fx, fy);
        if (d < std::max(g.r * .30f, g_h_ref() * (SWIPE_THRESHOLD_VP / 352.f) * .45f)) continue;
        float ang = std::atan2(fy, fx) * 180.f / PI;
        int dir = static_cast<int>(std::lround((ang + 90.f) / 45.f));
        dir = ((dir % 8) + 8) % 8;
        if (mask & (1u << dir)) { active_dir = dir; active_f = &f; break; }
    }
    // 45-degree sector fans for every bound direction; the active one glows, its rim/edges get crisp lines
    for (int d = 0; d < 8; d++) {
        if (!(mask & (1u << d))) continue;
        const float a0 = (d * 45.f - 90.f - 22.5f) * PI / 180.f, a1 = a0 + 45.f * PI / 180.f;
        const float breathe = .5f + .5f * std::sin((now % 900) / 900.f * 2.f * PI + d);
        const bool active = (d == active_dir);
        const ImU32 col = combo_dir_color(d);
        dl->PathClear();
        // donut-like wedge: start a bit outside the rim so the key face stays readable
        const float r0 = g.r * .70f;
        dl->PathLineTo(ImVec2(g.c.x + std::cos(a0) * r0, g.c.y + std::sin(a0) * r0));
        for (int k = 0; k <= 8; k++) {
            const float ang = a0 + (a1 - a0) * k / 8.f;
            dl->PathLineTo(ImVec2(g.c.x + std::cos(ang) * reach, g.c.y + std::sin(ang) * reach));
        }
        dl->PathLineTo(ImVec2(g.c.x + std::cos(a1) * r0, g.c.y + std::sin(a1) * r0));
        dl->PathFillConvex(fade(col, active ? (.30f + .12f * breathe) : (.07f + .05f * breathe)));
        if (active) {
            // bright outer arc + two radial edges from the rim out to the reach
            dl->PathClear();
            for (int k = 0; k <= 10; k++) {
                const float ang = a0 + (a1 - a0) * k / 10.f;
                dl->PathLineTo(ImVec2(g.c.x + std::cos(ang) * reach, g.c.y + std::sin(ang) * reach));
            }
            dl->PathStroke(fade(col, .85f), false, line * 1.6f);
            dl->AddLine(ImVec2(g.c.x + std::cos(a0) * r0, g.c.y + std::sin(a0) * r0),
                        ImVec2(g.c.x + std::cos(a0) * reach, g.c.y + std::sin(a0) * reach),
                        fade(col, .55f), line * 1.1f);
            dl->AddLine(ImVec2(g.c.x + std::cos(a1) * r0, g.c.y + std::sin(a1) * r0),
                        ImVec2(g.c.x + std::cos(a1) * reach, g.c.y + std::sin(a1) * reach),
                        fade(col, .55f), line * 1.1f);
        }
        // arrow glyph at the sector's mid-angle, near its rim (dim; bright when active)
        ImFont* font = font_or_null();
        if (font) {
            const char* arrow = dir_arrow(d);
            const float fs = std::max(11.f, g_h_ref() * .028f);
            const float am = (a0 + a1) * .5f;
            const float rr = reach * .82f;
            const ImVec2 ts = font->CalcTextSizeA(fs, FLT_MAX, 0, arrow);
            dl->AddText(font, fs, ImVec2(g.c.x + std::cos(am) * rr - ts.x * .5f,
                                        g.c.y + std::sin(am) * rr - ts.y * .5f),
                        fade(col, active ? 1.f : .55f), arrow);
        }
    }
    // gold pointer at the finger's current radius (clamped to the range)
    for (const Finger& f : g_fingers) {
        if (f.id < 0 || f.ctl != ctl) continue;
        const float d = std::hypot(f.px - g.c.x, f.py - g.c.y);
        if (d > g.r * 1.02f)
            dl->AddCircle(g.c, std::min(d, reach), IM_COL32(245, 190, 80, 235), 64, line * 1.4f);
    }
    // ghost combo badge for the active direction: "ZL+A ↑" / "ZR ↑" floating just beyond the fan rim
    if (active_dir >= 0 && active_f) {
        const ComboBinding* b = binding_of(ctl, active_dir);
        if (b) {
            char text[96];
            combo_binding_label(*b, active_dir, text, sizeof text);
            const float ang = (active_dir * 45.f - 90.f) * PI / 180.f;
            const float ux = std::cos(ang), uy = std::sin(ang);
            const float d = std::hypot(active_f->px - g.c.x, active_f->py - g.c.y);
            const float prog = std::clamp(d / reach, 0.f, 1.f);
            const float breathe = .5f + .5f * std::sin((now % 620) / 620.f * 2.f * PI);
            // outer rim position, then a little further out in the swipe direction; badge fades in with progress
            const ImVec2 c(g.c.x + ux * (reach + g_h_ref() * .040f),
                           g.c.y + uy * (reach + g_h_ref() * .040f));
            combo_badge(dl, c, text, combo_dir_color(active_dir),
                        .55f + .30f * prog + .10f * breathe, .82f + .20f * prog);
        }
    }
}

// XTH drawArc543: cyan gradient fan (bright at the outer rim, fading inward) that sweeps out over 150 ms
// after a swipe fires and is gone by 300 ms.
void draw_arc_fan(ImDrawList* dl, ImVec2 c, float radius, int dir, float fraction, float fade01) {
    if (fraction <= 0 || fade01 <= 0 || radius <= 0) return;
    const float mid = (dir * 45.f - 90.f) * PI / 180.f;
    const float half = 22.5f * PI / 180.f;
    const float start = mid - half;
    const float end = start + 2.f * half * std::clamp(fraction, 0.f, 1.f);
    constexpr int rings = 16, segments = 24;
    static const int alphaRef[17] = {244, 210, 180, 152, 128, 106, 86, 70, 55, 43, 33, 25, 18, 12, 8, 4, 0};
    const ImVec2 uv = ImGui::GetFontTexUvWhitePixel();
    const unsigned base = dl->_VtxCurrentIdx;
    dl->PrimReserve(rings * segments * 6, (rings + 1) * (segments + 1));
    for (int k = 0; k <= segments; k++) {
        const float angle = start + (end - start) * k / segments;
        const float dx = std::cos(angle) * radius, dy = std::sin(angle) * radius;
        for (int i = 0; i <= rings; i++) {
            const float ratio = 1.f - .435f * i / rings;
            const int alpha = int(alphaRef[i] * fade01);
            dl->PrimWriteVtx(ImVec2(c.x + dx * ratio, c.y + dy * ratio), uv, IM_COL32(86, 224, 255, alpha));
            if (k && i) {
                const unsigned d = base + k * (rings + 1) + i, b = d - 1, cc = d - rings - 1, a = cc - 1;
                dl->PrimWriteIdx(a); dl->PrimWriteIdx(b); dl->PrimWriteIdx(cc);
                dl->PrimWriteIdx(cc); dl->PrimWriteIdx(b); dl->PrimWriteIdx(d);
            }
        }
    }
}

// A fired swipe combo: expanding ring + XTH cyan gradient fan + ghost "ZL+A ↑" badge at the origin control.
void draw_combo_effect(ImDrawList* dl, float w, float h, long now) {
    std::lock_guard ml(g_macro_mu);
    const float line = std::max(1.5f, h * .0045f);
    for (const ComboMacro& m : g_macros) {
        if (m.src < 0 || m.src >= C_COUNT) continue;
        const long dt = now - m.start;
        const int life = std::max(m.lead + m.hold, 1);
        const float t = std::clamp(dt / static_cast<float>(life), 0.f, 1.f);
        const Geo g = place(g_pad.layout, m.src, w, h);
        // XTH effect: a cyan gradient fan sweeps out along the swipe direction over 150 ms, gone by 300 ms.
        constexpr long ARC_MS = 300;
        if (dt < ARC_MS) {
            const float fr = std::min(1.f, dt / 150.f);
            const float fade01 = 1.f - dt / static_cast<float>(ARC_MS);
            draw_arc_fan(dl, g.c, std::max(g.r * 1.15f, h * (SWIPE_THRESHOLD_VP / 352.f)), m.dir & 7, fr, fade01);
        }
        // expanding ring pulse in the direction colour
        const float ringR = g.r * (1.15f + .75f * t);
        dl->AddCircle(g.c, ringR, fade(combo_dir_color(m.dir & 7), (1.f - t) * .65f), 48, line * 1.5f);
        // ghost combo badge ("ZL+A ↑") pops in above the origin control and fades out near the end
        char label[96];
        const char* n1 = m.k1 ? DEFS[ctl_of_buttons(m.k1)].letter : "";
        const char* n2 = m.k2 ? DEFS[ctl_of_buttons(m.k2)].letter : "";
        if (m.k1 && m.k2) snprintf(label, sizeof label, "%s+%s %s", n1, n2, dir_arrow(m.dir));
        else snprintf(label, sizeof label, "%s %s", (m.k1 ? n1 : n2), dir_arrow(m.dir));
        const float pop = dt < 120 ? (.78f + .22f * (dt / 120.f)) : 1.f;
        const float outA = 1.f - std::max(0.f, (t - .55f) / .45f);
        const float breathe = .5f + .5f * std::sin((now % 500) / 500.f * 2.f * PI);
        const ImVec2 bp(g.c.x, g.c.y - g.r - h * (.055f + .025f * t));
        combo_badge(dl, bp, label, combo_dir_color(m.dir & 7), outA * (.88f + .12f * breathe), pop);
    }
}

// Finger A slid onto finger B's control: draw the held combination ("A+X") as a ghost badge at the midpoint
// between the two controls, a pulsing connector and rings on both keys.
void draw_slide_combo(ImDrawList* dl, float w, float h, long now) {
    ImFont* font = font_or_null();
    const float line = std::max(1.5f, h * .0045f);
    for (const Finger& f : g_fingers) {
        if (f.id < 0 || f.ctl < 0 || f.ctl >= C_COUNT || !f.slide_buttons || !f.slide_active) continue;
        int tgt = -1;
        for (int i = 0; i < C_COUNT; i++) {
            if (i == f.ctl || i == C_SETTINGS || i == C_DPAD || i == C_LSTICK || i == C_RSTICK) continue;
            const uint64_t b = DEFS[i].buttons;
            if (!b || (b & (b - 1)) != 0) continue;  // single-button controls only
            if ((f.slide_buttons & b) == b) { tgt = i; break; }
        }
        if (tgt < 0) continue;
        const Geo s = place(g_pad.layout, f.ctl, w, h);
        const Geo d = place(g_pad.layout, tgt, w, h);
        const float pulse = .5f + .5f * std::sin((now % 800) / 800.f * 2.f * PI);
        const ImU32 col = IM_COL32(255, 214, 92, 255);
        dl->AddCircle(s.c, s.r * (1.06f + .07f * pulse), fade(col, .55f + .25f * pulse), 48, line * 1.3f);
        dl->AddCircle(d.c, d.r * (1.12f + .09f * pulse), fade(col, .72f + .22f * pulse), 48, line * 1.7f);
        // dotted-chain connector from the origin control to the target control
        constexpr int N = 16;
        for (int k = 0; k < N; k++) {
            const float t0 = (k + .08f * pulse) / N, t1 = t0 + .55f / N;
            const ImVec2 a(s.c.x + (d.c.x - s.c.x) * t0, s.c.y + (d.c.y - s.c.y) * t0);
            const ImVec2 b(s.c.x + (d.c.x - s.c.x) * t1, s.c.y + (d.c.y - s.c.y) * t1);
            dl->AddLine(a, b, fade(IM_COL32(255, 214, 92, 255), .30f + .35f * pulse), line * 1.2f);
        }
        if (font) {
            const char* n1 = DEFS[f.ctl].letter ? DEFS[f.ctl].letter : "";
            const char* n2 = DEFS[tgt].letter ? DEFS[tgt].letter : "";
            char label[64];
            snprintf(label, sizeof label, "%s+%s", n1, n2);
            const ImVec2 mid((s.c.x + d.c.x) * .5f, (s.c.y + d.c.y) * .5f - h * .045f);
            combo_badge(dl, mid, label, col, .85f + .12f * pulse, .95f + .06f * pulse);
        }
    }
}

void draw(float w, float h) {
    std::lock_guard lock(g_mu);
    if (!g_pad.loaded) load_layout_locked();
    if (w <= 0 || h <= 0) return;
    g_w = w;
    g_h = h;
    refresh_cfg();
    g_alpha = g_pad.editing ? 1.f : g_cfg.opacity.load();
    // While hidden the gear has to stay: MHGU-XX keeps it alone on screen (touch_drawn: g_gear_only).
    // A gamepad in hand hides even the gear (MHGU-XX's TOUCH_AUTO with a controller connected).
    if (g_gamepad_hidden && !g_pad.editing) { g_alpha = 1.f; return; }
    const bool all = g_pad.visible;
    if (!all && !g_pad.editing) {
        const Geo g = place(g_pad.layout, C_SETTINGS, w, h);
        disc(ImGui::GetBackgroundDrawList(), g.c, g.r, false, I_GEAR, "", false);
        g_alpha = 1.f;
        return;
    }
    ImDrawList* dl = ImGui::GetBackgroundDrawList();
    if (g_pad.editing && g_pad.grid) {  // the grid MHGU-XX shows while editing
        for (int i = 1; i < 20; i++) {
            const float x = w * i / 20.f;
            dl->AddLine(ImVec2(x, 0), ImVec2(x, h), COL_GRID, 1.f);
        }
        for (int i = 1; i < 20; i++) {
            const float y = h * i / 20.f;
            dl->AddLine(ImVec2(0, y), ImVec2(w, y), COL_GRID, 1.f);
        }
    }
    const Layout& l = g_pad.layout;
    Out o;
    {
        std::lock_guard olock(g_out_mu);
        o = g_out;
    }
    // Floating left stick: it replaces the fixed left stick's centre while a finger owns it.
    const Finger* fl = nullptr;
    for (const Finger& f : g_fingers)
        if (f.id >= 0 && f.ctl == C_LSTICK && f.float_stick) fl = &f;
    for (int c = 0; c < C_COUNT; c++) {
        // Editing shows every control (a hidden one at reduced alpha), so it can be found and turned back on.
        if (!l.shown[c] && !g_pad.editing) continue;
        if (c == C_DPAD && !g_pad.editing && !g_cfg.show_dpad.load()) continue;
        Geo g = place(l, c, w, h);
        bool held_here = false;
        for (const Finger& f : g_fingers)
            if (f.id >= 0 && f.ctl == c) { held_here = true; break; }
        if (!g_pad.editing && c != C_LSTICK && c != C_RSTICK && c != C_DPAD && c != C_SETTINGS &&
            g_dir_mask[c] != 0) {
            if (held_here) {
                // 按住时: the bound directions play their own looping animations (per-direction colour/motion).
                if (g_cfg.combo_ring.load()) {
                    const float rr = std::max(g.r * 1.15f, h * (SWIPE_THRESHOLD_VP / 352.f));
                    dl->AddCircle(g.c, rr, fade(IM_COL32(86, 224, 255, 255), .30f), 48, std::max(1.5f, h * .003f));
                }
                draw_swipe_anim(dl, g, c, ms_now());
            } else {
                draw_dir_hints(dl, g, g_dir_mask[c]);
                // 超范围划动蓝圈样式: the swipe range circle around a bound button (XTH RadiusCombo ring).
                if (g_cfg.combo_ring.load()) {
                    const float rr = std::max(g.r * 1.15f, h * (SWIPE_THRESHOLD_VP / 352.f));
                    dl->AddCircle(g.c, rr, fade(IM_COL32(86, 224, 255, 255), .55f), 48, std::max(1.5f, h * .003f));
                }
            }
        }
        if (c == C_LSTICK && fl && !g_pad.editing) {
            g.c.x = fl->fcx;
            g.c.y = fl->fcy;
        }
        if (g.c.x < -g.r || g.c.x > w + g.r || g.c.y < -g.r || g.c.y > h + g.r) continue;
        const bool sel = g_pad.editing && g_pad.sel == c;
        const bool lit = !g_pad.editing && DEFS[c].buttons != 0 && (o.buttons & DEFS[c].buttons) == DEFS[c].buttons;
        const bool dim = !l.shown[c];  // MHGU-XX's a0/3 for a control the layout hides
        if (c == C_LSTICK || c == C_RSTICK) {
            float kx = 0, ky = 0;
            if (lit || (o.lstick_touch && c == C_LSTICK) || (o.rstick_touch && c == C_RSTICK)) {
                kx = (c == C_LSTICK ? o.lx : o.rx) * g.r * .6f;
                ky = -(c == C_LSTICK ? o.ly : o.ry) * g.r * .6f;
            }
            const float a = dim ? .33f : 1.f;
            stick_body(dl, g.c, ImVec2(g.c.x + kx, g.c.y + ky), g.r, lit, sel, a);
            if (g_pad.editing) edit_label(dl, g, DEFS[c].name, h);
            continue;
        }
        if (c == C_DPAD) {
            // the held direction, back from the button bits: 1 up, 2 right, 3 down, 4 left
            const int part = (o.buttons & NUP) ? 1 : (o.buttons & NRIGHT) ? 2
                           : (o.buttons & NDOWN) ? 3 : (o.buttons & NLEFT) ? 4 : 0;
            dpad_draw(dl, g, part, sel);
            if (g_pad.editing) edit_label(dl, g, DEFS[c].name, h);
            continue;
        }
        // == not !=: a combo (A+X) must light only when BOTH are held — with != it lit whenever the player
        // touched any single button one of its bits happened to contain.
        const bool on = !g_pad.editing && (o.buttons & DEFS[c].buttons) == DEFS[c].buttons && DEFS[c].buttons != 0;
        const float a = dim ? .33f : 1.f;
        disc(dl, g.c, g.r, on, DEFS[c].icon, DEFS[c].letter, sel, a, g_cfg.button_icons.load() == 1);
        if (g_pad.editing) edit_label(dl, g, DEFS[c].name, h);
    }
    if (!g_pad.editing) {
        const long tnow = ms_now();
        draw_combo_effect(dl, w, h, tnow);
        draw_slide_combo(dl, w, h, tnow);
    }
    if (g_pad.editing) {
        g_alpha = 1.f;
        {
            // The box sits on the recorded item bar position (item_bar_pos.txt): WYSIWYG, nothing assumed.
            float r[4] = {0, 0, 0, 0};
            if (item_rect_locked(r)) {
                const ImVec2 a(r[0] * w, r[1] * h), b(r[2] * w, r[3] * h);
                const ImVec2 c((a.x + b.x) * .5f, (a.y + b.y) * .5f);
                dl->AddRectFilled(a, b, IM_COL32(86, 224, 255, 36));
                dl->AddRect(a, b, g_pad.hud_drag ? GLOW : IM_COL32(86, 224, 255, 220), 0.f, 0, std::max(2.f, h * .004f));
                ImFont* hf = font_or_null();
                if (hf) {
                    const float fs = std::max(10.f, h * .022f);
                    const ImVec2 ts = hf->CalcTextSizeA(fs, FLT_MAX, 0, "ITEM BAR");
                    dl->AddText(hf, fs, ImVec2(c.x - ts.x * .5f, c.y - ts.y * .5f), IM_COL32(86, 224, 255, 255), "ITEM BAR");
                }
            }
        }
        draw_editor_panel(dl, w, h, g_pad);
    }
    g_alpha = 1.f;
}

bool editor_finger(int32_t id, float x, float y, int state) {
    (void)id;
    std::lock_guard lock(g_mu);
    if (!g_pad.editing) return false;
    const float w = g_w, h = g_h;
    if (w <= 0 || h <= 0) return false;
    const float px = x * w, py = y * h;
    if (state != 1) return true;  // the editor owns every finger while it is open
    const int b = edit_button_at(px, py, w, h);
    if (b >= 0) {
        edit_button_apply(b);
        return true;
    }
    if (g_pad.weapon_menu) {
        const int wp = edit_weapon_at(px, py, w, h);
        if (wp >= 0) edit_weapon_pick(wp);
        else g_pad.weapon_menu = false;
    }
    return true;
}

bool finger(int32_t id, float x, float y, int state) {
    std::lock_guard lock(g_mu);
    if (!g_pad.loaded) load_layout_locked();
    refresh_cfg();
    if (g_gamepad_hidden) return false;  // the controller owns the input; every touch goes to the game
    if (!g_pad.visible && !g_pad.editing) {
        // Only the gear is on screen: it alone can take the finger.
        const Geo g = place(g_pad.layout, C_SETTINGS, g_w, g_h);
        const float px2 = x * g_w, py2 = y * g_h;
        const bool on = state == 1 && g_w > 0 &&
                        (px2 - g.c.x) * (px2 - g.c.x) + (py2 - g.c.y) * (py2 - g.c.y) <= g.r * g.r * 1.15f;
        if (on) {
            Finger* fs = finger_slot(id, true);
            if (fs) {
                fs->ctl = C_SETTINGS;
                fs->t0 = ms_now();
            }
            g_vibrate_request.store(1);
        } else if (state == 0 || state == 2) {
            Finger* fs = finger_slot(id, false);
            if (fs) {
                if (fs->ctl == C_SETTINGS && fs->t0 > 0) {
                    if (ms_now() - fs->t0 >= 800) g_edit_request.store(1);
                    else g_settings_request.store(1);
                    // A gear tap while hidden brings the buttons back too (the shell only re-sends visible on
                    // change, so this local show persists until the next real hide).
                    g_pad.visible = true;
                }
                *fs = Finger{};
                recompute_locked();
            }
        }
        nnsdk::diag::touchpad::finger(on, on ? C_SETTINGS : -1, x, y, state);
        return on;
    }
    const float w = g_w, h = g_h;
    if (w <= 0 || h <= 0) return false;
    const float px = x * w, py = y * h;

    if (g_pad.editing) {  // the editor owns the fingers while it is open
        {
            float r[4] = {0, 0, 0, 0};
            float cw = 0, ch = 0, sc = 1;
            const bool have = item_rect_locked(r, &cw, &ch, &sc);
            const ImVec2 a(r[0] * w, r[1] * h), b(r[2] * w, r[3] * h);
            const float cx = (a.x + b.x) * .5f, cy = (a.y + b.y) * .5f;
            const bool in_box = have && px >= a.x && px <= b.x && py >= a.y && py <= b.y;
            if (state == 1 && in_box) {
                g_pad.hud_drag = true;
                g_pad.hud_gx = px - cx;
                g_pad.hud_gy = py - cy;
                g_pad.hud_px = px;
                g_pad.hud_py = py;
                g_pad.hud_box[0] = a.x; g_pad.hud_box[1] = a.y;
                g_pad.hud_box[2] = b.x; g_pad.hud_box[3] = b.y;
                g_pad.hud_cx0 = cx;
                g_pad.hud_cy0 = cy;
                g_pad.hud_dx0 = g_hud_dx.load();
                g_pad.hud_dy0 = g_hud_dy.load();
                g_pad.hud_cw = cw;
                g_pad.hud_ch = ch;
                g_pad.hud_s = sc;
                Finger* hf2 = finger_slot(id, true);
                if (hf2) hf2->ctl = -2;
                return true;
            }
            if (g_pad.hud_drag && state == 3) {
                // The box rides the finger; the game's bar rides the box, because the HUD offset moves it by
                // offset * canvas. So the drag, in canvas units, is the offset's change from where it started.
                g_pad.hud_px = px;
                g_pad.hud_py = py;
                const float ncx = px - g_pad.hud_gx, ncy = py - g_pad.hud_gy;
                g_hud_dx.store(std::clamp(g_pad.hud_dx0 + (ncx - g_pad.hud_cx0) / (sc * cw), -1.f, 1.f));
                g_hud_dy.store(std::clamp(g_pad.hud_dy0 + (ncy - g_pad.hud_cy0) / (sc * ch), -1.f, 1.f));
                g_hud_dirty.store(true);
                return true;
            }
            if (g_pad.hud_drag && (state == 0 || state == 2)) {
                g_pad.hud_drag = false;
                Finger* hf2 = finger_slot(id, false);
                if (hf2) *hf2 = Finger{};
                return true;
            }
        }
        if (state == 1) {
            const int b = edit_button_at(px, py, w, h);
            if (b >= 0) {  // the panel: Save / Cancel / +/- / Hide / Grid / Defaults
                edit_button_apply(b);
                return true;
            }
            if (g_pad.weapon_menu) {
                const int wp = edit_weapon_at(px, py, w, h);
                if (wp >= 0) {
                    edit_weapon_pick(wp);
                    return true;
                }
                g_pad.weapon_menu = false;  // tap outside the list closes it
            }
        }
        Finger* f = finger_slot(id, state == 1);
        if (state == 1) {
            if (!f) return true;
            int part = 0;
            const int c = hit(g_pad.layout, px, py, w, h, &part, true);
            if (c < 0) { *f = Finger{}; return true; }   // blank space while editing: nothing else reacts
            g_pad.sel = c;
            g_pad.drag = c;
            const Geo g = place(g_pad.layout, c, w, h);
            g_pad.drag_dx = g.c.x - px;
            g_pad.drag_dy = g.c.y - py;
            f->ctl = c;
        } else if (state == 3) {
            if (!f || g_pad.drag < 0) return true;
            const int c = g_pad.drag;
            const float cx = px + g_pad.drag_dx;
            const float cy = py + g_pad.drag_dy;
            // Back into the layout's unit (a fraction of the height, from the control's edge and from the bottom).
            float nx = DEFS[c].right ? (w - cx) / h : cx / h;
            float ny = (h - cy) / h;
            if (g_pad.grid) {  // MHGU-XX's grid: snap to a twentieth of the height
                nx = std::round(nx * 20.f) / 20.f;
                ny = std::round(ny * 20.f) / 20.f;
            }
            // Across the WHOLE screen: a right-edge control may travel past the centre, so its stored x runs to
            // w/h (the far edge), not 1. The old 1.2 clamp pinned every right-hand button to its own half.
            const float xmax = w / h + .05f;
            g_pad.layout.x[c] = std::clamp(nx, 0.f, xmax);
            g_pad.layout.y[c] = std::clamp(ny, 0.f, 1.f);
        } else if (state == 0 || state == 2) {
            if (g_pad.drag >= 0) save_layout_locked();
            g_pad.drag = -1;
            if (f) *f = Finger{};
        }
        return true;
    }

    Finger* f = finger_slot(id, state == 1);
    if (state == 1) {
        if (!f) return false;
        int part = 0;
        int c = hit(g_pad.layout, px, py, w, h, &part, false);
        f->float_stick = false;
        if (c < 0 && g_cfg.floating.load() && px < w * .40f && py > h * .55f) {
            // Floating left stick: the down point becomes the stick's centre.
            c = C_LSTICK;
            f->float_stick = true;
            f->fcx = px;
            f->fcy = py;
        }
        if (c < 0) {
            // No control here: the finger is the shell's again (it hit-tests the item bar and the camera swipe,
            // or hands the touch to the game). Returning true here claimed every touch and the shell's own
            // touch features never saw one.
            *f = Finger{};
            nnsdk::diag::touchpad::finger(false, -1, x, y, state);
            return false;
        }
        f->ctl = c;
        f->part = part;
        f->sx = px;
        f->sy = py;
        f->px = px;
        f->py = py;
        f->moved = false;
        f->gesture_done = false;
        f->suppress = false;
        f->t0 = ms_now();
        nnsdk::diag::touchpad::finger(c >= 0, c, x, y, state);
        if (c == C_LSTICK || c == C_RSTICK) {
            if (f->float_stick) {
                f->ox = 0;
                f->oy = 0;
            } else {
                const Geo g = place(g_pad.layout, c, w, h);
                f->ox = px - g.c.x;
                f->oy = py - g.c.y;
            }
        }
        if (c >= 0 && (DEFS[c].buttons != 0 || c == C_DPAD)) g_vibrate_request.store(1);
        // ZL lead keeps working on A/X/B that have no swipe binding; a swipe-bound control stays a normal key.
        f->adaptive = false;
        f->adaptive_choice = 0;
        f->slide_buttons = 0;
        f->slide_active = false;
        f->slide_step_at = 0;
        if (c >= 0 && DEFS[c].buttons != 0 && c != C_SHEATHE && g_cfg.button_drag.load() == 0 &&
            !(g_cfg.wire.load() && g_dir_mask[c] == 0 && (c == C_A || c == C_X || c == C_DODGE))) {
            f->adaptive = true;      // XTH RadiusCombo: origin held off for 200 ms (or until a second button)
            f->adaptive_t0 = f->t0;
        }
        if (g_cfg.wire.load() && g_dir_mask[c] == 0 && (c == C_A || c == C_X || c == C_DODGE)) {
            g_wire_key.store(DEFS[c].buttons);
            g_wire_t0.store(ms_now());
        }
        recompute_locked();
    } else if (state == 3) {
        if (!f || f->ctl < 0) return false;   // not ours: the shell's touch handler follows this finger
        f->px = px;
        f->py = py;
        // ---- XTH-style button drag (MHGU-Xth 0.2.9): hold a button and drag turns the camera while
        // the button stays held. A short flick inside the combo window in a bound direction still plays the
        // swipe combo; an unbound direction, a control with no bindings, or a drag after the window
        // becomes a camera drag instead.
        if (DEFS[f->ctl].buttons != 0) {
            const long nowms = ms_now();
            const long age = nowms - f->t0;
            const float dx = px - f->sx, dy = py - f->sy;
            const float dist = std::sqrt(dx * dx + dy * dy);
            const bool bound = g_dir_mask[f->ctl] != 0;
            const int drag_mode = g_cfg.button_drag.load();
            // ---- XTH RadiusCombo (default 超范围划动组合键): 按住一个键, 手指滑过范围移到另一个屏上按键 -> 组合键 ----
            // MHGU-Xth's adaptive slide combo: while the finger is down, sliding onto another control adds
            // its buttons to the held combination (hold X and slide onto A -> X+A). The finger's own control
            // stays pressed; the combo follows the finger until it lifts. Buttons that must not start a
            // gesture (gear / d-pad / sticks / Y-sheathe) keep their plain behaviour, as in XTH.
            if (drag_mode == 0 && f->adaptive) {
                const long elapsed = nowms - f->adaptive_t0;
                if (f->adaptive_choice == 0 && elapsed >= 200) f->adaptive_choice = 1;  // hold: origin pressed now
                int tpart = 0;
                const int target = hit(g_pad.layout, px, py, w, h, &tpart, false);
                if (target >= 0 && target != f->ctl && target != C_SETTINGS && target != C_DPAD &&
                    target != C_LSTICK && target != C_RSTICK && DEFS[target].buttons != 0) {
                    const uint64_t add = ctl_buttons(target, tpart);
                    const uint64_t own = DEFS[f->ctl].buttons;
                    if (add != 0 && (add & ~own)) {
                        // second button reached before 200 ms -> release-deferred slide combo (choice 2);
                        // after the hold decision -> hold-and-slide (choice 1) adds it too.
                        if (f->adaptive_choice == 0 && elapsed < 200) f->adaptive_choice = 2;
                        if ((f->slide_buttons | add) != f->slide_buttons) {
                            f->slide_buttons |= add;
                            g_vibrate_request.store(1);
                        }
                        f->slide_active = true;
                        f->slide_step_at = nowms;
                        f->gesture_done = true;  // a slide-combo finger never also starts an 8-way swipe macro
                        recompute_locked();
                        return true;
                    }
                }
            }
            // 0 超范围划动组合键: combo first, past the window = camera; 1 按住拖动转镜头: camera only;
            // 2 关闭: combos only, a button drag never turns the camera (XTH 按键划动 ButtonCamera).
            // XTH RadiusCombo (default 超范围划动组合键): dragging a button triggers ONLY its bound swipe
            // combos; it never turns the camera (that is the separate 拖动转镜头 / CameraDrag mode).
            if (drag_mode == 0 && !f->gesture_done && bound && age <= swipe_window_ms() &&
                dist >= h * (SWIPE_THRESHOLD_VP / 352.f)) {
                f->gesture_done = true;
                const float ang = std::atan2(dy, dx) * 180.f / PI;
                int dir = static_cast<int>(std::lround((ang + 90.f) / 45.f));
                dir = ((dir % 8) + 8) % 8;
                const ComboBinding* hit = nullptr;
                for (const ComboBinding& b : g_bindings)
                    if (b.src == f->ctl && b.dir == dir) { hit = &b; break; }
                if (hit) {
                    {
                        std::lock_guard ml(g_macro_mu);
                        if (g_macros.size() < 16) {
                            ComboMacro m;
                            m.start = ms_now();
                            m.k1 = hit->k1;
                            m.k2 = hit->k2;
                            m.lead = hit->lead;
                                m.hold = hit->hold;
                                m.src = f->ctl;
                                m.dir = dir;
                            g_macros.push_back(m);
                        }
                    }
                    if (!hit->keep) f->suppress = true;
                    g_vibrate_request.store(1);
                    recompute_locked();
                    return true;
                }
            }
            if (drag_mode == 1 && !f->suppress && !f->cam && dist >= h * 0.03f) {
                f->cam = true;
                f->gesture_done = true;
                f->cam_dx = dx; f->cam_dy = dy;
                f->cam_vx = 0; f->cam_vy = 0;
                f->cam_t = nowms;
            }
            if (f->cam) {
                const long dt = std::clamp(nowms - f->cam_t, 1L, 50L);
                const float mdx = dx - f->cam_dx, mdy = dy - f->cam_dy;
                const float nvx = std::clamp(mdx / static_cast<float>(dt) * 0.9f, -1.f, 1.f);
                const float nvy = std::clamp(mdy / static_cast<float>(dt) * 0.9f, -1.f, 1.f);
                f->cam_vx = f->cam_vx * 0.35f + nvx * 0.65f;
                f->cam_vy = f->cam_vy * 0.35f + nvy * 0.65f;
                f->cam_dx = dx; f->cam_dy = dy;
                f->cam_t = nowms;
                recompute_locked();
                return true;
            }
        }
        if (f->suppress) {  // gesture fired on an earlier move: keep the base control released
            recompute_locked();
            return true;
        }
        if (f->ctl == C_LSTICK || f->ctl == C_RSTICK) {
            const Geo g = place(g_pad.layout, f->ctl, w, h);
            const float cx = f->float_stick ? f->fcx : g.c.x;
            const float cy = f->float_stick ? f->fcy : g.c.y;
            f->ox = px - cx;
            f->oy = py - cy;
            if (std::hypot(px - f->sx, py - f->sy) > h * (8.f / 352.f)) f->moved = true;
        }
        recompute_locked();
    } else if (state == 0 || state == 2) {
        const bool claimed = f && f->ctl >= 0;   // an unclaimed finger belongs to the shell (item bar, swipe)
        if (f && f->ctl == C_SETTINGS && f->t0 > 0) {
            if (ms_now() - f->t0 >= 800) g_edit_request.store(1);
            else g_settings_request.store(1);
        }
        if (f && (f->ctl == C_LSTICK || f->ctl == C_RSTICK) && g_cfg.stick_tap.load() && !f->moved &&
            ms_now() - f->t0 < 600) {
            g_pulse_bits.store(f->ctl == C_LSTICK ? NLSTICK : NRSTICK);
            g_pulse_until.store(ms_now() + 70);
            g_vibrate_request.store(1);
        }
        if (f && f->adaptive && f->adaptive_choice == 0 && !f->suppress) {
            // released before the 200 ms decision without a second button: a quick tap (XTH MIN_PRESS 70 ms)
            const uint64_t b = DEFS[f->ctl].buttons;
            if (b) {
                g_pulse_bits.store(b);
                g_pulse_until.store(ms_now() + 70);
            }
        }
        if (f) *f = Finger{};
        recompute_locked();
        return claimed;
    }
    return true;
}

void pump(NnsdkInput* input) {
    if (!input) return;
    if (g_edit_request.exchange(0)) edit_begin();
    // The stick-tap L3/R3 pulse expires here (recompute also ORs it while it lasts).
    if (g_pulse_bits.load() != 0 && ms_now() >= g_pulse_until.load()) {
        std::lock_guard lock(g_mu);
        g_pulse_bits.store(0);
        recompute_locked();
    }
    // XTH RadiusCombo timing: 200 ms after down a still-undecided gesture button is treated as a plain hold
    // (its origin key starts being pressed now); hold-and-slide combos drop after 180 ms without contact.
    {
        std::lock_guard lock(g_mu);
        const long now = ms_now();
        bool changed = false;
        for (Finger& f : g_fingers) {
            if (f.id < 0 || !f.adaptive) continue;
            if (f.adaptive_choice == 0 && now - f.adaptive_t0 >= 200) {
                f.adaptive_choice = 1;
                changed = true;
            }
            if (f.adaptive_choice == 1 && f.slide_active && now - f.slide_step_at >= 180) {
                f.slide_buttons = 0;
                f.slide_active = false;
                changed = true;
            }
        }
        if (changed) recompute_locked();
    }
    // XTH button-drag camera: the deflection fades while the thumb rests, so the view stops when the
    // finger stops moving (an angle gesture, not a held right stick).
    {
        std::lock_guard lock(g_mu);
        bool cam_any = false;
        for (Finger& f : g_fingers) {
            if (f.id < 0 || !f.cam) continue;
            cam_any = true;
            f.cam_vx *= 0.86f; f.cam_vy *= 0.86f;
            if (std::fabs(f.cam_vx) < 0.02f) f.cam_vx = 0;
            if (std::fabs(f.cam_vy) < 0.02f) f.cam_vy = 0;
        }
        if (cam_any) recompute_locked();
    }
    Out o;
    {
        std::lock_guard lock(g_out_mu);
        o = g_out;
    }
    // Swipe-combo macros: press k1, join k2 after lead ms, release both after hold ms.
    {
        uint64_t mb = 0;
        std::lock_guard ml(g_macro_mu);
        const long mnow = ms_now();
        for (size_t i = 0; i < g_macros.size();) {
            ComboMacro& m = g_macros[i];
            // 组合键同时输入: k1 and k2 land together (the lead delay is ignored); otherwise sequential.
            const long lead = g_cfg.combo_simultaneous.load() ? 0 : m.lead;
            const long dt = mnow - m.start;
            if (dt >= lead + m.hold) {
                g_macros.erase(g_macros.begin() + static_cast<long>(i));
                continue;
            }
            mb |= m.k1;
            if (dt >= lead) mb |= m.k2;
            ++i;
        }
        o.buttons |= mb;
    }
    // ZL lead combo (touch_wire): ZL now, the A/X/B bit after wire_lead ms, released 100 ms later.
    {
        const long t0 = g_wire_t0.load();
        if (t0 > 0) {
            const long dt = ms_now() - t0;
            const long lead = static_cast<long>(g_cfg.wire_lead.load());
            if (dt < lead) o.buttons |= NZL;
            else if (dt < lead + 100) o.buttons |= NZL | g_wire_key.load();
            else if (dt < lead + 145) o.buttons |= NZL;
            else g_wire_t0.store(0);
        }
    }
    // The pad OWNS the bits its fingers hold: set them while held, and — this is the half that shipped missing —
    // clear exactly those bits on lift. OR-only left the first pressed key stuck down forever and the game
    // ignored everything after it.
    static std::atomic<uint64_t> g_held{0};
    const uint64_t prev = g_held.exchange(o.buttons, std::memory_order_relaxed);
    const uint64_t lifted = prev & ~o.buttons;
    if (lifted) input->buttons.fetch_and(~lifted);
    if (o.buttons) {
        nnsdk::diag::touchpad::pump_first(static_cast<unsigned long long>(o.buttons), o.lx, o.ly);
        input->buttons.fetch_or(o.buttons);
        input->latched.fetch_or(o.buttons);
        timespec ts{};
        clock_gettime(CLOCK_MONOTONIC, &ts);
        input->latched_until_ns.store(static_cast<int64_t>(ts.tv_sec) * 1000000000LL + ts.tv_nsec + 60000000LL);
    }
    // The sticks: written while a finger holds the touch stick, AND for one frame after it lifts — the release
    // must zero the axes, otherwise the last forward tilt stays in the pad forever and the hunter never stops
    // running (exactly the reported bug). `held_*` catches that lift frame.
    static bool held_l = false, held_r = false;
    if (o.lstick_touch || held_l) {
        input->sticks[0].store(static_cast<int32_t>(o.lx * 32767.f));
        input->sticks[1].store(static_cast<int32_t>(o.ly * 32767.f));
    }
    if (o.rstick_touch || held_r) {
        input->sticks[2].store(static_cast<int32_t>(o.rx * 32767.f));
        input->sticks[3].store(static_cast<int32_t>(o.ry * 32767.f));
    }
    held_l = o.lstick_touch;
    held_r = o.rstick_touch;
}

void set_game_state(unsigned state) { g_game_state.store(state, std::memory_order_relaxed); }

void set_hud_offset(float dx, float dy) {
    g_hud_dx.store(std::clamp(dx, -1.f, 1.f));
    g_hud_dy.store(std::clamp(dy, -1.f, 1.f));
}

// The item bar's rect normalized to the window (0..1) as recorded in <data>/item_bar_pos.txt; false while the
// game is not drawing the bar (no fresh record).
bool item_rect(float out[4]) {
    std::lock_guard lock(g_mu);
    return item_rect_locked(out);
}

bool poll_hud_offset(float* dx, float* dy) {
    if (!g_hud_dirty.exchange(false)) return false;
    if (dx) *dx = g_hud_dx.load();
    if (dy) *dy = g_hud_dy.load();
    return true;
}

bool visible() {
    std::lock_guard lock(g_mu);
    if (!g_pad.loaded) load_layout_locked();
    return g_pad.visible;
}

void set_gamepad_hidden(bool on) {
    std::lock_guard lock(g_mu);
    if (g_gamepad_hidden == on) return;
    g_gamepad_hidden = on;
    if (on) {  // drop held fingers so no key sticks while the pad is away
        for (Finger& f : g_fingers) f = Finger{};
        recompute_locked();
    }
}

void set_visible(bool on) {
    std::lock_guard lock(g_mu);
    g_pad.visible = on;
}

bool editing() {
    std::lock_guard lock(g_mu);
    return g_pad.editing;
}

void edit_begin() {
    std::lock_guard lock(g_mu);
    if (!g_pad.loaded) load_layout_locked();
    g_pad.hud_drag = false;
    g_pad.hud_off0[0] = g_hud_dx.load();
    g_pad.hud_off0[1] = g_hud_dy.load();
    g_pad.editing = true;
    g_pad.sel = -1;
    g_pad.drag = -1;
    g_pad.weapon_menu = false;
    for (Finger& f : g_fingers) f = Finger{};  // no key stays held while the layout is edited
    recompute_locked();
    fprintf(stderr, "[touch] layout editor\n");
    nnsdk::diag::touchpad::editor("open", layout_path().c_str());
}

void edit_cancel() {
    std::lock_guard lock(g_mu);
    g_pad.editing = false;
    g_pad.drag = -1;
    g_pad.weapon_menu = false;
    for (Finger& f : g_fingers) f = Finger{};
    recompute_locked();
}

bool consume_settings_request() { return g_settings_request.exchange(0) == 1; }

bool consume_vibrate_request() { return g_vibrate_request.exchange(0) == 1; }

float opacity() { return g_cfg.opacity.load(); }
void set_opacity(float a) { g_cfg.opacity.store(std::clamp(a, 0.0f, 1.0f)); }

}  // namespace nvn::touchpad
