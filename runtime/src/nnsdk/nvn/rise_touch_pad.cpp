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
    {"stick", "Left stick", I_STICK, "", 0, false, .155f, .30f, .155f},
    // Face diamond at the old ArkUI layer's proven places (converted to this file's unit): A right, X top,
    // Y left, B bottom. Separate buttons — the pill's seam kept catching fat thumbs as "X+A".
    {"a", "Attack  A", I_ATTACK, "A", NA, true, .094f, .602f, .062f},
    {"x", "Attack  X", I_ATTACK, "X", NX, true, .154f, .742f, .062f},
    {"dodge", "Dodge  B", I_DODGE, "B", NB, true, .10f, .12f, .056f},
    {"guard", "Guard  R", I_SHIELD, "R", NR, true, .505f, .095f, .058f},
    {"zr", "Special  ZR", I_BURST, "ZR", NZR, true, .075f, .68f, .045f},
    {"zl", "Target  ZL", I_TARGET, "ZL", NZL, true, .19f, .70f, .045f},
    {"l", "Camera  L", I_CAMERA, "L", NL, true, .31f, .64f, .045f},
    {"menu", "Menu  +", I_MENU, "+", NPLUS, false, .065f, .55f, .046f},
    {"map", "Left stick click", I_MAP, "L3", NLSTICK, false, .065f, .43f, .046f},
    {"settings", "Settings", I_GEAR, "SET", 0, false, .065f, .67f, .040f},
    {"sheathe", "Y", I_SHEATHE, "Y", NY, true, .214f, .602f, .062f},
    {"camup", "Camera up  R3", I_CAMERA, "R3", NRSTICK, true, .44f, .60f, .042f},
    {"rstick", "Right stick", I_STICK, "", 0, true, .155f, .62f, .120f},
    {"dpad", "D-pad", I_MAP, "", 0, false, .155f, .62f, .100f},
    {"minus", "Minus  -", I_MENU, "-", NMINUS, false, .065f, .24f, .040f},
    // No macro/combo keys: MHGU's charge-blade X+A is not an MHRise input, and four unexplained buttons on the
    // pad only confuse. Multi-button presses stay possible via the editor's codes field later if ever needed.
};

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
};
PadState g_pad;

std::atomic<uint64_t> g_fingers_down{0};  // bit per control, for the pressed look

// Where a control sits: centre in canvas units (the swapchain's pixels, y down) and its radius.
struct Geo {
    ImVec2 c;
    float r;
};

float g_w = 0, g_h = 0;  // the last drawn extent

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
    return l;
}

std::string layout_path() {
    // The app's working folder, beside mhr.ini (NIER_DATA), like MHGU-XX keeps touch_layout_relink.txt.
    const char* env = getenv("NIER_DATA");
    std::string dir = (env && *env) ? env : ".";
    return dir + "/touch_layout_pad.txt";
}

