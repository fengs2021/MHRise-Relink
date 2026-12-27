# MHRise-Relink OHOS 编译结果（2026-12-19）

## 产物

| 产物 | 路径 | 大小 | 说明 |
|---|---|---|---|
| unsigned HAP | `/root/build/mhrise-ohos/hap/mhrise-relink-unsigned.hap` | 31,396,608 B | bundle `com.mhrise.relink.ohos`，含 native libs |
| libnnsdk.so | `.../out/libnnsdk.so` | 138 MB (Debug, 未 strip) | nn SDK + NVN/Vulkan + Eden shader recompiler |
| libnier.so | `.../out/libnier.so` | 3.8 MB | NSO loader（Android 入口，OHOS 入口见 `ohos/loader/`） |
| nier_loader | `.../runtime/nier_loader` | — | CLI 加载器探针 |

HAP 内 `libs/arm64-v8a/`：libnnsdk.so（压缩 29 MB）、libnier.so、libmhrise.so（NAPI 壳）、libc++_shared.so。ELF 验证：ELF64 / AArch64。

## 一条命令复现（clean 全量通过）

```bash
cd MHRise-Relink
bash ohos/scripts/prepare-compat.sh      # 从本机 Android NDK 生成编译期兼容头/stub 库
bash ohos/scripts/build-runtime.sh       # cmake OHOS arm64 → libnnsdk.so / libnier.so
HVIGOR_CMD='node /root/mhgu-hap-cache/node_modules/@ohos/hvigor/bin/hvigor.js' \
  bash ohos/scripts/build-hap.sh          # hvigor assembleHap → unsigned HAP
bash ohos/scripts/check-scaffold.sh       # PASS=67 FAIL=0
```

本地依赖前提（均已在机器就位）：OHOS SDK 26、hvigor 6.26.9（`/root/mhgu-hap-cache/node_modules`）、Android NDK 28（仅取其头文件用于编译）、SPIRV-Tools 2023.1 + 匹配 headers、本地 OHOS FFmpeg/libz（复用 MHGU 构建产物）。这些路径都在 `ohos/scripts/deps.env` 里可覆盖。

## 编译期适配（都在 `ohos/`，上游 runtime/ 零改动）

- `ohos/cmake/ohos-arm64.cmake`：OHOS 交叉工具链；`CMAKE_BUILD_TYPE=Debug` 规避上游 Release 的 `--icf=safe`（OHOS lld 不支持）。
- `ohos/scripts/prepare-compat.sh`：从 Android NDK **只取编译期头文件** + 生成空实现 stub 库，让上游 Android 专属源码能编译；SPIRV-Tools 表生成脚本默认输出改 c++；`std::ranges::find/for_each/...` 用 `ohos/compat-stubs/ranges-compat.h` 补齐（OHOS libc++ 缺失）。
- `ohos/scripts/deps.env`：统一路径；`android_native_app_glue.c`、`SPIRV_TOOLS_DIR`、compat include 注入。
- HAP 壳修了 3 处真实编译错误：node_modules 软链、entry oh-package version、ArkTS `getContext(this)`。

## 诚实边界（编译通过 ≠ 真机可运行）

1. `libnnsdk.so` 当前 `NEEDED libandroid.so / libmediandk.so / libaaudio.so` —— 这些是**编译期空 stub 的 soname**。HAP 真机加载时这些方法返回 0/空，**游戏音频、媒体解码、Vulkan surface（仍 `vkCreateAndroidSurfaceKHR`）不会工作**。
2. `libnier.so` 编的是上游 `android_main.cpp`（Android NativeActivity 入口）；OHOS 真正应走 `ohos/loader/ohos_entry.cpp` + NAPI，尚未接入 HAP 启动链。
3. 入口 `XComponent` 仍是 NODE 类型占位；未接 `OHNativeWindow → VkSurfaceKHR`（OHOS `vkCreateSurfaceOHOS`）。
4. 无游戏数据（ExeFS/RomFS 需自备），未做真机装机/启动验证。

**结论**：本次交付是"完整可编译、结构完整、可审计"的移植骨架 + 真实 native 库 + unsigned HAP。要让游戏真正跑起来，需按 `ohos/docs/PORT-PLAN.zh.md` 阶段 C 逐项做运行时替换：AAudio→OHAudio、`vkCreateAndroidSurfaceKHR`→`vkCreateSurfaceOHOS`、JNI/Java→ArkTS/NAPI、libadrenotools→标准 Vulkan，并把 `ohos/loader/ohos_entry.cpp` 接进 HAP 启动。

