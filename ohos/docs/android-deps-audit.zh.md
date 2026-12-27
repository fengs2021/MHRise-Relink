# MHRise-Relink Android 专属依赖审计报告（HarmonyOS NEXT 移植）

> 审计对象：`MHRise-Relink` main tarball（Android APK 运行链）。方法论参照 `MHGU-Relink/docs/ohos-migration-playbook.zh.md` 与 `MHGU-Xth-OHOS/README-OHOS.zh.md`：`runtime` 零改动、平台差异收进 ohos 桥接、探针先行。本报告只做静态审计，不修改 `runtime/`、`android/`、`tools/` 或 git 状态。
>
> 代码行号均基于审计时工作区文件，路径以 `MHRise-Relink/` 为根。工作量：S=小时级 shim；M=1–3 天模块适配；L=≥1 周或需重写/平台能力替代。阻断首包=第一阶段骨架探针能否成立。

## 1. 结论速览

首包（启动 + 进游戏 + 出图）真正阻断项集中在 4 处：

1. `android_native_app_glue` + `ANativeActivity` + `jni.h` 生命周期/回调（入口层）。
2. `VK_KHR_android_surface` / `ANativeWindow*` Vulkan surface（图形层）。
3. `libadrenotools` 的 Android linker namespace / `android_dlopen_ext` / KGSL 驱动绕过（GPU 驱动层；只在“用户自定义 Adreno 驱动”路径，系统 Vulkan 路径可先绕开）。
4. NSO 加载器的 bionic/musl 符号解析 + JIT thunk 假设（核心加载层）。

AAudio、JNI UI 回调、输入法、文件选择器、字体、媒体解码、震动属于第二阶段以后；其中多数可用 C API shim 替换，字体/系统属性为可删或可替换项。

## 2. 依赖矩阵（逐项：位置 / 作用 / OHOS 替代 / 工作量 / 阻断 / 验证）

### 2.1 链接库、android log、dl、ANativeActivity glue

| # | 所在文件:行号 | 当前作用 | OHOS 替代方案（优先 C API） | 工作量 | 阻断首包 | 验证方式 |
|---|---|---|---|---|---|---|
| A1 | `runtime/CMakeLists.txt:239-244` | `GLUE=$ANDROID_NDK/sources/android/native_app_glue`；`libnier.so` 同时编译 `android_main.cpp` + glue，`target_link_libraries(... android log dl)`，`-u ANativeActivity_onCreate` 保入口 | OHOS 用 NAPI/XComponent 生命周期替代：ArkTS `EntryAbility` + `XComponent` surfaceId → native `start(sid,w,h)`，仿 `MHGU-Xth-OHOS/ohos/mhgu-hap/entry/src/main/cpp/napi_init.cpp:11-18,92-107` 的 NAPI 边界；去掉 native_app_glue，`android/log.h` → `hilog/log.h` `OH_LOG_Print`；`dl` 仍用 libc `dlopen/dlsym` | L | 是 | probe HAP 能进入 native `start()`，hilog 输出生命周期事件；无 `ANativeActivity_onCreate` undefined |
| A2 | `runtime/src/loader/android_main.cpp:1180` (`void android_main(android_app*)`) | NativeActivity 主入口；等 `APP_CMD_INIT_WINDOW` 后开线程跑游戏，自身 `ALooper` 循环 | 用 `OH_NativeXComponent` 回调 + 自有 uv/eventfd 线程替换 `android_app`；保留 `RunConfig.native_window` 抽象，把 `ANativeWindow*` 换成 `OHOS_NativeWindow*` | L | 是 | 独立 probe 收到 surfaceId → 建立 native window → 首帧 present 成功 |
| A3 | `runtime/src/loader/android_main.cpp:762-767` | `APP_CMD_INIT_WINDOW` 时保存 `app->window`，用 `ANativeWindow_getWidth/Height` 填 `g_cfg.window_width/height`，起 `game_main` 线程 | `OH_NativeXComponent_GetXComponentSize` / `OH_NativeWindow` 查询尺寸；`APP_CMD_TERM_WINDOW` → `stop/release` 映射 | S | 是 | XComponent 改变尺寸后 native 日志宽高一致；surface 销毁无崩溃 |
| A4 | `runtime/src/loader/android_main.cpp:790` | `ALooper_pollOnce(-1,...)` 驱动 `android_app` 命令/输入循环 | 替换成 `OH_NativeXComponent` 回调队列或 epoll/eventfd；不再依赖 `android_app_glue` | M | 是 | 生命周期事件（前后台、窗口销毁）可重现，输入线程无忙等 |
| A5 | `runtime/src/loader/android_main.cpp:1194-1195,1273` | `__android_log_print` 错误日志；`ANativeActivity_finish` 退出；`ANativeActivity_setWindowFlags(...KEEP_SCREEN_ON)` | `OH_LOG_Print`；退出用 `EntryAbility.terminateSelf()` 经 NAPI；常亮用 `OH_PowerMgr`/窗口属性（首包可删） | S | 否 | hilog 可见启动/错误；无 android 符号残留 |
| A6 | `runtime/src/loader/crash.cpp:42-80,104-112` | POSIX `sigaction`+altstack 捕获 SIGSEGV/SIGBUS/...，把 pc/lr/x29 backtrace 写 `stdout`（由 `android_main` 重定向到日志文件） | POSIX 信号 API 可直接在 musl 用；输出目标换成 OHOS 沙箱日志文件/NAPI，`describe_addr` 的 dladdr 语义需实测 | S | 否 | 主动制造崩溃能落文件或 hilog |
| A7 | `runtime/src/loader/native_hook.cpp:2` (`#include <android/log.h>`) | native hook 日志与符号拦截诊断 | 同上 `OH_LOG_Print` | S | 否 | grep 无 `android/log.h`；hook 日志可见 |

