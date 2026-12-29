// XEngine spatial upscale on HarmonyOS: dlopen libxengine.so (system library of the XEngine Kit,
// present only on Maleoon GPUs, mainland-China images, API 12+). Linked at first use; every entry
// point optional - a device without the kit changes nothing. See ohosxeg.h.
//
// The kit is input image -> output image and nothing else: inputSize must equal the input view's
// size (the whole window texture), inputRegion selects the part that is sampled (the window's crop,
// i.e. the 1280x720 picture inside the 1920x1080 texture - no copy, no resample of ours), and the
// output is the swapchain image at its own extent. Sharpness is baked into the instance, so a
// change means recreate; here it is fixed at 0.8 (mhgu's on-device value; over-sharpening shows as
// noise).
//
// Must run with the camera jitter off: XEG is spatial only and would not compensate for it (the
// game has no jitter anyway).

#include "nnsdk/nvn/ohosxeg.h"

#include <dlfcn.h>
#include <string.h>

#include "nnsdk/nvn/flags.h"
#include "nnsdk/nvn/gpu_memory.h"
#include "nnsdk/nvn/cmd_thread.h"
#include "nnsdk/nvn/nvn.h"
#include "nnsdk/nvn/objects.h"

namespace nvn {
namespace ohosxeg {

namespace {

#define LOG(...) NVN_LOG(__VA_ARGS__)

// xeg_vulkan_spatial_upscale.h, restated: the header is not in this SDK's sysroot and the kit is
// opened at run time anyway (signatures mirrored from the API reference). CmdRender and Destroy
// return void, unlike most Vk-style entry points.
typedef struct XEG_SpatialUpscale_T* XEG_SpatialUpscale;
typedef struct {
    VkExtent2D inputSize;
    VkRect2D inputRegion;
    VkExtent2D outputSize;
    VkRect2D outputRegion;
    VkFormat format;
    float sharpness;
} XEG_SpatialUpscaleCreateInfo;
typedef struct {
    VkImageView inputImage;
    VkImageView outputImage;
} XEG_SpatialUpscaleDescription;
// xeg_vulkan_extension.h: what HMS_XEG_EnumerateDeviceExtensionProperties fills (Vulkan's shape,
// 256-byte name).
typedef struct {
    char extensionName[256];
    uint32_t version;
} XegExtensionProperties;

typedef VkResult (*PfnCreate)(VkDevice, const XEG_SpatialUpscaleCreateInfo*, XEG_SpatialUpscale*);
typedef void (*PfnCmdRender)(VkCommandBuffer, XEG_SpatialUpscale, XEG_SpatialUpscaleDescription*);
typedef void (*PfnDestroy)(XEG_SpatialUpscale);
typedef VkResult (*PfnEnumerate)(VkPhysicalDevice, uint32_t*, XegExtensionProperties*);

const char* const kExtName = "XEG_spatial_upscale";
constexpr float kSharpness = 0.8f;

struct Xeg {
    bool decided = false, available = false;
    void* lib = nullptr;
    PfnCreate create = nullptr;
    PfnCmdRender cmd_render = nullptr;
    PfnDestroy destroy = nullptr;
    PfnEnumerate enumerate = nullptr;
    XEG_SpatialUpscale inst = nullptr;
    // what the live instance was made for: any change means recreate
    uint32_t in_w = 0, in_h = 0, out_w = 0, out_h = 0;
    VkFormat format = VK_FORMAT_UNDEFINED;
    Texture* in_texture = nullptr;
    VkRect2D region{};
    // cached views: a view made per frame and destroyed right away is a use-after-free while the
    // command buffer that names it is still being recorded / executed
    VkImage in_img = VK_NULL_HANDLE, out_img = VK_NULL_HANDLE;
    VkFormat in_fmt = VK_FORMAT_UNDEFINED, out_fmt = VK_FORMAT_UNDEFINED;
    VkImageView in_view = VK_NULL_HANDLE, out_view = VK_NULL_HANDLE;
};
Xeg g_x;

bool has_extension_name(const char* name) {
    VkPhysicalDevice phys = vk()->gpu;
    if (!g_x.enumerate || phys == VK_NULL_HANDLE) return false;
    uint32_t n = 0;
    if (g_x.enumerate(phys, &n, NULL) != VK_SUCCESS || n == 0) return false;
    if (n > 64) n = 64;  // (the kit advertises a handful; a wild count is a broken answer)
    static XegExtensionProperties props[64];
    uint32_t got = n;
    if (g_x.enumerate(phys, &got, props) != VK_SUCCESS) return false;
    for (uint32_t i = 0; i < got; i++)
        if (strcmp(props[i].extensionName, name) == 0) return true;
    return false;
}
bool has_extension(VkPhysicalDevice phys) {
    (void)phys;
    return has_extension_name(kExtName);
}

const char* load_kit() {
    if (g_x.create) return NULL;
    if (!g_x.lib) g_x.lib = dlopen("libxengine.so", RTLD_NOW | RTLD_LOCAL);
    if (!g_x.lib) return "no libxengine.so";
    g_x.create = reinterpret_cast<PfnCreate>(dlsym(g_x.lib, "HMS_XEG_CreateSpatialUpscale"));
    g_x.cmd_render = reinterpret_cast<PfnCmdRender>(dlsym(g_x.lib, "HMS_XEG_CmdRenderSpatialUpscale"));
    g_x.destroy = reinterpret_cast<PfnDestroy>(dlsym(g_x.lib, "HMS_XEG_DestroySpatialUpscale"));
    g_x.enumerate = reinterpret_cast<PfnEnumerate>(dlsym(g_x.lib, "HMS_XEG_EnumerateDeviceExtensionProperties"));
    if (!g_x.create || !g_x.cmd_render || !g_x.destroy || !g_x.enumerate)
        return "libxengine.so lacks the spatial upscale entry points";
    return NULL;
}

bool decide() {
    if (g_x.decided) return g_x.available;
    g_x.decided = true;
    if (const char* why = load_kit()) {
        LOG("[xeg-sr] off: %s", why);
        return false;
    }
    VkContext* c = vk();
    if (!has_extension(c->gpu)) {
        LOG("[xeg-sr] absent (this GPU does not advertise %s)", kExtName);
        return false;
    }
    LOG("[xeg-sr] XEngine spatial upscale available");
    return g_x.available = true;
}

void destroy_instance() {
    VkContext* c = vk();
    if (g_x.inst && c) g_x.destroy(g_x.inst);
    g_x.inst = nullptr;
}

// Builds (or rebuilds) the instance for this frame's sizes and crop (the regions are baked into the
// instance at create time).
bool ensure_instance(uint32_t iw, uint32_t ih, const VkRect2D& crop, uint32_t ow, uint32_t oh, VkFormat fmt) {
    if (g_x.inst && g_x.in_w == iw && g_x.in_h == ih && g_x.out_w == ow && g_x.out_h == oh && g_x.format == fmt &&
        g_x.region.offset.x == crop.offset.x && g_x.region.offset.y == crop.offset.y &&
        g_x.region.extent.width == crop.extent.width && g_x.region.extent.height == crop.extent.height)
        return true;
    if (g_x.inst) {
        destroy_instance();
        LOG("[xeg-sr] rebuilding for %ux%u -> %ux%u", iw, ih, ow, oh);
    }
    XEG_SpatialUpscaleCreateInfo ci{};
    ci.inputSize = {iw, ih};
    ci.inputRegion = {crop.offset, {static_cast<uint32_t>(crop.extent.width), static_cast<uint32_t>(crop.extent.height)}};
    ci.outputSize = {ow, oh};
    ci.outputRegion = {{0, 0}, {ow, oh}};
    ci.format = fmt;
    ci.sharpness = kSharpness;
    XEG_SpatialUpscale inst = NULL;
    if (VkResult r = g_x.create(vk()->device, &ci, &inst); r != VK_SUCCESS || !inst) {
        LOG("[xeg-sr] absent (CreateSpatialUpscale failed: %d)", (int)r);
        g_x.available = false;
        return false;
    }
    g_x.inst = inst;
    g_x.in_w = iw, g_x.in_h = ih, g_x.out_w = ow, g_x.out_h = oh, g_x.format = fmt, g_x.region = crop;
    LOG("[xeg-sr] active %ux%u -> %ux%u sharpness=%.2f", iw, ih, ow, oh, (double)kSharpness);
    return true;
}

// A plain colour view over a texture's image (GENERAL layout, as every image in this renderer).
VkImageView make_view(VkImage image, VkFormat fmt) {
    VkContext* c = vk();
    VkImageViewCreateInfo vi{VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
    vi.image = image;
    vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
    vi.format = fmt;
    vi.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    VkImageView view = VK_NULL_HANDLE;
    if (vkCreateImageView(c->device, &vi, nullptr, &view) != VK_SUCCESS) return VK_NULL_HANDLE;
    return view;
}

// ---- XEG adaptive VRS (doc §4): mirrored from xeg_vulkan_adaptive_vrs.h ----
typedef struct XEG_AdaptiveVRS_T* XEG_AdaptiveVRS;
typedef struct {
    VkExtent2D inputSize;
    VkRect2D inputRegion;
    int32_t adaptiveTileSize;
    float errorSensitivity;
    bool flip;
} XEG_AdaptiveVRSCreateInfo;
typedef struct {
    float* reprojectionMatrix;
    VkImageView inputColorImage;
    VkImageView inputDepthImage;
    VkImageView outputShadingRateImage;
} XEG_AdaptiveVRSDescription;
typedef VkResult (*PfnVrsCreate)(VkDevice, const XEG_AdaptiveVRSCreateInfo*, XEG_AdaptiveVRS*);
typedef void (*PfnVrsDispatch)(VkCommandBuffer, XEG_AdaptiveVRS, XEG_AdaptiveVRSDescription*);
typedef void (*PfnVrsDestroy)(XEG_AdaptiveVRS);

struct VrsState {
    bool decided = false, available = false;
    PfnVrsCreate create = nullptr;
    PfnVrsDispatch dispatch = nullptr;
    PfnVrsDestroy destroy = nullptr;
    XEG_AdaptiveVRS inst = nullptr;
    uint32_t w = 0, h = 0;
};
VrsState g_v;

const char* const kVrsExtName = "XEG_adaptive_vrs";
constexpr int32_t kVrsTile = 16;  // doc §4: texel = adaptiveTileSize (16), not the driver's max

bool vrs_decide() {
    if (g_v.decided) return g_v.available;
    g_v.decided = true;
    if (const char* why = load_kit()) {
        LOG("[xeg-vrs] off: %s", why);
        return false;
    }
    if (!has_extension_name(kVrsExtName)) {
        LOG("[xeg-vrs] absent (GPU does not advertise %s)", kVrsExtName);
        return false;
    }
    g_v.create = reinterpret_cast<PfnVrsCreate>(dlsym(g_x.lib, "HMS_XEG_CreateAdaptiveVRS"));
    g_v.dispatch = reinterpret_cast<PfnVrsDispatch>(dlsym(g_x.lib, "HMS_XEG_CmdDispatchAdaptiveVRS"));
    g_v.destroy = reinterpret_cast<PfnVrsDestroy>(dlsym(g_x.lib, "HMS_XEG_DestroyAdaptiveVRS"));
    if (!g_v.create || !g_v.dispatch || !g_v.destroy) {
        LOG("[xeg-vrs] off: entry points missing");
        return false;
    }
    LOG("[xeg-vrs] XEngine adaptive VRS available (tile %d)", kVrsTile);
    return g_v.available = true;
}

}  // namespace

bool run(VkCommandBuffer cmd, Texture& t, const VkRect2D& crop, VkImage dst, VkFormat dst_format,
         VkExtent2D extent) {
    if (!NVN_FLAG_DEF("xeg")) return false;
    if (!decide()) return false;
    if (!t.image || t.desc.width <= 0 || t.desc.height <= 0) return false;
    // colour only, single sample: anything else is undefined behaviour in the kit
    if (!(t.aspect & VK_IMAGE_ASPECT_COLOR_BIT) || t.desc.samples != 1) return false;
    const uint32_t iw = (uint32_t)t.desc.width, ih = (uint32_t)t.desc.height;
    const VkRect2D region{crop.offset,
                          {crop.extent.width ? crop.extent.width : (uint32_t)iw, crop.extent.height ? crop.extent.height : (uint32_t)ih}};
    if (!ensure_instance(iw, ih, region, extent.width, extent.height, t.vk_format)) return false;
    if (g_x.in_img != t.image || g_x.in_fmt != t.vk_format) {
        if (g_x.in_view) vkDestroyImageView(vk()->device, g_x.in_view, nullptr);
        g_x.in_view = make_view(t.image, t.vk_format);
        g_x.in_img = t.image, g_x.in_fmt = t.vk_format;
    }
    if (g_x.out_img != dst || g_x.out_fmt != dst_format) {
        if (g_x.out_view) vkDestroyImageView(vk()->device, g_x.out_view, nullptr);
        g_x.out_view = make_view(dst, dst_format);
        g_x.out_img = dst, g_x.out_fmt = dst_format;
    }
    if (!g_x.in_view || !g_x.out_view) return false;
    XEG_SpatialUpscaleDescription d{};
    d.inputImage = g_x.in_view;
    d.outputImage = g_x.out_view;
    VkMemoryBarrier mb{VK_STRUCTURE_TYPE_MEMORY_BARRIER};  // the game's draws wrote the input; the present reads ours
    mb.srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT;
    mb.dstAccessMask = VK_ACCESS_MEMORY_READ_BIT | VK_ACCESS_MEMORY_WRITE_BIT;
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 1, &mb, 0,
                         nullptr, 0, nullptr);
    // cmd may be the deferred recorder's command buffer: flush the ring so cmd_render records on this
    // thread only, after all prior calls (otherwise two threads write the driver's chunk at once -> crash).
    cmd_thread_direct(cmd);
    g_x.cmd_render(cmd, g_x.inst, &d);  // void: the kit records, it reports nothing
    mb.srcAccessMask = VK_ACCESS_MEMORY_WRITE_BIT;
    mb.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 1, &mb, 0,
                         nullptr, 0, nullptr);
    return true;
}

bool vrs_available() { return vrs_decide(); }

struct RateImg { VkImage image = VK_NULL_HANDLE; VkImageView view = VK_NULL_HANDLE; GpuAllocation mem; uint32_t w = 0, h = 0; bool initialized = false; };
static RateImg g_rate;

bool vrs_rate_image(uint32_t w, uint32_t h, VkImage* image, VkImageView* view) {
    if (!vk() || !vk()->fsr_rate_att || !w || !h) return false;
    if (g_rate.image && g_rate.w == w && g_rate.h == h) {
        *image = g_rate.image; *view = g_rate.view; return true;
    }
    if (g_rate.image) {
        if (g_rate.view) vkDestroyImageView(vk()->device, g_rate.view, nullptr);
        vkDestroyImage(vk()->device, g_rate.image, nullptr);
        if (g_rate.mem.memory) gpu_free(g_rate.mem);
        g_rate = {};
    }
    const uint32_t rw = (w + kVrsTile - 1) / kVrsTile, rh = (h + kVrsTile - 1) / kVrsTile;
    VkImageCreateInfo ci{VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO};
    ci.imageType = VK_IMAGE_TYPE_2D;
    ci.format = VK_FORMAT_R8_UINT;
    ci.extent = {rw, rh, 1};
    ci.mipLevels = ci.arrayLayers = 1;
    ci.samples = VK_SAMPLE_COUNT_1_BIT;
    ci.tiling = VK_IMAGE_TILING_LINEAR;  // doc §4 四件套 ②
    ci.usage = VK_IMAGE_USAGE_FRAGMENT_SHADING_RATE_ATTACHMENT_BIT_KHR | VK_IMAGE_USAGE_TRANSFER_DST_BIT |
               VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_STORAGE_BIT;
    ci.initialLayout = VK_IMAGE_LAYOUT_UNDEFINED;
    if (vkCreateImage(vk()->device, &ci, nullptr, &g_rate.image) != VK_SUCCESS) return false;
    VkMemoryRequirements req;
    vkGetImageMemoryRequirements(vk()->device, g_rate.image, &req);
    uint32_t type = 0; bool found = false;
    for (uint32_t k = 0; k < vk()->memory.memoryTypeCount && !found; k++)
        if ((req.memoryTypeBits & (1u << k)) &&
            (vk()->memory.memoryTypes[k].propertyFlags & VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT))
            type = k, found = true;
    if (!found || !gpu_alloc(req, type, g_rate.mem)) {
        vkDestroyImage(vk()->device, g_rate.image, nullptr);
        g_rate = {};
        return false;
    }
    vkBindImageMemory(vk()->device, g_rate.image, g_rate.mem.memory, g_rate.mem.offset);
    VkImageViewCreateInfo vi{VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
    vi.image = g_rate.image;
    vi.viewType = VK_IMAGE_VIEW_TYPE_2D;
    vi.format = VK_FORMAT_R8_UINT;
    vi.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    if (vkCreateImageView(vk()->device, &vi, nullptr, &g_rate.view) != VK_SUCCESS) {
        vkDestroyImage(vk()->device, g_rate.image, nullptr);
        if (g_rate.mem.memory) gpu_free(g_rate.mem);
        g_rate = {};
        return false;
    }
    g_rate.w = w, g_rate.h = h;
    g_rate.initialized = false;  // first use must transition UNDEFINED -> GENERAL
    LOG("[xeg-vrs] rate image %ux%u (texel 16) for pass %ux%u", rw, rh, w, h);
    *image = g_rate.image; *view = g_rate.view;
    return true;
}

bool vrs_rate_initialized() { return g_rate.initialized; }
void vrs_rate_mark_initialized() { g_rate.initialized = true; }

bool vrs_dispatch(VkCommandBuffer cmd, uint32_t w, uint32_t h, VkImageView prev_color, VkImageView depth,
                  VkImageView rate_view) {
    if (!vrs_decide() || !prev_color || !depth || !rate_view) return false;
    if (g_v.inst && (g_v.w != w || g_v.h != h)) {
        g_v.destroy(g_v.inst);
        g_v.inst = nullptr;
    }
    if (!g_v.inst) {
        XEG_AdaptiveVRSCreateInfo ci{};
        ci.inputSize = {w, h};
        ci.inputRegion = {{0, 0}, {w, h}};
        ci.adaptiveTileSize = kVrsTile;
        ci.errorSensitivity = 0.5f;
        ci.flip = false;
        XEG_AdaptiveVRS inst = nullptr;
        if (g_v.create(vk()->device, &ci, &inst) != VK_SUCCESS || !inst) {
            LOG("[xeg-vrs] CreateAdaptiveVRS failed for %ux%u", w, h);
            g_v.available = false;
            return false;
        }
        g_v.inst = inst;
        g_v.w = w, g_v.h = h;
        LOG("[xeg-vrs] active %ux%u tile=%d", w, h, kVrsTile);
    }
    XEG_AdaptiveVRSDescription d{};
    d.reprojectionMatrix = nullptr;
    d.inputColorImage = prev_color;
    d.inputDepthImage = depth;
    d.outputShadingRateImage = rate_view;
    cmd_thread_direct(cmd);  // same race as cmd_render: the kit records via its own driver calls right now
    g_v.dispatch(cmd, g_v.inst, &d);
    return true;
}

}  // namespace ohosxeg
}  // namespace nvn