void load_layout_locked() {
    Layout& l = g_pad.layout;
    l = defaults();
    FILE* f = fopen(layout_path().c_str(), "r");
    if (!f) return;
    char line[160];
    // Version gate: the first build saved centres as fractions of WIDTH; the layout's real unit is a fraction of
    // HEIGHT from the control's edge. A file without this header is from that build — ignore it entirely.
    if (!fgets(line, sizeof line, f) || strncmp(line, "# touchpad2", 11) != 0) {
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
    fprintf(f, "# touchpad2: name, x (fraction of HEIGHT from the control's edge), y (from bottom), scale, shown\n");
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
    g.r = d.r * l.scale[i] * h;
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
enum EditBtn { E_SIZE_DOWN, E_SIZE_UP, E_HIDE, E_GRID, E_DEFAULT, E_CANCEL, E_SAVE, E_COUNT };
const char* const EDIT_LABEL[E_COUNT] = {"-", "+", "Hide", "Grid", "Defaults", "Cancel", "Save"};

void edit_panel(float w, float h, ImVec2* panel_org, float* panel_h, ImVec2 btn[E_COUNT], ImVec2* btn_sz) {
    const float bh = std::max(28.f, h * .072f);
    const float pad = bh * .30f;
    const float bw = std::max(52.f, bh * 1.55f);
    const float total = bw * E_COUNT + pad * (E_COUNT - 1);
    const float x0 = (w - total) * .5f;
    for (int i = 0; i < E_COUNT; i++) btn[i] = ImVec2(x0 + i * (bw + pad), h * .035f);
    *panel_org = ImVec2(x0 - pad, h * .035f - pad);
    *panel_h = bh + pad * 2;
    *btn_sz = ImVec2(bw, bh);
}

// ---- drawing ------------------------------------------------------------------------------------------------
const ImU32 COL_RIM = IM_COL32(196, 150, 74, 240);
const ImU32 COL_RIM_LIT = IM_COL32(255, 217, 138, 255);
const ImU32 COL_FACE = IM_COL32(18, 13, 8, 170);
const ImU32 COL_FACE_LIT = IM_COL32(181, 138, 42, 204);
const ImU32 COL_TEXT = IM_COL32(242, 228, 198, 255);
const ImU32 COL_TEXT_LIT = IM_COL32(255, 246, 224, 255);
const ImU32 COL_SEL = IM_COL32(127, 224, 255, 255);
const ImU32 COL_GRID = IM_COL32(255, 255, 255, 40);

// ImGui's default font is always there once NewFrame ran, but a backend that failed to build its atlas leaves
// GetFont() null: the discs still draw, the glyphs are skipped, and the overlay never dereferences null.
ImFont* font_or_null() { return ImGui::GetFont(); }

// One disc: the face, the rim, the label and (optionally) the game's button on a badge.
void disc(ImDrawList* dl, ImVec2 c, float r, bool lit, const char* label, const char* letter, bool selected) {
    const ImU32 face = lit ? COL_FACE_LIT : COL_FACE;
    const ImU32 rim = selected ? COL_SEL : (lit ? COL_RIM_LIT : COL_RIM);
    dl->AddCircleFilled(c, r, face, 40);
    dl->AddCircle(c, r, rim, 40, selected ? 3.f : 2.f);
    ImFont* font = font_or_null();
    if (label && *label && font) {
        const float sz = r * (strlen(label) > 2 ? .46f : .68f);
        const ImVec2 ts = font->CalcTextSizeA(sz, FLT_MAX, 0, label);
        dl->AddText(font, sz, ImVec2(c.x - ts.x * .5f, c.y - ts.y * .5f), lit ? COL_TEXT_LIT : COL_TEXT, label);
    }
    if (letter && *letter) {  // the game's button, on a small badge at the rim's lower right
        const float br = r * .30f;
        const ImVec2 bc(c.x + r * .66f, c.y + r * .66f);
        dl->AddCircleFilled(bc, br, IM_COL32(10, 8, 6, 220), 20);
        dl->AddCircle(bc, br, COL_RIM, 20, 1.f);
        if (font) {
            const float sz = br * 1.15f;
            const ImVec2 ts = font->CalcTextSizeA(sz, FLT_MAX, 0, letter);
            dl->AddText(font, sz, ImVec2(bc.x - ts.x * .5f, bc.y - ts.y * .5f), COL_TEXT, letter);
        }
    }
}

void stick(ImDrawList* dl, Geo g, float kx, float ky, bool lit) {
    dl->AddCircleFilled(g.c, g.r, IM_COL32(14, 10, 6, 170), 48);
    dl->AddCircle(g.c, g.r, lit ? COL_RIM_LIT : COL_RIM, 48, 2.f);
    dl->AddCircle(g.c, g.r * .36f, IM_COL32(232, 217, 184, 150), 32, 1.5f);
    dl->AddCircleFilled(ImVec2(g.c.x + kx, g.c.y + ky), g.r * .30f,
                        IM_COL32(232, 217, 184, lit ? 240 : 150), 28);
}

void dpad_draw(ImDrawList* dl, Geo g, bool selected) {
    dl->AddCircleFilled(g.c, g.r, IM_COL32(14, 10, 6, 170), 40);
    dl->AddCircle(g.c, g.r, selected ? COL_SEL : COL_RIM, 40, selected ? 3.f : 2.f);
    const float t = g.r * .30f, l = g.r * .78f;
    const ImVec2 c = g.c;
    dl->AddTriangleFilled(ImVec2(c.x, c.y - l), ImVec2(c.x - t, c.y - t), ImVec2(c.x + t, c.y - t), COL_TEXT);
    dl->AddTriangleFilled(ImVec2(c.x, c.y + l), ImVec2(c.x - t, c.y + t), ImVec2(c.x + t, c.y + t), COL_TEXT);
    dl->AddTriangleFilled(ImVec2(c.x - l, c.y), ImVec2(c.x - t, c.y - t), ImVec2(c.x - t, c.y + t), COL_TEXT);
    dl->AddTriangleFilled(ImVec2(c.x + l, c.y), ImVec2(c.x + t, c.y - t), ImVec2(c.x + t, c.y + t), COL_TEXT);
}

void draw_editor_panel(ImDrawList* dl, float w, float h, const PadState& s) {
    ImVec2 org, bsz, btn[E_COUNT];
    float ph = 0;
    edit_panel(w, h, &org, &ph, btn, &bsz);
    dl->AddRectFilled(org, ImVec2(org.x + bsz.x * E_COUNT + (bsz.x * .3f) * (E_COUNT - 1) + bsz.x * .6f, org.y + ph),
                      IM_COL32(26, 15, 16, 220), 8.f);
    for (int i = 0; i < E_COUNT; i++) {
        const bool save = i == E_SAVE;
        const ImU32 fill = save ? IM_COL32(240, 226, 182, 92) : IM_COL32(40, 16, 16, 240);
        dl->AddRectFilled(btn[i], ImVec2(btn[i].x + bsz.x, btn[i].y + bsz.y), fill, 4.f);
        dl->AddRect(btn[i], ImVec2(btn[i].x + bsz.x, btn[i].y + bsz.y), IM_COL32(196, 150, 74, 255), 4.f, 0, 1.f);
        const char* t = EDIT_LABEL[i];
        if (i == E_GRID && s.grid) t = "Grid*";
        if (i == E_SIZE_UP || i == E_SIZE_DOWN) {
            // The selected control's size, so the row reads without a tooltip.
            if (s.sel >= 0) {
                static char buf[24];
                snprintf(buf, sizeof buf, "%s %d", i == E_SIZE_UP ? "+" : "-",
                         static_cast<int>(s.layout.scale[s.sel] * 100.f));
                t = buf;
            }
        }
        ImFont* font = font_or_null();
        if (!font) continue;
        const float sz = std::max(11.f, bsz.y * .42f);
        const ImVec2 ts = font->CalcTextSizeA(sz, FLT_MAX, 0, t);
        dl->AddText(font, sz, ImVec2(btn[i].x + (bsz.x - ts.x) * .5f, btn[i].y + (bsz.y - ts.y) * .5f),
                    save ? IM_COL32(40, 16, 16, 255) : IM_COL32(240, 228, 200, 255), t);
    }
    ImFont* font = font_or_null();
    if (s.sel >= 0 && font) {
        const char* name = DEFS[s.sel].name;
        const float sz = std::max(11.f, h * .028f);
        const ImVec2 ts = font->CalcTextSizeA(sz, FLT_MAX, 0, name);
        dl->AddText(font, sz, ImVec2((w - ts.x) * .5f, org.y + ph + h * .012f), IM_COL32(226, 182, 92, 255), name);
    }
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
};
long ms_now() {
    timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<long>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}
// One-shot requests the pad hands to the shell / the draw loop (finger() runs under g_mu, so it cannot call
// edit_begin directly; pump() and the NAPI poll consume these).
std::atomic<int> g_edit_request{0};
std::atomic<int> g_settings_request{0};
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
    const float len = std::sqrt(x * x + y * y);
    if (len > 1.f) x /= len, y /= len;
    *ax = x;
    *ay = y;
}

void recompute_locked() {
    const Layout& l = g_pad.layout;
    uint64_t bits = 0;
    float lx = 0, ly = 0, rx = 0, ry = 0;
    bool lt = false, rt = false;
    for (const Finger& f : g_fingers) {
        if (f.id < 0 || f.ctl < 0) continue;
        bits |= ctl_buttons(f.ctl, f.part);
        if (f.ctl == C_LSTICK || f.ctl == C_RSTICK) {
            float ax = 0, ay = 0;
            const Geo g = place(l, f.ctl, g_w, g_h);
            stick_axes(f.ox, f.oy, g.r * .78f, &ax, &ay);
            if (f.ctl == C_LSTICK) lx = ax, ly = ay, lt = true;
            else rx = ax, ry = ay, rt = true;
        }
    }
    std::lock_guard lock(g_out_mu);
    g_out.buttons = bits;
    g_out.lx = lx, g_out.ly = ly, g_out.rx = rx, g_out.ry = ry;
    g_out.lstick_touch = lt, g_out.rstick_touch = rt;
    g_fingers_down.store(bits, std::memory_order_relaxed);
}

void edit_button_apply(int b) {
    switch (b) {
    case E_SIZE_DOWN:
    case E_SIZE_UP: {
        if (g_pad.sel < 0) break;
        const float d = b == E_SIZE_UP ? .1f : -.1f;
        g_pad.layout.scale[g_pad.sel] = std::clamp(g_pad.layout.scale[g_pad.sel] + d, .5f, 2.5f);
        break;
    }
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
        g_pad.editing = false;
        g_pad.drag = -1;
        for (Finger& f : g_fingers) f = Finger{};
        recompute_locked();
        break;
    case E_SAVE:
        save_layout_locked();
        g_pad.editing = false;
        g_pad.drag = -1;
        for (Finger& f : g_fingers) f = Finger{};
        recompute_locked();
        break;
    default:
        break;
    }
}


}  // namespace