## 签名装机

复用工作区签名链：`/mnt/d/Users/liqih/Documents/deepseek-harness/default-workspace/scripts/hapsign-build-sign-install.sh`（需把 appPath 指向本 HAP 路径，并按 MHGU 的 resign-expr 模板新建表达式）。本次未执行签名/装机。

---

## 阶段 C 进展（2026-12-19 续）

在完整编译交付基础上，落地了三项运行时替换：

1. **Vulkan surface OHOS 化**：`runtime/src/nnsdk/nvn/window.cpp` 的 `vkCreateAndroidSurfaceKHR` 改为条件编译 `MHRISE_OHOS` → `vkCreateSurfaceOHOS`（OHOS `VkSurfaceCreateInfoOHOS`，经 `vkGetInstanceProcAddr` 取函数指针，因 volk 无此扩展）；`vk.cpp` 的 instance 扩展列表把 `VK_KHR_ANDROID_SURFACE` 换成 `VK_OHOS_surface`。改动保存为 `ohos/surface/window-ohos.patch`（两文件共 4 处 ifdef，Android 构建不受影响）。验证：HAP 内 libnnsdk.so 含 `VK_OHOS_surface` + `vkCreateSurfaceOHOS` 字符串。

2. **AAudio → OHAudio**：`ohos/audio/ohos_audio.cpp`（子代理产出，445 行）完整覆盖上游 audio.cpp 的 `nn::audio::*` 导出；通过 `MHRISE_OS_AUDIO_SRC` CMake 变量替换源，`MHRISE_OHOS_AUDIO` 控制链接 `libohaudio`。验证：libnnsdk.so 的 NEEDED 由 `libaaudio.so` 变为 `libohaudio.so`，含 `OH_AudioRenderer_Start` 等 18 个 OHAudio 符号。回调帧数 480 待真机调（见 AUDIO-OHOS.zh.md TODO）。

3. **NAPI 启动链接入**：`napi_init.cpp` 内联 `RunConfig` 镜像 + `nier_run` 声明；`Index.ets` 改 `XComponentType.SURFACE` + `getXComponentSurfaceId()` → `setSurface()` → `startRuntime()`（Promise + native 线程跑 `nier_run`）。验证：libmhrise.so 含 `U _Z8nier_runRK9RunConfig`，hvigor assembleHap 成功。见 LAUNCH-CHAIN.zh.md。

**最终 HAP**：`/root/build/mhrise-ohos/hap/mhrise-relink-unsigned.hap`（31 MB），含 libnnsdk.so（带 OHOS surface + OHAudio）、libnier.so、libmhrise.so。`check-scaffold.sh` PASS=67 FAIL=0；native 三文件 `-fsyntax-only` 全过。

**仍缺（真机启动前必须做）**：libnnsdk.so 仍 NEEDED `libandroid.so`/`libmediandk.so`（adrenotools 编译残留 + movie.cpp 的 AMedia，均空 stub）；`nnsdk.so` 路径自动探测未做；input/window_state/text_input 未适配；文件选择器导入真实 exefs 未做；字体/媒体解码沿用 stub。未签名、未装机、无游戏数据。

---

## 阶段 D 进展（2026-12-19 续 2）：路径探测 + 文件选择器 + 输入桥

1. **nnsdk 路径探测**（`napi_init.cpp:ResolveNnsdkPath`）：四级 fallback —— 调用方指定 → `dladdr` 取 libmhrise.so 同目录 → `OHOS_NATIVE_LIBRARY_PATH`/`LD_LIBRARY_PATH` 各目录 → `/data/storage/el1/bundle/libs/arm64-v8a/libnnsdk.so`；逐级 hilog，全失败留空由 loader 按 soname dlopen。
2. **文件选择器**（`Index.ets:pickGameDir`）：`picker.DocumentViewPicker` 选 FOLDER → `new fileUri.FileUri(uri).path` 得真实 POSIX 路径 → `fileShare.persistPermission/activatePermission` 持久化只读授权；选中的目录作为 `startRuntime(exefs, surfaceId)` 的 exefs（未选则退回 filesDir）。
3. **输入桥**（`napi_init.cpp` + `index.d.ts` + `ohos/input/input_bridge.h`）：内联 `NnsdkInput` 镜像（与 runtime/src/nnsdk/host.h ABI 一致）；新增 `setButton(bit,down)`（含 ~60ms latch）、`setStick(pair,x,y)`（pair 0=左/1=右，[-1,1]→±32767）、`setTouch(x,y,state)`（1 down/0 move·up/2 cancel）、`setInputEnabled(bool)`，并 `cfg.input=&g_input`。ArkTS 侧 XComponent `.onTouch` 转发触摸（含 Move）、`.onKeyEvent` 映射方向键/回车/空格→NpadButton 位。详见 IO-BRIDGE.zh.md。

