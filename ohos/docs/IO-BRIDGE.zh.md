# OHOS Native I/O Bridge — MHRise

## 1. libnnsdk.so 路径探测 (`ResolveNnsdkPath`)

优先级从高到低；每一步用 `access(path, R_OK)` 探测，命中即返回：

1. `startRuntime(exefsPath, surfaceId?)` 之外的调用方显式传入的 `nnsdk` 参数（当前 ArkTS 未传，留空）。
2. `dladdr(&ResolveNnsdkPath, &info)` 取 `libmhrise.so` 自身路径，取其同目录的 `libnnsdk.so`（同 HAP `libs/arm64-v8a` 打包场景）。
3. 环境变量 `OHOS_NATIVE_LIBRARY_PATH`，再 `LD_LIBRARY_PATH`，按 `:` 分割每个目录拼 `libnnsdk.so`。
4. 固定路径 `/data/storage/el1/bundle/libs/arm64-v8a/libnnsdk.so`。
5. 全部未命中时返回空串并打 `LOGE`；`cfg.nnsdk` 留空，由上游按 soname `dlopen` 兜底。
   注意：旧的 `exefs + "/libnnsdk.so"` 猜测已移除——ArkTS 传的是 filesDir，不是 HAP 原生库目录。

## 2. 输入 ABI 映射表

`napi_init.cpp` 内联镜像 `runtime/src/nnsdk/host.h::NnsdkInput`，参考副本在 `ohos/input/input_bridge.h`（标注“必须与 runtime/src/nnsdk/host.h 同步”）。build-hap.sh 只 stage HAP 树，跨目录 include 不可见，故不能从 HAP cpp 直接 include `ohos/input/`。

| 字段 | 类型 | 写入方 | 语义 |
| --- | --- | --- | --- |
| `buttons` | `atomic<uint64_t>` | setButton | NpadButton 位图，按位 OR/AND |
| `sticks[4]` | `atomic<int32_t>[4]` | setStick | [0]左x [1]左y [2]右x [3]右y；-32767..32767，y 向上为正 |
| `latched` | `atomic<uint64_t>` | setButton(down) | 短按锁存位 |
| `latched_until_ns` | `atomic<int64_t>` | setButton(down) | CLOCK_MONOTONIC ns + 60ms（~4 帧） |
| `touch_start` | `atomic<uint64_t>` | setTouch(state=1) | `y<<32 \| x`，窗口像素坐标 |
| `touch_last` | `atomic<uint64_t>` | setTouch(state=0/1) | 同上；抬起时写最后位置 |
| `touch_state` | `atomic<uint32_t>` | setTouch | 1=按下 0=抬起/移动 2=取消 |
| `touch_serial` | `atomic<uint32_t>` | setTouch(state=1) | 按下时 +1，且最后写 |
| `hud_gesture` | `atomic<uint64_t>` | （未接） | 系统右边缘“返回”手势计数 |

## 3. 按键位对照（nn::hid::NpadButton）

| bit | 名称 |
| --- | --- |
| 0 | A |
| 1 | B |
| 2 | X |
| 3 | Y |
| 4 | StickL |
| 5 | StickR |
| 6 | L |
| 7 | R |
| 8 | ZL |
| 9 | ZR |
| 10 | Plus |
| 11 | Minus |
| 12 | Left |
| 13 | Up |
| 14 | Right |
| 15 | Down |

映射来自 `runtime/src/loader/android_main.cpp`。GameControllerKit 设备按键到上述位的转换尚未接入。

## 4. NAPI 接口契约

| 接口 | 参数 | 返回 | 行为 |
| --- | --- | --- | --- |
| `setInputEnabled` | `enabled: boolean` | void | false → `cfg.input = nullptr`，屏蔽输入 |
| `setButton` | `bit: number, down: boolean` | void | 写 buttons 位，按下时锁存 60ms |
| `setStick` | `pair: 0\|1, x: number, y: number` | void | x/y∈[-1,1] → [-32767,32767]；pair 0=左，1=右 |
| `setTouch` | `x: number, y: number, state: 0\|1\|2` | void | x/y 为窗口像素；state 1=down，0=move/up，2=cancel |

`startRuntime` 保持 `Promise<number>` 现状。`cfg.window_state` 与 `cfg.text_input`/`ask_text` 仍留 `nullptr` 并标 TODO。

## 5. 已知缺口

- GameControllerKit 手柄未接：物理手柄按钮/摇杆需要另起 native 模块或 dlopen Kit 后写同一 `g_input`。
- InputMethod 文本输入未接：`window_state` / `text_input` / `ask_text` 仍为 `nullptr`。
- 触摸坐标需按窗口尺寸换算：ArkTS `onTouch` 给的是 XComponent 局部坐标/归一化值，调用 `setTouch` 前必须乘当前 `window_width/height`；本桥不内置换算。
- 未在真机验证：以上仅完成编译期 ABI 与语法自检，真机输入链路未测。
