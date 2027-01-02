// HAP NAPI shell: ArkTS -> libmhrise.so -> nier_run(RunConfig).
// Loader bridge is inlined here (one implementation only) because build-hap.sh
// stages this HAP tree into a temp dir, so ../../../loader is not available.
#include <napi/native_api.h>
#include <hilog/log.h>
#include <native_window/external_window.h>

#include <dlfcn.h>
#include <unistd.h>
#include <errno.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/prctl.h>
#include <sys/stat.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <time.h>
#include <vector>
#include <thread>

#include "shader_pack_scan.h"
#include "builtin_probes.h"

// 必须与 runtime/src/nnsdk/host.h 同步 — local mirror of NnsdkInput ABI.
// build-hap.sh stages only the HAP tree, so runtime headers are not visible here.
struct NnsdkInput {
    std::atomic<uint64_t> buttons{0};          // nn::hid::NpadButton bits (A 0, B 1, X 2, Y 3 ...)
    std::atomic<int32_t> sticks[4] = {};       // left x,y; right x,y; -32767..32767, y positive up
    std::atomic<uint64_t> latched{0};
    std::atomic<int64_t> latched_until_ns{0};  // CLOCK_MONOTONIC
    std::atomic<uint64_t> touch_start{0}, touch_last{0};  // x low32 | y<<32, window pixels
    std::atomic<uint32_t> touch_state{0}, touch_serial{0}; // state: 1 down, 0 up, 2 cancel
    std::atomic<uint64_t> hud_gesture{0};
};

// 必须与 runtime/src/nnsdk/host.h:41-50 同步 — local mirror of NnsdkText ABI.
// nnsdk/swkbd.cpp fills the request, bumps serial, calls ask_text, then polls
// answered==serial before reading result/text/length. One request at a time.
struct NnsdkText {
    uint32_t serial = 0;
    char16_t header[65] = {}, guide[257] = {}, initial[501] = {}, error[513] = {};
    int32_t min_length = 0, max_length = 0;  // characters; 0: no limit
    bool password = false, multiline = false;
    std::atomic<uint32_t> answered{0};
    int32_t result = 0;  // 1 accepted, 0 cancelled, -1 no input box
    char16_t text[501] = {};
    int32_t length = 0;
};

// Mirror of runtime/src/nnsdk/host.h NnsdkWindow: lets the loader follow
// XComponent surface re-creation (destroy/recreate swapchain+surface). Without
// it, after background the game keeps presenting to a dead VkSurfaceKHR
// (VK_ERROR_SURFACE_LOST_KHR loop), the same problem Xth solved by handing the
// new OHNativeWindow over on every surface change.
struct NnsdkWindow {
    std::atomic<void*> window{nullptr};
    std::atomic<uint32_t> serial{0}, done{0};
};

// Local mirror of runtime/src/loader/run.h ABI for the HAP NAPI module.
// build-hap.sh stages only the HAP tree, so runtime/ headers are not visible.
// Keep this in sync with runtime/src/loader/run.h.
struct RunConfig {
    std::string exefs;
    std::string nnsdk;
    bool list_stubs = false;
    int watchdog_seconds = 15;
    void* native_window = nullptr;
    int window_width = 0, window_height = 0;
    struct NnsdkInput* input = nullptr;
    struct NnsdkWindow* window_state = nullptr;
    struct NnsdkText* text_input = nullptr;
    void (*ask_text)(struct NnsdkText*) = nullptr;
};

// libnier.so exports the C++ mangled _Z8nier_runRK9RunConfig, not extern "C".
int nier_run(const RunConfig& cfg);

#define MHRISE_LOG_DOMAIN 0x4D485249
#define MHRISE_LOG_TAG "MHRiseShell"
#define LOGI(...) OH_LOG_Print(LOG_APP, LOG_INFO, MHRISE_LOG_DOMAIN, MHRISE_LOG_TAG, __VA_ARGS__)
#define LOGE(...) OH_LOG_Print(LOG_APP, LOG_ERROR, MHRISE_LOG_DOMAIN, MHRISE_LOG_TAG, __VA_ARGS__)

// File trace so startup progress is readable via hdc even when hilog custom
// domains are filtered out. Written next to the app files (always writable).
#include <fcntl.h>
#include <dirent.h>
#include <sys/stat.h>
inline void Trace(const char* stage, const std::string& detail = {}) {
    const char* path = "/data/storage/el2/base/haps/entry/files/mhrise_trace.log";
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0666);
    if (fd >= 0) {
        char buf[1024];
        int n = snprintf(buf, sizeof buf, "[mhrise] %s %s\n", stage, detail.c_str());
        if (n > 0) (void)write(fd, buf, (size_t)n);
        close(fd);
    }
    LOGI("%{public}s %{public}s", stage, detail.c_str());
}

// ---- Deep-touch base: camera_swipe drag transport (exported by libnier.so) --------------
// Android feeds these same entries from GameActivity JNI (android_main.cpp
// nativeCameraSwipe / nativeTouch). Declared weak: when the runtime was built without the
// module every pointer stays null, cameraSwipe reports mask 0 and the caller keeps its
// smoothed-stick path — the same degradation as an Android build without RISE_CAMERA_SWIPE.
// Signatures mirror modules/camera_swipe/native/transport.h and runtime loader/rise_touch.h.
namespace camera_swipe {
using Clock = std::chrono::steady_clock;
unsigned add(double dx, double dy, Clock::time_point now = Clock::now()) __attribute__((weak));
void set_direct(unsigned mask, Clock::time_point now = Clock::now()) __attribute__((weak));
unsigned direct_axes(Clock::time_point now = Clock::now()) __attribute__((weak));
void discard_motion() __attribute__((weak));
void touch_stick(float x, float y, bool held) __attribute__((weak));
}  // namespace camera_swipe
// Deep-touch state stack (rise_touch_ohos.cpp inside libnier.so, the OHOS port of the
// Android loader's rise_touch/rise_hud_layout/rise_menu_pointer). Declared weak: when
// the linked runtime was built without the stack every pointer stays null, the taps
// report nothing and callers keep the stick path — the same degradation as an Android
// build without MHRISE_LUA_DEBUG. Signatures mirror runtime/src/loader/rise_touch.h,
// rise_hud_layout.h and rise_menu_pointer.h.
namespace rise_touch {
unsigned state() __attribute__((weak));  // rise_touch::State bits; Menu while the Lua sampling stack is unported
bool radial_geometry(float out[6]) __attribute__((weak));
void interacting(bool active) __attribute__((weak));
}
// Probe entry points from runtime/src/nnsdk/diag.cpp (weak: absent if the runtime predates them).
extern "C" void nnsdk_diag_touch(int owner, float x, float y, float w, float h) __attribute__((weak));
extern "C" void nnsdk_diag_item_bar(const char* state, float x0, float y0, float x1, float y1)
    __attribute__((weak));
extern "C" void nnsdk_diag_summary(const char* reason) __attribute__((weak));

namespace nnsdk_gperf {
void init(const char* bundle, const char* version) __attribute__((weak));
bool query_thermal(int* level, int* headroom, int* trend) __attribute__((weak));
bool query_cpu(int* level, int* khz) __attribute__((weak));
bool query_gpu(int* level, int* khz) __attribute__((weak));
}
namespace rise_hud_layout {
void position(int part, float x, float y) __attribute__((weak));
}
// The window patch's canvas shape (0 = it stayed 16:9), from runtime loader game_window.cpp.
namespace game_window {
double shape() __attribute__((weak));
}
namespace rise_menu_pointer {
void point(int action, float x, float y, void (*confirm)(bool)) __attribute__((weak));
void item_pouch_point(int action, float x, float y, void (*confirm)(bool)) __attribute__((weak));
}
// Lua MOD UI (runtime loader mod_ui.cpp). Weak so a runtime built with
// MHRISE_LUA_DEBUG=OFF still loads this NAPI shell; the calls then report the
// same "no script runtime" state as an Android build without scripts.
namespace mod_lua {
void set_menu(bool open) __attribute__((weak));
bool ui_visible() __attribute__((weak));
}

// Lua state for the ArkTS MOD UI panel / Lua-TDB report page (runtime loader
// tdb_lua.cpp: rise_lua_report_text/rise_lua_scripts; mod_ui.cpp: rise_lua_errors).
// Weak so a runtime built without the Lua stack still loads this NAPI shell: every
// pointer stays null and the accessors report the "Lua not enabled" text instead.
std::string rise_lua_report_text() __attribute__((weak));
std::vector<std::string> rise_lua_scripts() __attribute__((weak));
std::vector<std::string> rise_lua_errors() __attribute__((weak));

// Game rumble + gyro motion bridges (runtime nnsdk game_rumble.cpp / gyro_motion.cpp,
// compiled in behind RISE_OPTIONAL_RUMBLE / RISE_OPTIONAL_GYRO). Weak so a runtime
// built without those modules still loads this NAPI shell: rumbleRead reports "" and
// motionSample/motionReset become no-ops — the same degradation as an Android build
// without the game_rumble / gyro_motion modules. Signatures mirror modules/game_rumble/
// game_rumble.h and modules/gyro_motion/motion.h (Packet defined below, before MotionSample).
namespace rise_motion {  // NOLINT: mirror of modules/gyro_motion/motion.h — defined here
struct Packet {          // field-for-field (the struct is consumed by rise_motion_publish
    int64_t timestamp;   // inside libnier.so, which was compiled from the real motion.h)
    float acceleration[3];
    float gyro[3];
    int rotation, sensitivity, deadzone, smoothing;
    bool ignore_shock, invert_yaw, invert_pitch;
};
}
extern "C" {
bool rise_rumble_read(float* left, float* right) __attribute__((weak));
void rise_motion_publish(const rise_motion::Packet* packet) __attribute__((weak));
extern "C" void rise_mod_ui_set_opacity(float alpha) __attribute__((weak));
}

