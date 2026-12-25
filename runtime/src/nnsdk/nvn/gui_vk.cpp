// Dear ImGui over the swapchain (see gui_vk.h).
//
// window.cpp's present path blits the game's texture into the swapchain image, leaving it in
// TRANSFER_DST_OPTIMAL, then calls guivk::record(). This barriers to COLOR_ATTACHMENT_OPTIMAL, renders the draw
// lists with dynamic rendering (the port's Vulkan 1.1 instance enables VK_KHR_dynamic_rendering, so no render pass
// or framebuffers are needed), then barriers to the layout the caller asked for.
//
// Dynamic rendering still needs a VkImageView, and PresentImage has none (it only carries the image and its
// semaphores), so the views are kept here, keyed by the VkImage handle: they survive a swapchain rebuild only by
// luck, so on_swapchain() drops them.
//
// Present thread only: that is the thread recording command buffers.

#include "nnsdk/nvn/gui_vk.h"

#include <cstdio>
#include <map>

#include "nnsdk/nvn/commands.h"
#include "nnsdk/nvn/vk.h"

#include <backends/imgui_impl_vulkan.h>

namespace nvn::guivk {
namespace {

struct State {
    bool inited = false;
    bool failed = false;
    const char* why = "";
    VkFormat format = VK_FORMAT_UNDEFINED;
    VkExtent2D extent{};
    uint32_t image_count = 0;
    std::map<VkImage, VkImageView> views;  // per swapchain image, made on first use
};
State g;

void barrier(VkCommandBuffer cmd, VkImage image, VkImageLayout from, VkImageLayout to, VkAccessFlags src,
             VkAccessFlags dst) {
    VkImageMemoryBarrier b{VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER};
    b.srcAccessMask = src;
    b.dstAccessMask = dst;
    b.oldLayout = from;
    b.newLayout = to;
    b.srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    b.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    b.image = image;
    b.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, VK_PIPELINE_STAGE_ALL_COMMANDS_BIT, 0, 0, nullptr,
                         0, nullptr, 1, &b);
}

VkImageView view_for(VkImage image) {
    auto it = g.views.find(image);
    if (it != g.views.end()) return it->second;
    VkContext* c = vk();
    if (!c) return VK_NULL_HANDLE;
    VkImageViewCreateInfo ci{VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO};
    ci.image = image;
    ci.viewType = VK_IMAGE_VIEW_TYPE_2D;
    ci.format = g.format;
    ci.components = {VK_COMPONENT_SWIZZLE_IDENTITY, VK_COMPONENT_SWIZZLE_IDENTITY, VK_COMPONENT_SWIZZLE_IDENTITY,
                     VK_COMPONENT_SWIZZLE_IDENTITY};
    ci.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    VkImageView view = VK_NULL_HANDLE;
    if (vkCreateImageView(c->device, &ci, nullptr, &view) != VK_SUCCESS) return VK_NULL_HANDLE;
    g.views[image] = view;
    return view;
}

void drop_views() {
    VkContext* c = vk();
    if (c) {
        for (auto& [image, view] : g.views) {
            (void)image;
            if (view) vkDestroyImageView(c->device, view, nullptr);
        }
    }
    g.views.clear();
}

}  // namespace

bool ready() { return g.inited; }

const char* why_off() { return g.why ? g.why : ""; }

