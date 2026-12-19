# OHOS native 手柄与文本输入桥（HID-IME）

状态：native 侧已实现（编译自检见文末）。**未在真机验证手柄/输入法行为**。

## 涉及文件
- `mhrise-hap/entry/src/main/cpp/napi_init.cpp`：全部实现（NnsdkText 镜像、GameControllerKit dlopen、NAPI）。
- `mhrise-hap/entry/src/main/cpp/types/libmhrise/index.d.ts`：接口契约。
- `ohos/hid/`：SDK 头镜像与映射参考（不参与构建）。
- ArkTS 侧隐藏 `TextInput`：由 lead 在 `Index.ets` 实现，本任务不修改该文件。

## 文本输入契约（NnsdkText <-> ArkTS）
`runtime/src/nnsdk/swkbd.cpp` 填 `header/guide/initial/error/min/max/password/multiline`，
`serial++`，调用 `ask_text(t)`，随后轮询 `answered == serial` 再读 `result/text/length`。

`OhosAskText()` **不阻塞**：保存请求、把 `initial` 拷进 `g_text.text`、置
`g_text_request_pending=true`。ArkTS 轮询与回填顺序：

1. `isTextInput(): number` — 返回 1 表示有待处理请求（显示隐藏 TextInput）。
2. `textHeader() / textGuide() / currentText(): string` — 读提示与当前缓冲（UTF-8）。
3. `textInput(text, action)`：
   - `0` 插入/追加：把传入 text（本次键入的增量）追加到缓冲末尾。
   - `1` 提交：`text` 忽略，以当前累积缓冲为答案；`result=1`，`length=UTF-16 码元数`，
     `answered=serial`，清除 pending。
   - `2` 退格一个 UTF-16 码元（text 忽略）。
   - `3` 取消：`result=0`，清空文本，`answered=serial`，清除 pending。
   - ArkTS 侧由 lead 的隐藏 TextInput 发送 delta（新尾/退格/重写=清空+重打）。
4. `currentText()` 提交后返回最终答案（UTF-8）。

`MHRiseRunOnce()` 已设 `cfg.text_input=&g_text; cfg.ask_text=OhosAskText;`
（`window_state` 仍为 nullptr，需 XComponent 窗口丢失事件，未做）。

## 手柄映射表
底层用 `dlopen("libohgame_controller.z.so") + dlsym` 注册 monitor；dlsym 失败只打 hilog
警告并退化到已有的 `setButton/setStick` 触屏/虚拟按键，不 crash。
`gamepadStatus(): 0 未初始化 / 1 已注册 / 2 失败`；`initGamepad()` 幂等，首次
`startRuntime()` 也会懒初始化。位号沿用 runtime 的 NpadButton（A0..Down15）：

| GameControllerKit monitor | NpadButton 位 |
| --- | --- |
| ButtonA / B / X / Y | A(0) / B(1) / X(2) / Y(3) |
| LeftShoulder / RightShoulder | L(6) / R(7) |
| LeftTrigger / RightTrigger | ZL(8) / ZR(9) |
| ButtonMenu / ButtonHome | Plus(10) / Minus(11) |
| Dpad Left/Up/Right/Down | DLeft(12)/DUp(13)/DRight(14)/DDown(15) |
| LeftThumbstick / RightThumbstick 按下 | LStick(4) / RStick(5) |

按下写 `g_input.buttons` 与 `latched`（~60ms），松开清 bit；轴按 `GetAxisSourceType`
解码，左摇杆→`sticks[0..1]`，右摇杆→`sticks[2..3]`，-1..1→±32767，Y 取负（Kit 向下为正，
`host.h` 要求向上为正）。按钮/轴用 `GetButtonAction`/`GetAxisSourceType` 判源，
而非按回调名猜轴（MHGU 的经验）。

## 已知缺口
1. UTF-16↔UTF-8 仅覆盖 BMP；代理项对（emoji/生僻字）未处理。
2. `textInput` 只支持尾部追加/退格（无光标定位）；输入法组合中间态由 ArkTS 以
   「清空 + 重打 delta」模拟，可能丢输入法组合语义。
3. 手柄多设备：所有 monitor 汇入同一 `g_input`，未做玩家号/设备热插拔区分。
4. 振动未实现；`window_state`（XComponent 窗口丢失）仍为 nullptr。
5. 真机 GameControllerKit 可用性、输入法弹出时序均未验证。

## 自检
- native 语法：`clang++ --target=aarch64-linux-ohos --sysroot=<SDK>/native/sysroot -std=c++17 -I<sysroot>/usr/include -fsyntax-only napi_init.cpp`（结果见交付消息）。
- HAP：`hvigor assembleHap`（若 lead 的 `Index.ets` 处于中间态导致失败，仅报告，不修改）。
