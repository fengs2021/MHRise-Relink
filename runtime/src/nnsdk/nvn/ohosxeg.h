#pragma once
// XEngine spatial upscale on HarmonyOS (ohosxeg.cpp): the hardware upscaler instead of the linear
// blit / FSR 1. Port of mhgu's runtime/nvn/vulkan/xeg_upscale.c to this renderer's present path.
// Off by default: the live switch <datos>/xeg (or mhr.ini [switches] xeg = 1).

#include "nnsdk/nvn/vk.h"

namespace nvn {

struct Texture;

namespace ohosxeg {

// From Executor::blit, before the FSR/linear paths: upscales the crop area of the window texture
// straight into the swapchain image (inputRegion = the crop; no copies). false = not available here
// (no libxengine.so / the GPU does not advertise XEG_spatial_upscale / the kit refused), the caller
// falls back as before. Records into `cmd` (outside any render pass).
bool run(VkCommandBuffer cmd, Texture& t, const VkRect2D& crop, VkImage dst, VkFormat dst_format,
         VkExtent2D extent);

// XEngine adaptive VRS (doc §4): the kit watches the previous frame's colour and this frame's depth
// and writes a rate image; the kit's dispatch is recorded right before the full-size pass begins.
// available() checks the library + XEG_adaptive_vrs extension (cached). dispatch() returns false
// when not available or the kit refused this size.
bool vrs_available();
bool vrs_dispatch(VkCommandBuffer cmd, uint32_t w, uint32_t h, VkImageView prev_color, VkImageView depth,
                  VkImageView rate_view);

// The rate image (R8_UINT, LINEAR tiling, ceil(w/16) x ceil(h/16), usage FRAGMENT_SHADING_RATE_ATTACHMENT |
// STORAGE | TRANSFER_DST | SAMPLED) the kit writes into and the pass consumes. Cached per size.
bool vrs_rate_image(uint32_t w, uint32_t h, VkImage* image, VkImageView* view);
bool vrs_rate_initialized();
void vrs_rate_mark_initialized();

}  // namespace ohosxeg
}  // namespace nvn
