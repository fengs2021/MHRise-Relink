// Thread QoS for the OHOS port.
//
// OpenHarmony schedules by QoS level (KernelEnhanceKit's OH_QoS_SetThreadQoS), not only
// by nice value: the level decides which scheduler class buckets a thread lands in and
// how the system weighs it against other apps. The Android build has no such API, and
// the port used setpriority() alone, which the scheduler only treats as a hint.
//
// Two entry points, both callable from any thread on itself:
//   qos::foreground()  user-visible, latency-critical work: presentation, command
//                      submission, the game's own threads. QOS_USER_INTERACTIVE.
//   qos::background()  catch-up work the frame doesn't wait for: shader warm-up, ASTC
//                      encoding, pipeline caching. Keeps the nice() the call sites
//                      already set and adds QOS_UTILITY so those threads stop competing
//                      with the frame.
//
// The library is linked weakly: on a system image without it the symbol resolves to
// null and the calls become no-ops, so the same binary runs on older devices.
#pragma once

namespace nnsdk::qos {

// Latency-critical: frame presentation and submission.
void foreground();

// Catch-up work below the game's threads.
void background();

// Clears whatever this thread had; the scheduler goes back to its default policy.
void reset();

// True when the running image actually provided libqos (logged once at first use).
bool available();

}  // namespace nnsdk::qos
