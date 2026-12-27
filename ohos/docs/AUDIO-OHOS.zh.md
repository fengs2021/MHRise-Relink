# MHRise-Relink HarmonyOS 音频后端：AAudio → OHAudio 编译期替换方案

状态：**编译期方案已落地；真机音频未验证。** 参考实现：`ohos/audio/ohos_audio.cpp`、`ohos/audio/ohos_audio.h`、`ohos/audio/CMakeLists.txt`。

## 1. 上游 API 清单与回调语义

`runtime/src/nnsdk/audio.cpp` 使用 AAudio 调用（共 **19 个** API / typedef 点）：

| AAudio API | 用途 | OHAudio 映射 |
| --- | --- | --- |
| `AAudio_createStreamBuilder` | 建 builder | `OH_AudioStreamBuilder_Create(&b, AUDIOSTREAM_TYPE_RENDERER)` |
| `AAudioStreamBuilder_setFormat` | PCM_I16 | `OH_AudioStreamBuilder_SetSampleFormat(b, AUDIOSTREAM_SAMPLE_S16LE)` |
| `AAudioStreamBuilder_setChannelCount` | 2 声道 | `OH_AudioStreamBuilder_SetChannelCount(b, 2)` |
| `AAudioStreamBuilder_setSampleRate` | 48000 | `OH_AudioStreamBuilder_SetSamplingRate(b, 48000)` |
| `AAudioStreamBuilder_setPerformanceMode(LOW_LATENCY)` | 低延迟 | `SetLatencyMode(b, AUDIOSTREAM_LATENCY_MODE_FAST)` |
| `AAudioStreamBuilder_setDataCallback` | 帧回调 | `OH_AudioStreamBuilder_SetRendererWriteDataCallback(b, cb, this)` |
| `AAudioStreamBuilder_setErrorCallback` | 错误回调 | `SetRendererErrorCallback(b, cb, this)`（API≥20，TODO-2） |
| `AAudioStreamBuilder_openStream` | 打开流 | `OH_AudioStreamBuilder_GenerateRenderer(b, &r)` |
| `AAudioStreamBuilder_delete` | 释放 builder | `OH_AudioStreamBuilder_Destroy(b)` |
| `AAudioStream_requestStart` | 启动 | `OH_AudioRenderer_Start(r)` |
| `AAudioStream_requestPause` | 暂停 | `OH_AudioRenderer_Pause(r)` |
| `AAudioStream_requestStop` | 停止 | `OH_AudioRenderer_Stop(r)` |
| `AAudioStream_close` | 关闭 | `OH_AudioRenderer_Release(r)` |
| `AAudioStream_getFramesPerBurst` / `getBufferSizeInFrames` | 回调周期 | `OH_AudioRenderer_GetFrameSizeInCallback(r, &n)` + 固定 `kCallbackFrames=480`（TODO-1） |
| `AAudioStream_getSampleRate` / `getChannelCount` | 查询 | `GetSamplingRate` / `GetChannelCount` |
| `AAudioStream_getState` | 状态 | `GetCurrentState` |
| `AAudioStream_getXRunCount` | xrun 统计 | `GetUnderflowCount` |
| `AAudio_convertResultToText` / `convertStreamStateToText` | 日志 | `%d` 结果码 + 自写状态名（TODO-5） |
| `aaudio_data_callback_result_t` (CONTINUE) | 回调返回 | `AUDIO_DATA_CALLBACK_RESULT_VALID` / `INVALID` |

回调语义差异：
- AAudio 回调参数是 **帧数**，OHAudio `audioDataSize` 是 **字节数**（帧数 = bytes / (2ch × 2B)）。
- AAudio 返回 `CONTINUE` 且半满缓冲会播放静音+数据的混合；OHAudio 返回 `AUDIO_DATA_CALLBACK_RESULT_INVALID` 时系统**丢弃整个周期且不播放**，避免爆音（参考 `MHGU-Relink-OHOS-038/ohos/sdl3-ohos-overlay/.../SDL_ohosaudio.c` 的 underflow 策略）。
- 错误回调签名由 `void(AAudioStream*, void*, aaudio_result_t)` 变为 `void(OH_AudioRenderer*, void*, OH_AudioStream_Result)`，且 API 20 才有独立 setter。