### 2.2 bionic linker / NSO 加载假设（核心加载器）

| # | 所在文件:行号 | 当前作用 | OHOS 替代方案 | 工作量 | 阻断首包 | 验证方式 |
|---|---|---|---|---|---|---|
| B1 | `runtime/src/loader/nso.cpp:13-18,188-199` | 手工 ELF/NSO 装载：DT_* 解析、AArch64 RELA（ABS64/GLOB_DAT/JUMP_SLOT/RELATIVE）重定位 | AArch64 ELF 重定位逻辑与 musl 兼容，可保留；但需把 `resolve()` 的宿主符号来源从 bionic 换成 OHOS libc/linker 导出 | M | 是 | `nso.cpp` 自检：每个重定位类型命中计数、未解析符号 dump 与 Android baseline 一致 |
| B2 | `runtime/src/loader/nso.cpp:216` | `__builtin___clear_cache` 刷新 JIT 代码 | OHOS aarch64 clang 同样支持；直接用 | S | 否 | 生成 thunk 后立即执行，指令正确 |
| B3 | `runtime/src/loader/imports.cpp:62-79` | `mmap(PROT_READ\|WRITE)` + `mprotect(PROT_READ\|EXEC)` 写蹦床 | OHOS 同样 POSIX 可用；注意 W^X / SELinux 策略，失败要回退到 `dlopen` 命名 stub | S | 是 | 探针 mprotect RX 成功；失败路径可记录 errno |
| B4 | `runtime/src/loader/imports.cpp:100-109` | `dlopen(libnnsdk.so, RTLD_NOW\|RTLD_LOCAL)` + `dlsym(nnsdk_attach)` + `dladdr` 校验 | OHOS musl `dlopen/dlsym/dladdr` API 兼容，保留；验证命名空间可见性（不要依赖 Android classloader namespace） | S | 是 | `libnnsdk.so` 能加载，`nnsdk_attach` 取到地址 |
| B5 | `runtime/src/loader/host_symbols.c:87-97,100-103` | 导出宿主 libc/libm 符号表（含注释：bionic 不序列化 init，与 Switch musl 不同）；`pthread_once` 返回 0 | OHOS musl 语义更接近 Switch，但 `pthread_once` 仍按当前约定返回 0；符号表逐项对照 OHOS NDK ABI，必要时补 `__cxa_*` | M | 是 | undefined-symbol 清单对照 baseline 全过 |
| B6 | `runtime/src/loader/run.cpp:95-101` | 隐藏导出 `dl_iterate_phdr` 包装 `dlsym(RTLD_NEXT)`，把主模块 text/eh_frame 注入 unwind 视图（bionic 内部行为） | OHOS dl_iterate_phdr 语义可能不同；保留 hook 需实测，否则删掉并让游戏用 nnsdk 自带 unwind 数据 | L | 否 | 崩溃 backtrace 能解析游戏模块帧 |
| B7 | `runtime/src/loader/tls.cpp`, `tls_slow.S`, `probe_slow.S`, `stub_dispatch.S` | TLS / 探针对齐 e_flags、ARM64 指令仿真 | 属平台无关汇编，优先原样保留；只在 OHOS clang 汇编失败时适配 | M | 是 | 汇编编译通过，TLS 回调返回一致 |