namespace {

std::mutex g_lock;
std::string g_surface_id;
std::string g_data_dir;  // NIER_DATA mirror: <data>/mhr.ini live settings
std::atomic<bool> g_running{false};
NnsdkInput g_input;  // shared with nnsdk via RunConfig::input
NnsdkWindow g_window; // shared with nnsdk via RunConfig::window_state
std::atomic<bool> g_input_enabled{true};

// ---- The port's own on-screen controls (libnnsdk.so: nnsdk_touch_*) ----
// Resolved with dlsym from the same libnnsdk.so the loader opens, so this shell needs no ImGui or Vulkan of its own.
// Weak: a runtime built without MHRISE_TOUCH_OVERLAY exports nothing and the ArkUI layer stays in charge.
using TouchFingerFn = int (*)(int32_t, float, float, int);  // 1: a control took the finger
using TouchFlagFn = void (*)(int);
using TouchGetFn = int (*)();
TouchFingerFn g_touch_finger = nullptr;
TouchFlagFn g_touch_set_visible = nullptr;
TouchGetFn g_touch_visible = nullptr;
TouchFlagFn g_touch_set_gamepad = nullptr;  // the runtime's whole-pad hide (controller in hand)
std::atomic<int64_t> g_gp_last_ns{0};       // last controller button/axis event
std::atomic<bool> g_gp_watch_started{false};
bool g_gp_hidden = false;
TouchFlagFn g_touch_edit_begin = nullptr;
TouchGetFn g_touch_editing = nullptr;
TouchGetFn g_touch_poll_settings = nullptr;
TouchGetFn g_touch_poll_vibrate = nullptr;
using TouchStateFn = void (*)(unsigned);
TouchStateFn g_touch_set_state = nullptr;  // push rise_touch::state() to the runtime pad (sheathed bit)
using HudOffFn = void (*)(float, float);
using HudPollFn = int (*)(float*, float*);
HudOffFn g_touch_set_hud = nullptr;
HudPollFn g_touch_poll_hud = nullptr;
using CanvasFn = void (*)(float, float);
using ItemRectFn = int (*)(float*);
CanvasFn g_touch_set_canvas = nullptr;
ItemRectFn g_touch_item_rect = nullptr;
static std::atomic<int> g_touch_show_mode{0};  // 0 auto (hide w/ controller), 1 always on, 2 off
using ThermalSetFn = void (*)(int32_t, int32_t);
ThermalSetFn g_thermal_set = nullptr;
using PowerSetFn = void (*)(int32_t, int32_t);
PowerSetFn g_power_set = nullptr;
// The surface's size in the shell's own units (vp), set by setSurface: the fingers arrive in those.
float g_touch_surface_w = 0, g_touch_surface_h = 0;

void ResolveTouchControls() {
    if (g_touch_finger) return;
    const char* path = std::getenv("NIER_NNSDK_PATH");
    void* lib = path && *path ? dlopen(path, RTLD_NOW | RTLD_NOLOAD) : nullptr;
    if (!lib) lib = dlopen("libnnsdk.so", RTLD_NOW | RTLD_NOLOAD);
    if (!lib) return;
    g_touch_finger = reinterpret_cast<TouchFingerFn>(dlsym(lib, "nnsdk_touch_finger"));
    g_touch_set_visible = reinterpret_cast<TouchFlagFn>(dlsym(lib, "nnsdk_touch_set_visible"));
    g_touch_visible = reinterpret_cast<TouchGetFn>(dlsym(lib, "nnsdk_touch_visible"));
    g_touch_set_gamepad = reinterpret_cast<TouchFlagFn>(dlsym(lib, "nnsdk_touch_set_gamepad"));
    g_touch_edit_begin = reinterpret_cast<TouchFlagFn>(dlsym(lib, "nnsdk_touch_edit_begin"));
    g_touch_set_hud = reinterpret_cast<HudOffFn>(dlsym(lib, "nnsdk_touch_set_hud_offset"));
    g_touch_poll_hud = reinterpret_cast<HudPollFn>(dlsym(lib, "nnsdk_touch_poll_hud_offset"));
    g_touch_set_canvas = reinterpret_cast<CanvasFn>(dlsym(lib, "nnsdk_touch_set_canvas"));
    g_touch_item_rect = reinterpret_cast<ItemRectFn>(dlsym(lib, "nnsdk_touch_item_rect"));
    g_touch_editing = reinterpret_cast<TouchGetFn>(dlsym(lib, "nnsdk_touch_editing"));
    g_touch_set_state = reinterpret_cast<TouchStateFn>(dlsym(lib, "nnsdk_touch_set_game_state"));
    g_touch_poll_settings = reinterpret_cast<TouchGetFn>(dlsym(lib, "nnsdk_touch_poll_settings"));
    g_touch_poll_vibrate = reinterpret_cast<TouchGetFn>(dlsym(lib, "nnsdk_touch_poll_vibrate"));
    g_thermal_set = reinterpret_cast<ThermalSetFn>(dlsym(lib, "nnsdk_thermal_set"));
    g_power_set = reinterpret_cast<PowerSetFn>(dlsym(lib, "nnsdk_power_set"));
    LOGI("touch controls: %{public}s (finger=%{public}d visible=%{public}d editing=%{public}d)",
         g_touch_finger ? "runtime overlay" : "absent (ArkUI layer)", g_touch_finger != nullptr,
         g_touch_visible != nullptr, g_touch_editing != nullptr);
    Trace("touch", std::string("overlay=") + (g_touch_finger ? "yes" : "no")
          + " nnsdk=" + (path && *path ? path : "(env unset)"));
    if (!g_touch_finger) {
        // NOLOAD only: resolving what the LOADER already opened. A plain dlopen here would load libnnsdk.so into
        // the shell's linker namespace ahead of the loader's own load, and the game would then run against a
        // second copy (two NnsdkInput instances, input dead).
        void* late = path && *path ? dlopen(path, RTLD_NOW | RTLD_NOLOAD) : dlopen("libnnsdk.so", RTLD_NOW | RTLD_NOLOAD);
        if (late) {
            g_touch_finger = reinterpret_cast<TouchFingerFn>(dlsym(late, "nnsdk_touch_finger"));
            g_touch_set_visible = reinterpret_cast<TouchFlagFn>(dlsym(late, "nnsdk_touch_set_visible"));
            g_touch_visible = reinterpret_cast<TouchGetFn>(dlsym(late, "nnsdk_touch_visible"));
            g_touch_set_gamepad = reinterpret_cast<TouchFlagFn>(dlsym(late, "nnsdk_touch_set_gamepad"));
            g_touch_edit_begin = reinterpret_cast<TouchFlagFn>(dlsym(late, "nnsdk_touch_edit_begin"));
            g_touch_editing = reinterpret_cast<TouchGetFn>(dlsym(late, "nnsdk_touch_editing"));
            g_touch_poll_settings = reinterpret_cast<TouchGetFn>(dlsym(late, "nnsdk_touch_poll_settings"));
            g_touch_poll_vibrate = reinterpret_cast<TouchGetFn>(dlsym(late, "nnsdk_touch_poll_vibrate"));
            g_thermal_set = reinterpret_cast<ThermalSetFn>(dlsym(late, "nnsdk_thermal_set"));
            g_power_set = reinterpret_cast<PowerSetFn>(dlsym(late, "nnsdk_power_set"));
            Trace("touch", std::string("retry dlopen: overlay=") + (g_touch_finger ? "yes" : "no"));
        }
    }
}

// ---- Text input bridge (NnsdkText <-> ArkTS hidden TextInput) ----------------
NnsdkText g_text;                              // shared with nnsdk via RunConfig::text_input
std::atomic<bool> g_text_request_pending{false};
std::mutex g_text_mutex;                       // guards the editing buffer during ArkTS round-trips

// Naive UTF-16 -> UTF-8 (BMP is enough for the game's prompts; surrogate pairs TODO).
// ponytail: BMP-only conversion, extend with surrogate handling if astral input is needed.
std::string Utf16ToUtf8(const char16_t* s, size_t max) {
    std::string out;
    size_t n = 0;
    while (n < max && s[n]) {
        uint32_t cp = s[n++];
        if (cp < 0x80) {
            out.push_back(static_cast<char>(cp));
        } else if (cp < 0x800) {
            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else {
            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        }
    }
    return out;
}

// UTF-8 -> UTF-16 (BMP; invalid/overlong bytes become U+FFFD placeholder).
void Utf8ToUtf16(const std::string& in, char16_t* dst, size_t cap) {
    size_t d = 0;
    for (size_t i = 0; i < in.size() && d + 1 < cap;) {
        uint32_t cp = static_cast<unsigned char>(in[i++]);
        if (cp < 0x80) { /* 1 byte */
        } else if ((cp & 0xE0) == 0xC0 && i < in.size()) {
            cp = ((cp & 0x1F) << 6) | (static_cast<unsigned char>(in[i++]) & 0x3F);
        } else if ((cp & 0xF0) == 0xE0 && i + 1 < in.size()) {
            uint32_t b1 = static_cast<unsigned char>(in[i++]);
            uint32_t b2 = static_cast<unsigned char>(in[i++]);
            cp = ((cp & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F);
        } else {
            cp = 0xFFFD;
        }
        dst[d++] = static_cast<char16_t>(cp);
    }
    dst[d] = 0;
}

// Called on the nnsdk thread: only publishes the request, never blocks.
// ArkTS polls isTextInput(), shows a hidden TextInput, then feeds textInput().
void OhosAskText(NnsdkText* t) {
    if (!t) return;
    LOGI("ask_text serial=%{public}u header=%{public}s guide=%{public}s initial=%{public}s "
         "min=%{public}d max=%{public}d password=%{public}d multiline=%{public}d",
         t->serial, Utf16ToUtf8(t->header, 65).c_str(), Utf16ToUtf8(t->guide, 257).c_str(),
         Utf16ToUtf8(t->initial, 501).c_str(), t->min_length, t->max_length,
         t->password ? 1 : 0, t->multiline ? 1 : 0);
    {
        std::lock_guard<std::mutex> guard(g_text_mutex);
        // start from the initial string offered by nnsdk (ArkTS can rewrite it)
        size_t n = 0;
        while (n < 500 && t->initial[n]) { g_text.text[n] = t->initial[n]; ++n; }
        g_text.text[n] = 0;
        g_text.length = static_cast<int32_t>(n);
    }
    g_text_request_pending.store(true);
}

// nn::hid::NpadButton bits (matches runtime/src/loader/android_main.cpp).
enum NpadButton : uint64_t {
    NPAD_A = 1ull << 0, NPAD_B = 1ull << 1, NPAD_X = 1ull << 2, NPAD_Y = 1ull << 3,
    NPAD_STICK_L = 1ull << 4, NPAD_STICK_R = 1ull << 5, NPAD_L = 1ull << 6, NPAD_R = 1ull << 7,
    NPAD_ZL = 1ull << 8, NPAD_ZR = 1ull << 9, NPAD_PLUS = 1ull << 10, NPAD_MINUS = 1ull << 11,
    NPAD_LEFT = 1ull << 12, NPAD_UP = 1ull << 13, NPAD_RIGHT = 1ull << 14, NPAD_DOWN = 1ull << 15,
};

void InitGamepad();  // lazy, idempotent (defined below; called by StartRuntime)

struct RunState {
    std::string exefs;
    std::string nnsdk;
    std::string surface_id;
    std::string internal_dir;
    int width = 0;
    int height = 0;
    int rc = -1;
    napi_deferred deferred = nullptr;
    napi_async_work work = nullptr;
};

napi_status GetStringArg(napi_env env, napi_callback_info info, size_t index, std::string* out) {
    size_t argc = 4;
    napi_value argv[4] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || index >= argc)
        return napi_invalid_arg;
    napi_valuetype type = napi_undefined;
    if (napi_typeof(env, argv[index], &type) != napi_ok || type != napi_string) return napi_invalid_arg;
    size_t len = 0;
    if (napi_get_value_string_utf8(env, argv[index], nullptr, 0, &len) != napi_ok) return napi_invalid_arg;
    out->resize(len);
    if (napi_get_value_string_utf8(env, argv[index], out->data(), len + 1, &len) != napi_ok)
        return napi_invalid_arg;
    out->resize(len);
    return napi_ok;
}

napi_value ThrowErr(napi_env env, const char* msg) {
    LOGE("%{public}s", msg);
    napi_throw_error(env, nullptr, msg);
    return nullptr;
}

napi_value SetSurface(napi_env env, napi_callback_info info) {
    std::string sid;
    if (GetStringArg(env, info, 0, &sid) != napi_ok) return ThrowErr(env, "setSurface expects surfaceId");
    {
        std::lock_guard<std::mutex> guard(g_lock);
        g_surface_id = sid;
    }
    // Publish the (new) native window: the loader's follow_native_window() will
    // drop the old swapchain/surface and create fresh ones for this window.
    OHNativeWindow* win = nullptr;
    if (!sid.empty() && sid != "not-created") {
        char* end = nullptr;
        uint64_t s = std::strtoull(sid.c_str(), &end, 10);
        if (OH_NativeWindow_CreateNativeWindowFromSurfaceId(s, &win) != 0) win = nullptr;
    }
    g_window.window.store(win, std::memory_order_release);
    g_window.serial.fetch_add(1, std::memory_order_release);
    LOGI("setSurface %{public}s win=%{public}p", sid.c_str(), win);
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value GetNativeWindow(napi_env env, napi_callback_info /*info*/) {
    std::string sid;
    {
        std::lock_guard<std::mutex> guard(g_lock);
        sid = g_surface_id;
    }
    napi_value out = nullptr;
    napi_create_string_utf8(env, sid.empty() ? "TODO:OH_NativeWindow" : sid.c_str(),
                            NAPI_AUTO_LENGTH, &out);
    return out;
}

bool IsReadableFile(const std::string& path) { return access(path.c_str(), R_OK) == 0; }

// Resolve libnnsdk.so: caller override -> dladdr sibling -> env library dirs -> HAP bundle dir.
std::string ResolveNnsdkPath(const std::string& requested) {
    if (!requested.empty()) {
        LOGI("nnsdk path from caller: %{public}s", requested.c_str());
        return requested;
    }
    Dl_info info{};
    if (dladdr(reinterpret_cast<void*>(&ResolveNnsdkPath), &info) != 0 && info.dli_fname && *info.dli_fname) {
        std::string self(info.dli_fname);
        size_t slash = self.find_last_of('/');
        std::string candidate = (slash == std::string::npos ? "." : self.substr(0, slash)) + "/libnnsdk.so";
        LOGI("probe nnsdk via dladdr: %{public}s", candidate.c_str());
        if (IsReadableFile(candidate)) return candidate;
    } else {
        LOGE("dladdr failed for libmhrise.so");
    }
    for (const char* name : {"OHOS_NATIVE_LIBRARY_PATH", "LD_LIBRARY_PATH"}) {
        const char* raw = std::getenv(name);
        if (!raw || !*raw) continue;
        std::string paths(raw);
        size_t begin = 0;
        while (begin <= paths.size()) {
            size_t end = paths.find(':', begin);
            if (end == std::string::npos) end = paths.size();
            if (end > begin) {
                std::string candidate = paths.substr(begin, end - begin) + "/libnnsdk.so";
                LOGI("probe nnsdk via %{public}s: %{public}s", name, candidate.c_str());
                if (IsReadableFile(candidate)) return candidate;
            }
            if (end == paths.size()) break;
            begin = end + 1;
        }
    }
    const char* fixed = "/data/storage/el1/bundle/libs/arm64-v8a/libnnsdk.so";
    LOGI("probe nnsdk fixed: %{public}s", fixed);
    if (IsReadableFile(fixed)) return fixed;
    LOGE("nnsdk not found; leaving path empty for loader soname fallback");
    return {};
}

// ---- HarmonyOS 7 executable-memory probe (diagnoses execmem loss; remove once fixed) ----
// HarmonyOS LSM silently drops anonymous PROT_EXEC after loading ELF images (dlopen);
// this runs once right before nier_run and records which mapping strategy survives.
static void ProbeExecMem() {
    auto one = [](const char* name, int prot, int flags) {
        errno = 0;
        void* p = mmap(nullptr, 4096, prot, flags, -1, 0);
        if (p == MAP_FAILED) {
            Trace("probe_mem", std::string(name) + " FAIL errno=" + std::to_string(errno) +
                                   " (" + strerror(errno) + ")");
            return;
        }
        Trace("probe_mem", std::string(name) + " OK");
        munmap(p, 4096);
    };
    errno = 0;
    long r = prctl(0x6a6974, 'E', 0);
    Trace("probe_mem", "prctl('E')=" + std::to_string(r) +
                           (r < 0 ? " errno=" + std::to_string(errno) + " (" + strerror(errno) + ")" : ""));
    errno = 0;
    r = prctl(0x6a6974, 0, 0);
    Trace("probe_mem", "prctl(0,0)=" + std::to_string(r) +
                           (r < 0 ? " errno=" + std::to_string(errno) + " (" + strerror(errno) + ")" : ""));
    // A: anon RW then mprotect RX (what imports.cpp write_thunks does today)
    {
        errno = 0;
        void* p = mmap(nullptr, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p == MAP_FAILED) {
            Trace("probe_mem", std::string("A mmapRW FAIL errno=") + std::to_string(errno) + " (" + strerror(errno) + ")");
        } else {
            errno = 0;
            int mr = mprotect(p, 4096, PROT_READ | PROT_EXEC);
            Trace("probe_mem", std::string("A mprotectRX ") + (mr == 0 ? "OK" :
                "FAIL errno=" + std::to_string(errno) + " (" + strerror(errno) + ")"));
            munmap(p, 4096);
        }
    }
    // B: prctl JITFORT off/on around mprotect (harmoninux qemu route)
    {
        errno = 0;
        void* p = mmap(nullptr, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p != MAP_FAILED) {
            prctl(0x6a6974, 0, 0);
            errno = 0;
            int mr = mprotect(p, 4096, PROT_READ | PROT_EXEC);
            Trace("probe_mem", std::string("B prctl0+mprotectRX ") + (mr == 0 ? "OK" :
                "FAIL errno=" + std::to_string(errno) + " (" + strerror(errno) + ")"));
            prctl(0x6a6974, 0, 1);
            munmap(p, 4096);
        }
    }
    // C/D/G: mmap directly with/without MAP_EXECUTABLE
    one("C mmapRX|MAP_EXECUTABLE", PROT_READ | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS | MAP_EXECUTABLE);
    one("D mmapRWX|MAP_EXECUTABLE", PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS | MAP_EXECUTABLE);
    one("G mmapRWX anon", PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS);
    // F: PROT_NONE then MAP_FIXED RX|MAP_EXECUTABLE (servo JIT detect route)
    {
        errno = 0;
        void* p = mmap(nullptr, 4096, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (p != MAP_FAILED) {
            errno = 0;
            void* q = mmap(p, 4096, PROT_READ | PROT_EXEC,
                           MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED | MAP_EXECUTABLE, -1, 0);
            Trace("probe_mem", std::string("F PROT_NONE->MAP_FIXED RX|EXECUTABLE ") + (q == p ? "OK" :
                "FAIL errno=" + std::to_string(errno) + " (" + strerror(errno) + ")"));
            munmap(p, 4096);
        }
    }
    // E: memfd split-WX
    {
        errno = 0;
        int fd = (int)syscall(SYS_memfd_create, "mhrise_probe", 0);
        if (fd < 0) {
            Trace("probe_mem", std::string("E memfd_create FAIL errno=") + std::to_string(errno) + " (" + strerror(errno) + ")");
        } else {
            if (ftruncate(fd, 4096) != 0) {
                Trace("probe_mem", std::string("E ftruncate FAIL errno=") + std::to_string(errno));
            } else {
                errno = 0;
                void* rw = mmap(nullptr, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
                errno = 0;
                void* rx = mmap(nullptr, 4096, PROT_READ | PROT_EXEC, MAP_SHARED, fd, 0);
                Trace("probe_mem", std::string("E memfd RW ") + (rw == MAP_FAILED ?
                    "FAIL errno=" + std::to_string(errno) : "OK") +
                    (rx == MAP_FAILED ? " RX FAIL errno=" + std::to_string(errno) + " (" + strerror(errno) + ")"
                                      : " RX OK"));
                if (rw != MAP_FAILED) munmap(rw, 4096);
                if (rx != MAP_FAILED) munmap(rx, 4096);
            }
            close(fd);
        }
    }
    errno = 0;
    r = prctl(0x6a6974, 0, 1);
    Trace("probe_mem", "prctl(0,1)=" + std::to_string(r));
}

// DLC folder names are either a plain add-on number ("12") or a 16-digit TitleID
// ("0100B0401174300C"); the add-on number is the TitleID's low 16 bits minus 0x3000.
// atoi() on a TitleID parsed its leading "0100" as 100, so every DLC folder in an aoc/
// dump collapsed to index 100 and the game sat forever on "checking add-on content".
static int aoc_index_from_name(const char* name) {
    const size_t len = strlen(name);
    bool all_hex = (len == 16);
    for (size_t i = 0; i < len && all_hex; i++) {
        const char c = name[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'))) all_hex = false;
    }
    if (all_hex) {
        const unsigned long id = strtoul(name, nullptr, 16);
        return static_cast<int>((id & 0xFFFFul) - 0x3000ul);
    }
    char* end = nullptr;
    const long n = strtol(name, &end, 10);
    return (end != name && *end == '\0') ? static_cast<int>(n) : -1;
}

// A DLC folder may be the RomFS root itself (has re_dlc_000.pak) or contain a romfs/
// subfolder (the usual extracted dump). Mount the folder that actually holds the pak;
// otherwise the game mounts 251 empty DLCs, probes re_dlc_000.pak 251 times and sits on
// "checking add-on content" (each failed open on the user-file path is very slow).
static std::string dlc_root_for(const std::string& cand) {
    struct stat st {};
    const std::string direct = cand + "/re_dlc_000.pak";
    if (stat(direct.c_str(), &st) == 0 && S_ISREG(st.st_mode)) return cand;
    const std::string nested = cand + "/romfs/re_dlc_000.pak";
    if (stat(nested.c_str(), &st) == 0 && S_ISREG(st.st_mode)) return cand + "/romfs";
    return std::string();
}

int MHRiseRunOnce(const std::string& exefs, const std::string& nnsdk,
                  const std::string& surface_id, int width, int height,
                  const std::string& internal_dir) {
    // `exefs` argument is the game ROOT folder picked in ArkTS: it contains
    // exefs/, romfs/ and aoc/ subfolders. Upstream expects NIER_DATA=<root> and
    // cfg.exefs=<root>/exefs (loader reads <cfg.exefs>/main; libnnsdk reads
    // <NIER_DATA>/romfs and <NIER_DATA>/aoc/<index>). Without NIER_DATA the
    // game looks in /sdcard/NieR and finds no romfs/DLC/saves.
    const std::string root = exefs;            // read-only game folder: exefs/ romfs/ aoc/
    const std::string data = internal_dir.empty() ? root : internal_dir;  // writable data dir
    Trace("enter", "root=" + root + " internal_dir=" + internal_dir);
    // Android's design: NIER_DATA is the WRITABLE data folder (saves, cache, mods,
    // pipelines); a rutas.txt inside it points at the read-only game dump. If
    // NIER_DATA points at the read-only game folder instead, every write fails
    // (save:, cache:, pipelines_recent.bin...) and the game stalls loading.
    setenv("NIER_DATA", data.c_str(), 1);
    setenv("NIER_SETUP", "1", 1);
    g_data_dir = data;
    if (!internal_dir.empty()) {
        setenv("NIER_INTERNO", internal_dir.c_str(), 1);
        setenv("NIER_HOME", internal_dir.c_str(), 1);
    }
    // Write rutas.txt: exefs=..., romfs=..., aoc <index>=...
    {
        const std::string rp = data + "/rutas.txt";
        FILE* f = fopen(rp.c_str(), "w");
        if (f) {
            fprintf(f, "exefs=%s/exefs\n", root.c_str());
            fprintf(f, "romfs=%s/romfs\n", root.c_str());
            // DLC: two layouts are understood, because the dumps in the wild use both.
            //   aoc/<index>/romfs        the world's own naming (the index is the DLC's add-on number)
            //   dlc/<TitleID>/romfs      what the Switch tools and the Android builds produce
            // The add-on number is the TitleID's low 16 bits minus the DLC base 0x3000: 0100B0401174300C -> 0x300C
            // - 0x3000 = 12. (aoc.cpp's comment says 0x1000, but the working rutas.txt an Android build wrote for
            // this very dump maps 0x...300C to 12, and 0x1000 would put every one of the 251 out of range.)
            // Both layouts are read and the plain-index one wins, so converting a folder later changes nothing.
            const std::string dlcDir = root + "/dlc";
            if (DIR* dd = opendir((root + "/aoc").c_str())) {
                struct dirent* e;
                while ((e = readdir(dd)) != nullptr) {
                    if (e->d_name[0] == '.') continue;
                    const int idx = aoc_index_from_name(e->d_name);
                    const std::string dlcRoot = dlc_root_for(root + "/aoc/" + e->d_name);
                    if (idx > 0 && idx < 4096 && !dlcRoot.empty())
                        fprintf(f, "aoc %d=%s\n", idx, dlcRoot.c_str());
                }
                closedir(dd);
            } else if (DIR* dl = opendir(dlcDir.c_str())) {
                struct dirent* e;
                while ((e = readdir(dl)) != nullptr) {
                    if (e->d_name[0] == '.') continue;
                    // The Switch TitleID is 16 hex digits; the add-on number lives in its low 16 bits.
                    const size_t len = strlen(e->d_name);
                    if (len < 4) continue;
                    char* end = nullptr;
                    const unsigned long id = strtoul(e->d_name, &end, 16);
                    if (end != e->d_name + len) continue;  // not a plain hex TitleID
                    const int idx = static_cast<int>((id & 0xFFFFul) - 0x3000ul);
                    const std::string dlcRoot = dlc_root_for(dlcDir + "/" + e->d_name);
                    if (idx > 0 && idx < 4096 && !dlcRoot.empty())
                        fprintf(f, "aoc %d=%s\n", idx, dlcRoot.c_str());
                }
                closedir(dl);
            }
            fclose(f);
            Trace("rutas", "wrote " + rp);
        } else {
            Trace("rutas_fail", rp);
        }
    }
    // Debug: if the sandbox holds mhrise_debug.ini, copy it to <data>/mhr.ini
    // (hdc -b cannot write the user-picked cfg folder; this lets us toggle
    // verbose_log/fs_trace into the data dir the game actually reads).
    {
        const char* dbg = "/data/storage/el2/base/haps/entry/files/mhrise_debug.ini";
        if (access(dbg, R_OK) == 0) {
            FILE* in = fopen(dbg, "r");
            FILE* out = fopen((data + "/mhr.ini").c_str(), "w");
            if (in && out) {
                char buf[4096];
                size_t n;
                while ((n = fread(buf, 1, sizeof buf, in)) > 0) fwrite(buf, 1, n, out);
                Trace("debug_ini", "copied to " + data + "/mhr.ini");
            }
            if (in) fclose(in);
            if (out) fclose(out);
        }
    }
    // Item-bar touch now uses plain gamepad buttons (hold L to open the game's own item slider, Y/A to step,
    // release to use), so the old Lua probe scripts are no longer needed: remove any copy we dropped earlier.
    {
        const std::string autoDir = data + "/reframework/autorun";
        unlink((autoDir + "/dsh_item_bar_bounds.lua").c_str());
        unlink((autoDir + "/dsh_item_bar_tree.lua").c_str());
    }
    Trace("env", "NIER_DATA=" + data + " (root=" + root + ") NIER_INTERNO=" + internal_dir);
    RunConfig cfg;
    cfg.exefs = root + "/exefs";
    cfg.nnsdk = ResolveNnsdkPath(nnsdk);
    cfg.window_width = width;
    cfg.window_height = height;
    Trace("config", "exefs=" + cfg.exefs + " nnsdk=" + cfg.nnsdk);
    if (!cfg.nnsdk.empty()) setenv("NIER_NNSDK_PATH", cfg.nnsdk.c_str(), 1);
    // Probe that the native process can actually POSIX-open the game files
    // (File Picker URI grant does not always expose a real POSIX path).
    {
        auto probe = [](const std::string& p) -> std::string {
            int fd = open(p.c_str(), O_RDONLY);
            if (fd < 0) return "MISS";
            off_t sz = lseek(fd, 0, SEEK_END);
            close(fd);
            return "OK(" + std::to_string((long long)sz) + ")";
        };
        Trace("probe", "main=" + probe(cfg.exefs + "/main")
              + " args=" + probe(root + "/romfs/natives/NSW/runtime.args")
              + " pak=" + probe(root + "/romfs/re_chunk_000.pak"));
    }

    if (!surface_id.empty() && surface_id != "not-created") {
        char* end = nullptr;
        uint64_t sid = std::strtoull(surface_id.c_str(), &end, 10);
        OHNativeWindow* window = nullptr;
        int32_t rc = OH_NativeWindow_CreateNativeWindowFromSurfaceId(sid, &window);
        if (rc != 0 || !window) {
            LOGE("CreateNativeWindowFromSurfaceId(%{public}s) = %{public}d", surface_id.c_str(), rc);
            Trace("surface_fail", "sid=" + surface_id + " rc=" + std::to_string(rc));
            return -2;
        }
        cfg.native_window = window;
    }

    cfg.window_state = &g_window;
    g_window.window.store(const_cast<void*>(reinterpret_cast<const void*>(cfg.native_window)), std::memory_order_release);
    g_window.serial.fetch_add(1, std::memory_order_release);
    cfg.input = g_input_enabled.load() ? &g_input : nullptr;
    cfg.text_input = &g_text;
    cfg.ask_text = &OhosAskText;
    // Vulkan surface is already OHOS (vkCreateSurfaceOHOS, see ohos/surface/).

    ProbeExecMem();
    Trace("before_nier_run", "window=" + std::to_string((uintptr_t)cfg.native_window));
    int rc = nier_run(cfg);
    Trace("nier_run_done", "rc=" + std::to_string(rc));
    return rc;
}

void RunExecute(napi_env /*env*/, void* data) {
    auto* state = static_cast<RunState*>(data);
    // Upstream loader/crash handler write diagnostics to stdout/stderr. On OHOS
    // those go nowhere, so redirect them to a file we can pull with hdc -b.
    // Always write to the app sandbox (readable via hdc -b), not the user-picked
    // config folder which may be outside our shell-visible paths.
    {
        // Log into the user-picked settings/data folder (cfgDir) so it can be read/copied from the file
        // manager without hdc -b; fall back to the sandbox path if that folder is not writable.
        const std::string sandbox = "/data/storage/el2/base/haps/entry/files/loader_stdout.log";
        std::string log = sandbox;
        if (!state->internal_dir.empty()) {
            const std::string wanted = state->internal_dir + "/loader_stdout.log";
            if (FILE* probe = fopen(wanted.c_str(), "a")) {
                fclose(probe);
                log = wanted;
            }
        }
        (void)freopen(log.c_str(), "w", stdout);
        (void)freopen(log.c_str(), "a", stderr);
        setvbuf(stdout, nullptr, _IOLBF, 0);
    }
    state->rc = MHRiseRunOnce(state->exefs, state->nnsdk, state->surface_id,
                              state->width, state->height, state->internal_dir);
    fflush(stdout); fflush(stderr);
}

void RunComplete(napi_env env, napi_status status, void* data) {
    auto* state = static_cast<RunState*>(data);
    if (state->work) napi_delete_async_work(env, state->work);
    g_running.store(false);
    napi_value out = nullptr;
    if (status == napi_ok) {
        napi_create_int32(env, state->rc, &out);
        napi_resolve_deferred(env, state->deferred, out);
    } else {
        napi_value msg = nullptr;
        napi_create_string_utf8(env, "nier_run failed", NAPI_AUTO_LENGTH, &msg);
        napi_create_error(env, nullptr, msg, &out);
        napi_reject_deferred(env, state->deferred, out);
    }
    delete state;
}

napi_value StartRuntime(napi_env env, napi_callback_info info) {
    InitGamepad();  // lazy, once; failure degrades to touch/virtual buttons
    auto state = std::make_unique<RunState>();
    if (GetStringArg(env, info, 0, &state->exefs) != napi_ok || state->exefs.empty())
        return ThrowErr(env, "startRuntime expects exefsPath");
    GetStringArg(env, info, 1, &state->surface_id);
    GetStringArg(env, info, 2, &state->internal_dir);  // app filesDir, for saves/cache
    {
        std::lock_guard<std::mutex> guard(g_lock);
        if (state->surface_id.empty()) state->surface_id = g_surface_id;
    }

    if (g_running.exchange(true)) return ThrowErr(env, "runtime already running");

    napi_value promise = nullptr;
    if (napi_create_promise(env, &state->deferred, &promise) != napi_ok) {
        g_running.store(false);
        return ThrowErr(env, "cannot create promise");
    }
    napi_value name = nullptr;
    napi_create_string_utf8(env, "MHRiseStartRuntime", NAPI_AUTO_LENGTH, &name);
    if (napi_create_async_work(env, nullptr, name, RunExecute, RunComplete,
                               state.get(), &state->work) != napi_ok ||
        napi_queue_async_work(env, state->work) != napi_ok) {
        g_running.store(false);
        napi_value err = nullptr;
        napi_create_error(env, nullptr, name, &err);
        napi_reject_deferred(env, state->deferred, err);
        return ThrowErr(env, "cannot queue runtime work");
    }
    state.release();
    return promise;
}

napi_value StopRuntime(napi_env env, napi_callback_info /*info*/) {
    // TODO(OHOS): nier_run has no cancellation API. Native worker returns when
    // nnMain exits; stopRuntime only marks the stopped state.
    g_running.store(false);
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value NumArg(napi_env env, napi_value v, double* out) {
    napi_valuetype t = napi_undefined;
    if (napi_typeof(env, v, &t) != napi_ok || (t != napi_number && t != napi_boolean)) return nullptr;
    double result = 0;
    if (t == napi_boolean) {
        bool b = false;
        if (napi_get_value_bool(env, v, &b) != napi_ok) return nullptr;
        result = b ? 1 : 0;
    } else if (napi_get_value_double(env, v, &result) != napi_ok) return nullptr;
    *out = result;
    return v;
}

napi_value SetInputEnabled(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 1) return ThrowErr(env, "setInputEnabled expects boolean");
    double enabled = 0;
    if (!NumArg(env, argv[0], &enabled)) return ThrowErr(env, "setInputEnabled expects boolean");
    g_input_enabled.store(enabled != 0);
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value SetButton(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 2) return ThrowErr(env, "setButton expects (bit, down)");
    double bit = 0, down = 0;
    if (!NumArg(env, argv[0], &bit) || !NumArg(env, argv[1], &down)) return ThrowErr(env, "setButton expects (bit, down)");
    uint64_t mask = bit >= 0 && bit < 64 ? (1ull << static_cast<int>(bit)) : 0;
    if (!mask) return ThrowErr(env, "setButton bit out of range");
    if (down != 0) {
        g_input.buttons.fetch_or(mask);
        timespec ts{};
        clock_gettime(CLOCK_MONOTONIC, &ts);
        g_input.latched.fetch_or(mask);
        g_input.latched_until_ns.store(static_cast<int64_t>(ts.tv_sec) * 1000000000LL + ts.tv_nsec + 60000000LL); // ~4 frames, matches android_main.cpp latch()
    } else {
        g_input.buttons.fetch_and(~mask);
    }
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// ---- Live settings switches (mirror of runtime/src/nnsdk/ini.h semantics) ----
// <NIER_DATA>/mhr.ini: one "name = value" per line. The runtime's LiveFlags
// thread re-reads the file every second, so writes from this panel take effect
// in-game without a restart — the same channel Android's settings menu uses.
std::string IniPath() {
    const char* env = getenv("NIER_DATA");
    return (g_data_dir.empty() ? (env ? env : ".") : g_data_dir) + "/mhr.ini";
}

std::string IniTrim(const std::string& s) {
    const size_t a = s.find_first_not_of(" \t\r\n");
    if (a == std::string::npos) return {};
    return s.substr(a, s.find_last_not_of(" \t\r\n") - a + 1);
}

napi_value SetIni(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 2)
        return ThrowErr(env, "setIni expects (name, value)");
    std::string name, value;
    if (GetStringArg(env, info, 0, &name) != napi_ok || GetStringArg(env, info, 1, &value) != napi_ok)
        return ThrowErr(env, "setIni expects (name, value)");
    if (name.empty() || name.find('/') != std::string::npos) return ThrowErr(env, "setIni bad name");
    // value "": remove the line (and the marker file), like nnsdk::ini::set(name, "").
    std::vector<std::string> lines;
    bool done = false;
    if (FILE* f = fopen(IniPath().c_str(), "r")) {
        char buf[1024];
        while (fgets(buf, sizeof buf, f)) {
            std::string line = buf;
            while (!line.empty() && (line.back() == '\n' || line.back() == '\r')) line.pop_back();
            const std::string t = IniTrim(line);
            const size_t eq = t.find('=');
            if (!t.empty() && t[0] != '#' && t[0] != ';' && t[0] != '[' && eq != std::string::npos &&
                IniTrim(t.substr(0, eq)) == name) {
                if (!done && !value.empty()) lines.push_back(name + " = " + value);
                done = true;
                continue;
            }
            lines.push_back(line);
        }
        fclose(f);
    }
    if (!done && !value.empty()) lines.push_back(name + " = " + value);
    const std::string tmp = IniPath() + ".tmp";
    bool wrote = false;
    if (FILE* f = fopen(tmp.c_str(), "w")) {
        for (const std::string& l : lines) fprintf(f, "%s\n", l.c_str());
        fclose(f);
        wrote = rename(tmp.c_str(), IniPath().c_str()) == 0;
    }
    LOGI("setIni %{public}s=%{public}s path=%{public}s wrote=%{public}s g_data_dir=%{public}s",
         name.c_str(), value.c_str(), IniPath().c_str(), wrote ? "yes" : "NO",
         g_data_dir.empty() ? "(empty)" : g_data_dir.c_str());
    const char* d = getenv("NIER_DATA");
    if (d) unlink((std::string(d) + "/" + name).c_str());
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value SetEnvVar(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 2)
        return ThrowErr(env, "setEnv expects (name, value)");
    std::string name, value;
    if (GetStringArg(env, info, 0, &name) != napi_ok || GetStringArg(env, info, 1, &value) != napi_ok)
        return ThrowErr(env, "setEnv expects (name, value)");
    if (name.empty() || name.find('=') != std::string::npos) return ThrowErr(env, "setEnv bad name");
    // Runtime env settings (Mesa TU_DEBUG and the like): the game thread reads
    // them at start, so the UI asks for a restart after changing one.
    setenv(name.c_str(), value.c_str(), 1);
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value GetIni(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 1)
        return ThrowErr(env, "getIni expects (name)");
    std::string name;
    if (GetStringArg(env, info, 0, &name) != napi_ok) return ThrowErr(env, "getIni expects (name)");
    std::string value;
    if (FILE* f = fopen(IniPath().c_str(), "r")) {
        char buf[1024];
        while (fgets(buf, sizeof buf, f)) {
            std::string line = buf;
            while (!line.empty() && (line.back() == '\n' || line.back() == '\r')) line.pop_back();
            const std::string t = IniTrim(line);
            const size_t eq = t.find('=');
            if (!t.empty() && t[0] != '#' && t[0] != ';' && t[0] != '[' && eq != std::string::npos &&
                IniTrim(t.substr(0, eq)) == name) {
                value = IniTrim(t.substr(eq + 1));
                break;
            }
        }
        fclose(f);
    }
    napi_value out = nullptr;
    napi_create_string_utf8(env, value.c_str(), value.size(), &out);
    return out;
}

napi_value SetStick(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 3) return ThrowErr(env, "setStick expects (index, x, y)");
    double idxd = 0, x = 0, y = 0;
    if (!NumArg(env, argv[0], &idxd) || !NumArg(env, argv[1], &x) || !NumArg(env, argv[2], &y)) return ThrowErr(env, "setStick expects (index, x, y)");
    int pair = static_cast<int>(idxd);
    if (pair < 0 || pair > 1) return ThrowErr(env, "setStick pair out of range (0=left, 1=right)");
    auto to_stick = [](double v) -> int32_t {
        v = v < -1.0 ? -1.0 : (v > 1.0 ? 1.0 : v);  // ponytail: std::clamp via comparison, no <algorithm>
        return static_cast<int32_t>(std::lround(v * 32767.0));
    };
    g_input.sticks[pair * 2].store(to_stick(x));
    g_input.sticks[pair * 2 + 1].store(to_stick(y));
    // Deep-touch base: the swipe's smoothed right stick also feeds camera_swipe, the same
    // handoff android_main.cpp nativeTouch does (camera_swipe::touch_stick). ArkTS zeroes
    // axes the module owns before calling, so these are the leftover stick values.
    if (pair == 1 && camera_swipe::touch_stick)
        camera_swipe::touch_stick(static_cast<float>(x), static_cast<float>(y), x != 0.0 || y != 0.0);
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value SetTouch(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 3) return ThrowErr(env, "setTouch expects (x, y, state)");
    double xd = 0, yd = 0, sd = 0;
    if (!NumArg(env, argv[0], &xd) || !NumArg(env, argv[1], &yd) || !NumArg(env, argv[2], &sd)) return ThrowErr(env, "setTouch expects (x, y, state)");
    uint32_t x = static_cast<uint32_t>(std::lround(xd));
    uint32_t y = static_cast<uint32_t>(std::lround(yd));
    uint64_t point = (static_cast<uint64_t>(y) << 32) | x;  // x low32, y high32 — matches android_main.cpp touch_point()
    uint32_t state = static_cast<uint32_t>(sd);
    if (state == 1) {
        g_input.touch_start.store(point);
        g_input.touch_last.store(point);
        g_input.touch_serial.fetch_add(1);  // last write, as in android_main.cpp
    } else if (state == 0) {
        g_input.touch_last.store(point);
    }
    g_input.touch_state.store(state > 2 ? 2 : state);
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// ---- Deep-touch base: per-finger touch + camera swipe (Android GameActivity semantics) ----

// Per-finger table for setTouchEx. NnsdkInput keeps ONE panel touch slot (android_main.cpp
// touch_point): ids stop a second finger's moves from clobbering it, and lifting the tracked
// finger promotes the oldest still-down one as a fresh panel touch.
struct ExFinger {
    int32_t id = -1;     // ArkTS TouchObject.id
    bool down = false;
    uint64_t point = 0;  // x low32 | y high32, window pixels — android_main.cpp touch_point()
};
ExFinger g_ex_fingers[10];
int32_t g_ex_active = -1;  // id that currently owns the NnsdkInput touch slot

void ExWriteDown(uint64_t point) {
    g_input.touch_start.store(point);
    g_input.touch_last.store(point);
    g_input.touch_state.store(1);
    g_input.touch_serial.fetch_add(1);  // last write, as android_main.cpp touch_point()
}

napi_value SetTouchEx(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value argv[4] = {nullptr};
    double idd = 0, xd = 0, yd = 0, sd = 0;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 4 ||
        !NumArg(env, argv[0], &idd) || !NumArg(env, argv[1], &xd) || !NumArg(env, argv[2], &yd) ||
        !NumArg(env, argv[3], &sd))
        return ThrowErr(env, "setTouchEx expects (id, x, y, state)");
    const int32_t id = static_cast<int32_t>(idd);
    const uint64_t point = (static_cast<uint64_t>(static_cast<uint32_t>(std::lround(yd))) << 32) |
                           static_cast<uint32_t>(std::lround(xd));
    const int state = static_cast<int>(sd);
    if (state < 0 || state > 3) return ThrowErr(env, "setTouchEx state: 0 up, 1 down, 2 cancel, 3 move");

    // The port's own controls: they place themselves in fractions of the surface, so the shell's vp coordinates go
    // in normalized (the runtime's own scaling stays the only place that decides where a control is).
    int consumed = 0;
    // Always feed the pad: while it is hidden (loading auto-hide / 触控按键显示隐藏) the runtime keeps the
    // gear on screen and its finger() hidden branch turns a gear tap into the settings request. Gating this on
    // g_touch_visible() left the gear drawn but untappable, so the pad could never be brought back.
    if (g_touch_finger && g_touch_surface_w > 0 && g_touch_surface_h > 0) {
        consumed = g_touch_finger(id, static_cast<float>(xd) / g_touch_surface_w,
                                  static_cast<float>(yd) / g_touch_surface_h, state);
    }
    // A finger a control took is the overlay's alone: it must not also reach the game's own touch channel (a thumb
    // on a button would turn the camera). The shell is told with the return value; the table is left untouched.
    if (consumed) {
        napi_value taken = nullptr;
        napi_create_int32(env, 1, &taken);
        return taken;
    }
    ExFinger* slot = nullptr;
    for (ExFinger& f : g_ex_fingers)
        if (f.id == id && f.down) { slot = &f; break; }
    if (!slot) {
        for (ExFinger& f : g_ex_fingers)
            if (!f.down) { slot = &f; break; }
    }
    if (state == 1) {  // down: a new panel touch (touch_point ACTION_DOWN)
        if (slot) {
            slot->id = id;
            slot->down = true;
            slot->point = point;
            g_ex_active = id;
            ExWriteDown(point);
        }  // table full (10 fingers): drop, as Android MAX_FINGERS would
    } else if (state == 3) {  // move: the panel slot only follows the active finger
        if (slot && slot->down) {
            slot->point = point;
            if (g_ex_active == id) g_input.touch_last.store(point);  // state stays 1, ACTION_MOVE
        }
    } else if (state == 0 || state == 2) {  // up / cancel (ACTION_UP / ACTION_CANCEL)
        if (slot && slot->down && slot->id == id) {
            slot->down = false;
            slot->id = -1;
            if (g_ex_active == id) {
                g_input.touch_last.store(point);
                g_input.touch_state.store(state == 2 ? 2u : 0u);
                g_ex_active = -1;
                for (const ExFinger& f : g_ex_fingers) {  // promote the oldest still-down finger
                    if (f.down) {
                        g_ex_active = f.id;
                        ExWriteDown(f.point);
                        break;
                    }
                }
            }
        }
    }
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// ---- The port's own on-screen controls: size, switches, editor ----
// The shell's fingers arrive in its own units (vp); the overlay places controls in fractions of the surface, so it
// needs the surface's size in those same units. Reported from the XComponent's onAreaChange.
napi_value SetSurfaceSize(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr};
    double w = 0, h = 0;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 2 ||
        !NumArg(env, argv[0], &w) || !NumArg(env, argv[1], &h))
        return ThrowErr(env, "setSurfaceSize expects (w, h)");
    if (w > 0 && h > 0) {
        g_touch_surface_w = static_cast<float>(w);
        g_touch_surface_h = static_cast<float>(h);
    }
    ResolveTouchControls();
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// Device stats from the ArkTS shell's poll (batteryInfo.batteryTemperature in tenths of °C, thermal.getLevel()
// 0..6): the only permission-free temperature source on OHOS. Pushed into the runtime's HUD (thermal_hud).
napi_value SetDeviceStats(napi_env env, napi_callback_info info) {
    size_t argc = 4;
    napi_value argv[4] = {nullptr};
    double temp = 0, level = 0, uv = 0, ma = 0;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 2 ||
        !NumArg(env, argv[0], &temp) || !NumArg(env, argv[1], &level))
        return ThrowErr(env, "setDeviceStats expects (tempTenths, thermalLevel, voltageUv?, nowCurrentMa?)");
    if (argc > 2 && !NumArg(env, argv[2], &uv)) uv = 0;
    if (argc > 3 && !NumArg(env, argv[3], &ma)) ma = 0;
    ResolveTouchControls();
    if (g_thermal_set) g_thermal_set(static_cast<int32_t>(temp), static_cast<int32_t>(level));
    if (g_power_set) g_power_set(static_cast<int32_t>(uv), static_cast<int32_t>(ma));
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// Settings -> Touch: the runtime overlay's own switches (they do nothing when the overlay is absent).
napi_value TouchOverlay(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr};
    std::string action;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 1 ||
        GetStringArg(env, info, 0, &action) != napi_ok)
        return ThrowErr(env, "touchOverlay expects (action)");
    ResolveTouchControls();
    double value = 0;
    const bool has_value = argc > 1 && NumArg(env, argv[1], &value) != nullptr;
    if (action == "support") {
        // Does this runtime built the overlay at all? The shell picks its layer with it.
        napi_value on = nullptr;
        napi_create_int32(env, g_touch_finger ? 1 : 0, &on);
        return on;
    }
    if (action == "pollSettings") {
        napi_value r = nullptr;
        napi_create_int32(env, g_touch_poll_settings ? g_touch_poll_settings() : 0, &r);
        return r;
    }
    if (action == "pollVibrate") {
        napi_value r = nullptr;
        napi_create_int32(env, g_touch_poll_vibrate ? g_touch_poll_vibrate() : 0, &r);
        return r;
    }
    if (action == "visible" && has_value && g_touch_set_visible) g_touch_set_visible(value != 0 ? 1 : 0);
    else if (action == "edit" && g_touch_edit_begin) g_touch_edit_begin(1);
    else if (action == "showmode" && has_value) g_touch_show_mode.store(value == 2 ? 2 : (value == 1 ? 1 : 0));
    const int state = (action == "editing" && g_touch_editing) ? g_touch_editing()
                     : (action == "visible" && g_touch_visible) ? g_touch_visible()
                                                               : 0;
    napi_value out = nullptr;
    napi_create_int32(env, state, &out);
    return out;
}

napi_value CameraSwipe(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3] = {nullptr};
    double dx = 0, dy = 0;
    bool eligible = false;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 3 ||
        !NumArg(env, argv[0], &dx) || !NumArg(env, argv[1], &dy) ||
        napi_get_value_bool(env, argv[2], &eligible) != napi_ok)
        return ThrowErr(env, "cameraSwipe expects (dx, dy, eligible)");
    // android_main.cpp nativeCameraSwipe: ineligible drags reset the learned axes and drop
    // the queued motion; eligible ones accumulate and return the fresh direct-axis mask.
    unsigned mask = 0;
    if (camera_swipe::add) {
        if (!eligible && camera_swipe::set_direct && camera_swipe::discard_motion) {
            camera_swipe::set_direct(0);
            camera_swipe::discard_motion();
        } else if (eligible) {
            mask = camera_swipe::add(dx, dy) & 3u;
        }
    }
    napi_value out = nullptr;
    napi_create_uint32(env, mask, &out);
    return out;
}

// android_main.cpp's menu handoff: rise_menu_pointer calls back with the synthesized
// A-button press that confirms the highlighted item (g_menu_buttons bit 0 there, the
// same NpadButton bit here), released on cancel/up.
void menu_confirm(bool down) {
    if (down) g_input.buttons.fetch_or(1u);
    else g_input.buttons.fetch_and(~1ull);
}

napi_value TouchHudSet(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr};
    double dx = 0, dy = 0;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 2 ||
        !NumArg(env, argv[0], &dx) || !NumArg(env, argv[1], &dy))
        return ThrowErr(env, "touchHudSet expects (dx, dy)");
    ResolveTouchControls();
    if (g_touch_set_hud) g_touch_set_hud(static_cast<float>(dx), static_cast<float>(dy));
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// The game's HUD canvas (1920x1080 at 16:9) as the window patch built it, pushed once to the touch overlay so the
// item bar's rect is computed where the game really draws it (the canvas is fitted and centred in the window).
static bool g_canvas_pushed = false;
static void PushCanvasOnce() {
    if (g_canvas_pushed) return;
    g_canvas_pushed = true;
    double shape = 0;
    if (&game_window::shape != nullptr) shape = game_window::shape();
    double cw = 1920, ch = 1080;
    if (shape > 16.0 / 9.0) { cw = 1080 * shape; ch = 1080; }
    else if (shape > 0 && shape < 16.0 / 9.0) { cw = 1920; ch = 1920 / shape; }
    if (g_touch_set_canvas) g_touch_set_canvas(static_cast<float>(cw), static_cast<float>(ch));
}

