// Dear ImGui over the swapchain image (Vulkan), for overlays the runtime draws itself: the on-screen touch
// controls (rise_touch_pad.cpp) and their layout editor. Modelled on MHGU-XX-Relink's runtime/overlay.cpp: the
// game's thread builds the frame, this records the draw lists into the present command buffer, right before the
// image goes to VK_IMAGE_LAYOUT_PRESENT_SRC_KHR.
//
// The swapchain image arrives as a TRANSFER_DST target (window.cpp blitted the game's texture into it), so the
// overlay records in two steps: an image barrier to COLOR_ATTACHMENT_OPTIMAL, the draw, and a barrier back to
// whatever layout the caller needs next.
#pragma once

#include <vulkan/vulkan.h>
#include <imgui.h>

namespace nvn::guivk {

// One-time init on the present thread. Returns false when this GPU/driver cannot host it (the overlay is then
// skipped and the port still runs). `format` and `extent` are the swapchain's.
bool init(VkFormat format, VkExtent2D extent, uint32_t image_count);
void shutdown();
bool ready();
// Why init() said no (a probe line prints it once); empty when it is on.
const char* why_off();
// Swapchain recreated (window.cpp build_swapchain): pipelines and the font texture stay, the render pass is
// format/extent dependent, so it is rebuilt when either changes.
void on_swapchain(VkFormat format, VkExtent2D extent, uint32_t image_count);

// The frame: begin_frame() excuses the ImGui frame; the caller builds it (GetBackgroundDrawList and friends);
// then `record` puts it in a command buffer on `image`, leaving that image in `final_layout`.
void begin_frame();
void record(VkCommandBuffer cmd, VkImage image, VkExtent2D extent, VkImageLayout initial,
            VkImageLayout final_layout);

// The draw lists built this frame actually contain something (skip the barrier pair and the render pass).
bool has_draw_data();

// A font from a file (the port ships DejaVuSans; Chinese goes through the system font's fallback in
// rise_touch_pad's own rasterizer). Empty: ImGui's built-in.
void set_font(const char* path, float size_px);

}  // namespace nvn::guivk