### 2.3 Vulkan surface / GPU 驱动

| # | 所在文件:行号 | 当前作用 | OHOS 替代方案 | 工作量 | 阻断首包 | 验证方式 |
|---|---|---|---|---|---|---|
| C1 | `runtime/src/nnsdk/nvn/window.cpp:5` | `#include <android/native_window.h>` | `OH_NativeWindow_CreateNativeWindowFromSurfaceId(sid)`（见 `MHGU-Xth-OHOS/ohos/docs/reference/PORT-VALIDATION.md:36`），统一成自研 `ohos_window.h` 类型 | M | 是 | probe HAP XComponent(SURFACE) → native 得到可查询尺寸/可 present 的 handle |
| C2 | `runtime/src/nnsdk/nvn/window.cpp:138-140` | `VkAndroidSurfaceCreateInfoKHR` + `vkCreateAndroidSurfaceKHR` | 改 `VK_OHOS_surface` / `vkCreateSurfaceOHOS`（`VkSurfaceCreateInfoOHOS`，函数名以 OHOS SDK `vulkan/vulkan_ohos.h` 为准；volk 需加 OHOS 扩展定义，参考 `MHGU-XX-Relink-OHOS/runtime/nvn/vulkan/vk_driver.c`）；present mode 优先 MAILBOX（playbook §3） | L | 是 | 首帧与连续 60fps 截图；无 FIFO 隔帧闪 |
| C3 | `runtime/src/nnsdk/nvn/window.cpp:145-187` | 查询 surface capabilities/formats、创建 swapchain | 保留 Vulkan 逻辑，替换 surface handle 与扩展名；纹理上传跳过短路审计（playbook） | M | 是 | 4-image swapchain 完整绘制，无旧帧/黑帧交替 |
| C4 | `runtime/CMakeLists.txt:133-147` | `VK_NO_PROTOTYPES VK_USE_PLATFORM_ANDROID_KHR`，volk 按函数指针加载；不链 `libvulkan.so` | 改 `VK_USE_PLATFORM_OHOS` 或自定义扩展宏；保留 volk 无链库策略，由 OHOS 驱动提供 `libvulkan.so` 动态加载 | M | 是 | `nm -D` 无 `vkCreateAndroidSurfaceKHR` 静态依赖；vkGetInstanceProcAddr 可解析 OHOS 扩展 |
| C5 | `runtime/src/nnsdk/nvn/driver.cpp:73-80` | 自定义 GPU 驱动：`adrenotools_open_libvulkan(...)` 失败则回退系统驱动 | OHOS 无 Android GPU driver APK 机制：首包禁用自定义驱动路径，固定用系统 Vulkan；自定义驱动能力从目标删去（或未来改 OHOS GPU driver 接口） | L | 否 | `NIER_GPU_DRIVER` 不设置时走系统驱动日志；设置时明确 fallback |
| C6 | `runtime/external/libadrenotools/CMakeLists.txt:3-4,24` | 强制 `arm64-v8a`，`linkernsbypass` 链接 `android` | OHOS 平台无 Android linker namespace API，整库从 ohos 构建图剔除；保留源码供 Android 分支 | L | 否 | ohos CMake 不 add_subdirectory(libadrenotools)，链接线无 android/adrenotools |
| C7 | `runtime/external/libadrenotools/lib/linkernsbypass/android_linker_ns.cpp:57-60,162-165` | `android_create_namespace_escape`/`android_dlopen_ext` 绕过 App namespace，加载受限系统库 | 需重写/放弃：OHOS 无等价 C API；若要加载系统 Vulkan，直接用 `dlopen("libvulkan.so")` | L | 否 | 不再引用 android_dlopen_ext；系统 libvulkan 可 dlopen |
| C8 | `runtime/external/libadrenotools/src/driver.cpp:182-205`, `src/hook/hook_impl.cpp:109-116,209-218` | `/dev/kgsl-3d0` mmap、KGSL ioctl、`gsl_*` hook、文件重定向 | 需重写/放弃：Adreno 内核接口，OHOS Maleoon 不适用；首包跳过 | L | 否 | 不编译 KGSL 路径；无 `/dev/kgsl` 引用 |
| C9 | `android/java/.../Drivers.java:157` | Java 侧探测 `/vendor/lib64/hw`、`/system/lib64/hw` 驱动 | OHOS 用 `systemParameter`/驱动列表 API 或完全删掉自定义驱动 UI | S | 否 | UI 不出现无效驱动项 |