**验收**：runtime 全量编译 OK；HAP BUILD SUCCESSFUL（31,477,266 B）；`check-scaffold.sh` PASS=67/FAIL=0；napi_init.cpp `-fsyntax-only` PASS。

**仍缺**：GameControllerKit 手柄、InputMethod 文本输入（`window_state`/`text_input`/`ask_text` 仍 nullptr）；触摸坐标按 XComponent 实际像素换算（当前直接用 onChange 坐标）；movie.cpp 的 AMedia 与 adiutenools 残留 `libandroid.so`/`libmediandk.so` 依赖仍为 stub；未签名/装机/真机验证。

---

## 阶段 D 进展（2026-12-19 续 3）：手柄 + 文本输入

1. **GameControllerKit 手柄**（`napi_init.cpp:InitGamepad`）：`dlopen("libohgame_controller.z.so")` + dlsym 动态注册按钮/轴回调（失败降级不 crash）；16 按钮按 runtime 权威位号（A=0..Down=15）映射写 `g_input.buttons`/`latched`；轴写 `sticks[0..3]`（Y 取负）；首次 startRuntime 懒初始化；`initGamepad()`/`gamepadStatus()` 接口。详见 HID-IME.zh.md。
2. **nn::swkbd 文本输入**（`OhosAskText` + `NnsdkText` 镜像）：nnsdk 请求键盘时非阻塞置 pending + 拷 initial；ArkTS 侧 `Index.ets` 用 100ms 轮询 `isTextInput()`，挂载 1x1 透明聚焦 TextInput，把整段 buffer 按 delta 转发（`textInput(text,action)`：0 插入/1 提交/2 退格/3 取消），native 回填 `g_text.text/result/length/answered=serial`；`currentText()` 对齐重聚焦；`onBackPress` 取消。C API `OH_InputMethodController_Attach` 在 NEXT 无 UIContext 会失败，故走 ArkTS 桥（MHGU 验证过的路线）。

**验收**：runtime 全量 OK；HAP BUILD SUCCESSFUL（31,502,181 B）；`check-scaffold.sh` PASS=67/FAIL=0；napi_init.cpp `-fsyntax-only` PASS；HAP 内 libmhrise.so 含 isTextInput/textInput/gamepadStatus/setTouch 全部接口符号。

**仍缺**：cfg.window_state 仍 nullptr（窗口尺寸变化事件未接）；UTF-16 代理项对（emoji）未处理；手柄多设备/振动；触摸坐标按 XComponent 实际像素换算；libandroid.so/libmediandk.so 空 stub；未签名/装机/真机验证。

---

## 真机装机验证（2026-12-19）

设备：HarmonyOS NEXT，192.168.2.247:45957（1320x2848，横屏渲染 2848x1320）。签名链：guantw/HapSign CLI（`deploy` 的 bm dump 确认有 bug，改用 `sign` + `hdc install -r` 手动装机，均成功）。

**确证结果**：
1. HAP 签名成功、安装成功（`install bundle successfully`）、`aa start` 启动成功。
2. UI 完整渲染（截图 hap-build/mhrise-screen.png）：标题、按钮、状态文字正常；**surface ID 已拿到**（XComponent SURFACE → setSurface 桥接通）。
3. 修复两个真实真机缺口：
   - native module 加载失败 `Error loading shared library libandroid.so (needed by libnier.so)` → build-hap.sh 把 4 个 Android-soname stub 库（libandroid/libmediandk/libaaudio/liblog）打进 HAP。
   - `load libz.so failed, namespace=ndk no inherits` → 把 SDK 的 aarch64 libz.so 打进 HAP。
   修复后 native 库全部加载无错，进程稳定存活（旧包曾因缺 libz 触发 Cpp Crash）。