// ---- public API ---------------------------------------------------------------------------------------------

void draw(float w, float h) {
    std::lock_guard lock(g_mu);
    if (!g_pad.loaded) load_layout_locked();
    if (w <= 0 || h <= 0) return;
    g_w = w;
    g_h = h;
    // While hidden the gear has to stay: MHGU-XX keeps it alone on screen (touch_drawn: g_gear_only).
    const bool all = g_pad.visible;
    if (!all && !g_pad.editing) {
        const Geo g = place(g_pad.layout, C_SETTINGS, w, h);
        disc(ImGui::GetBackgroundDrawList(), g.c, g.r, false, "gear", "", false);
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
    for (int c = 0; c < C_COUNT; c++) {
        // Editing shows every control (a hidden one at reduced alpha), so it can be found and turned back on.
        if (!l.shown[c] && !g_pad.editing) continue;
        const Geo g = place(l, c, w, h);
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
            if (dim) dl->AddCircle(g.c, g.r, IM_COL32(196, 150, 74, 80), 40, 1.f);
            stick(dl, g, kx, ky, lit);
            if (sel) dl->AddCircle(g.c, g.r * 1.08f, COL_SEL, 40, 2.f);
            continue;
        }
        if (c == C_DPAD) {
            dpad_draw(dl, g, sel);
            continue;
        }
        // == not !=: a combo (A+X) must light only when BOTH are held — with != it lit whenever the player
        // touched any single button one of its bits happened to contain.
        const bool on = !g_pad.editing && (o.buttons & DEFS[c].buttons) == DEFS[c].buttons && DEFS[c].buttons != 0;
        disc(dl, g.c, g.r, on, g_pad.editing ? "" : DEFS[c].letter, DEFS[c].letter, sel);
        if (dim) dl->AddCircle(g.c, g.r, IM_COL32(196, 150, 74, 80), 40, 1.f);
        if (sel) dl->AddCircle(g.c, g.r * 1.22f, COL_SEL, 40, 2.f);
    }
    if (g_pad.editing) draw_editor_panel(dl, w, h, g_pad);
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
    if (b < 0) return true;
    edit_button_apply(b);
    return true;
}