### 2.4 AAudio / 音频时钟

| # | 所在文件:行号 | 当前作用 | OHOS 替代方案 | 工作量 | 阻断首包 | 验证方式 |
|---|---|---|---|---|---|---|
| D1 | `runtime/src/nnsdk/audio.cpp:5` | `#include <aaudio/AAudio.h>` | 换 OHAudio C API `OH_AudioStreamBuilder_*` / `OH_AudioStream_*`（playbook §1/§2 已验证路线） | M | 否（首包可静音，但游戏音频时钟会卡住，实际很早需要） | 独立音频 probe 出声且无 underflow |
| D2 | `runtime/src/nnsdk/audio.cpp:236-250` | `AAudioStreamBuilder_setDataCallback`、`openStream`，创建共享输出流 | OHAudio renderer builder：设采样率/声道/format/callback；保留 `SharedStream` 状态机与环形缓冲 | M | 否 | 回调周期与 `getFramesPerBurst` 对齐，日志无 xrun |
| D3 | `runtime/src/nnsdk/audio.cpp:159,250,256,262,311,339` | start/pause、burst/buffer 查询、错误回调、xrun 统计 | `OH_AudioStream_Start/Pause/GetBurstSize/GetState` 一一映射；错误回调换 OHAudio 回调 | M | 否 | 播放 30min 无杂音/卡顿，`AAudio` 字符串清零 |
| D4 | `runtime/CMakeLists.txt:147,229` | 链 `aaudio mediandk` | OHOS 链 `ohaudio`（或 `libohaudio.so`）；媒体解码另见 F4 | S | 否 | CMake 无 aaudio/mediandk，OHOS so 可加载 |

### 2.5 JNI / Java Activity / 输入 / 手柄

