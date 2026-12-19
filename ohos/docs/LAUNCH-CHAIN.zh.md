# MHRise-Relink OHOS 启动调用链

## 调用链

`Index.ets` XComponent(SURFACE) → `xc.getXComponentSurfaceId()` / `onLoad()` → `mhrise.setSurface/startRuntime(filesDir, surfaceId)` → `napi_init.cpp` 创建 Promise + `napi_create_async_work` → native 线程 `MHRiseRunOnce()`（内联于 napi_init.cpp）→ 填 `RunConfig` → `nier_run()` (`libnier.so`)。

`build-hap.sh` 把 HAP 树 rsync 到临时目录，跨项目 `../../../loader/ohos_entry.cpp` 与 `runtime/src/loader/run.h` 不在暂存树内，因此 `napi_init.cpp` 内联唯一一份 RunConfig 镜像和启动桥接（需与 runtime/src/loader/run.h 保持字段一致）。`ohos/loader/ohos_entry.cpp` 仅保留为独立 `mhrise_loader.init` 探针入口。

## surfaceId 获取

SDK 26 的 ArkUI `XComponentAttribute` 没有 `onSurfaceCreated` 组件回调；可用的是 `XComponentController.getXComponentSurfaceId()`（SURFACE/TEXTURE 有效）。当前在 `onLoad()` 中调用该方法，将十进制字符串传给 `mhrise.setSurface()`，native 侧用 `OH_NativeWindow_CreateNativeWindowFromSurfaceId()` 转 `OHNativeWindow*` 填 `RunConfig.native_window`。

## 线程模型

`nier_run` 会阻塞直到 `nnMain` 结束。ArkTS 调 `startRuntime()` 立即得到 Promise；`napi_create_async_work` 在 native 线程执行 `MHRiseRunOnce`，完成回调里 resolve `rc`。同一时刻只允许一个 runtime；`stopRuntime()` 只做状态标记（当前 `nier_run` 无取消 API），worker 返回时自动清理。

## nnsdk 路径方案

当前：`RunConfig.nnsdk = exefs + "/libnnsdk.so"`，ArkTS 传 `ctx.filesDir` 作为 exefsPath，需先把 main/sdk/main.npdm/libnnsdk.so 放到该目录。

后续方案：从 `dladdr((void*)&nier_run, &info).dli_fname` 得到 `libnier.so` 的 code-path，拼同目录 `libnnsdk.so`；SDK 26 无 `gets.hw` 头文件，此路优先。若失败，可让 ArkTS 用 bundle codePath/文件选择器显式传 nnsdkPath（需扩展 d.ts），或等待 bundle manager 暴露 codePath。

## 已知缺口

- `RunConfig.input/window_state/text_input/ask_text` 未填：缺 ArkTS 触控/按键 → NnsdkInput、InputMethod Kit、GameControllerKit。
- `nnsdk/nvn/window.cpp` 仍用 `vkCreateAndroidSurfaceKHR(ANativeWindow*)`，渲染前需改 `VK_OHOS_surface` + `OHNativeWindow`。
- 文件选择器未接：当前用 `ctx.filesDir` 占位；缺实际游戏 exefs 的导入/授权。
- `stopRuntime` 无强制取消；`nnsdk` 路径自动探测未实现。

## 验证方法

1. Native 语法：`$SDK/llvm/bin/clang++ --target=aarch64-linux-ohos --sysroot=$SYSROOT -I$SYSROOT/usr/include -I$PWD/runtime/src -fsyntax-only ohos/loader/ohos_entry.cpp ohos/mhrise-hap/entry/src/main/cpp/napi_init.cpp`。
2. HAP：`HVIGOR_CMD='node /root/mhgu-hap-cache/node_modules/@ohos/hvigor/bin/hvigor.js' bash ohos/scripts/build-hap.sh`。
3. 真机：启动后日志应依次出现 `XComponent onLoad, surface=...`、`setSurface`、`run ...`、`nier_run -> ...`；未做真机游戏启动验证。