// touchItemRect(): [x0, y0, x1, y1] of the item slider normalized to the surface, or [] when unknown.
napi_value TouchItemRect(napi_env env, napi_callback_info /*info*/) {
    ResolveTouchControls();
    PushCanvasOnce();
    napi_value out = nullptr;
    napi_create_array(env, &out);
    if (!g_touch_item_rect) return out;
    float r[4] = {0, 0, 0, 0};
    if (!g_touch_item_rect(r)) return out;
    for (uint32_t i = 0; i < 4; i++) {
        napi_value v = nullptr;
        napi_create_double(env, static_cast<double>(r[i]), &v);
        napi_set_element(env, out, i, v);
    }
    return out;
}

napi_value TouchHudPoll(napi_env env, napi_callback_info /*info*/) {
    ResolveTouchControls();
    float dx = 0, dy = 0;
    if (!g_touch_poll_hud || !g_touch_poll_hud(&dx, &dy)) {
        napi_value empty = nullptr;
        napi_create_string_utf8(env, "", NAPI_AUTO_LENGTH, &empty);
        return empty;
    }
    char buf[64];
    snprintf(buf, sizeof buf, "%.5f,%.5f", dx, dy);
    napi_value out = nullptr;
    napi_create_string_utf8(env, buf, NAPI_AUTO_LENGTH, &out);
    return out;
}