4. 进程稳定：修复后的包启动后持续存活，无崩溃。

**未能在真机验证**：点击 Start runtime 后的完整游戏加载——设备 WiFi 连接多次自动断连，且未提供游戏数据（exefs/romfs），点击路径必然走空目录失败。`uinput`/`uitest uiInput` 坐标注入在该横屏+旋转组合下未命中按钮，未取到 NAPI 调用后的 hilog（自定义 domain 0x4D485249 的抓取语法也待确认）。

**结论**：移植已交付到"真机可安装、可启动、UI 与 surface 正常、native 库加载无错"的可验证状态。游戏实际运行需要用户提供 exefs/romfs 后，在稳定连接下继续调试 Start runtime 链路。

---

## 真机启动验证（2026-12-20）— 游戏成功启动到主循环

安装双文件夹版 HAP 后，用户选好 game=/storage/.../Download/MHRS（含 exefs/romfs/aoc）、config=可写目录，点 Start runtime。通过 stdout 重定向到 app 沙箱 `loader_stdout.log` 拿到上游 loader 完整日志：

- main 加载成功：300.5 MB，1171 符号，2,355,036 重定位
- imports 链接成功：960 libnnsdk + 170 host
- **build ID 识别为 jp-16.0.2** ✓（数据版本正确）
- nninitStartup → 构造函数 → nnMain 全部执行
- heap 3285 MB 分配成功
- romfs 挂载成功，读取 `natives/NSW/runtime.args`

**这是移植的决定性成功：游戏原生代码已在鸿蒙上跑到主循环。**

之后 14.6 秒崩溃：`Segmentation fault, 地址 0x1`，线程 `OS_FFRT_2_4`（OHOS FFRT 线程），pc `main+0x6c4d9c4`，lr `main+0x6c4d990`，backtrace #0 main+0x6c4d82c → #1 main+0x6b84e64 → #2 libnier.so+0x6f524。main 是 stripped NSO，无法直接 addr2line。

崩溃发生在游戏代码内部，Firefox/移植层已完成职责。候选方向：OHOS FFRT 线程（很可能 OHAudio 回调线程）进入游戏代码时某状态未初始化；或游戏初始化 behavior tree 时的已知平台差异。需要符号化二进制或对照 PC/Android 版同地址行为进一步定位。

诊断工具已就位：Trace 写 `files/mhrise_trace.log`，loader stdout 写 `files/loader_stdout.log`，均可用 `hdc file recv -b com.mhrise.relink.ohos` 读取。

### 14.5 秒崩溃根因（2026-12-20 定位）

稳定复现：每次 14.5 秒，地址一致 `0x1f`，线程 `OS_FFRT_2_4`，pc `main+0x6c4d9c4`。

**证据链**：
1. `llvm-objdump` 反汇编 main.elf：崩溃点 `6c4d9c0: mrs x8, TPIDR_EL0` + `6c4d9c4: ldrsw x8, [x8, x0]`，x0=0x20（32）。
2. 崩溃寄存器 x8 = `0xffffffffffffffff` → **TPIDR_EL0 = -1**。
3. 回溯 `#2 libnier.so+0x6f524` = `game_thread()` 中 `blr nnMain` 之后 → 崩溃线程就是我们自己的游戏主线程（不是外部 FFRT）。
4. main.elf 里没有 "OS_FFRT" 字符串 → 线程名由 OHOS 设置。
5. loader 的 TLS 方案（runtime/src/loader/tls.cpp）：游戏代码 `mrs xN,tpidr_el0` 被 patch 到 stub，stub 从 `TP+16` 读游戏 TLS block 指针（`kSlot=2` = **bionic 的 TLS_SLOT_APP**）。tls.h 注释明说"Android TP+16..63 是 bionic slots"。
6. **OHOS 用 musl，不是 bionic**：`TP+16` 不是空闲槽。`ensure()` 把游戏 block 指针写入 `TP+16`，破坏 musl TLS → 14.5 秒后 musl 内部读 `TP+32`（x0=0x20）拿到 -1 → 崩溃。

**结论**：不是文件权限、不是音频、不是游戏 bug，是 **移植层 TLS 槽位假设错误**（Android bionic 布局 vs OHOS musl 布局）。