## 2. Wwise 反复 open/close 与帧对齐

上游用一个**进程级常驻流** + `ColaContinua` 环形缓冲：Wwise 的 `OpenDefaultAudioOut/Start/Stop/Close` 只增删 `HostAudioOut` 条目和释放标记，不触碰底层 renderer。`Stop/Close` 时 `cola_.parar()` 立即归还 Wwise buffer，但 PCM 留在队列里（continuidad，`audio_v1` 开关可切回旧行为），这样重新 open 后听到的是上一段音频而非 4 个静音"种子" buffer。`RelojDeReserva` 在回调停顿时按单调时钟推进 `r_`，保证 Wwise 的 `GetReleasedAudioOutBuffer` 持续返回 buffer，音频时钟不停。

帧对齐：队列容量 `48000/4=12000` 帧，回调周期 480 帧（10 ms），`SetFrameSizeInCallback` 固定回调大小，underflow 时返回 INVALID 而不填半周期数据；`kCallbackFrames` 与真实设备 burst 的偏差是 TODO-1。

## 3. 集成步骤（lead 执行）

1. 在 `runtime/CMakeLists.txt` 的 `if(NOT MHRISE_LOADER_ONLY)` nnsdk 块中加 `option(MHRISE_OHOS_AUDIO ...)`；开启时把 `src/nnsdk/audio.cpp` 从源列表移除。
2. `add_subdirectory(${CMAKE_CURRENT_LIST_DIR}/../ohos/audio ohos_audio_build)`，然后 `target_sources(nnsdk PRIVATE $<TARGET_OBJECTS:mhrise_ohos_audio_obj>)`，`target_link_libraries(nnsdk PRIVATE ohaudio)`。
3. 编译定义 `MHRISE_OHOS_AUDIO=1` 已由本目录 CMake 设置；也可在 build-runtime.sh 的 `CFLAGS_TARGET` 加 `-DMHRISE_OHOS_AUDIO=1`。
4. `bash ohos/scripts/build-runtime.sh` 重新构建，检查 `libnnsdk.so` 导出 `OpenDefaultAudioOut` 等符号。
5. 若只做 scaffold 验证，`nm -D libnnsdk.so | grep AAudio` 应为空（不再依赖 AAudio stub）。

## 4. 验证方法

**语法检查（已执行）：** `/root/sdk/native/llvm/bin/clang++ --target=aarch64-linux-ohos --sysroot=/root/sdk/native/sysroot -I/root/sdk/native/sysroot/usr/include -I<repo>/runtime/src -DMHRISE_OHOS_AUDIO=1 -fsyntax-only ohos/audio/ohos_audio.cpp`。

**真机检查项（待 lead/装机后验证）：**
- 日志出现 `[audio] salida OHAudio 48000 Hz, 2 canales, frame/callback ...`，且无 `GenerateRenderer` 失败。
- 5 秒报告里的 `underflows` 长期为 0 或偶发（持续非零说明回调周期不匹配，调 TODO-1）。
- 反复切换场景触发 Wwise AudioOut 重建，听感连续无静音断档；`GetReleasedAudioOutBuffer` 不停顿。
- 后台/前台切换时 `OH_AudioRenderer_Pause/Start` 返回 0，游戏不卡在音频启动。
- 音频服务重启后日志出现 `OHAudio desconectado: se reabre`，随后恢复出声（错误回调 TODO-2 打开后生效）。

## 5. TODO 清单（未声称完成）

- **TODO-1** `ohos_audio.cpp:107-108`：`kCallbackFrames=480` 是假定值，需按真机路由 burst 调整。
- **TODO-2** `ohos_audio.cpp:233-236`：`SetRendererErrorCallback` 目前注释掉（syscap API≥20）；API 10-19 需切回 struct 回调，否则断连不触发自动重开。
- **TODO-3** `ohos_audio.cpp:108`：250 ms 队列容量与真实 burst 的整数倍关系需实测确认。
- **TODO-4** `ohos_audio.cpp:60-75`：设备通知事件保留上游单次通知语义；接入 OHAudio device-change 回调后应联动。
- **TODO-5** `ohos_audio.cpp:296-305`：日志只打数字结果码，未做文本转换。