napi_value HudPosition(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3] = {nullptr};
    double part = 0, x = 0, y = 0;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 3 ||
        !NumArg(env, argv[0], &part) || !NumArg(env, argv[1], &x) || !NumArg(env, argv[2], &y))
        return ThrowErr(env, "hudPosition expects (part, x, y)");
    // android_main.cpp nativeHudPosition: screen-normalized HUD part drag position.
    if (rise_hud_layout::position)
        rise_hud_layout::position(static_cast<int>(part), static_cast<float>(x), static_cast<float>(y));
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value MenuPoint(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3] = {nullptr};
    double action = 0, x = 0, y = 0;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 3 ||
        !NumArg(env, argv[0], &action) || !NumArg(env, argv[1], &x) || !NumArg(env, argv[2], &y))
        return ThrowErr(env, "menuPoint expects (action, x, y)");
    // android_main.cpp nativeMenuPoint: normalized-screen tap on the live menu
    // (0/1/2/4/5 = tap/move/cancel/…), confirm drives the synthesized A button.
    if (rise_menu_pointer::point)
        rise_menu_pointer::point(static_cast<int>(action), static_cast<float>(x), static_cast<float>(y), menu_confirm);
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value ItemPouchPoint(napi_env env, napi_callback_info info) {
    size_t argc = 3;
    napi_value argv[3] = {nullptr};
    double action = 0, x = 0, y = 0;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 3 ||
        !NumArg(env, argv[0], &action) || !NumArg(env, argv[1], &x) || !NumArg(env, argv[2], &y))
        return ThrowErr(env, "itemPouchPoint expects (action, x, y)");
    // android_main.cpp nativeItemPouchPoint: item-pouch drag selects its grid item.
    if (rise_menu_pointer::item_pouch_point)
        rise_menu_pointer::item_pouch_point(static_cast<int>(action), static_cast<float>(x), static_cast<float>(y), menu_confirm);
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value GameTouchState(napi_env env, napi_callback_info /*info*/) {
    // Android: nativeTouchState -> rise_touch::state(). libnier.so now exports the real
    // touch-state stack (rise_touch_ohos.cpp); the weak-null branch stays for shells
    // linking an older runtime built without it. Returns Menu while the Lua sampling
    // stack is unported, matching the Android sampling-timeout behavior.
    const unsigned state = rise_touch::state ? rise_touch::state() : 0u;
    if (g_touch_set_state) g_touch_set_state(state);  // runtime pad reads CanRun (4) for XTH AutoR
    napi_value out = nullptr;
    napi_create_uint32(env, state, &out);
    return out;
}