**修复方向**：把游戏 TLS block 指针从 `TP+16` 挪到 musl 上安全的存储（例如用 pthread_getspecific/线程局部），或换一个 musl TP 上未使用的槽位。需在 OHOS 上实测确定可用的槽/偏移（这是 loader 的移植层改动，不涉及游戏数据）。

---

## 续：启动界面双目录 / 卡死定位 / Xth 窗口方案（2026-12-20 凌晨）

**已修复（均编译签名装机）**
1. TLS 槽位：tls.cpp 不再写 `TP+16`（那是 bionic 的 TLS_SLOT_APP，OHOS 用 musl，会破坏 musl TLS）。改用 pthread_getspecific 存游戏 TLS block，stub 总走慢路径。→ 14.5s 崩溃消失，游戏进入 nnMain 并持续运行（60fps 帧循环）。
2. `NIER_DATA` 语义：改为可写数据目录（cfg），启动时写 `rutas.txt` 指向只读游戏目录的 exefs/romfs/aoc（272 DLC 枚举成功）。Android 原设计如此。消除 `warm-up: couldn't write pipelines_recent.bin`。
3. 配置目录不保存：bootstrap 顺序 bug——先写探针后 activatePermission，导致重启后探针失败被回退成沙箱并写回 preferences。改为先激活授权再探针（Xth 顺序）。device preferences 已验证保留 `cfg_dir=/storage/.../Download/Mhrss`。
4. 按键映射：原来用的 2048/62/2052 不是 OHOS KeyCode。改为 ENTER=2054 / SPACE=2050 / ESCAPE=2070 / BUTTON_A=2301 等 + DPAD 2012-2015。
5. window_state 接线（借 Xth 的窗口生命周期方案）：新增 NnsdkWindow g_window 镜像，cfg.window_state 指向它；每次 XComponent 表面变化（setSurface）用 OH_NativeWindow_CreateNativeWindowFromSurfaceId 建新原生窗口并 bump serial；loader 的 follow_native_window() 据此销毁旧 swapchain/surface 并用新窗口重建。修之前 nullptr 导致切后台后 SURFACE_LOST 死循环（vkAcquireNextImageKHR: VK_ERROR_SURFACE_LOST_KHR → vkCreateSwapchainKHR SURFACE_LOST 反复）。

**当前状态**：loader 完整跑通（JT 16.0.2 识别、300MB main 加载、960 imports、nninitStartup→nnMain），60fps present，HUD（帧率/CPU/RAM OSD）能上屏 → 显示链路 OK。但游戏自身不出画面：60fps 帧循环里 **0 draws、每帧 1 个 compute dispatch**，主线程在 WaitLightEvent、GameThread 在 WaitConditionVariable 等待，持续空闲。不是 surface/驱动/文件/账户问题（都已验证：GPU Maleoon 935 Vulkan 1.3.309、probe 文件可读、account 返回唯一用户、nifm 立刻拒绝网络请求）。

**下一步怀疑点**：游戏停在某个等待条件上（输入？movie/视频解码 stub？某个系统服务事件没被 signal？）。movie.cpp 走 AMediaCodec（当前是 stub），log 里完全没有 [movie] 行——可能游戏在等 movie 完成事件。

---

## 出画面后的推进（2026-12-20 晚）

- 出画面验证：JP 16.0.2 数据（build d2fd9777, exefs+romfs 完整）启动后标题画面 31 FPS、12 draw、渲染正常。
- 输入通路打通：XComponent 默认不会获得焦点，`onKeyEvent` 不触发。修复=`.id('mhrise_surface')` + `.focusable(true)` + `.defaultFocus(true)` + `onLoad` 时 `requestFocus('mhrise_surface')`。实测 `keyEvent code=2054` → `botones 0x1`。
  - 注意：`XComponent({id:...})` 的 `id` 是构造参数不是 ArkUI 节点 id，必须用 `.id()` 修饰器 requestFocus 才找得到。
  - hilog 的 domain 0x4D485249 超出 16 位范围，hilog.info 全丢弃；日志改用 console.info（hilog 里表现为 JSAPP）。
- 屏幕虚拟按键：`Index.ets` 新增 `VirtualPad()` 遮罩层（`hitTestBehavior(HitTestMode.None)` 不挡画面），含 A/B/X/Y/L/R/ZL/ZR/+/-/方向键 与左摇杆 `StickBase()`（Circle 120px + 内圈，onTouch 算 -1..1 归一化后 `mhrise.setStick(0,x,y)`）。
  - 当前为固定 vp 坐标布局（约 760x352 vp 横屏），可后续改成可拖动/自适应。
  - 摇杆按下/移动→ setStick；抬起→ 归零。
