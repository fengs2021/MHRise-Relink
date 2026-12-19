# ohos/hid — 参考/镜像头（不参与构建）

本目录只放**参考与镜像材料**，HAP 编译不会 include 这里；真正实现在
`mhrise-hap/entry/src/main/cpp/napi_init.cpp`。

- `game_controller_min.h`：GameControllerKit C ABI 最小镜像。来源 SDK 26 的
  `include/GameControllerKit/{game_controller_type,game_pad,game_pad_event}.h`。
  运行时用 `dlopen("libohgame_controller.z.so") + dlsym` 按名字解析函数，避免硬链接。
- 实现参考：`MHGU-Xth-OHOS/runtime/platform/ohos_gamepad.c`（NX2Harmony 风格：按
  `GetAxisSourceType` 解码轴，按钮用各自 `ButtonInputMonitor`，一个写入者一个状态）。

## 本机 SDK 路径
`/root/ohos-hms/sdk-hms-4052b12129c566db2033/26.0.0/native/sysroot/usr/include/GameControllerKit/`

## 关键 ABI 事实（核对用）
- `GameController_ErrorCode`: 0 = SUCCESS。
- `GamePad_Button_ActionType`: DOWN=0, UP=1（`OH_GamePad_ButtonEvent_GetButtonAction`）。
- `GamePad_AxisSourceType`: LEFT_THUMBSTICK=1, RIGHT_THUMBSTICK=2
  （`OH_GamePad_AxisEvent_GetAxisSourceType`；轴值经 `Get{X,Y,Z,RZ}AxisValue` 读取）。
- 事件结构体是 opaque（SDK 只前向声明），只能通过访问器读取。

## 按钮映射（GameControllerKit monitor → NpadButton 位）
位号沿用 `runtime/src/loader/android_main.cpp:151`：A0 B1 X2 Y3 StickL4 StickR5 L6 R7
ZL8 ZR9 Plus10 Minus11 Left12 Up13 Right14 Down15。

| Kit monitor | NpadButton |
| --- | --- |
| ButtonA / B / X / Y | A / B / X / Y |
| LeftShoulder / RightShoulder | L / R |
| LeftTrigger / RightTrigger | ZL / ZR |
| ButtonMenu / ButtonHome | Plus / Minus |
| Dpad Left / Up / Right / Down | DLeft / DUp / DRight / DDown |
| LeftThumbstick / RightThumbstick（按下） | LStick / RStick |

轴：`LEFT_THUMBSTICK` → `sticks[0]/[1]`，`RIGHT_THUMBSTICK`（或 Z/RZ 回退）→
`sticks[2]/[3]`，值域 -1..1 → ±32767；Kit 的 Y 向下为正，写 NnsdkInput 时取负
（`host.h`：y 向上为正）。