// ---- GameControllerKit gamepad (dlopen, no hard link) -----------------------
// Mirrors the C ABI of GameControllerKit/game_pad*.h so this TU builds without
// the SDK headers and without linking libohgame_controller.z.so. See ohos/hid/.
using GckError = int32_t;                       // GameController_ErrorCode (0 == success)
using GckButtonCb = void (*)(const void*);
using GckAxisCb = void (*)(const void*);
using GckButtonReg = GckError (*)(GckButtonCb);
using GckAxisReg = GckError (*)(GckAxisCb);
using GckActionGet = GckError (*)(const void*, int32_t*);
using GckSourceGet = GckError (*)(const void*, int32_t*);
using GckAxisGet = GckError (*)(const void*, double*);

enum class GpadState : int { UNINIT = 0, READY = 1, FAILED = 2 };
std::atomic<int> g_gamepad_state{static_cast<int>(GpadState::UNINIT)};
void* g_gamepad_lib = nullptr;
GckActionGet gp_action = nullptr;   // DOWN=0, UP=1
GckSourceGet gp_source = nullptr;   // LEFT_THUMBSTICK=1, RIGHT_THUMBSTICK=2
GckAxisGet gp_axis_x = nullptr, gp_axis_y = nullptr, gp_axis_z = nullptr, gp_axis_rz = nullptr;