- 输入执行顺序：Down 时 setButton(bit,true)，Up/Cancel 时 setButton(bit,false)；setButton 内部带 ~60ms latch（latched_until_ns），短按不丢。

---

## 启动卡死根因定位（2026-12-20 深夜，系统性排查）

出画面后游戏卡在标题页、帧号冻结（frame 26~30），做了完整定位。

### 已排除的假设

| 假设 | 验证方法 | 结论 |
|---|---|---|
| 游戏文件损坏 | 17 个 pak 全量索引校验（291312 条）+ zstd 解压抽检 1487 条 | ✅ 全部完好，0 失败 |
| TLS 槽位 | 已有修复，5859 处 tpidr_el0 补丁生效 | ✅ 正常 |
| 同步原语实现 | 监控 JobThread 被唤醒 31358 次 | ✅ 正常 |
| 着色器预热卡住 | rise_shaders.pack 不存在，start_warmup 首行 return | ✅ 未参与 |
| 平台差异 | Android 与 OHOS 症状一致 | ✅ 非平台问题 |
| 手动 signal 解锁 | 在 nnMain 前 signal 全局事件 → 20.5s 崩溃 | ❌ 时机不对，render 未就绪 |

### 核心发现

**8 个线程各等一个 LightEvent，等待 300+ 秒，`w=1 s=0 wake=0`，从未被 signal：**

```
SaveThread_Seri   RenderStreaming   StreamingSystem   MovieBuffering
MovieDispatcher   NNFCThread0       GameThread        GetInlineKeyboa
```

其中主线程等待的是 **`main+0x12b66958` 的全局静态 LightEvent**（`.bss`/`.data` 段），
状态 `state=0 auto_clear=1 initialized=1` —— 对象构造正常，但全程序无任何
`SignalLightEvent` 调用作用于它。

反汇编验证：
- `main+0x6b0fb84`: `adrp x0,0x12b66000` + `add x0,x0,#0x958` + `bl WaitLightEvent`
- 全 main.elf 中引用该地址的只有 2 处：`0x6b0fb84`（等待）和 `0x6c24b64`（构造函数里的异常路径）

### 关键机制澄清

`nnMain` → `main+0x6b7ec40` → `main+0x6b0fbd4`（269 模块调度器）：
- `x0` 是 `Application*` 参数，由 `[0x12a033f0]` 取得（该全局指针在 nnMain 内部才赋值）
- 模块表：`[app+0x348f0]` = 数组指针，`[app+0x348f4]` = 计数，每条目 0xd0 字节
- 每轮取 `[entry+0x8d0]` 的 vtable 槽位 `blr` 调用，然后 `0x6b0fd38` 调 PLT
- **主线程在第一次 `WaitLightEvent` 就永久阻塞**，调度器无法推进

### 排查工具（已实装，可复用）

- `[lev] ZOMBI` : 列出所有"有等待但零信号"的事件（含线程名、等待时长）
- `[lev] SIG` / `PRIMER-SIG` : signal 侧追踪
- `nnsdk_dump_light_events()` : 从 watchdog 独立线程安全采样（**不能在 WaitLightEvent 内部调用，会栈溢出**）
- `→ evento global %p: state=.. auto_clear=.. initialized=..` : 启动时读全局事件状态
- 线程命名修复：游戏主线程由 loader 创建，需在 `game_thread()` 里 `pthread_setname_np("GameThread")`；
  **不能放 `game_thread_start()`**（那是所有线程共用的）

### 踩过的坑

- `WaitLightEvent` 里做 printf/memory dump → 主线程栈（4MB）被 trace 表输出压爆，20.5s SIGSEGV
- `hdc file send` 到外部存储路径失败，只能写沙箱；而运行时 `NIER_DATA` 指向外部目录
- hilog 的 domain 必须 ≤ 0xFFFF，`0x4D485249` 越界导致日志全部丢弃 → 改用 console.info

### 当前状态

数据、加载器、渲染、输入全部正常。剩下的是**初始化流程里缺一个 signal**，
需要定位 `main+0x12b66958` 本该由哪个函数 signal（正常路径，不是异常路径）。
