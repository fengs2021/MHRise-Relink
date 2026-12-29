// Graphics Accelerate Kit frame generation (华为超帧), Vulkan INTERPOLATION mode, FG_PRESENT_BY_GAME.
// Port of mhgu's runtime/nvn/vulkan/framegen.c to this renderer (nvn::show's present path).
//
//   MHRISE_FRAMEGEN=1  turn it on (default off: unset means this file dlopens nothing and logs nothing)
//
// The official flow, statement for statement (华为开发者文档「超帧功能开发 > Vulkan 平台 > 内插模式」
// + the API reference of frame_generation_base.h / frame_generation_vk.h):
//   1 HMS_FG_CreateContext_VK          instance / physical device / device / framesInFlight=2 / loader
//   2 HMS_FG_SetAlgorithmMode_VK       { INTERPOLATION, ME_MODE_BASIC }
//   3 HMS_FG_SetResolution_VK          inputColor == inputDepthStencil == outputColor == the picture's crop extent
//   4 HMS_FG_SetCvvZSemantic_VK        FG_CVV_Z_SEMANTIC_ZERO_TO_ONE_FORWARD_Z
//   5 HMS_FG_SetImageFormat_VK         { colour, depth-stencil, colour } - the real formats
//   6 HMS_FG_SetDepthStencilYDirectionInverted_VK(false)
//   7 HMS_FG_SetIntegrationMode_VK     { FG_PRESENT_BY_GAME, textureCachedByGame=false, no flips }
//   8 HMS_FG_Activate_VK               once; running state checked with HMS_FG_IsActive_VK
//   per frame  HMS_FG_Dispatch_VK (three images + view/proj + invViewProj + cb + frameIdx < framesInFlight)
//   per frame  the predicted frame is presented first, the real frame second (window.cpp's show())
//
// Differences from mhgu's version, all of them this renderer's shape:
//   - the real frame's colour is the game's window texture, 1920x1080 with the picture in w.crop
//     (1280x720 at the top-left): the kit gets a 1:1, unscaled vkCmdCopyImage of the crop area into
//     our own input image (any scale or size mismatch breaks the motion estimation - mhgu's lesson §2.3.1;
//     the copy itself is lossless, the prediction is computed over exactly the pixels shown);
//   - the scene depth (1280x720, executor's apply_render_targets) is vkCmdBlitImage'd (DEPTH aspect,
//     NEAREST - Vulkan depth blits) to the same extent;
//   - the camera arrives from the loader (game_frame.cpp, via.Camera managed calls) through
//     nngame_framegen_camera: view*proj assembled here, guest row-vector matrices are copied as-is
//     into the kit's column-major FG_Mat4x4 (transpose would rotate every prediction - mhgu §2.3.3);
//     this game calls nvnDeviceSetDepthMode(1), so the kit is told MINUS_ONE_TO_ONE_FORWARD_Z and
//     the guest matrices go over unchanged (fg_cvv_zero_one restores the old 0..1 fold); no jitter;
//   - this game runs at its own frame rate: predictions are made only when the real frame period is
//     long enough (>= 24 ms EMA) - like LSFG's pace gate, without touching the engine's limiter.

#include "nnsdk/nvn/ohosfg.h"
#include "nnsdk/ini.h"

#include <dlfcn.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <cstdlib>
#include <cstdio>
#include <cstdarg>
#include <string>
#include <vector>
#include <mutex>

#include "nnsdk/nvn/commands.h"
#include "nnsdk/nvn/flags.h"
#include "nnsdk/nvn/gpu_memory.h"
#include "nnsdk/nvn/hud.h"
#include "nnsdk/nvn/ohosxeg.h"
#if defined(MHRISE_TOUCH_OVERLAY)
#include "nnsdk/nvn/gui_vk.h"
#include "nnsdk/nvn/rise_touch_pad.h"
#include <imgui.h>
#endif
#include "nnsdk/nvn/nvn.h"
#include "nnsdk/nvn/vk.h"