// Button remapping (SettingsMenu's Controller section): mhr.ini "map_<NAME>" holds
// the target NpadButton bit index, or "off". Loaded once, on the first event.
struct GpMapEntry { uint64_t from; uint64_t to; };
GpMapEntry g_gp_map[16] = {};
bool g_gp_map_ready = false;

void GpMapLoad() {
    const uint64_t defs[16] = {NPAD_A, NPAD_B, NPAD_X, NPAD_Y, NPAD_L, NPAD_R, NPAD_ZL, NPAD_ZR,
                               NPAD_PLUS, NPAD_MINUS, NPAD_LEFT, NPAD_UP, NPAD_RIGHT, NPAD_DOWN,
                               NPAD_STICK_L, NPAD_STICK_R};
    const char* names[16] = {"A", "B", "X", "Y", "L", "R", "ZL", "ZR",
                             "PLUS", "MINUS", "LEFT", "UP", "RIGHT", "DOWN", "STICK_L", "STICK_R"};
    for (int i = 0; i < 16; i++) {
        g_gp_map[i].from = defs[i];
        g_gp_map[i].to = defs[i];
        std::string key = std::string("map_") + names[i];
        // (same file format as SetIni/GetIni below)
        std::string value;
        if (FILE* f = fopen(IniPath().c_str(), "r")) {
            char buf[1024];
            while (fgets(buf, sizeof buf, f)) {
                std::string line = buf;
                while (!line.empty() && (line.back() == '\n' || line.back() == '\r')) line.pop_back();
                const std::string t = IniTrim(line);
                const size_t eq = t.find('=');
                if (!t.empty() && t[0] != '#' && t[0] != ';' && t[0] != '[' && eq != std::string::npos &&
                    IniTrim(t.substr(0, eq)) == key) {
                    value = IniTrim(t.substr(eq + 1));
                    break;
                }
            }
            fclose(f);
        }
        if (value == "off") g_gp_map[i].to = 0;
        else if (!value.empty()) {
            const long b = strtol(value.c_str(), nullptr, 10);
            if (b >= 0 && b < 64) g_gp_map[i].to = 1ull << b;
        }
    }
    g_gp_map_ready = true;
}

void GpActivity() {
    timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    g_gp_last_ns.store(static_cast<int64_t>(ts.tv_sec) * 1000000000LL + ts.tv_nsec, std::memory_order_relaxed);
}

void GpButton(const void* e, uint64_t mask) {
    GpActivity();
    if (!g_gp_map_ready) GpMapLoad();
    for (int i = 0; i < 16; i++) {
        if (g_gp_map[i].from == mask) { mask = g_gp_map[i].to; break; }
    }
    if (!mask) return;
    int32_t act = 1;
    if (!e || !gp_action || gp_action(e, &act) != 0) return;
    timespec ts{};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    int64_t now = static_cast<int64_t>(ts.tv_sec) * 1000000000LL + ts.tv_nsec;
    if (act == 0) {  // DOWN
        g_input.buttons.fetch_or(mask);
        g_input.latched.fetch_or(mask);
        g_input.latched_until_ns.store(now + 60000000LL);
    } else {
        g_input.buttons.fetch_and(~mask);
    }
}

// One callback per button; each closure only differs by the NpadButton mask.
#define GP_BTN(fn, mask) static void fn(const void* e) { GpButton(e, mask); }
GP_BTN(gp_a, NPAD_A) GP_BTN(gp_b, NPAD_B) GP_BTN(gp_x, NPAD_X) GP_BTN(gp_y, NPAD_Y)
GP_BTN(gp_l, NPAD_L) GP_BTN(gp_r, NPAD_R) GP_BTN(gp_zl, NPAD_ZL) GP_BTN(gp_zr, NPAD_ZR)
GP_BTN(gp_plus, NPAD_PLUS) GP_BTN(gp_minus, NPAD_MINUS)
GP_BTN(gp_left, NPAD_LEFT) GP_BTN(gp_up, NPAD_UP) GP_BTN(gp_right, NPAD_RIGHT) GP_BTN(gp_down, NPAD_DOWN)
GP_BTN(gp_lstick, NPAD_STICK_L) GP_BTN(gp_rstick, NPAD_STICK_R)
#undef GP_BTN

double GpAxisValue(GckAxisGet f, const void* e) {
    double v = 0;
    if (!f || f(e, &v) != 0 || std::isnan(v) || std::isinf(v)) return 0;
    if (std::fabs(v) > 1.0001) v /= (std::fabs(v) <= 255.5 ? 255.0 : 32767.0);
    return v > 1 ? 1 : v < -1 ? -1 : v;
}

void GpAxis(const void* e) {
    GpActivity();
    int32_t src = -1;
    if (!e || !gp_source || gp_source(e, &src) != 0) return;
    if (src == 1) {  // LEFT_THUMBSTICK -> sticks[0],[1]
        g_input.sticks[0].store(static_cast<int32_t>(std::lround(GpAxisValue(gp_axis_x, e) * 32767)));
        g_input.sticks[1].store(static_cast<int32_t>(std::lround(-GpAxisValue(gp_axis_y, e) * 32767)));
    } else if (src == 2) {  // RIGHT_THUMBSTICK -> sticks[2],[3]
        double x = GpAxisValue(gp_axis_x, e), y = GpAxisValue(gp_axis_y, e);
        double z = GpAxisValue(gp_axis_z, e), rz = GpAxisValue(gp_axis_rz, e);
        if (z != 0 || rz != 0) { x = z; y = rz; }
        g_input.sticks[2].store(static_cast<int32_t>(std::lround(x * 32767)));
        g_input.sticks[3].store(static_cast<int32_t>(std::lround(-y * 32767)));
    }
}

