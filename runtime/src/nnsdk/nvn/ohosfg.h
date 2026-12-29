#pragma once
#include <stdint.h>
// Graphics Accelerate Kit frame generation (华为超帧, Vulkan 内插模式, FG_PRESENT_BY_GAME):
// ohosfg.cpp. HarmonyOS only, off by default (MHRISE_FRAMEGEN=1). See ohosfg.cpp for what is
// and is not wired. Port of mhgu's runtime/nvn/vulkan/framegen.c to this renderer's present path.

#ifdef __cplusplus
extern "C" {
#endif

// The loader's camera capture (loader/game_frame.cpp, update_camera): the main camera's view and
// projection of this frame, guest row-vector matrices. Published every frame while the game runs;
// the kit is only fed when a fresh record exists.
__attribute__((visibility("default"))) void nngame_framegen_camera(const float* view, const float* proj);

#ifdef __cplusplus
}
#endif

struct VkSurfaceCapabilitiesKHR;  // volk's, global

namespace nvn {

struct Texture;
struct Window;

namespace ohosfg {

// The feature switch: env MHRISE_FRAMEGEN=1, read live (never cached).
bool wants_fg();

// One shot from the first present: dlopens libframegeneration.so and resolves the kit. Nothing at
// all while the feature is off (and silently off when the device has no kit).
void probe();

// From executor.cpp's apply_render_targets: the scene depth of this frame (1280x720). Plain store:
// the executor thread is the only writer, present reads it under executor_mutex().
void note_depth(Texture* depth);
// One draw that writes into `depth` (the executor calls it per draw): the kit is fed the render-size depth target
// with the most depth-writing draws this frame (mhgu's rule), not simply the last one bound.
void note_depth_draw(Texture* depth, bool writes);

// From window.cpp's show(), between the pacing and the real frame's blit: records this frame's
// inputs into the kit and, when a prediction is due, shows it as its own present (own acquire,
// dispatch, blit, present) BEFORE the real frame is presented - the official frame loop. Returns
// the reserved GPU time in ns (0: no predicted frame this present). Takes executor_mutex() and
// vk_queue_mutex() itself, in that order.
int64_t predicted_present(Window& w, Texture* t);

// From window.cpp's swapchain creation: 4+ images when frame generation may insert its own present
// (the predicted and the real one go back to back on FIFO), like lsfg::swapchain_images.
uint32_t min_swapchain_images(const ::VkSurfaceCapabilitiesKHR& caps);

// The official path is on (switch set and the kit was not disabled): gates the LSFG path so the two
// never both insert their own presents. True from the first frame, before the context exists -
// predicted_present() creates it on its first call.
bool enabled();

// Predicted frames that reached the screen so far (0 while off).
uint64_t presented();

// presentID (odd) of the most recent predicted present, paired with the real present's id+1 (display_timing).
uint32_t last_id();

// True while a predicted frame is being shown: the game renders at half the display rate and the
// predicted present fills the other vsync (doc §0.7). Only after a real prediction was presented;
// reset on any gap so a stuck collector does not halve the rate for nothing (pitfall #17).
bool pacing();

}  // namespace ohosfg
}  // namespace nvn
