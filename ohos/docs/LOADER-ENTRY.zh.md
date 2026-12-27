# OHOS 加载器入口与 NSO 加载可行性

范围：`ohos/loader/`（新增）。不修改 `runtime/`、`android/`、`tools/`、`ohos/mhrise-hap/`、`ohos/scripts/`、`ohos/cmake/`。

## 0. 入口契约

`ohos_entry.cpp` 导出 NAPI 模块 `mhrise_loader.init`：

- `init(exefsPath)`：无窗口/探针模式，`nnsdk` 默认 `<exefsPath>/libnnsdk.so`。
- `init({exefsPath, nnsdkPath?, surfaceId?, width?, height?})`：从 ArkTS `XComponent.onSurfaceCreated` 取 `surfaceId`，
  经 `OH_NativeWindow_CreateNativeWindowFromSurfaceId` 得到 `OHNativeWindow*`，填入 `RunConfig.native_window` 后调用 `nier_run`。
- SDK 26 未提供 `OH_NativeXComponent_GetNativeWindow` 头；入口预留 `OH_NativeXComponent*` 路径的 TODO（见源码）。
- 独立 CMake 只产出 `ohos_entry.o` 壳 + `linker_probe`；`nier_run` 由可选 `-DLOADER_CORE=` 提供的
  `libloader_core.so` 链接，未提供时 linker 失败是预期现象。

## 1. 风险 A：linker namespace 与 libc/libdl/liblog 符号

游戏 NSO 及其 `libnnsdk.so` 按 Android/Bionic 期望 `/system/lib/libc.so`、`libdl.so`、`liblog.so` 等；OHOS 用户态是 musl，
路径、符号版本、namespace 隔离不同，`dlopen` 与重定位可能在加载阶段失败。当前 `runtime/src/loader/` 的 `host_symbols.c`、
`imports.cpp` 就是宿主符号桥，Android 依赖审计见已有文档。

**最小探针**：`ohos/loader/linker_probe.cpp`（`add_executable(linker_probe ...)` 同 CMake）。

```bash
/root/ohos-hms/sdk-hms-4052b12129c566db2033/26.0.0/native/llvm/bin/clang++ \
  --target=aarch64-linux-ohos --sysroot=/root/ohos-hms/sdk-hms-4052b12129c566db2033/26.0.0/native/sysroot \
  -fsyntax-only ohos/loader/linker_probe.cpp
# 设备上（hdc shell）：
linker_probe /data/app/.../libnnsdk.so nnMain
# 预期：PROBE_OK；若 dlopen 返回 null，dlerror 会指出 missing SO / symbol。
```

验证方法：在 HAP 的 native library 目录部署 `libnnsdk.so`、`linker_probe`，`hdc shell` 运行；若缺 libc 符号，检查
`readelf -d libnnsdk.so | grep NEEDED` 与 `nm -D libnnsdk.so`，再用 `host_symbols.c`/`imports.cpp` 补桥接。

## 2. 风险 B：ANativeWindow → OHNativeWindow / Vulkan surface 扩展

`runtime/src/nnsdk/nvn/window.cpp:139` 把 `RunConfig.native_window` 强转为 `ANativeWindow*`，随后在
`window.cpp:140-141` 调 `vkCreateAndroidSurfaceKHR`（`VK_KHR_android_surface`）。OHOS 的窗口句柄是 `OHNativeWindow*`，
需改 `VK_OHOS_surface` / `vkCreateSurfaceOHOS`（函数名与结构体 `VkSurfaceCreateInfoOHOS` 以 OHOS SDK `vulkan/vulkan_ohos.h` 为准；该扩展名确为 `VK_OHOS_surface`），并让入口传入的
`OHNativeWindow*` 直接抵达 `nvn::Window::native_window`。

**最小探针**：入口已打印 `window=%p`（`ohos_entry.cpp` 的 `LOGI`）并校验 `CreateNativeWindowFromSurfaceId` 返回；
`window.cpp:135-145` 是唯一需替换的 surface 创建段。

验证方法：先用 `vulkaninfo` 或设备日志确认 `VK_OHOS_surface` 扩展存在；把 `window.cpp` 中 `VkAndroidSurfaceCreateInfoKHR`
换为 OHOS 结构后，观察 `vkCreate*SurfaceKHR` 返回值与 `swapchain` 日志。

## 3. 风险 C：JNI/Java Activity 功能替代

`runtime/src/loader/android_main.cpp` 依赖 ANativeActivity 回调、Java 文本输入（`ask_text` / `NnsdkText`）、
GameActivity 手柄与存储权限。`ohos_entry.cpp` 的 `#if 0` 段标注未适配部分：

```cpp
// TODO(OHOS): cfg.input / cfg.window_state / cfg.text_input / cfg.ask_text
```

替代路径：ArkTS XComponent `onTouch`/`onKey` → NAPI `touch`/`key` → `NnsdkInput`；InputMethod Kit 提供软键盘文本；
`GameControllerKit`（参考 `MHGU-Relink-OHOS-038/ohos/native-bridge/ohos_gamepad.cpp`）提供手柄；
文件权限由 ArkTS `fileAccess` + HAP 沙箱路径传入 `exefsPath`。

验证方法：在 ArkTS 侧发一个 touch/key 及手柄轴事件，native 侧 `LOGI` 打印是否进入 `NnsdkInput`；
`ask_text` 用 InputMethod Kit 回填后检查 `NnsdkText` 字段。

## 4. 交付文件与语法检查

- `ohos/loader/ohos_entry.cpp`、`ohos/loader/CMakeLists.txt`、`ohos/loader/linker_probe.cpp`、`ohos/loader/README.md`
- `ohos/docs/LOADER-ENTRY.zh.md`（本文件）

clang 语法检查（见 README 与最终交付证据）：

```bash
SDK=/root/ohos-hms/sdk-hms-4052b12129c566db2033/26.0.0/native
$SDK/llvm/bin/clang++ --target=aarch64-linux-ohos --sysroot=$SDK/sysroot \
  -I$MHRiseRoot/runtime/src -I$SDK/sysroot/usr/include \
  -fsyntax-only ohos/loader/ohos_entry.cpp ohos/loader/linker_probe.cpp
```