void InitGamepad() {
    if (g_gamepad_state.load() != static_cast<int>(GpadState::UNINIT)) return;
    void* lib = dlopen("libohgame_controller.z.so", RTLD_NOW);
    if (!lib) {
        LOGE("GameControllerKit unavailable (%{public}s); touch controls only", dlerror());
        g_gamepad_state.store(static_cast<int>(GpadState::FAILED));
        return;
    }
#define GSYM(var, name) (*reinterpret_cast<void**>(&var) = dlsym(lib, name))
    GSYM(gp_action, "OH_GamePad_ButtonEvent_GetButtonAction");
    GSYM(gp_source, "OH_GamePad_AxisEvent_GetAxisSourceType");
    GSYM(gp_axis_x, "OH_GamePad_AxisEvent_GetXAxisValue");
    GSYM(gp_axis_y, "OH_GamePad_AxisEvent_GetYAxisValue");
    GSYM(gp_axis_z, "OH_GamePad_AxisEvent_GetZAxisValue");
    GSYM(gp_axis_rz, "OH_GamePad_AxisEvent_GetRZAxisValue");
#undef GSYM
    if (!gp_action || !gp_source) {
        LOGE("GameControllerKit event accessors missing; touch controls only");
        dlclose(lib);
        g_gamepad_state.store(static_cast<int>(GpadState::FAILED));
        return;
    }
    static const struct { const char* name; GckButtonCb cb; } kButtons[] = {
        {"OH_GamePad_ButtonA_RegisterButtonInputMonitor", gp_a},
        {"OH_GamePad_ButtonB_RegisterButtonInputMonitor", gp_b},
        {"OH_GamePad_ButtonX_RegisterButtonInputMonitor", gp_x},
        {"OH_GamePad_ButtonY_RegisterButtonInputMonitor", gp_y},
        {"OH_GamePad_LeftShoulder_RegisterButtonInputMonitor", gp_l},
        {"OH_GamePad_RightShoulder_RegisterButtonInputMonitor", gp_r},
        {"OH_GamePad_LeftTrigger_RegisterButtonInputMonitor", gp_zl},
        {"OH_GamePad_RightTrigger_RegisterButtonInputMonitor", gp_zr},
        {"OH_GamePad_ButtonMenu_RegisterButtonInputMonitor", gp_plus},
        {"OH_GamePad_ButtonHome_RegisterButtonInputMonitor", gp_minus},
        {"OH_GamePad_Dpad_LeftButton_RegisterButtonInputMonitor", gp_left},
        {"OH_GamePad_Dpad_UpButton_RegisterButtonInputMonitor", gp_up},
        {"OH_GamePad_Dpad_RightButton_RegisterButtonInputMonitor", gp_right},
        {"OH_GamePad_Dpad_DownButton_RegisterButtonInputMonitor", gp_down},
        {"OH_GamePad_LeftThumbstick_RegisterButtonInputMonitor", gp_lstick},
        {"OH_GamePad_RightThumbstick_RegisterButtonInputMonitor", gp_rstick},
    };
    static const char* kAxisRegs[] = {
        "OH_GamePad_LeftThumbstick_RegisterAxisInputMonitor",
        "OH_GamePad_RightThumbstick_RegisterAxisInputMonitor",
    };
    int ok = 0;
    for (const auto& b : kButtons) {
        GckButtonReg reg = nullptr;
        *reinterpret_cast<void**>(&reg) = dlsym(lib, b.name);
        if (reg && reg(b.cb) == 0) ++ok;
        else LOGE("gamepad register failed: %{public}s", b.name);
    }
    for (const char* name : kAxisRegs) {
        GckAxisReg reg = nullptr;
        *reinterpret_cast<void**>(&reg) = dlsym(lib, name);
        if (reg && reg(GpAxis) == 0) ++ok;
        else LOGE("gamepad register failed: %{public}s", name);
    }
    g_gamepad_lib = lib;  // keep loaded for the process lifetime
    g_gamepad_state.store(ok ? static_cast<int>(GpadState::READY)
                             : static_cast<int>(GpadState::FAILED));
    LOGI("gamepad monitors registered: %{public}d of %{public}zu", ok,
         sizeof(kButtons) / sizeof(kButtons[0]) + sizeof(kAxisRegs) / sizeof(kAxisRegs[0]));
    if (ok && !g_gp_watch_started.exchange(true)) {
        // MHGU-XX's TOUCH_AUTO: a controller in the player's hands hides the touch pad (gear included);
        // idle past the window shows it again. GCK has no connect/disconnect events, so activity is the signal.
        std::thread([] {
            constexpr int64_t kHideAfterNs = 500'000'000LL;     // half a second of controller use
            constexpr int64_t kShowAfterNs = 10'000'000'000LL;  // idle 10 s: touch pad back
            for (;;) {
                std::this_thread::sleep_for(std::chrono::milliseconds(500));
                if (!g_touch_set_gamepad) continue;
                const int64_t last = g_gp_last_ns.load(std::memory_order_relaxed);
                if (!last) continue;
                timespec ts{};
                clock_gettime(CLOCK_MONOTONIC, &ts);
                const int64_t now = static_cast<int64_t>(ts.tv_sec) * 1000000000LL + ts.tv_nsec;
                const int64_t idle = now - last;
                // 触控按键显示/隐藏: Auto hides while a controller is in use; 显示 (on) keeps the pad on screen.
                const bool auto_mode = g_touch_show_mode.load(std::memory_order_relaxed) == 0;
                const bool want_hidden = auto_mode && idle < (g_gp_hidden ? kShowAfterNs : kHideAfterNs);
                if (want_hidden != g_gp_hidden) {
                    g_gp_hidden = want_hidden;
                    g_touch_set_gamepad(want_hidden ? 1 : 0);
                    LOGI("touch pad %{public}s (controller %{public}s)", want_hidden ? "hidden" : "shown",
                         want_hidden ? "in hand" : "idle");
                }
            }
        }).detach();
    }
}

napi_value GamepadStatus(napi_env env, napi_callback_info /*info*/) {
    InitGamepad();  // lazy: first call registers (safe to call from startRuntime too)
    napi_value out = nullptr;
    napi_create_int32(env, g_gamepad_state.load(), &out);
    return out;
}

napi_value InitGamepadNApi(napi_env env, napi_callback_info /*info*/) {
    InitGamepad();
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// ---- text input NAPI: ArkTS hidden TextInput bridge -------------------------
// Returns 1 while a text request is pending (ArkTS should show the hidden input).
napi_value IsTextInput(napi_env env, napi_callback_info /*info*/) {
    napi_value out = nullptr;
    napi_create_int32(env, g_text_request_pending.load() ? 1 : 0, &out);
    return out;
}

napi_value TextHeader(napi_env env, napi_callback_info /*info*/) {
    std::string s = Utf16ToUtf8(g_text.header, 65);
    napi_value out = nullptr;
    napi_create_string_utf8(env, s.c_str(), NAPI_AUTO_LENGTH, &out);
    return out;
}

napi_value TextGuide(napi_env env, napi_callback_info /*info*/) {
    std::string s = Utf16ToUtf8(g_text.guide, 257);
    napi_value out = nullptr;
    napi_create_string_utf8(env, s.c_str(), NAPI_AUTO_LENGTH, &out);
    return out;
}

// Current editing buffer (UTF-8). Before submit it is the live text; after submit it is the answer.
napi_value CurrentText(napi_env env, napi_callback_info /*info*/) {
    std::lock_guard<std::mutex> guard(g_text_mutex);
    std::string s = Utf16ToUtf8(g_text.text, 501);
    napi_value out = nullptr;
    napi_create_string_utf8(env, s.c_str(), NAPI_AUTO_LENGTH, &out);
    return out;
}

// textInput(text, action): 0 insert/append, 1 submit, 2 backspace, 3 cancel.
napi_value TextInput(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 2)
        return ThrowErr(env, "textInput expects (text, action)");
    std::string text;
    if (GetStringArg(env, info, 0, &text) != napi_ok) return ThrowErr(env, "textInput expects a string");
    double actiond = 0;
    if (!NumArg(env, argv[1], &actiond)) return ThrowErr(env, "textInput expects an action");
    const int action = static_cast<int>(actiond);
    const uint32_t serial = g_text.serial;
    std::lock_guard<std::mutex> guard(g_text_mutex);
    if (action == 3) {  // cancel
        g_text.result = 0;
        g_text.length = 0;
        g_text.text[0] = 0;
        g_text.answered.store(serial, std::memory_order_release);
        g_text_request_pending.store(false);
    } else if (action == 1) {  // submit: answer is the accumulated buffer
        size_t n = 0;
        while (n < 500 && g_text.text[n]) ++n;
        g_text.length = static_cast<int32_t>(n);
        g_text.result = 1;
        g_text.answered.store(serial, std::memory_order_release);
        g_text_request_pending.store(false);
    } else if (action == 2) {  // backspace one UTF-16 code unit
        size_t n = 0;
        while (n < 500 && g_text.text[n]) ++n;
        if (n) g_text.text[--n] = 0;
        g_text.length = static_cast<int32_t>(n);
    } else {  // 0 insert/append: ArkTS forwards the delta typed since last change
        size_t n = 0;
        while (n < 500 && g_text.text[n]) ++n;
        char16_t delta[501] = {};
        Utf8ToUtf16(text, delta, 501);
        size_t d = 0;
        while (d < 500 - n && delta[d]) { g_text.text[n + d] = delta[d]; ++d; }
        g_text.text[n + d] = 0;
        g_text.length = static_cast<int32_t>(n + d);
    }
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value AppEvent(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    int32_t state = -1;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) == napi_ok && argc >= 1)
        napi_get_value_int32(env, argv[0], &state);
    napi_value out = nullptr;
    napi_create_int32(env, state, &out);
    return out;
}

// ---- Lua MOD UI bridge (mirror of GameActivity.showModUi/modsChanged/reloadScripts) ----
// Scripts reload in place through <data>/reframework/reload.request, the flag file
// tdb_lua.cpp's player probe looks for each frame. Game files still wait for a restart.
std::atomic<bool> g_mods_restart_pending{false};

std::string ModsDir() {
    const char* data = getenv("NIER_DATA");
    const char* internal = getenv("NIER_INTERNO");
    const std::string home = !g_data_dir.empty() ? g_data_dir
                              : (data ? data : (internal ? internal : "."));
    return home + "/reframework";
}

bool RequestScriptReload() {
    // No Lua runtime in this libnier.so: nothing would consume reload.request.
    if (mod_lua::set_menu == nullptr) return false;
    const std::string dir = ModsDir();
    mkdir(dir.c_str(), 0700);
    const std::string request = dir + "/reload.request";
    if (FILE* f = fopen(request.c_str(), "wb")) {
        fclose(f);
        LOGI("reloadScripts: request=%{public}s", request.c_str());
        return true;
    }
    LOGE("reloadScripts: cannot create %{public}s", request.c_str());
    return false;
}

napi_value ShowModUi(napi_env env, napi_callback_info /*info*/) {
    if (mod_lua::set_menu) {
        mod_lua::set_menu(true);
    } else {
        LOGI("showModUi: no Lua runtime in this build");
    }
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value ModsChanged(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr};
    bool game_files = false, scripts = false;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) == napi_ok) {
        if (argc >= 1) napi_get_value_bool(env, argv[0], &game_files);
        if (argc >= 2) napi_get_value_bool(env, argv[1], &scripts);
    }
    if (scripts && !RequestScriptReload()) game_files = true;
    if (game_files) g_mods_restart_pending.store(true);
    napi_value out = nullptr;
    napi_get_boolean(env, game_files, &out);
    return out;
}

napi_value ReloadScripts(napi_env env, napi_callback_info /*info*/) {
    napi_value out = nullptr;
    napi_get_boolean(env, RequestScriptReload(), &out);
    return out;
}

