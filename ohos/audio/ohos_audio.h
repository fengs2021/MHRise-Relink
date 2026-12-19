#pragma once
// HarmonyOS OHAudio replacement for runtime/src/nnsdk/audio.cpp.
//
// Compile this translation unit with MHRISE_OHOS_AUDIO=1 instead of the upstream
// audio.cpp when building libnnsdk for OHOS. The ABI (nn::audio::* exports) is
// identical; only the backend changes: OHAudio renderer (OH_AudioStreamBuilder_*
// / OH_AudioRenderer_*) replaces AAudio.
//
// NOTE: the guest structs are defined locally in the .cpp with the same layout
// the game expects (AudioOutBuffer 40 bytes, AudioOut handle word). No header
// with those definitions exists in this repo; audio.cpp declares them locally.

namespace nnsdk {
void update_audio_activity(bool resumed);
}