bool finger(int32_t id, float x, float y, int state) {
    std::lock_guard lock(g_mu);
    if (!g_pad.loaded) load_layout_locked();
    if (!g_pad.visible && !g_pad.editing) {
        // Only the gear is on screen: it alone can take the finger.
        const Geo g = place(g_pad.layout, C_SETTINGS, g_w, g_h);
        const float px2 = x * g_w, py2 = y * g_h;
        const bool on = state == 1 && g_w > 0 &&
                        (px2 - g.c.x) * (px2 - g.c.x) + (py2 - g.c.y) * (py2 - g.c.y) <= g.r * g.r * 1.15f;
        if (on) {
            Finger* fs = finger_slot(id, true);
            if (fs) fs->ctl = C_SETTINGS;
        } else if (state != 1) {
            finger_slot(id, false);
        }
        nnsdk::diag::touchpad::finger(on, on ? C_SETTINGS : -1, x, y, state);
        return on;
    }
    const float w = g_w, h = g_h;
    if (w <= 0 || h <= 0) return false;
    const float px = x * w, py = y * h;

    if (g_pad.editing) {  // the editor owns the fingers while it is open
        if (state == 1) {
            const int b = edit_button_at(px, py, w, h);
            if (b >= 0) {  // the panel: Save / Cancel / +/- / Hide / Grid / Defaults
                edit_button_apply(b);
                return true;
            }
        }
        Finger* f = finger_slot(id, state == 1);
        if (state == 1) {
            if (!f) return true;
            int part = 0;
            const int c = hit(g_pad.layout, px, py, w, h, &part, true);
            if (c < 0) return false;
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
        const int c = hit(g_pad.layout, px, py, w, h, &part, false);
        f->ctl = c;
        f->part = part;
        nnsdk::diag::touchpad::finger(c >= 0, c, x, y, state);
        if (c == C_LSTICK || c == C_RSTICK) {
            const Geo g = place(g_pad.layout, c, w, h);
            f->ox = px - g.c.x;
            f->oy = py - g.c.y;
        } else if (c == C_SETTINGS) {
            f->t0 = ms_now();  // tap: shell settings; held >= 800 ms: this layout editor
        }
        recompute_locked();
    } else if (state == 3) {
        if (!f || f->ctl < 0) return false;
        if (f->ctl == C_LSTICK || f->ctl == C_RSTICK) {
            const Geo g = place(g_pad.layout, f->ctl, w, h);
            f->ox = px - g.c.x;
            f->oy = py - g.c.y;
        }
        recompute_locked();
    } else if (state == 0 || state == 2) {
        if (f && f->ctl == C_SETTINGS && f->t0 > 0) {
            if (ms_now() - f->t0 >= 800) g_edit_request.store(1);
            else g_settings_request.store(1);
        }
        if (f) *f = Finger{};
        recompute_locked();
    }
    return true;
}

void pump(NnsdkInput* input) {
    if (!input) return;
    if (g_edit_request.exchange(0)) edit_begin();
    Out o;
    {
        std::lock_guard lock(g_out_mu);
        o = g_out;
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

bool visible() {
    std::lock_guard lock(g_mu);
    if (!g_pad.loaded) load_layout_locked();
    return g_pad.visible;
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
    g_pad.editing = true;
    g_pad.sel = -1;
    g_pad.drag = -1;
    for (Finger& f : g_fingers) f = Finger{};  // no key stays held while the layout is edited
    recompute_locked();
    fprintf(stderr, "[touch] layout editor\n");
    nnsdk::diag::touchpad::editor("open", layout_path().c_str());
}

void edit_cancel() {
    std::lock_guard lock(g_mu);
    g_pad.editing = false;
    g_pad.drag = -1;
    for (Finger& f : g_fingers) f = Finger{};
    recompute_locked();
}

bool consume_settings_request() { return g_settings_request.exchange(0) == 1; }

float opacity() { return 1.f; }
void set_opacity(float) {}

}  // namespace nvn::touchpad