napi_value RestartGame(napi_env env, napi_callback_info /*info*/) {
    // TODO(OHOS): restarting needs EntryAbility.terminateSelf()+startAbility from the
    // ArkTS shell (Index.ets is owned by another change). Keep the request observable.
    g_mods_restart_pending.store(true);
    LOGI("restartGame: restart deferred to the ArkTS shell");
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// ---- Lua state for the MOD UI panel / report page (luaReport/luaScripts/luaErrors) ----
static std::string JsonStringArray(const std::vector<std::string>& items) {
    std::string out = "[";
    for (size_t i = 0; i < items.size(); ++i) {
        if (i) out += ',';
        out += '"';
        for (unsigned char c : items[i]) {
            if (c == '"') out += "\\\"";
            else if (c == '\\') out += "\\\\";
            else if (c == '\n') out += "\\n";
            else if (c == '\r') out += "\\r";
            else if (c == '\t') out += "\\t";
            else if (c < 0x20) { char b[8]; snprintf(b, sizeof(b), "\\u%04x", c); out += b; }
            else out += static_cast<char>(c);
        }
        out += '"';
    }
    out += ']';
    return out;
}

napi_value LuaReport(napi_env env, napi_callback_info /*info*/) {
    std::string text = "此版本未启用 Lua";
    if (&rise_lua_report_text != nullptr) {
        try { text = rise_lua_report_text(); } catch (...) { text = "此版本未启用 Lua"; }
    }
    napi_value out = nullptr;
    napi_create_string_utf8(env, text.c_str(), text.size(), &out);
    return out;
}

napi_value LuaScripts(napi_env env, napi_callback_info /*info*/) {
    std::vector<std::string> scripts;
    if (&rise_lua_scripts != nullptr) {
        try { scripts = rise_lua_scripts(); } catch (...) {}
    }
    const std::string json = JsonStringArray(scripts);
    napi_value out = nullptr;
    napi_create_string_utf8(env, json.c_str(), json.size(), &out);
    return out;
}

napi_value LuaErrors(napi_env env, napi_callback_info /*info*/) {
    std::vector<std::string> errors;
    if (&rise_lua_errors != nullptr) {
        try { errors = rise_lua_errors(); } catch (...) {}
    }
    const std::string json = JsonStringArray(errors);
    napi_value out = nullptr;
    napi_create_string_utf8(env, json.c_str(), json.size(), &out);
    return out;
}

// ---- Game rumble + gyro motion (Android RiseGameRumbleModule / RiseGyroMotionModule) ----
// rise_motion::Packet is the global mirror at the top of this file (weak-declaration area).

// Android nativeRead: Java polls ~16 ms and turns the floats into phone vibration.
// Returns "left,right" (%.4f); "" when the runtime lacks game_rumble or no fresh rumble.
// rise_touch::radial_geometry: 6 floats (cx, cy, rx, ry, click, angle) in window pixels.
// Returns an empty array when the ring isn't on screen.
napi_value RadialGeometry(napi_env env, napi_callback_info /*info*/) {
    napi_value out = nullptr;
    napi_create_array(env, &out);
    if (rise_touch::radial_geometry == nullptr) return out;
    float g[6] = {0, 0, 0, 0, 0, 0};
    if (!rise_touch::radial_geometry(g)) return out;
    for (int i = 0; i < 6; i++) {
        napi_value v = nullptr;
        napi_create_double(env, static_cast<double>(g[i]), &v);
        napi_set_element(env, out, static_cast<uint32_t>(i), v);
    }
    return out;
}

// nnsdk::gperf: tell the OHOS game service what this app is and how the scene looks.
// Details and the graceful degradation live in runtime/src/nnsdk/gperf.cpp.
napi_value GperfInit(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value argv[2] = {nullptr};
    std::string bundle, version;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 2 ||
        GetStringArg(env, info, 0, &bundle) != napi_ok || GetStringArg(env, info, 1, &version) != napi_ok)
        return ThrowErr(env, "gperfInit expects (bundleName, versionName)");
    if (nnsdk_gperf::init != nullptr) nnsdk_gperf::init(bundle.c_str(), version.c_str());
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// Returns [level, extra1, extra2] or an empty array when the device can't answer.
napi_value GperfQuery(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    double which = 0;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 1 ||
        !NumArg(env, argv[0], &which))
        return ThrowErr(env, "gperfQuery expects (0 thermal | 1 cpu | 2 gpu)");
    int a = -1, b = -1, c = -1;
    bool ok = false;
    if (which < 0.5) ok = nnsdk_gperf::query_thermal != nullptr && nnsdk_gperf::query_thermal(&a, &b, &c);
    else if (which < 1.5) ok = nnsdk_gperf::query_cpu != nullptr && nnsdk_gperf::query_cpu(&a, &b);
    else ok = nnsdk_gperf::query_gpu != nullptr && nnsdk_gperf::query_gpu(&a, &b);
    napi_value out = nullptr;
    napi_create_array(env, &out);
    if (!ok) return out;
    const int vals[3] = {a, b, c};
    const int n = which < 0.5 ? 3 : 2;
    for (int i = 0; i < n; i++) {
        napi_value v = nullptr;
        napi_create_int32(env, vals[i], &v);
        napi_set_element(env, out, static_cast<uint32_t>(i), v);
    }
    return out;
}

// Probe: which subsystem claimed a touch. owner: 0 game, 1 item bar, 2 radial, 3 blank-A.
napi_value DiagTouch(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value argv[5] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 5) {
        return ThrowErr(env, "diagTouch expects (owner, x, y, w, h)");
    }
    double owner = 0, x = 0, y = 0, w = 0, h = 0;
    if (!NumArg(env, argv[0], &owner) || !NumArg(env, argv[1], &x) || !NumArg(env, argv[2], &y) ||
        !NumArg(env, argv[3], &w) || !NumArg(env, argv[4], &h)) {
        return ThrowErr(env, "diagTouch expects numbers");
    }
    if (nnsdk_diag_touch != nullptr)
        nnsdk_diag_touch(static_cast<int>(owner), static_cast<float>(x), static_cast<float>(y),
                         static_cast<float>(w), static_cast<float>(h));
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// Probe: the item bar bounds probe's current state and the box it resolved to.
napi_value DiagItemBar(napi_env env, napi_callback_info info) {
    size_t argc = 5;
    napi_value argv[5] = {nullptr};
    std::string state;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 5 ||
        GetStringArg(env, info, 0, &state) != napi_ok) {
        return ThrowErr(env, "diagItemBar expects (state, x0, y0, x1, y1)");
    }
    double x0 = 0, y0 = 0, x1 = 0, y1 = 0;
    if (!NumArg(env, argv[1], &x0) || !NumArg(env, argv[2], &y0) || !NumArg(env, argv[3], &x1) ||
        !NumArg(env, argv[4], &y1)) {
        return ThrowErr(env, "diagItemBar expects numbers after the state");
    }
    if (nnsdk_diag_item_bar != nullptr)
        nnsdk_diag_item_bar(state.c_str(), static_cast<float>(x0), static_cast<float>(y0),
                            static_cast<float>(x1), static_cast<float>(y1));
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// Probe: write the accumulated summary (call when leaving the game).
napi_value DiagSummary(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    std::string reason;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok) {
        return ThrowErr(env, "diagSummary expects (reason)");
    }
    if (argc >= 1 && GetStringArg(env, info, 0, &reason) != napi_ok) reason = "exit";
    if (nnsdk_diag_summary != nullptr) nnsdk_diag_summary(reason.c_str());
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value SetModUiOpacity(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value argv[1] = {nullptr};
    double pct = 94;
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 1 ||
        !NumArg(env, argv[0], &pct))
        return ThrowErr(env, "setModUiOpacity expects (percent)");
    if (rise_mod_ui_set_opacity != nullptr) rise_mod_ui_set_opacity(static_cast<float>(pct) / 100.0f);
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value RumbleRead(napi_env env, napi_callback_info /*info*/) {
    std::string text;
    if (&rise_rumble_read != nullptr) {
        try {
            float left = 0, right = 0;
            if (rise_rumble_read(&left, &right)) {
                char buf[64];
                snprintf(buf, sizeof(buf), "%.4f,%.4f", left, right);
                text = buf;
            }
        } catch (...) {}
    }
    napi_value out = nullptr;
    napi_create_string_utf8(env, text.c_str(), text.size(), &out);
    return out;
}

// Android nativeSample: sensor listener builds a Packet in motion.h field order.
napi_value MotionSample(napi_env env, napi_callback_info info) {
    const char* usage = "motionSample expects (ts, ax, ay, az, gx, gy, gz, rotation, sensitivity, deadzone, smoothing, shock, yaw, pitch)";
    size_t argc = 14;
    napi_value argv[14] = {nullptr};
    if (napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr) != napi_ok || argc < 14) return ThrowErr(env, usage);
    double d[14] = {0};
    for (size_t i = 0; i < 14; ++i) {
        if (!NumArg(env, argv[i], &d[i])) return ThrowErr(env, usage);
    }
    if (&rise_motion_publish != nullptr) {
        try {
            rise_motion::Packet p{};
            p.timestamp = static_cast<int64_t>(d[0]);
            p.acceleration[0] = static_cast<float>(d[1]);
            p.acceleration[1] = static_cast<float>(d[2]);
            p.acceleration[2] = static_cast<float>(d[3]);
            p.gyro[0] = static_cast<float>(d[4]);
            p.gyro[1] = static_cast<float>(d[5]);
            p.gyro[2] = static_cast<float>(d[6]);
            p.rotation = static_cast<int>(d[7]);
            p.sensitivity = static_cast<int>(d[8]);
            p.deadzone = static_cast<int>(d[9]);
            p.smoothing = static_cast<int>(d[10]);
            p.ignore_shock = d[11] != 0;
            p.invert_yaw = d[12] != 0;
            p.invert_pitch = d[13] != 0;
            rise_motion_publish(&p);
        } catch (...) {}
    }
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// Android nativeReset: publish(nullptr) clears the motion filter state.
napi_value MotionReset(napi_env env, napi_callback_info /*info*/) {
    if (&rise_motion_publish != nullptr) {
        try { rise_motion_publish(nullptr); } catch (...) {}
    }
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

// ---- Launcher-stage shader pack builder (Android GameShaderPackBuilder/ShaderPackBuildDialog) ----
napi_value ShaderPackStart(napi_env env, napi_callback_info info) {
    std::string game_root, data_dir;
    if (GetStringArg(env, info, 0, &game_root) != napi_ok || GetStringArg(env, info, 1, &data_dir) != napi_ok)
        return ThrowErr(env, "shaderPackStart expects (gameRoot, dataDir)");
    if (data_dir.empty()) return ThrowErr(env, "shaderPackStart expects a data dir");
    const std::string r = shaderpack::start(game_root, data_dir);
    napi_value out = nullptr;
    napi_create_string_utf8(env, r.c_str(), r.size(), &out);
    return out;
}

napi_value ShaderPackStatus(napi_env env, napi_callback_info /*info*/) {
    const std::string s = shaderpack::status();
    napi_value out = nullptr;
    napi_create_string_utf8(env, s.c_str(), s.size(), &out);
    return out;
}

napi_value ShaderPackCancel(napi_env env, napi_callback_info /*info*/) {
    shaderpack::cancel();
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value ShaderPackClear(napi_env env, napi_callback_info info) {
    std::string data_dir;
    if (GetStringArg(env, info, 0, &data_dir) != napi_ok)
        return ThrowErr(env, "shaderPackClear expects (dataDir)");
    shaderpack::clear(data_dir);
    napi_value out = nullptr;
    napi_get_undefined(env, &out);
    return out;
}

napi_value ShaderPackInfo(napi_env env, napi_callback_info info) {
    std::string data_dir;
    if (GetStringArg(env, info, 0, &data_dir) != napi_ok)
        return ThrowErr(env, "shaderPackInfo expects (dataDir)");
    const std::string s = shaderpack::info(data_dir);
    napi_value out = nullptr;
    napi_create_string_utf8(env, s.c_str(), s.size(), &out);
    return out;
}

napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"setSurface", nullptr, SetSurface, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getNativeWindow", nullptr, GetNativeWindow, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"startRuntime", nullptr, StartRuntime, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"stopRuntime", nullptr, StopRuntime, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"appEvent", nullptr, AppEvent, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setInputEnabled", nullptr, SetInputEnabled, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setButton", nullptr, SetButton, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setIni", nullptr, SetIni, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"getIni", nullptr, GetIni, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setEnv", nullptr, SetEnvVar, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setStick", nullptr, SetStick, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setTouch", nullptr, SetTouch, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setTouchEx", nullptr, SetTouchEx, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setSurfaceSize", nullptr, SetSurfaceSize, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"touchOverlay", nullptr, TouchOverlay, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setDeviceStats", nullptr, SetDeviceStats, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"cameraSwipe", nullptr, CameraSwipe, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"gameTouchState", nullptr, GameTouchState, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"touchHudSet", nullptr, TouchHudSet, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"touchHudPoll", nullptr, TouchHudPoll, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"touchItemRect", nullptr, TouchItemRect, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"hudPosition", nullptr, HudPosition, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"menuPoint", nullptr, MenuPoint, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"itemPouchPoint", nullptr, ItemPouchPoint, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"isTextInput", nullptr, IsTextInput, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"currentText", nullptr, CurrentText, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"textHeader", nullptr, TextHeader, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"textGuide", nullptr, TextGuide, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"textInput", nullptr, TextInput, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"initGamepad", nullptr, InitGamepadNApi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"gamepadStatus", nullptr, GamepadStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"showModUi", nullptr, ShowModUi, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"modsChanged", nullptr, ModsChanged, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"reloadScripts", nullptr, ReloadScripts, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"restartGame", nullptr, RestartGame, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"luaReport", nullptr, LuaReport, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"luaScripts", nullptr, LuaScripts, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"luaErrors", nullptr, LuaErrors, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"setModUiOpacity", nullptr, SetModUiOpacity, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"radialGeometry", nullptr, RadialGeometry, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"gperfInit", nullptr, GperfInit, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"gperfQuery", nullptr, GperfQuery, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"diagTouch", nullptr, DiagTouch, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"diagItemBar", nullptr, DiagItemBar, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"diagSummary", nullptr, DiagSummary, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"rumbleRead", nullptr, RumbleRead, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"motionSample", nullptr, MotionSample, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"motionReset", nullptr, MotionReset, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"shaderPackStart", nullptr, ShaderPackStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"shaderPackStatus", nullptr, ShaderPackStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"shaderPackCancel", nullptr, ShaderPackCancel, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"shaderPackClear", nullptr, ShaderPackClear, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"shaderPackInfo", nullptr, ShaderPackInfo, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}

}  // namespace

__attribute__((used)) napi_module mhriseModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "mhrise",
    .nm_priv = nullptr,
    .reserved = {nullptr, nullptr, nullptr, nullptr},
};

extern "C" __attribute__((constructor)) void RegisterMHRiseModule(void) {
    napi_module_register(&mhriseModule);
}