| # | 所在文件:行号 | 当前作用 | OHOS 替代方案 | 工作量 | 阻断首包 | 验证方式 |
|---|---|---|---|---|---|---|
| E1 | `runtime/src/loader/android_main.cpp:17,190,225` | `jni.h`；`JavaVM->AttachCurrentThread` 查询 `InputDevice` 名称/VID/PID，`DetachCurrentThread` | NAPI 边界由 ArkTS 传设备信息，或用 GameControllerKit C API `OH_GameDevice_*` 枚举；不保留 JNI | M | 否 | 手柄名称/VID/PID 在 native 日志正确 |
| E2 | `runtime/src/loader/android_main.cpp:228-231` | `__system_property_get("persist.sys.gamepad.type")` 判断 Retroid 手柄布局 | OHOS `GetParameter`/系统参数或改为设置项；首包可默认 Xbox 布局 | S | 否 | 设置切换后 A/B 映射正确 |
| E3 | `runtime/src/loader/android_main.cpp:301-310,646-708` | `AInputEvent`/`AKeyEvent`/`AMotionEvent` 按键轴映射 | OHOS 输入：`OH_NativeXComponent` 触屏 + GameControllerKit（`OH_GamePad_*Button/Axis*`，playbook §1），归一到同一 `g_pad_sticks`/`g_key_buttons` | L | 否 | 全按键探针：A/B/X/Y、肩键、摇杆、扳机逐项落日志 |
| E4 | `runtime/src/loader/android_main.cpp:853,872,891,898,1172` | `GameActivity_nativeMenuPoint/nativeItemPouchPoint/nativeTouchState/nativeText/nativeTurbo` JNI 入口 | NAPI 导出等价 `nativeMenuPoint` 等；ArkTS 触屏层调用；坐标基于 xcomponent 宽高 | M | 否 | 触屏点击坐标与 UI 命中一致 |
| E5 | `runtime/src/loader/mod_ui.cpp:1806,1820`, `tdb_lua.cpp:930,941` | `ModUi_nativeChar/nativeClose/nativeRuntime` 等 JNI 入口 | NAPI shim；字符输入走 `OH_InputMethodController`/`OH_TextEditorProxy`（playbook §1） | M | 否 | MOD UI 能打开、输字、关闭 |
| E6 | `runtime/src/loader/android_main.cpp:817-829` | 陀螺仪/震动 JNI 桥 | `OH_Sensor`/`OH_Vibrator_PlayVibration`（参考端口已用 `OH_Vibrator_*`） | S | 否 | 陀螺/震动 probe 有回调 |
| E7 | `android/AndroidManifest.xml:9-17,23-50` | minSdk 30、`MANAGE_EXTERNAL_STORAGE`、VIBRATE/网络权限、SetupActivity/DriverActivity/GameActivity(NativeActivity, `android.app.lib_name=nier`) | OHOS `module.json5` 能力声明 + `EntryAbility` + XComponent + 文件授权（picker / OH_FileShare）；NativeActivity 概念删除 | M | 是 | HAP 能安装启动，权限弹窗与文件选择生效 |
| E8 | `android/java/io/.../GameActivity.java:5,29-30` | `extends NativeActivity`，触屏层覆盖表面 | ArkTS `EntryAbility` + `XComponent` + overlay 控件；C++ 只收 NAPI 事件 | L | 是 | HAP 首屏可见、surface 可写 |
| E9 | `runtime/CMakeLists.txt:231` | `jnigraphics` 用于 d2d 图片（`AndroidBitmap_*`） | OHOS 用 `OH_PixelMap`/`OH_Drawing_Bitmap` 或自写解码到 RGBA；本项目实际只在 `mod_ui.cpp:1095` AImageDecoder 用到 Android bitmap format | M | 否 | 图片显示正确，无 jnigraphics 依赖 |

### 2.6 文件系统路径 / 字体 / 媒体 / 其他隐藏依赖

