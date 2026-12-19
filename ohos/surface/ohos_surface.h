// OHOS Vulkan surface bridge for MHRise's NVN presenter.
// Included from runtime/src/nnsdk/nvn/window.cpp only when MHRISE_OHOS is defined.
// Upstream Android path stays untouched.
#pragma once

#include <vulkan/vulkan.h>
#include <vulkan/vulkan_ohos.h>   // VkSurfaceCreateInfoOHOS, vkCreateSurfaceOHOS, OHNativeWindow

#include <volk.h>                 // vkGetInstanceProcAddr

namespace mhrise_ohos {

// Create a VkSurfaceKHR from the OHNativeWindow handed over by the ArkTS
// XComponent/NAPI bridge. Uses vkGetInstanceProcAddr because volk does not
// expose the OHOS surface extension. Returns VK_ERROR_EXTENSION_NOT_PRESENT
// when the driver has no VK_OHOS_surface support.
inline VkResult create_surface(VkInstance instance, void* native_window, VkSurfaceKHR* out) {
    if (!instance || !native_window || !out) return VK_ERROR_INITIALIZATION_FAILED;
    auto fn = reinterpret_cast<PFN_vkCreateSurfaceOHOS>(
        vkGetInstanceProcAddr(instance, "vkCreateSurfaceOHOS"));
    if (!fn) return VK_ERROR_EXTENSION_NOT_PRESENT;
    VkSurfaceCreateInfoOHOS sci{VK_STRUCTURE_TYPE_SURFACE_CREATE_INFO_OHOS};
    sci.window = static_cast<OHNativeWindow*>(native_window);
    return fn(instance, &sci, nullptr, out);
}

}  // namespace mhrise_ohos
