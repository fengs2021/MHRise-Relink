# MHRise Relink → HarmonyOS NEXT / OpenHarmony 构建脚手架说明

本文件只描述**骨架**和构建路径；当前未声称全量编译通过。MHRise 原构建链依赖 Android NDK、JNI 与 NativeActivity，Android 专属依赖清单见 `ohos/docs/android-deps-audit.zh.md`（已产出 136 行）。

## 1. 环境依赖

- OHOS/HarmonyOS native SDK：`/root/ohos-hms/sdk-hms-4052b12129c566db2033/26.0.0/native`（API 26），含 `build/cmake/ohos.toolchain.cmake`、`llvm/bin/clang`、`sysroot`。
- CMake ≥ 3.22、rsync、bash、python3（check-scaffold.sh 用）、node + hvigor（`hvigor` 在 PATH，或用 `HVIGOR_CMD` 指定）。
- HVIGOR 常用环境：`HVIGOR_USER_HOME=/root/ohos-sdk-build/hvigor-home`、`OHOS_BASE_SDK_HOME=/root/ohos-hms/sdk-hms-4052b12129c566db2033`。
- 可复用缓存：`/root/mhgu-hap-cache/node_modules`、`/mnt/e/tools/ohbuild/jdk/bin`。

## 2. 从 MHGU xth 项目复用的路径

来源目录：`MHGU-Xth-OHOS/ohos/`（与本项目同级）。

| 复用项 | 路径 | 说明 |
| --- | --- | --- |
| HAP 壳骨架 | `MHGU-Xth-OHOS/ohos/mhgu-hap` | 已复制到 `ohos/mhrise-hap`，bundleName/label/NAPI 模块名改成 MHRise，XComponent 保留 node 类型，NAPI 仅 stub |
| 依赖路径模板 | `MHGU-Xth-OHOS/ohos/scripts/deps.env` | SDK/CFLAGS/LDFLAGS、`libSDL3.a`、shaderc、zlib、FFmpeg、libc++_shared.so、`OHOS_SYS_LIBS` 均可直接复用；路径改成 env override |
| HAP 组装脚本 | `MHGU-Xth-OHOS/ohos/scripts/build-hap.sh` | 改为 rsync 到临时目录、复制已有 so、hvigor assembleHap，并给出 hvigor 不在 PATH 的提示 |
| arm64 工具链 | `MHGU-Relink-OHOS-038/ohos/cmake/ohos-arm64.cmake` | 改为固定 OHOS SDK / arm64-v8a，不引入 Android NDK 变量 |

`ohos/scripts/deps.env` 里标注了 MHRise 独有路径：期望产物 `libnier.so` / `libnnsdk.so`（NativeActivity 入口）、`runtime/external/{libadrenotools,volk,astcenc}`、`FetchContent` 的 lua54/imgui/freetype、Android 侧 `jnigraphics`/`aaudio`/`mediandk`/`android/log`。

## 3. 分阶段命令

在工作区根目录执行（WSL 路径；Windows 侧对应 `D:\Users\liqih\Documents\deepseek-harness\default-workspace`）：

```bash
cd MHRise-Relink

# 0) 静态自检（无需编译）
bash ohos/scripts/check-scaffold.sh

# 1) 查看依赖是否齐全（只打印 MISS，不做写操作）
. ohos/scripts/deps.env && deps_env_check && echo "deps OK" || echo "see MISS lines above"

# 2) 先尝试交叉配置/编译 runtime；失败会打印缺失依赖清单
bash ohos/scripts/build-runtime.sh

# 3) 已有 so 时 ONLY 组装 HAP（不会强制跑 runtime）
LIB_SOURCE_DIR=/root/build/mhrise-ohos/out bash ohos/scripts/build-hap.sh
```

输出位置：`/root/build/mhrise-ohos/runtime`（CMake build 目录）、`/root/build/mhrise-ohos/out`（staged `libnier.so`/`libnnsdk.so`）、`/root/build/mhrise-ohos/hap/mhrise-relink-unsigned.hap`。

## 4. 当前已知不可编译项

- `runtime/CMakeLists.txt` 现在按 Android 变量 `CMAKE_ANDROID_ARCH_ABI`/`ANDROID_ABI` 与 Android NDK toolchain 配置；OHOS toolchain 不含这些变量，配置阶段预计失败。
- Android 专属依赖：`jnigraphics`（d2d images）、`aaudio`/`mediandk`（声音）、`android/log`，详见 `MHRise-Relink/tools/build_apk.sh` 与 `runtime/CMakeLists.txt`。
- `runtime/external/libadrenotools`、`volk`、`astcenc` 尚未有 OHOS 移植路径；`FetchContent` 的 lua54、imgui、freetype 需要离线源码或 OHOS 兼容替代。
- `libnier.so` 以 NativeActivity 为入口；当前 HAP 壳的 NAPI（`getNativeWindow`/`startRuntime`/`stopRuntime`/`appEvent`）均为 stub，需要把 OH_NativeWindow / XComponent 生命周期接到 runtime 的事件循环，详见 `ohos/mhrise-hap/entry/src/main/cpp/napi_init.cpp` 的 TODO。
- 完整审计结论见：`ohos/docs/android-deps-audit.zh.md`；首包四个阻断项（glue/JNI、Vulkan surface、libadrenotools、bionic/musl NSO 符号解析）均在该文档第 1 节列出。

## 5. 写域与边界

本任务只创建了 `ohos/mhrise-hap/**`、`ohos/scripts/**`、`ohos/cmake/**` 与本文档；未修改 `runtime/`、`android/`、`tools/` 或外层 README，未触碰 `ohos/docs/android-deps-audit.zh.md`。同目录下 `ohos/loader/**` 与 `ohos/docs/PORT-PLAN.zh.md` 属其他子代理写域，不在本任务清单内。