| # | 所在文件:行号 | 当前作用 | OHOS 替代方案 | 工作量 | 阻断首包 | 验证方式 |
|---|---|---|---|---|---|---|
| F1 | `runtime/src/loader/android_main.cpp:1182,1188,1200` | 读 `internalDataPath/carpeta.txt`、`mods_directory.txt`，`setenv("NIER_INTERNO", internalDataPath)` | `setHome(dir)` NAPI（见 Xth napi_init）传 OHOS 沙箱目录，写入同名 txt；保留 env 作为内部约定 | S | 是 | native 读到的游戏目录=用户授权目录 |
| F2 | `runtime/src/nnsdk/oe.cpp:80-81,89`, `nvn/hud.cpp:120`, `time.cpp:67` | `/sdcard/NieR/idioma.txt` 默认路径；`persist.sys.locale`/`ro.product.locale`、`persist.sys.timezone` 系统属性 | 统一 `NIER_DATA` env（已存在）指向 OHOS 数据目录；语言用 ArkTS/系统参数传入，时区用 OHOS `Localization` C API 或 `setenv("TZ")` 保留 | S | 否 | 语言/时区探针与系统设置一致 |
| F3 | `runtime/src/loader/mod_ui.cpp:21,229-233,259` | FreeType 加载 `/system/fonts/NotoSansCJK-*` / Roboto 字体 | OHOS 字体路径不同：随 HAP 打包 Noto CJK 字体作为 rawfile → 解压到 `NIER_DATA/fonts`，或 `OHOS` 系统字体路径探针；首包用自带字体最稳 | M | 否 | UI 中文不缺字，无 `/system/fonts` 硬编码 |
| F4 | `runtime/src/nnsdk/movie.cpp:12,459,621,633` | `NdkMediaCodec` / `AMediaCodec*` 视频解码 + format 查询 | OHOS `OH_AVCodec` C API（playbook 已验证）：`OH_VideoDecoder_*` + `OH_AVFormat_*`；NV12 平面处理保留 | L | 否（无视频首包可跑） | 视频播放首帧正确，无 UV 错位 |
| F5 | `runtime/src/loader/mod_ui.cpp:1095` | `AImageDecoder_setAndroidBitmapFormat` | OHOS `OH_ImageSource`/`OH_PixelMap` 解码，转成 RGBA 上传 | M | 否 | 图片资源正确显示 |
| F6 | `runtime/CMakeLists.txt:229` | `aaudio mediandk z` 链到 loader_core（音效模块） | 同 D4：OHOS ohaudio + avcodec；zlib 保留 | S | 否 | loader_core 链接无 android so |
| F7 | 全局 grep：`AAssetManager`/`AAsset_*` | **无命中**：未使用 Android Asset Manager | 不需要替代；资源走普通文件/picker | S | 否 | grep 复核为空 |
| F8 | 全局 grep：`AInputQueue` 直接调用 | **无命中**：输入队列由 `android_app_glue` 内部处理 | 随 E2/E3 的 NAPI/GameControllerKit 替换一起消除 | S | 否 | grep 复核为空 |
| F9 | `tools/build_apk.sh:92-95,120-122,172,177` | Android NDK toolchain、`ANDROID_ABI=arm64-v8a`、`libnier.so`/`libnnsdk.so`/hook so 打包、zipalign/apksigner 出 APK | OHOS 工具链（`ohos-sdk` clang + CMake toolchain）+ hvigor 出 HAP，native so 放 `libs/arm64-v8a`；签名用 HapSigner（参考 Xth README） | L | 是 | 一条命令出 unsigned/signed HAP，`hdc install -r -d` 可启动 |
| F10 | `runtime/CMakeLists.txt:18-19,239` | `CMAKE_ANDROID_ARCH_ABI`/`ANDROID_ABI`/`ANDROID_NDK` 路径假设 | OHOS toolchain 提供 `OHOS_ARCH=arm64-v8a`，去掉 NDK glue 路径 | S | 是 | CMake configure 无 ANDROID_* 变量残留 |

## 3. 三类处置清单

### 3.1 可直接用 musl/bionic 兼容 API（保留代码，换 include/链接名）

- `dlopen/dlsym/dladdr/dlerror`（B4）、`mmap/mprotect/__builtin___clear_cache`（B2/B3）、`pthread`/`sigaction`/`clock_gettime`（A6）、zlib。
- Vulkan volk 的无原型函数指针加载框架（C4，仅换平台扩展宏）。
- ELF/NSO 重定位算法本身（B1，仅换宿主符号来源）。
- 文件系统读写与 `setenv/getenv`（F1/F2）。

