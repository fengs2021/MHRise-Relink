# OHOS loader 入口契约

`ohos_entry.cpp` 实现 `MHRiseRunOnce(exefs, nnsdk, surfaceId, width, height)`，内部填 `RunConfig` 并同步调用 `nier_run`。

HAP 的 `libmhrise.so` 在 `napi_init.cpp` 中内联等价的 `MHRiseRunOnce` 逻辑（单一实现），由 `startRuntime()` 通过 NAPI async_work 调用；本文件保留为独立 `mhrise_loader.init` 探针入口。

## ArkTS 调用（HAP）

```ts
import mhrise from 'libmhrise.so';

XComponent({ type: XComponentType.SURFACE, controller: xc })
  .onSurfaceCreated((surfaceId: string) => {
    // surfaceId 由组件给出；startRuntime 在 native 线程运行，不阻塞 UI。
    void mhrise.startRuntime(ctx.filesDir, surfaceId).then(rc => console.info(`nier_run=${rc}`));
  });
```

- `startRuntime(exefsPath, surfaceId?)`：返回 Promise<number>；`surfaceId` 为空表示 headless 探针。
- `setSurface(surfaceId)`：保存 surfaceId；SURFACE 组件创建后调用，供 startRuntime 缺省使用。
- `surfaceId` 由 `OH_NativeWindow_CreateNativeWindowFromSurfaceId` 转成 `OHNativeWindow*` 填入 `RunConfig.native_window`。

## 独立构建

```bash
cmake -S ohos/loader -B out/loader -DOHOS_NDK_HOME=$SDK/native \
  -DLOADER_CORE=/path/to/libloader_core.so
cmake --build out/loader
```

独立 target 定义 `OHOS_LOADER_ENTRY`，注册 `mhrise_loader.init({exefsPath, nnsdkPath?, surfaceId?, width?, height?})`；没有 `LOADER_CORE` 时 `nier_run` 未解析。

## 未适配项

- `RunConfig.input/window_state/text_input/ask_text` 未填；需要 ArkTS 触控/按键、InputMethod Kit、GameControllerKit 适配。
- `nnsdk/nvn/window.cpp` 仍用 `VK_KHR_android_surface` + `ANativeWindow*`；渲染前需改 `VK_OHOS_surface`。
- `libnnsdk.so` 路径当前按 `<exefsPath>/libnnsdk.so` 约定；真实 HAP codePath 获取待补（详见 `../docs/LAUNCH-CHAIN.zh.md`）。