bool init(VkFormat format, VkExtent2D extent, uint32_t image_count) {
    if (g.inited) return true;
    if (g.failed) return false;
    VkContext* c = vk();
    if (!c || c->device == VK_NULL_HANDLE) {
        g.why = "no VkContext yet";
        g.failed = true;
        return false;
    }

    // ImGui needs a context before any backend call that touches ImGui::GetIO() (Init does, and NewFrame
    // dereferences it): without this the first present segfaults, which is what the device showed.
    if (ImGui::GetCurrentContext() == nullptr) {
        ImGui::CreateContext();
        ImGuiIO& io = ImGui::GetIO();
        io.IniFilename = nullptr;   // no imgui.ini beside the game's data: this overlay has no windows
        io.LogFilename = nullptr;
        io.DisplaySize = ImVec2(static_cast<float>(extent.width), static_cast<float>(extent.height));
        io.DeltaTime = 1.f / 60.f;
        io.ConfigFlags |= ImGuiConfigFlags_NoMouse;  // nothing here is a widget: the fingers drive the pad directly
    }

    ImGui_ImplVulkan_InitInfo info{};
    info.ApiVersion = VK_API_VERSION_1_1;  // the instance's (vk.cpp: app.apiVersion)
    info.Instance = c->instance;
    info.PhysicalDevice = c->gpu;
    info.Device = c->device;
    info.QueueFamily = c->queue_family;
    info.Queue = c->queue;
    info.DescriptorPool = VK_NULL_HANDLE;
    info.DescriptorPoolSize = 8;
    info.MinImageCount = 2;
    info.ImageCount = image_count < 2 ? 2 : image_count;
    info.MSAASamples = VK_SAMPLE_COUNT_1_BIT;
    info.UseDynamicRendering = true;
    info.PipelineRenderingCreateInfo.sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO_KHR;
    info.PipelineRenderingCreateInfo.colorAttachmentCount = 1;
    // The backend keeps a shallow copy of this struct (bd->VulkanInitInfo = *info), so the format must outlive
    // init(): a pointer to the parameter would dangle as soon as this returns.
    static VkFormat formats[1];
    formats[0] = format;
    info.PipelineRenderingCreateInfo.pColorAttachmentFormats = formats;

    // Dynamic rendering needs these two; on a driver without VK_KHR_dynamic_rendering volk leaves them null and
    // the backend would call through a null pointer (its own IM_ASSERT is compiled out in release builds).
    if (vkCmdBeginRenderingKHR == nullptr || vkCmdEndRenderingKHR == nullptr) {
        fprintf(stderr, "[gui] no VK_KHR_dynamic_rendering on this driver; the overlay stays off\n");
        g.why = "no VK_KHR_dynamic_rendering";
        g.failed = true;
        return false;
    }
    if (!ImGui_ImplVulkan_Init(&info)) {
        fprintf(stderr, "[gui] ImGui Vulkan backend unavailable (dynamic rendering)\n");
        g.why = "backend init refused";
        g.failed = true;
        return false;
    }
    g.inited = true;
    g.format = format;
    g.extent = extent;
    g.image_count = info.ImageCount;
    // The font atlas uploads with its own submit + vkQueueWaitIdle inside the backend, which would race the
    // game's submits on the same queue (the port serialises those with vk_queue_mutex).
    {
        std::lock_guard queue_lock(vk_queue_mutex());
        ImGui_ImplVulkan_CreateFontsTexture();
    }
    return true;
}

void shutdown() {
    if (!g.inited) return;
    drop_views();
    ImGui_ImplVulkan_Shutdown();
    if (ImGui::GetCurrentContext() != nullptr) ImGui::DestroyContext();
    g.inited = false;
}

void on_swapchain(VkFormat format, VkExtent2D extent, uint32_t image_count) {
    if (!g.inited) return;
    const bool same = format == g.format && extent.width == g.extent.width && extent.height == g.extent.height &&
                      image_count == g.image_count;
    if (same) return;
    // New images: the old handles are gone with the old swapchain, so their views are dangling.
    drop_views();
    g.format = format;
    g.extent = extent;
    g.image_count = image_count < 2 ? 2 : image_count;
}

void begin_frame() {
    if (!g.inited) return;
    ImGui_ImplVulkan_NewFrame();
    ImGui::NewFrame();
}

bool has_draw_data() {
    if (!g.inited) return false;
    ImDrawData* dd = ImGui::GetDrawData();
    return dd != nullptr && dd->Valid && dd->CmdListsCount > 0 && dd->TotalVtxCount > 0;
}

void record(VkCommandBuffer cmd, VkImage image, VkExtent2D extent, VkImageLayout initial,
            VkImageLayout final_layout) {
    if (!g.inited || cmd == VK_NULL_HANDLE || image == VK_NULL_HANDLE) return;
    ImDrawData* dd = ImGui::GetDrawData();
    if (!dd || !dd->Valid || dd->CmdListsCount <= 0 || dd->TotalVtxCount <= 0) return;
    VkImageView view = view_for(image);
    if (view == VK_NULL_HANDLE) return;

    barrier(cmd, image, initial, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, VK_ACCESS_TRANSFER_WRITE_BIT,
            VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT);

    VkRenderingAttachmentInfo color{VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO};
    color.imageView = view;
    color.imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
    color.loadOp = VK_ATTACHMENT_LOAD_OP_LOAD;  // the game's frame is already in it
    color.storeOp = VK_ATTACHMENT_STORE_OP_STORE;

    VkRenderingInfo ri{VK_STRUCTURE_TYPE_RENDERING_INFO};
    ri.renderArea = {{0, 0}, extent};
    ri.layerCount = 1;
    ri.colorAttachmentCount = 1;
    ri.pColorAttachments = &color;

    vkCmdBeginRendering(cmd, &ri);
    ImGui_ImplVulkan_RenderDrawData(dd, cmd);
    vkCmdEndRendering(cmd);

    barrier(cmd, image, VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, final_layout,
            VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, VK_ACCESS_TRANSFER_READ_BIT);
}

void set_font(const char* path, float size_px) {
    if (!g.inited || !path || !*path) return;
    ImGuiIO& io = ImGui::GetIO();
    ImFont* f = io.Fonts->AddFontFromFileTTF(path, size_px);
    if (f) io.FontDefault = f;
}

}  // namespace nvn::guivk