namespace nvn {

namespace ohosfg {

namespace {

using clock_ = std::chrono::steady_clock;

#define LOG(...) NVN_LOG(__VA_ARGS__)

// ============================================================ the kit's types (not in the sysroot)
enum FG_ErrorCode {
    FG_SUCCESS = 0,
    FG_INVALID_PARAMETER = 401,
    FG_CONTEXT_NOT_CONFIG = 1009500001,
    FG_CONTEXT_NOT_ACTIVE = 1009500002,
    FG_COLLECTING_PREVIOUS_FRAMES = 1009500003,
};
enum FG_PredictionMode { FG_PREDICTION_MODE_INTERPOLATION = 0 };
enum FG_MeMode { FG_ME_MODE_BASIC = 0 };
enum FG_CvvZSemantic {
    FG_CVV_Z_SEMANTIC_MINUS_ONE_TO_ONE_FORWARD_Z = 0, FG_CVV_Z_SEMANTIC_ZERO_TO_ONE_REVERSE_Z = 1,
    FG_CVV_Z_SEMANTIC_MINUS_ONE_TO_ONE_REVERSE_Z = 2, FG_CVV_Z_SEMANTIC_ZERO_TO_ONE_FORWARD_Z = 3
};
int cvv_z_semantic() {
    static const int v = []() {
        FILE* f = fopen((std::string(nnsdk::ini::data_dir()) + "/mhr.ini").c_str(), "r");
        if (!f) return 1;
        char buf[256]; int r = 1;
        while (fgets(buf, sizeof buf, f)) {
            char* eq = strchr(buf, '=');
            if (!eq) continue;
            std::string key(buf, eq);
            while (!key.empty() && (key.back()==' '||key.back()=='\t'||key.back()=='\r'||key.back()=='\n')) key.pop_back();
            size_t st = key.find_first_not_of(" \t"); if (st != std::string::npos) key = key.substr(st);
            if (key == "fg_cvv") { int x = atoi(eq + 1); if (x >= 0 && x <= 3) r = x; }
        }
        fclose(f);
        return r;
    }();
    return v;
}
bool cvv_is_minus_one_to_one() { const int v = cvv_z_semantic(); return v == 0 || v == 2; }
static double fg_near_value() {  // <=0: auto (use the matrix's own near plane)
    static const double v = []() {
        FILE* f = fopen((std::string(nnsdk::ini::data_dir()) + "/mhr.ini").c_str(), "r");
        double r = 8.0;
        if (f) {
            char buf[256];
            while (fgets(buf, sizeof buf, f)) {
                char* eq = strchr(buf, '=');
                if (!eq) continue;
                std::string key(buf, eq);
                while (!key.empty() && (key.back()==' '||key.back()=='\t'||key.back()=='\r'||key.back()=='\n')) key.pop_back();
                size_t st = key.find_first_not_of(" \t"); if (st != std::string::npos) key = key.substr(st);
                if (key == "fg_near") { double x = atof(eq + 1); if (x > 1e-4 && x < 1e5) r = x; }
            }
            fclose(f);
        }
        return r;
    }();
    return v;
}

enum FG_PresentMode { FG_PRESENT_BY_GAME = 0, FG_PRESENT_BY_SYSTEM = 1 };
enum FG_ImageSyncState { FG_UNDEFINED = 0, FG_SHADER_READ = 1 };

struct FG_Dimension2D { uint32_t width, height; };
// data[16] = {a11, a21, a31, a41, a12, ...}: column-major. The guest's row-vector matrices, stored
// row-major, are byte-identical to this (mhgu's lesson: copy, never transpose).
struct FG_Mat4x4 { float data[16]; };
struct FG_AlgorithmModeInfo { FG_PredictionMode predictionMode; FG_MeMode meMode; };
struct FG_ResolutionInfo {
    FG_Dimension2D inputColorResolution;
    FG_Dimension2D inputDepthStencilResolution;
    FG_Dimension2D outputColorResolution;
};
struct FG_IntegrationInfo {
    FG_PresentMode presentMode;
    bool textureCachedByGame;
    bool needFlipInputColor;
    bool needFlipOutputColor;
};
struct FG_Context_VK;
typedef struct FG_Image_VK FG_Image_VK;
struct FG_ImageSync_VK {
    VkAccessFlagBits access;
    VkImageLayout layout;
    VkPipelineStageFlagBits stage;
};
struct FG_Image_VK_Desc { VkImage image; VkImageView view; };
struct FG_ContextDescription_VK {
    VkInstance vkInstance;
    VkPhysicalDevice vkPhysicalDevice;
    VkDevice vkDevice;
    uint8_t framesInFlight;
    PFN_vkGetInstanceProcAddr fnVulkanLoaderFunction;
};
struct FG_ImageInfo_VK {
    FG_Image_VK* image;
    FG_ImageSync_VK initialSync;
    FG_ImageSync_VK finalSync;
};
struct FG_DispatchDescription_VK {
    FG_ImageInfo_VK inputColorInfo;
    FG_ImageInfo_VK inputDepthStencilInfo;
    FG_ImageInfo_VK outputColorInfo;
    FG_Mat4x4 viewProj;
    FG_Mat4x4 invViewProj;
    VkCommandBuffer vkCommandBuffer;
    uint8_t frameIdx;
};

struct FgApi {
    void* lib = nullptr;
    FG_Context_VK* (*create_context)(const FG_ContextDescription_VK*);
    FG_ErrorCode (*set_algorithm_mode)(FG_Context_VK*, const FG_AlgorithmModeInfo*);
    FG_ErrorCode (*set_resolution)(FG_Context_VK*, const FG_ResolutionInfo*);
    FG_ErrorCode (*set_cvv_z_semantic)(FG_Context_VK*, FG_CvvZSemantic);
    FG_ErrorCode (*set_image_format)(FG_Context_VK*, const struct FG_ImageFormat_VK*);
    FG_ErrorCode (*set_depth_stencil_y_inverted)(FG_Context_VK*, bool);
    FG_ErrorCode (*set_integration_mode)(FG_Context_VK*, const FG_IntegrationInfo*);
    FG_ErrorCode (*activate)(FG_Context_VK*);
    FG_ErrorCode (*is_active)(FG_Context_VK*, bool*);
    FG_ErrorCode (*dispatch)(FG_Context_VK*, const FG_DispatchDescription_VK*);
    FG_Image_VK* (*create_image)(FG_Context_VK*, VkImage, VkImageView);
    FG_ErrorCode (*destroy_image)(FG_Context_VK*, FG_Image_VK*);
    FG_ErrorCode (*deactivate)(FG_Context_VK*);
    FG_ErrorCode (*destroy_context)(FG_Context_VK**);
};
struct FG_ImageFormat_VK {
    VkFormat inputColorFormat;
    VkFormat inputDepthStencilFormat;
    VkFormat outputColorFormat;
};

FgApi g_fg;
bool g_fg_init_done;

bool fg_load() {
    if (g_fg_init_done) return g_fg.lib != nullptr;
    g_fg_init_done = true;
    g_fg.lib = dlopen("libframegeneration.so", RTLD_NOW | RTLD_LOCAL);
    if (!g_fg.lib) {
        LOG("[framegen] off: libframegeneration.so not on this device");
        return false;
    }
    return true;
}

// The rest of the resolves, written out: dlsym with a fatal log on the first miss.
template <typename T>
bool resolve_or(T& out, const char* name, const char* what) {
    void* p = dlsym(g_fg.lib, name);
    if (!p) {
        LOG("[framegen] off: %s missing (%s)", what, name);
        return false;
    }
    out = reinterpret_cast<T>(p);
    return true;
}

bool fg_load_all() {
    if (!fg_load()) return false;
    return resolve_or(g_fg.create_context, "HMS_FG_CreateContext_VK", "kit") &&
           resolve_or(g_fg.set_algorithm_mode, "HMS_FG_SetAlgorithmMode_VK", "kit") &&
           resolve_or(g_fg.set_resolution, "HMS_FG_SetResolution_VK", "kit") &&
           resolve_or(g_fg.set_cvv_z_semantic, "HMS_FG_SetCvvZSemantic_VK", "kit") &&
           resolve_or(g_fg.set_image_format, "HMS_FG_SetImageFormat_VK", "kit") &&
           resolve_or(g_fg.set_depth_stencil_y_inverted, "HMS_FG_SetDepthStencilYDirectionInverted_VK", "kit") &&
           resolve_or(g_fg.set_integration_mode, "HMS_FG_SetIntegrationMode_VK", "kit") &&
           resolve_or(g_fg.activate, "HMS_FG_Activate_VK", "kit") &&
           resolve_or(g_fg.is_active, "HMS_FG_IsActive_VK", "kit") &&
           resolve_or(g_fg.dispatch, "HMS_FG_Dispatch_VK", "kit") &&
           resolve_or(g_fg.create_image, "HMS_FG_CreateImage_VK", "kit") &&
           resolve_or(g_fg.destroy_image, "HMS_FG_DestroyImage_VK", "kit") &&
           resolve_or(g_fg.deactivate, "HMS_FG_Deactivate_VK", "kit") &&
           resolve_or(g_fg.destroy_context, "HMS_FG_DestroyContext_VK", "kit");
}

// ============================================================ the camera (from the loader)
struct CamBox {
    std::mutex m;
    float view[16] = {}, proj[16] = {};
    uint64_t seq = 0;      // records stored
    uint64_t last_feed = 0; // frames_seen at the last publish
    bool ok = false;
};
CamBox g_cam;

// ============================================================ the depth (from the executor)
std::atomic<Texture*> g_depth{nullptr};

// ============================================================ the kit's per-frame state
constexpr int kSlots = 2;  // framesInFlight

struct Slot {
    VkSemaphore acquired = VK_NULL_HANDLE, rendered = VK_NULL_HANDLE;
    VkFence done = VK_NULL_HANDLE;
    bool fence_used = false;
    VkCommandBuffer dispatch = VK_NULL_HANDLE, blit = VK_NULL_HANDLE;
};

struct State {
    bool tried = false, on = false;
    FG_Context_VK* ctx = nullptr;
    FG_Image_VK* cin = nullptr, *din = nullptr, *cout = nullptr;
    VkImage cin_image = VK_NULL_HANDLE, din_image = VK_NULL_HANDLE, out_image = VK_NULL_HANDLE;
    VkImageView cin_view = VK_NULL_HANDLE, din_view = VK_NULL_HANDLE, out_view = VK_NULL_HANDLE;
    GpuAllocation cin_mem, din_mem, out_mem;
    uint32_t w = 0, h = 0;
    VkFormat cfmt = VK_FORMAT_UNDEFINED, dfmt = VK_FORMAT_UNDEFINED;
    VkRect2D crop{};
    Texture* colour_texture = nullptr;  // the window texture the input copies come from
    VkImage colour_texture_image = VK_NULL_HANDLE;
    uint32_t frame_idx = 0;             // < framesInFlight
    int clean_run = 0;                  // consecutive real frames fed (a gap resets; 3 needed to present)
    int fails = 0;
    bool din_written = false, out_written = false;
    bool tried_but_never_ok = false;
    Slot slots[kSlots];
    VkCommandPool pool = VK_NULL_HANDLE;
    uint64_t presented_count = 0;
    uint64_t present_counter = 0;
    uint32_t last_id = 0;
    uint64_t frames_seen = 0;   // every call to predicted_present (the real-frame feed count)
    uint32_t last_predicted_at = 0;  // frames_seen at the last predicted present
    int cam_misses = 0, collecting_count = 0, predicted_ok = 0;
    int disp_err = 0;
    clock_::time_point last_real;
    float ema_ms = 0;
    uint32_t slot = 0;
};
State g_st;

void disable(const char* why) {
    LOG("[framegen] disabled this session: %s", why);
    g_st.on = false;
    g_st.tried_but_never_ok = true;
}

VkImageMemoryBarrier img_barrier(VkImage image, VkImageAspectFlags aspect, VkImageLayout from, VkImageLayout to,
                                 VkAccessFlags src, VkAccessFlags dst) {
    VkImageMemoryBarrier b{VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};
    b.srcAccessMask = src;
    b.dstAccessMask = dst;
    b.oldLayout = from;
    b.newLayout = to;
    b.srcQueueFamilyIndex = b.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    b.image = image;
    b.subresourceRange = {aspect, 0, 1, 0, 1};
    return b;
}

// A plain device-local image (gpu_alloc: the big blocks the textures share).
bool make_image(VkContext* c, VkFormat fmt, uint32_t w, uint32_t h, VkImageUsageFlags usage, VkImage* img,
                GpuAllocation* mem, VkImageView* view, VkImageAspectFlags aspect) {
    VkImageCreateInfo ii{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
    ii.imageType = VK_IMAGE_TYPE_2D;
    ii.format = fmt;
    ii.extent = {w, h, 1};
    ii.mipLevels = ii.arrayLayers = 1;
    ii.samples = VK_SAMPLE_COUNT_1_BIT;
    ii.tiling = VK_IMAGE_TILING_OPTIMAL;
    ii.usage = usage;
    ii.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    if (vkCreateImage(c->device, &ii, nullptr, img) != VK_SUCCESS) return false;
    VkMemoryRequirements req;
    vkGetImageMemoryRequirements(c->device, *img, &req);
    // device-local type, the way executor.cpp's find_memory picks it (types are the same order)
    uint32_t type = 0;
    {
        bool found = false;
        for (uint32_t k = 0; k < c->memory.memoryTypeCount && !found; k++)
            if ((req.memoryTypeBits & (1u << k)) && (c->memory.memoryTypes[k].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT))
                type = k, found = true;
        if (!found) return false;
    }
    if (!gpu_alloc(req, type, *mem)) return false;
    if (vkBindImageMemory(c->device, *img, mem->memory, mem->offset) != VK_SUCCESS) {
        gpu_free(*mem);
        vkDestroyImage(c->device, *img, nullptr);
        *img = VK_NULL_HANDLE;
        return false;
    }
    if (!view) return true;
    VkImageViewCreateInfo vi{VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
    vi.image = *img;
    vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
    vi.format = fmt;
    vi.subresourceRange = {aspect, 0, 1, 0, 1};
    if (vkCreateImageView(c->device, &vi, nullptr, view) != VK_SUCCESS) return false;
    return true;
}

bool fgp_teardown() {
    VkContext* c = vk();
    if (!c) return false;
    if (g_st.ctx) {
        if (g_st.cin) g_fg.destroy_image(g_st.ctx, g_st.cin);
        if (g_st.din) g_fg.destroy_image(g_st.ctx, g_st.din);
        if (g_st.cout) g_fg.destroy_image(g_st.ctx, g_st.cout);
        g_st.cin = g_st.din = g_st.cout = nullptr;
        g_fg.deactivate(g_st.ctx);
        g_fg.destroy_context(&g_st.ctx);
        g_st.ctx = nullptr;
    }
    // a rebuilt context starts from scratch: the kit's history and the image states are gone
    g_st.din_written = g_st.out_written = false;
    g_st.colour_texture = nullptr;
    g_st.clean_run = 0;
    g_st.frame_idx = 0;
    if (g_st.cin_view) vkDestroyImageView(c->device, g_st.cin_view, nullptr), g_st.cin_view = VK_NULL_HANDLE;
    if (g_st.din_view) vkDestroyImageView(c->device, g_st.din_view, nullptr), g_st.din_view = VK_NULL_HANDLE;
    if (g_st.out_view) vkDestroyImageView(c->device, g_st.out_view, nullptr), g_st.out_view = VK_NULL_HANDLE;
    if (g_st.cin_image) vkDestroyImage(c->device, g_st.cin_image, nullptr), g_st.cin_image = VK_NULL_HANDLE;
    if (g_st.din_image) vkDestroyImage(c->device, g_st.din_image, nullptr), g_st.din_image = VK_NULL_HANDLE;
    if (g_st.out_image) vkDestroyImage(c->device, g_st.out_image, nullptr), g_st.out_image = VK_NULL_HANDLE;
    if (g_st.cin_mem.memory) gpu_free(g_st.cin_mem);
    if (g_st.din_mem.memory) gpu_free(g_st.din_mem);
    if (g_st.out_mem.memory) gpu_free(g_st.out_mem);
    g_st.on = false;
    return false;
}

// Context creation: the official order, once per extent/format combination.
bool fgp_create(uint32_t w, uint32_t h, VkFormat cf, VkFormat df, VkContext* c) {
    // the depth resample needs BLIT on both sides (depth blits are NEAREST, same format, one aspect)
    VkFormatProperties fp;
    vkGetPhysicalDeviceFormatProperties(c->gpu, df, &fp);
    const bool blit = (fp.optimalTilingFeatures & VK_FORMAT_FEATURE_BLIT_SRC_BIT) &&
                      (fp.optimalTilingFeatures & VK_FORMAT_FEATURE_BLIT_DST_BIT);
    LOG("[framegen] configure: cvv_z=%d; colour %ux%u fmt %d, depth fmt %d resampled to %ux%u (blit %s)", (int)cvv_z_semantic(), w, h, (int)cf, (int)df,
        w, h, blit ? "supported" : "NOT supported");
    if (!blit) return false;

    FG_ContextDescription_VK cd;
    memset(&cd, 0, sizeof cd);
    cd.vkInstance = c->instance;
    cd.vkPhysicalDevice = c->gpu;
    cd.vkDevice = c->device;
    cd.framesInFlight = kSlots;
    cd.fnVulkanLoaderFunction = vkGetInstanceProcAddr;
    FG_Context_VK* ctx = g_fg.create_context(&cd);
    if (!ctx) {
        LOG("[framegen] off: HMS_FG_CreateContext_VK refused this device");
        return false;
    }
    g_st.ctx = ctx;

    FG_AlgorithmModeInfo am{FG_PREDICTION_MODE_INTERPOLATION, FG_ME_MODE_BASIC};
    FG_ResolutionInfo ri{{w, h}, {w, h}, {w, h}};
    FG_ImageFormat_VK fmt{cf, df, cf};
    FG_IntegrationInfo integ{FG_PRESENT_BY_GAME, false, false, false};
    FG_ErrorCode ec;
    if ((ec = g_fg.set_algorithm_mode(ctx, &am)) != FG_SUCCESS || (ec = g_fg.set_resolution(ctx, &ri)) != FG_SUCCESS ||
        (ec = g_fg.set_cvv_z_semantic(ctx, static_cast<FG_CvvZSemantic>(cvv_z_semantic()))) != FG_SUCCESS ||
        (ec = g_fg.set_image_format(ctx, &fmt)) != FG_SUCCESS ||
        (ec = g_fg.set_depth_stencil_y_inverted(ctx, false)) != FG_SUCCESS ||
        (ec = g_fg.set_integration_mode(ctx, &integ)) != FG_SUCCESS) {
        LOG("[framegen] configure failed (%d)", (int)ec);
        fgp_teardown();
        return false;
    }
    if ((ec = g_fg.activate(ctx)) != FG_SUCCESS) {
        LOG("[framegen] HMS_FG_Activate_VK failed (%d)", (int)ec);
        fgp_teardown();
        return false;
    }
    bool act = false;
    g_fg.is_active(ctx, &act);
    LOG("[framegen] context created and activated (IsActive %s)", act ? "true" : "false");

    // the three images: input colour (copy target), resampled depth, predicted colour
    if (!make_image(c, cf, w, h, VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT, &g_st.cin_image,
                    &g_st.cin_mem, &g_st.cin_view, VK_IMAGE_ASPECT_COLOR_BIT)) {
        LOG("[framegen] input colour image failed");
        return fgp_teardown();
    }
    if (!make_image(c, df, w, h, VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT, &g_st.din_image,
                    &g_st.din_mem, &g_st.din_view, VK_IMAGE_ASPECT_DEPTH_BIT)) {
        LOG("[framegen] depth image failed");
        return fgp_teardown();
    }
    if (!make_image(c, cf, w, h, VK_IMAGE_USAGE_TRANSFER_SRC_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT | VK_IMAGE_USAGE_SAMPLED_BIT,
                    &g_st.out_image, &g_st.out_mem, &g_st.out_view, VK_IMAGE_ASPECT_COLOR_BIT)) {
        LOG("[framegen] predicted image failed");
        return fgp_teardown();
    }
    g_st.cin = g_fg.create_image(ctx, g_st.cin_image, g_st.cin_view);
    g_st.din = g_fg.create_image(ctx, g_st.din_image, g_st.din_view);
    g_st.cout = g_fg.create_image(ctx, g_st.out_image, g_st.out_view);
    if (!g_st.cin || !g_st.din || !g_st.cout) {
        LOG("[framegen] HMS_FG_CreateImage_VK failed");
        return fgp_teardown();
    }
    g_st.w = w, g_st.h = h, g_st.cfmt = cf, g_st.dfmt = df;
    g_st.on = true;
    return true;
}

// guest row-vector view*proj, depth mode 0's z remap folded into the z column, inverted. The result is
// copied as-is (column-major for the kit = the guest's row-major memory; NEVER transpose).
bool camera_matrices(float* vp, float* ivp) {
    float v[16], p[16];
    {
        std::lock_guard lock(g_cam.m);
        if (!g_cam.ok) return false;
        // Camera freshness window: doc says allow 16 frames stale (a still camera does not recompute the
        // projection, so a strict "must be published this frame" feed would starve the kit). The loader
        // publishes every frame via update_camera; menus/event cameras stop publishing -> stale -> miss.
        if (g_st.frames_seen > g_cam.last_feed + 16) {
            g_st.cam_misses++;
            return false;
        }
        memcpy(v, g_cam.view, sizeof v);
        memcpy(p, g_cam.proj, sizeof p);
    }
    double vd[16], pd[16], vpd[16], inv[16];
    for (int i = 0; i < 16; i++) vd[i] = v[i], pd[i] = p[i];
    for (int r = 0; r < 4; r++)
        for (int cc = 0; cc < 4; cc++) {
            double s = 0;
            for (int k = 0; k < 4; k++) s += vd[r * 4 + k] * pd[k * 4 + cc];
            vpd[r * 4 + cc] = s;
        }
    // ---- clean projection for the kit ----------------------------------------------------------
    // The game's own viewProj has z_col == w_col to ~4 digits (its projection is depth-degenerate for
    // this scene), so un-projecting the depth with it explodes (measured: implies 100-500 px of motion
    // where the scene moves < 7 px - that is the blur). Rebuild a well-conditioned reverse-Z infinite
    // projection from the camera's focal (a, b) and a near plane, keep the game's view, and hand that to
    // the kit: z_ndc = near / eye_distance, which is what the depth buffer actually holds.
    if (!NVN_FLAG("fg_clean_off")) {
        // focal from the game's PROJECTION (pd), not from view*proj: vpd[0]/vpd[5] mix in the view
        // rotation, which shifts the focal whenever the camera turns.
        const double fa = std::fabs(pd[0]) > 1e-6 ? pd[0] : (std::fabs(vpd[0]) > 1e-6 ? vpd[0] : 1.0);
        const double fb = std::fabs(pd[5]) > 1e-6 ? pd[5] : (std::fabs(vpd[5]) > 1e-6 ? vpd[5] : 1.0);
        double near = fg_near_value();  // world units (reverse-Z: d = near / z)
        if (near <= 0.0) near = 8.0;    // default world-scale near
        // row-vector projection: clip = view_row * Prow ; Prow makes clip.z = near, clip.w = eye depth
        double Prow[16] = {fa, 0, 0, 0,
                           0, fb, 0, 0,
                           0, 0, 0, -1,
                           0, 0, near, 0};
        double clean[16];
        for (int r = 0; r < 4; r++)
            for (int cc = 0; cc < 4; cc++) {
                double s = 0;
                for (int k = 0; k < 4; k++) s += vd[r * 4 + k] * Prow[k * 4 + cc];
                clean[r * 4 + cc] = s;
            }
        for (int i = 0; i < 16; i++) vpd[i] = clean[i];
    } else if (g_depth_mode == 0 && cvv_is_minus_one_to_one()) {
        // Depth mode 1 (what this game sets): Vulkan NDC z is already 0..1 forward, no fold.
        // fg_cvv_zero_one restores the old mode-0-style fold for A/B comparison.
        for (int k = 0; k < 4; k++) vpd[k * 4 + 2] = 0.5 * vpd[k * 4 + 2] + 0.5 * vpd[k * 4 + 3];
    }
    // Gauss-Jordan with partial pivoting (mhgu's mat_inv)
    double a[4][8];
    for (int r = 0; r < 4; r++)
        for (int cc = 0; cc < 8; cc++) a[r][cc] = cc < 4 ? vpd[r * 4 + cc] : (cc - 4 == r);
    for (int cc = 0; cc < 4; cc++) {
        int pi = cc;
        for (int r = cc + 1; r < 4; r++)
            if (std::fabs(a[r][cc]) > std::fabs(a[pi][cc])) pi = r;
        if (std::fabs(a[pi][cc]) < 1e-30) return false;
        for (int k = 0; k < 8; k++) std::swap(a[cc][k], a[pi][k]);
        const double d = a[cc][cc];
        for (int k = 0; k < 8; k++) a[cc][k] /= d;
        for (int r = 0; r < 4; r++) {
            if (r == cc) continue;
            const double f = a[r][cc];
            for (int k = 0; k < 8; k++) a[r][k] -= f * a[cc][k];
        }
    }
    for (int r = 0; r < 4; r++)
        for (int cc = 0; cc < 4; cc++) inv[r * 4 + cc] = a[r][cc + 4];
    for (int i = 0; i < 16; i++) vp[i] = (float)vpd[i], ivp[i] = (float)inv[i];
    return true;
}

// The pace gate: predict only when the real frame is slow enough to need one (EMA >= 24 ms).
bool pace_ok() {
    const auto now = clock_::now();
    if (g_st.last_real.time_since_epoch().count()) {
        const double dt = std::chrono::duration<double, std::milli>(now - g_st.last_real).count();
        if (dt > 0 && dt < 1000) g_st.ema_ms = g_st.ema_ms ? (float)(g_st.ema_ms * 0.9 + dt * 0.1) : (float)dt;
    }
    g_st.last_real = now;
    return g_st.ema_ms >= 24.f;
}

}  // namespace

// ============================================================ the public entries

bool wants_fg() {
    // live switch: <datos>/framegen (an empty file) or [switches] framegen = 1 in mhr.ini, checked
    // every second by the flags thread - like LSFG's <datos>/lsfg
    return NVN_FLAG_DEF("framegen");
}

// The scene's depth target: the render-size one with the most depth-writing draws this frame.
struct DepthSlot {
    Texture* t = nullptr;
    uint32_t n = 0;
};
DepthSlot g_ds[4];

void note_depth(Texture* depth) {
    if (!wants_fg() || !depth) return;
    g_depth.store(depth, std::memory_order_relaxed);
    for (DepthSlot& s : g_ds)
        if (s.t == depth) return;
    for (DepthSlot& s : g_ds)
        if (!s.t) { s.t = depth, s.n = 0; return; }
}

void note_depth_draw(Texture* depth, bool writes) {
    if (!wants_fg() || !depth || !writes) return;
    for (DepthSlot& s : g_ds)
        if (s.t == depth) { s.n++; return; }
    for (DepthSlot& s : g_ds)
        if (!s.t) { s.t = depth, s.n = 1; return; }
}

// The winner of this frame; the table starts again for the next one.
Texture* pick_depth(uint32_t* draws_out, uint32_t* distinct_out, Texture** runner_up, uint32_t* runner_draws) {
    Texture* best = nullptr;
    uint32_t bestn = 0, distinct = 0;
    *runner_up = nullptr, *runner_draws = 0;
    for (DepthSlot& s : g_ds) {
        if (!s.t) continue;
        distinct++;
        if (s.n > bestn) {
            if (best) *runner_up = best, *runner_draws = bestn;
            best = s.t, bestn = s.n;
        } else if (s.n > *runner_draws) {
            *runner_up = s.t, *runner_draws = s.n;
        }
    }
    if (draws_out) *draws_out = bestn;
    if (distinct_out) *distinct_out = distinct;
    for (DepthSlot& s : g_ds) s = DepthSlot{};
    return best;
}

void nngame_framegen_camera(const float* view, const float* proj) {
    if (!wants_fg()) return;
    std::lock_guard lock(g_cam.m);
    memcpy(g_cam.view, view, sizeof g_cam.view);
    memcpy(g_cam.proj, proj, sizeof g_cam.proj);
    g_cam.seq++;
    g_cam.last_feed = g_st.frames_seen;
    g_cam.ok = true;
}

void probe() {
    if (!wants_fg()) return;
    if (!vk() || !vk()->device) return;
    if (!fg_load_all()) {
        g_st.tried_but_never_ok = true;
        return;
    }
}

uint64_t presented() { return g_st.presented_count; }

uint32_t last_id() { return g_st.last_id; }

bool pacing() {
    if (!wants_fg() || g_st.tried_but_never_ok || !g_st.on) return false;
    // 最近 2 个真实帧窗口内有预测帧送显才算（文档 #17：ok_streak 衰减，不能白半速）
    return (uint32_t)g_st.frames_seen - g_st.last_predicted_at <= 2;
}

uint32_t min_swapchain_images(const VkSurfaceCapabilitiesKHR& caps) {
    uint32_t n = 3;
    if (wants_fg()) {
        n = 4;  // the predicted and the real frame go back to back: the second must not wait for the screen
        LOG("[framegen] swapchain de %u imágenes", n);
    }
    return caps.maxImageCount ? std::min(n, caps.maxImageCount) : n;
}

bool enabled() { return wants_fg() && !g_st.tried_but_never_ok; }

int64_t predicted_present(Window& w, Texture* t) {
    if (!wants_fg()) return 0;
    // this frame's depth: the render-size target with the most depth-writing draws (resets the table)
    uint32_t dd_draws = 0, dd_distinct = 0, dd_runner = 0;
    Texture* dd_up = nullptr;
    Texture* depth_pick = pick_depth(&dd_draws, &dd_distinct, &dd_up, &dd_runner);
    g_st.frames_seen++;
    if (!g_st.tried) {
        g_st.tried = true;
        probe();
        if (!g_fg.lib) return 0;
        VkContext* c = vk();
        VkCommandPoolCreateInfo pci{VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO};
        pci.flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT;
        pci.queueFamilyIndex = c->queue_family;
        if (vkCreateCommandPool(c->device, &pci, nullptr, &g_st.pool) != VK_SUCCESS) return 0;
        for (Slot& s : g_st.slots) {
            VkCommandBuffer cmds[2];
            VkCommandBufferAllocateInfo ai{VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO};
            ai.commandPool = g_st.pool;
            ai.level = VK_COMMAND_BUFFER_LEVEL_PRIMARY;
            ai.commandBufferCount = 2;
            VkSemaphoreCreateInfo si{VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO};
            VkFenceCreateInfo fi{VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
            fi.flags = VK_FENCE_CREATE_SIGNALED_BIT;
            if (vkAllocateCommandBuffers(c->device, &ai, cmds) != VK_SUCCESS ||
                vkCreateSemaphore(c->device, &si, nullptr, &s.acquired) != VK_SUCCESS ||
                vkCreateSemaphore(c->device, &si, nullptr, &s.rendered) != VK_SUCCESS ||
                vkCreateFence(c->device, &fi, nullptr, &s.done) != VK_SUCCESS) {
                disable("no memory for the submissions");
                return 0;
            }
            s.dispatch = cmds[0], s.blit = cmds[1];
        }
    }
    // NOTE: must NOT gate on g_st.on here - on is only set by fgp_create below (chicken-and-egg: first
    // call would return and fgp_create would never run). g_st.ctx == null means "create it now".
    if (g_st.tried_but_never_ok || !t || !t->image) {
        g_st.clean_run = 0;
        return 0;
    }

    float vp[16], ivp[16];
    if (!camera_matrices(vp, ivp)) {
        g_st.clean_run = 0;
        return 0;
    }
    Texture* depth = depth_pick;
    if (!depth || !depth->image || !(depth->aspect & VK_IMAGE_ASPECT_DEPTH_BIT) || !depth->vk_format) {
        g_st.clean_run = 0;
        return 0;
    }
    const VkRect2D crop = w.crop;
    const uint32_t cw = crop.extent.width ? crop.extent.width : (uint32_t)t->desc.width;
    const uint32_t ch = crop.extent.height ? crop.extent.height : (uint32_t)t->desc.height;
    if (!g_st.ctx) {
        if (!fgp_create(cw, ch, t->vk_format, depth->vk_format, vk())) {
            g_st.tried_but_never_ok = true;
            return 0;
        }
    } else if (cw != g_st.w || ch != g_st.h || t->vk_format != g_st.cfmt || depth->vk_format != g_st.dfmt) {
        // Only a size / format change rebuilds the context: the kit allows no reconfiguration while
        // active, and a rebuild drops its 3-frame history (doc #9, pitfall #14) -> forever COLLECTING.
        LOG("[framegen] the frame's buffers changed (%ux%u) - rebuilding the context", cw, ch);
        fgp_teardown();
        if (!fgp_create(cw, ch, t->vk_format, depth->vk_format, vk())) return 0;
    } else if (t->image != g_st.colour_texture_image) {
        // Same size/format, a different colour texture (MSAA resolve / stand-in): rebind only the colour
        // FG_Image over our own cin_image (which receives this frame's copy anyway) -> nothing else moves.
        // The kit's FG_Image for the real colour is our own cin_image, so there is no per-frame rebind
        // needed at all: cin_image stays the same image every frame, only the *source* of the copy moves.
        static int changed_logged = 0;
        if (changed_logged++ < 4) LOG("[framegen] colour texture changed (same %ux%u) - source copy follows it, context kept", cw, ch);
    }
    g_st.colour_texture = t;
    g_st.colour_texture_image = t->image;
    g_st.crop = crop;

    // ---- record: copy the crop area, blit the depth, dispatch (its own submit; the queue runs it
    //      after the game's frame submit that filled these images, and the real frame's blit follows)
    VkContext* c = vk();
    Slot& s = g_st.slots[g_st.frame_idx];
    std::unique_lock executor_lock(executor_mutex());
    if (vkWaitForFences(c->device, 1, &s.done, VK_TRUE, 33 * 1000 * 1000ull) != VK_SUCCESS) {
        g_st.clean_run = 0;
        return 0;
    }
    vkResetFences(c->device, 1, &s.done);
    VkCommandBufferBeginInfo bi{VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
    bi.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    vkResetCommandBuffer(s.dispatch, 0);
    if (vkBeginCommandBuffer(s.dispatch, &bi) != VK_SUCCESS) return 0;

    const bool first_depth = !g_st.din_written;
    // colour: 1:1 copy of the crop area (no scale, no resample)
    {
        VkImageMemoryBarrier b = img_barrier(g_st.cin_image, VK_IMAGE_ASPECT_COLOR_BIT, VK_IMAGE_LAYOUT_UNDEFINED,
                                             VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_ACCESS_MEMORY_READ_BIT,
                                             VK_ACCESS_TRANSFER_WRITE_BIT);
        vkCmdPipelineBarrier(s.dispatch, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr,
                             0, nullptr, 1, &b);
        VkImageCopy copy{};
        copy.srcSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
        copy.srcOffset = {crop.offset.x, crop.offset.y, 0};
        copy.dstSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
        copy.extent = {cw, ch, 1};
        vkCmdCopyImage(s.dispatch, t->image, VK_IMAGE_LAYOUT_GENERAL, g_st.cin_image,
                       VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &copy);
    }
    // depth: blit (NEAREST) into our own image, same extent
    {
        VkImageMemoryBarrier b = img_barrier(g_st.din_image, VK_IMAGE_ASPECT_DEPTH_BIT,
                                             first_depth ? VK_IMAGE_LAYOUT_UNDEFINED : VK_IMAGE_LAYOUT_GENERAL,
                                             VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_ACCESS_MEMORY_READ_BIT,
                                             VK_ACCESS_TRANSFER_WRITE_BIT);
        vkCmdPipelineBarrier(s.dispatch, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr,
                             0, nullptr, 1, &b);
        VkImageBlit bl{};
        bl.srcSubresource = {VK_IMAGE_ASPECT_DEPTH_BIT, 0, 0, 1};
        bl.srcOffsets[1] = {(int32_t)depth->desc.width, (int32_t)depth->desc.height, 1};
        bl.dstSubresource = {VK_IMAGE_ASPECT_DEPTH_BIT, 0, 0, 1};
        bl.dstOffsets[1] = {(int32_t)cw, (int32_t)ch, 1};
        vkCmdBlitImage(s.dispatch, depth->image, VK_IMAGE_LAYOUT_GENERAL, g_st.din_image,
                       VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bl, VK_FILTER_NEAREST);
    }
    // everything to SHADER_READ for the dispatch
    {
        VkImageMemoryBarrier to_read[3] = {
            img_barrier(g_st.cin_image, VK_IMAGE_ASPECT_COLOR_BIT, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                        VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT),
            img_barrier(g_st.din_image, VK_IMAGE_ASPECT_DEPTH_BIT, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                        VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, VK_ACCESS_TRANSFER_WRITE_BIT, VK_ACCESS_SHADER_READ_BIT),
            img_barrier(g_st.out_image, VK_IMAGE_ASPECT_COLOR_BIT, VK_IMAGE_LAYOUT_GENERAL,
                        VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT,
                        VK_ACCESS_SHADER_READ_BIT)};
        vkCmdPipelineBarrier(s.dispatch, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0, 0,
                             nullptr, 0, nullptr, g_st.out_written ? 3 : 2, to_read);
    }
    FG_DispatchDescription_VK dd;
    memset(&dd, 0, sizeof dd);
    const FG_ImageSync_VK sync{VK_ACCESS_SHADER_READ_BIT, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                               VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT};
    const FG_ImageSync_VK undef{(VkAccessFlagBits)0, VK_IMAGE_LAYOUT_UNDEFINED, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT};
    dd.inputColorInfo = {g_st.cin, sync, sync};
    dd.inputDepthStencilInfo = {g_st.din, g_st.din_written ? sync : undef, sync};
    dd.outputColorInfo = {g_st.cout, g_st.out_written ? sync : undef, sync};
    memcpy(dd.viewProj.data, vp, sizeof vp);
    memcpy(dd.invViewProj.data, ivp, sizeof ivp);
    dd.vkCommandBuffer = s.dispatch;
    dd.frameIdx = (uint8_t)g_st.frame_idx;
    const FG_ErrorCode ec = g_fg.dispatch(g_st.ctx, &dd);
    // FG_SUCCESS: a predicted frame was written. FG_COLLECTING_PREVIOUS_FRAMES: the kit is still
    // gathering the 3 history frames - normal, not an error (mhgu's branch, verbatim).
    const bool collecting = ec == FG_COLLECTING_PREVIOUS_FRAMES;
    bool dispatched = ec == FG_SUCCESS || collecting;
    if (collecting) g_st.collecting_count++;
    else if (ec == FG_SUCCESS) g_st.predicted_ok++;
    if (!dispatched) {
        g_st.disp_err++;
        if (++g_st.fails >= 5) disable("HMS_FG_Dispatch_VK keeps failing");
        LOG("[framegen] dispatch error %d", (int)ec);
    } else {
        g_st.fails = 0;
        if (collecting) g_st.out_written = true;  // (mhgu sets out_written on collecting too)
        else g_st.din_written = g_st.out_written = true;
        // back to GENERAL: this renderer's images live in GENERAL (and the next blit/copy starts there)
        VkImageMemoryBarrier back[3] = {
            img_barrier(g_st.cin_image, VK_IMAGE_ASPECT_COLOR_BIT, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                        VK_IMAGE_LAYOUT_GENERAL, VK_ACCESS_SHADER_READ_BIT,
                        VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT),
            img_barrier(g_st.din_image, VK_IMAGE_ASPECT_DEPTH_BIT, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                        VK_IMAGE_LAYOUT_GENERAL, VK_ACCESS_SHADER_READ_BIT,
                        VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT),
            img_barrier(g_st.out_image, VK_IMAGE_ASPECT_COLOR_BIT, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                        VK_IMAGE_LAYOUT_GENERAL, VK_ACCESS_SHADER_READ_BIT,
                        VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT)};
        vkCmdPipelineBarrier(s.dispatch, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0,
                             nullptr, 0, nullptr, 3, back);
        if (vkEndCommandBuffer(s.dispatch) != VK_SUCCESS) dispatched = false;
    }
    executor_lock.unlock();

    g_st.clean_run = dispatched ? g_st.clean_run + 1 : 0;
    if (!dispatched) return 0;

    // No prediction this frame (COLLECTING, or fewer than 3 history frames): the kit's dispatch still
    // has to reach the GPU - it is what fills the history the next frame interpolates from. Submit it
    // alone (no swapchain acquire, no present) so the next frame's reset/begin finds it executed.
    const bool present_now = ec == FG_SUCCESS && g_st.clean_run >= 3;
    if (!present_now) {
        VkPipelineStageFlags no_wait = VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT;
        VkSubmitInfo one{VK_STRUCTURE_TYPE_SUBMIT_INFO};
        one.commandBufferCount = 1;
        one.pCommandBuffers = &s.dispatch;
        std::lock_guard queue_lock(vk_queue_mutex());
        if (vkQueueSubmit(c->queue, 1, &one, s.done) != VK_SUCCESS) {
            disable("vkQueueSubmit (history) failed");
            return 0;
        }
        s.fence_used = true;
        // the next frame uses this slot only after its fence is waited; frame_idx advances so the two
        // slots alternate (the kit's frameIdx must cycle 0/1)
        g_st.frame_idx = (g_st.frame_idx + 1) % kSlots;
        return 0;
    }

    // ---- the predicted frame as its own present, BEFORE the real frame's present (official order)
    std::lock_guard queue_lock(vk_queue_mutex());
    uint32_t img = 0;
    VkResult r = vkAcquireNextImageKHR(c->device, w.swapchain, 50 * 1000 * 1000ull, s.acquired, VK_NULL_HANDLE, &img);
    if (r != VK_SUCCESS && r != VK_SUBOPTIMAL_KHR) {
        if (r == VK_ERROR_OUT_OF_DATE_KHR || r == VK_ERROR_SURFACE_LOST_KHR) w.rebuild = true;
        return 0;
    }
    if (vkResetCommandBuffer(s.blit, 0) != VK_SUCCESS ||
        vkBeginCommandBuffer(s.blit, &bi) != VK_SUCCESS)
        return 0;
    {
        // the swapchain image comes back from the screen as UNDEFINED (the real blit's barrier too)
        VkImageMemoryBarrier acq = img_barrier(w.images[img], VK_IMAGE_ASPECT_COLOR_BIT, VK_IMAGE_LAYOUT_UNDEFINED,
                                               VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 0, VK_ACCESS_TRANSFER_WRITE_BIT);
        vkCmdPipelineBarrier(s.blit, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr, 0,
                             nullptr, 1, &acq);
        // Linear blit of out_image (in GENERAL from s.dispatch's back barrier), then back to GENERAL so
        // next frame's dispatch barriers see the layout they declare (oldLayout was mismatched every frame!).
        {
            VkImageMemoryBarrier b = img_barrier(g_st.out_image, VK_IMAGE_ASPECT_COLOR_BIT, VK_IMAGE_LAYOUT_GENERAL,
                                                 VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_ACCESS_SHADER_WRITE_BIT,
                                                 VK_ACCESS_TRANSFER_READ_BIT);
            vkCmdPipelineBarrier(s.blit, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, nullptr, 0,
                                 nullptr, 1, &b);
            VkExtent2D rect;
            VkOffset2D at;
            picture_rect(w.extent, &rect, &at);
            if (rect.width != w.extent.width || rect.height != w.extent.height) {
                const VkClearColorValue black{};
                const VkImageSubresourceRange range{VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
                vkCmdClearColorImage(s.blit, w.images[img], VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, &black, 1, &range);
            }
            VkImageBlit bl{};
            bl.srcSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
            bl.srcOffsets[1] = {(int32_t)g_st.w, (int32_t)g_st.h, 1};
            bl.dstSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
            bl.dstOffsets[0] = {at.x, at.y, 0};
            bl.dstOffsets[1] = {at.x + (int32_t)rect.width, at.y + (int32_t)rect.height, 1};
            vkCmdBlitImage(s.blit, g_st.out_image, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, w.images[img],
                           VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &bl, VK_FILTER_LINEAR);
            VkImageMemoryBarrier back_out = img_barrier(g_st.out_image, VK_IMAGE_ASPECT_COLOR_BIT,
                                                        VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, VK_IMAGE_LAYOUT_GENERAL,
                                                        VK_ACCESS_TRANSFER_READ_BIT, VK_ACCESS_MEMORY_READ_BIT |
                                                                                            VK_ACCESS_MEMORY_WRITE_BIT);
            vkCmdPipelineBarrier(s.blit, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0, nullptr, 0,
                                 nullptr, 1, &back_out);
        }
        hud::record(s.blit, w.images[img], w.extent, w.format);  // the FPS box on the generated frames too
#if defined(MHRISE_TOUCH_OVERLAY)
        // The port's own controls go on the predicted frames as well: window.cpp draws them only on the
        // real frame, so without this the buttons blink (UI on N, gone on N-0.5). Same barriers as there.
        if (guivk::ready()) {
            ImGuiIO& io = ImGui::GetIO();
            io.DisplaySize = ImVec2(static_cast<float>(w.extent.width), static_cast<float>(w.extent.height));
            io.DeltaTime = 1.f / 60.f;
            guivk::begin_frame();
            touchpad::draw(io.DisplaySize.x, io.DisplaySize.y);
            ImGui::Render();
            guivk::record(s.blit, w.images[img], w.extent, VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                          VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL);
        }
#endif
        VkImageMemoryBarrier to_present = img_barrier(w.images[img], VK_IMAGE_ASPECT_COLOR_BIT,
                                                      VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,
                                                      VK_ACCESS_TRANSFER_WRITE_BIT, 0);
        vkCmdPipelineBarrier(s.blit, VK_PIPELINE_STAGE_TRANSFER_BIT, VK_PIPELINE_STAGE_BOTTOM_OF_PIPE_BIT, 0, 0, nullptr,
                             0, nullptr, 1, &to_present);
        vkEndCommandBuffer(s.blit);
    }
    VkPipelineStageFlags wait_stage = VK_PIPELINE_STAGE_TRANSFER_BIT;
    VkSubmitInfo si[2] = {{VK_STRUCTURE_TYPE_SUBMIT_INFO}, {VK_STRUCTURE_TYPE_SUBMIT_INFO}};
    si[0].commandBufferCount = 1;
    si[0].pCommandBuffers = &s.dispatch;
    si[1].waitSemaphoreCount = 1;
    si[1].pWaitSemaphores = &s.acquired;
    si[1].pWaitDstStageMask = &wait_stage;
    si[1].commandBufferCount = 1;
    si[1].pCommandBuffers = &s.blit;
    si[1].signalSemaphoreCount = 1;
    si[1].pSignalSemaphores = &s.rendered;
    if (VkResult q = vkQueueSubmit(c->queue, 2, si, s.done); q != VK_SUCCESS) {
        disable("vkQueueSubmit failed");
        return 0;
    }
    s.fence_used = true;
    VkPresentInfoKHR pi{VK_STRUCTURE_TYPE_PRESENT_INFO_KHR};
    pi.waitSemaphoreCount = 1;
    pi.pWaitSemaphores = &s.rendered;
    pi.swapchainCount = 1;
    pi.pSwapchains = &w.swapchain;
    pi.pImageIndices = &img;
    // Odd presentID, shown ASAP (desiredPresentTime 0): display_timing reports its actualPresentTime, and the
    // real frame (id+1, window.cpp) is scheduled one refresh + measured latency after our submit time so the
    // compositor cannot drop the predicted frame by getting both in the same refresh (LSFG's rule here).
    const uint64_t pc = ++g_st.present_counter;
    const uint32_t pid = static_cast<uint32_t>(2 * pc + 1);
    g_st.last_id = pid;
    VkPresentTimeGOOGLE when{pid, 0};
    VkPresentTimesInfoGOOGLE times{VK_STRUCTURE_TYPE_PRESENT_TIMES_INFO_GOOGLE};
    if (c->display_timing) {
        times.swapchainCount = 1;
        times.pTimes = &when;
        pi.pNext = &times;
    }
    const int64_t queued_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
    r = vkQueuePresentKHR(c->queue, &pi);
    if (r != VK_SUCCESS && r != VK_SUBOPTIMAL_KHR && r != VK_ERROR_OUT_OF_DATE_KHR) {
        disable("predicted present failed");
        return 0;
    }
    g_st.presented_count++;
    g_st.last_predicted_at = (uint32_t)g_st.frames_seen;
    hud::generated_frame();
    g_st.frame_idx = (g_st.frame_idx + 1) % kSlots;

    static bool told = false;
    if (!told) {
        LOG("[framegen] first predicted frame");
        told = true;
    }
    return queued_ns;  // when the predicted was queued; window.cpp schedules the real one after it
}

}  // namespace ohosfg
}  // namespace nvn

// The loader publishes the main camera here (loader/game_frame.cpp, update_camera).
extern "C" __attribute__((visibility("default"))) void nngame_framegen_camera(const float* view, const float* proj) {
    nvn::ohosfg::nngame_framegen_camera(view, proj);
}