### 3.2 需写 shim（保留上层逻辑，改边界）

- `android/log.h` → `OH_LOG_Print`（A5/A7）。
- `android_native_app_glue` + `ANativeActivity` → NAPI + XComponent 生命周期（A1-A4/E7/E8）。
- `AAudio` → OHAudio C API，保留环形缓冲/时钟逻辑（D1-D4）。
- `AInputEvent`/JNI InputDevice → NAPI 触屏 + GameControllerKit（E1/E3/E4）。
- `/system/fonts` → 随包字体（F3）；`/sdcard/NieR` → `NIER_DATA`（F2）。
- `NdkMediaCodec` → `OH_AVCodec`（F4）；`AImageDecoder`/jnigraphics → PixelMap（F5/E9）。
- `AndroidManifest.xml` + zipalign/apksigner → `module.json5` + hvigor/HapSigner（F9）。

### 3.3 需重写/放弃

- libadrenotools 的 Android linker namespace escape、`android_dlopen_ext` hook、KGSL ioctl/gsl hook、自定义 Adreno 驱动加载（C5-C8）：OHOS 无等价机制；首包用系统 Vulkan，自定义驱动 UI 删除。
- `VK_KHR_android_surface` 本身（C2）：必须改 `VK_OHOS_surface` 与 surface handle 类型；这是重写而非 shim。
- `NativeActivity`/`JNIEXPORT` 入口符号（A1/E4/E5）：NAPI 重写，无 JNI 兼容层。
- bionic 特有的 `dl_iterate_phdr` 主模块注入 hook（B6）：先尝试原样，OHOS 语义不一致则删除并用 nnsdk unwind 数据替代。

## 4. 推荐四阶段路线

**阶段 1｜骨架探针（首包门槛）**：建 `ohos/<proj>-hap`（EntryAbility + XComponent SURFACE + NAPI `setHome/start/stop`），OHOS CMake toolchain 单一入口；验证 surfaceId → native window → 清屏三角形出图（注意 `opacity(0)` 坑）。对应 A1-A4/C1/E7/F9/F10。验收：probe HAP 截图有稳定画面，hilog 有生命周期日志。

**阶段 2｜核心加载器**：`libnier.so`/`libnnsdk.so` 空跑，逐项核对 B1-B7：NSO 重定位、JIT thunk、host symbol 表、`nnsdk_attach` 可达；undefined symbols 对照 Android baseline 全过。libadrenotools 从 OHOS 构建图剔除（C5-C8）。验收：不依赖任何 android so 能完成 `nnsdk_attach` + 加载 `main`/`sdk` NSO。

**阶段 3｜图形 / 音频 / 输入**：C2-C4 切 `VK_OHOS_surface` + MAILBOX fallback + 纹理上传短路审计；D1-D4 切 OHAudio 环形缓冲；E1-E6 切 NAPI + GameControllerKit + InputMethod；F4/F5 切 AV codec/PixelMap 按需要排期。验收：60fps 稳定出图、30min 音频无 underflow、全按键可玩。

**阶段 4｜UI / 工具链 / 出包**：F1/F2 直读模式与授权持久化、F3 随包字体、E9 图片、F9 hvigor + 签名 + `hdc install -r -d`；补齐图标三层 PNG、`docs/pitfalls`、release notes。验收：一条 `--ship` 命令出 signed HAP，二次启动直接进游戏。

## 5. 审计边界与未验证项

- 本报告为静态源码审计；OHOS NDK API 的具体可用性（如 `VK_OHOS_surface` 在当前 SDK 的扩展名，`OHAudio` 回调签名）需阶段 1/3 的 probe HAP 实测确认。
- C5-C8 的“放弃自定义驱动”以系统 Vulkan 可正常 present 为前提；若 Maleoon 驱动不满足游戏扩展需求，需单独做 GPU 能力探针。
- 未扫描 `runtime/eden/**` 的 shader translator（仅参与编译期，不进首包运行链）；如后续启用需单独审计。
