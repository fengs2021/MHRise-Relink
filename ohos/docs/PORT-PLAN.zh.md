# MHRise-Relink → HarmonyOS NEXT 移植路线

## 0. 与 MHGU 移植的本质差异

MHGU-Xth/Relink 是 **Switch 代码静态重编译** 后的原生可执行；OHOS 侧只补平台层（Vulkan surface / OHAudio / GameControllerKit / InputMethod / FileShare）与 HAP 壳，运行时基本零改动。

MHRise-Relink 是 **动态 NSO 加载器**：

```
HAP / ArkTS ──NAPI──> libnier.so (loader)
                         ├─ mmap/decompress/relocate Switch ExeFS (main, subsdk*, sdk)
                         ├─ link imports: libnnsdk.so → bionic/libc/ld → JNI 回调
                         └─ nier_run(): nninitStartup → constructors → nnMain
                         libnnsdk.so (从零重写的 nn SDK + NVN on Vulkan + Eden shader recompiler)
```

因此 Android 依赖不是薄薄一层，而是贯穿 loader、SDK、图形、音频、输入、文件、Java Activity 与驱动绕过。不能照搬 MHGU 的“加个 runtime/platform/ohos.c 就能跑”的方法。

## 1. 分层与总体策略

**原则：上游 runtime/ 保持零改动；所有 OHOS 差异收敛到 `ohos/`。**

具体做法：

1. OHOS 专用入口在 `ohos/loader/`：NAPI 从 ArkTS 接 `exefs/` 路径、`nnsdk.so` 路径、XComponent 的 `OHNativeWindow*`，填充 `RunConfig` 后调用上游 `nier_run()`。
2. Android 平台实现通过 CMake 目标替换在不碰上游文件的前提下做“同符号替换”：
   - `android_main.cpp` / JNI 入口不参与 OHOS 构建；
   - `nier` 的 OHOS 目标使用 `ohos/loader/ohos_entry.cpp`；
   - `libnnsdk.so` 保持上游源码，通过编译期宏和 `ohos/compat/` 提供 OHOS 实现。
3. 旧 Android 驱动绕过 `libadrenotools` 不进入首包；OHOS 用标准 Vulkan + 厂商驱动路径。后续如确需绕过，再单独评估 OHOS 的动态 linker 方案。
4. HAP 壳从 MHGU-Xth-OHOS 复制骨架，换成 `com.mhrise.relink.ohos`，XComponent type=node，ArkTS 负责文件授权/配置/日志与 NAPI 调用。
5. 一切以探针优先：先验证 OHOS 上 `dlopen/dlsym`、`OHNativeWindow→VkSurfaceKHR`、OHAudio 帧回调，再逐个替换 Android 依赖。

## 2. 四阶段路线

### 阶段 A：骨架与离线可验证构建（已完成）
- [x] 拉取目标源码（tarball）到 `MHRise-Relink/`
- [x] HAP 骨架：`ohos/mhrise-hap/`（ArkTS + NAPI + XComponent）
- [x] 工具链：`ohos/cmake/ohos-arm64.cmake`、`ohos/scripts/deps.env`
- [x] 构建脚本：`build-runtime.sh`、`build-hap.sh`、`check-scaffold.sh`
- [x] loader 入口草案：`ohos/loader/ohos_entry.cpp` + `linker_probe.cpp`
- [x] Android 依赖审计报告：`ohos/docs/android-deps-audit.zh.md`

**验收证据（2026-12-18）**：4 个脚本 `bash -n` 全通过；`check-scaffold.sh` = PASS 67 / FAIL 0；loader 入口与 HAP NAPI 均通过 `clang++ --target=aarch64-linux-ohos -fsyntax-only`；deps-audit 报告 136 行，5 处源码行号抽查全部命中。此阶段不承诺完整 HAP 可运行。

### 阶段 B：核心加载器可用
1. `dlopen("libnnsdk.so")` / `dlsym` 探针在 OHOS 通过。
2. 解决 NSO 加载对 bionic linker 符号/路径的假设；把 `/system/lib/libc.so` 等路径换成 OHOS loader 可接受的路径或改为 `dlopen` soname。
3. 用 `ohos/loader/ohos_entry.cpp` + `RunConfig` 跑最小 exefs，目标是能进入 `nier_run()` 并打印 stub 列表。
4. 删除/替换 JNI 回调依赖（文本输入、触摸、手柄、Activity 生命周期）。

**验收**：无窗口 CLI 探针能加载 ExeFS 并调用 `nnMain` 前初始化不崩溃；日志落盘。

### 阶段 C：图形/音频/输入原生化
- 图形：把 `runtime/src/nnsdk/nvn/window.cpp` 的 `VkAndroidSurfaceCreateInfoKHR` 改为 OHOS SDK `vulkan/vulkan_ohos.h` 的 `VkSurfaceCreateInfoOHOS` + `vkCreateSurfaceOHOS`（扩展名 `VK_OHOS_surface`），通过 `OHNativeWindow` 建 surface；volk 加载该扩展。参考 MHGU-Xth-OHOS 的 OHOS 图形实践。
- 音频：把 `runtime/src/nnsdk/audio.cpp` 的 AAudio 替换为 OHAudio C API（帧对齐环形缓冲；Wwise 反复 open/close 的兼容策略沿用 MHGU 经验）。
- 输入：ArkTS/GameControllerKit → `NnsdkInput`；InputMethod C API → `NnsdkText`；触摸沿用上游 `rise_touch.cpp`。
- 文件：ArkTS File Picker + `fileShare` 持久化授权，把真实路径传给 `RunConfig.exefs`；配置/存档同步策略参考 MHGU HAP。

**验收**：HAP 能出图、有声音、手柄/触摸/文本输入可用；不依赖 Android 兼容层。

### 阶段 D：UI/工具链/出包
- 设置面板（MHRise Android 是 Java SettingsMenu）用 ArkTS 重写最小集合：文件夹选择、GPU 驱动、分辨率、触控布局、日志导出。
- HAP 签名装机链复用工作区 `tools/hokit-asar/` 与 `scripts/hapsign-*`，bundleName `com.mhrise.relink.ohos`。
- 图标三层 PNG；release notes 记录根因与已知缺口。

## 3. 关键风险（决定工期的部分）

| 风险 | 为什么难 | 处置 |
|---|---|---|
| bionic linker 假设 | 游戏 NSO 以 Android ELF 动态链接语义打包，OHOS 用 musl/linker；符号/命名空间/路径都可能不同 | 阶段 B 探针；必要时把 nnsdk 与 loader 打包为同一 so、减少跨 so 符号 |
| NVN→Vulkan surface | 当前硬编码 Android surface | OHOS `vulkan_ohos.h` + `OHNativeWindow`；volk 需加载 OHOS 扩展 |
| AAudio | Wwise 对音频延迟/重开敏感 | OHAudio 环形缓冲 + 帧对齐，参考 MHGU |
| JNI/Java Activity | 回调、权限、输入、设置面板均在 Java 层 | ArkTS + NAPI 重写，工作量最大 |
| libadrenotools | Android 专属驱动绕过，依赖 Android linker namespace | 首包不做；OHOS 用标准 Vulkan |
| 游戏数据 | 不含 ExeFS/RomFS，需自备 | 与 MHGU 一样走 File Picker 引导 |

## 4. 本次交付边界

本次产出 **可审计的移植骨架 + 依赖审计 + 路线文档**，不是可运行完整游戏 HAP。真正跑起来需要阶段 B/C 的逐项替换与真机（含用户自备游戏数据）验证。
