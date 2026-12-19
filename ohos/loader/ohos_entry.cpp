// MHRise-Relink standalone OHOS loader entry: minimal NAPI shell around nier_run(RunConfig).
// The HAP uses the same bridge logic compiled into napi_init.cpp; this file only
// provides the optional `mhrise_loader` NAPI probe module.
#include <cstdint>
#include <cstdlib>
#include <string>

#include <hilog/log.h>
#include <napi/native_api.h>
#include <native_window/external_window.h>

#include "loader/run.h"

#define LOADER_DOMAIN 0x4D5257
#define LOADER_TAG "MHRiseLoader"
#define LOGI(...) OH_LOG_Print(LOG_APP, LOG_INFO, LOADER_DOMAIN, LOADER_TAG, __VA_ARGS__)
#define LOGE(...) OH_LOG_Print(LOG_APP, LOG_ERROR, LOADER_DOMAIN, LOADER_TAG, __VA_ARGS__)

namespace {

bool get_prop(napi_env env, napi_value obj, const char* key, std::string* out) {
    bool has = false;
    if (napi_has_named_property(env, obj, key, &has) != napi_ok || !has) return false;
    napi_value v = nullptr;
    if (napi_get_named_property(env, obj, key, &v) != napi_ok || !v) return false;
    napi_valuetype t = napi_undefined;
    if (napi_typeof(env, v, &t) != napi_ok) return false;
    if (t == napi_string) {
        char buf[4096] = {0};
        size_t n = 0;
        if (napi_get_value_string_utf8(env, v, buf, sizeof(buf), &n) != napi_ok) return false;
        out->assign(buf, n);
        return true;
    }
    if (t == napi_number) {
        double d = 0;
        if (napi_get_value_double(env, v, &d) != napi_ok) return false;
        *out = std::to_string(static_cast<int64_t>(d));
        return true;
    }
    return false;
}

int get_int_prop(napi_env env, napi_value obj, const char* key, int fallback) {
    std::string s;
    if (!get_prop(env, obj, key, &s) || s.empty()) return fallback;
    return std::atoi(s.c_str());
}

napi_value throw_err(napi_env env, const char* msg) {
    LOGE("init failed: %{public}s", msg);
    napi_throw_error(env, nullptr, msg);
    return nullptr;
}

napi_value Init(napi_env env, napi_callback_info cb) {
    napi_value args[1] = {nullptr};
    size_t argc = 1;
    if (napi_get_cb_info(env, cb, &argc, args, nullptr, nullptr) != napi_ok || argc < 1 || !args[0])
        return throw_err(env, "init expects {exefsPath, nnsdkPath?, surfaceId?} or exefsPath");

    std::string exefs, nnsdk, sid;
    napi_valuetype t = napi_undefined;
    if (napi_typeof(env, args[0], &t) != napi_ok) return throw_err(env, "bad argument type");
    if (t == napi_object) {
        if (!get_prop(env, args[0], "exefsPath", &exefs) || exefs.empty())
            return throw_err(env, "exefsPath is required");
        get_prop(env, args[0], "nnsdkPath", &nnsdk);
        get_prop(env, args[0], "surfaceId", &sid);
    } else if (t == napi_string) {
        char buf[4096] = {0};
        size_t n = 0;
        if (napi_get_value_string_utf8(env, args[0], buf, sizeof(buf), &n) != napi_ok || !n)
            return throw_err(env, "empty exefsPath");
        exefs.assign(buf, n);
    } else {
        return throw_err(env, "init expects an object or a path string");
    }

    RunConfig cfg;
    cfg.exefs = exefs;
    cfg.nnsdk = nnsdk.empty() ? exefs + "/libnnsdk.so" : nnsdk;
    cfg.window_width = t == napi_object ? get_int_prop(env, args[0], "width", 0) : 0;
    cfg.window_height = t == napi_object ? get_int_prop(env, args[0], "height", 0) : 0;

    if (!sid.empty() && sid != "not-created") {
        OHNativeWindow* window = nullptr;
        char* end = nullptr;
        uint64_t surface = std::strtoull(sid.c_str(), &end, 10);
        int32_t rc = OH_NativeWindow_CreateNativeWindowFromSurfaceId(surface, &window);
        if (rc != 0 || !window) {
            LOGE("CreateNativeWindowFromSurfaceId(%{public}s) = %{public}d", sid.c_str(), rc);
            return throw_err(env, "cannot create OHNativeWindow from surfaceId");
        }
        cfg.native_window = window;
    }

#if 0
    // TODO(OHOS): fill cfg.input/window_state/text_input/ask_text from ArkTS
    // touch/key events, InputMethodKit and GameControllerKit.
#endif

    LOGI("init exefs=%{public}s nnsdk=%{public}s surface=%{public}s window=%{public}p",
         cfg.exefs.c_str(), cfg.nnsdk.c_str(), sid.c_str(), cfg.native_window);
    int rc = nier_run(cfg);
    LOGI("nier_run -> %{public}d", rc);

    napi_value out = nullptr;
    if (napi_create_int32(env, rc, &out) != napi_ok) return throw_err(env, "cannot create result");
    return out;
}

}  // namespace

EXTERN_C_START
static napi_value ModuleInit(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"init", nullptr, Init, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    if (napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc) != napi_ok)
        return nullptr;
    return exports;
}
EXTERN_C_END

static napi_module loaderModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = ModuleInit,
    .nm_modname = "mhrise_loader",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterMHRiseLoaderModule(void) {
    napi_module_register(&loaderModule);
}
