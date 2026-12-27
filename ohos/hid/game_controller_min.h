#pragma once
// 参考/镜像头（非构建输入）：GameControllerKit C ABI 的最小子集。
// 来源：/root/ohos-hms/sdk-hms-4052b12129c566db2033/26.0.0/native/sysroot/usr/include/GameControllerKit/
//   game_controller_type.h / game_pad.h / game_pad_event.h  (API 21, libohgame_controller.z.so)
// napi_init.cpp 用 dlopen/dlsym 动态解析这些函数，避免硬链接缺失 SDK 库；
// 这里保留签名与枚举值，便于核对函数符号与回调语义。

#ifdef __cplusplus
extern "C" {
#endif

typedef enum GameController_ErrorCode {
    GAME_CONTROLLER_SUCCESS = 0,
    GAME_CONTROLLER_PARAM_ERROR = 401,
} GameController_ErrorCode;

// game_pad_event.h:51 / :88
typedef enum GamePad_AxisSourceType {
    DPAD = 0, LEFT_THUMBSTICK = 1, RIGHT_THUMBSTICK = 2, LEFT_TRIGGER = 3, RIGHT_TRIGGER = 4,
} GamePad_AxisSourceType;
typedef enum GamePad_Button_ActionType { DOWN = 0, UP = 1 } GamePad_Button_ActionType;

typedef struct GamePad_ButtonEvent GamePad_ButtonEvent;
typedef struct GamePad_AxisEvent GamePad_AxisEvent;
typedef void (*GamePad_ButtonInputMonitorCallback)(const GamePad_ButtonEvent*);
typedef void (*GamePad_AxisInputMonitorCallback)(const GamePad_AxisEvent*);

// 事件访问器（dlsym 符号）
GameController_ErrorCode OH_GamePad_ButtonEvent_GetButtonAction(
    const GamePad_ButtonEvent*, GamePad_Button_ActionType*);
GameController_ErrorCode OH_GamePad_AxisEvent_GetAxisSourceType(
    const GamePad_AxisEvent*, GamePad_AxisSourceType*);
GameController_ErrorCode OH_GamePad_AxisEvent_GetXAxisValue(const GamePad_AxisEvent*, double*);
GameController_ErrorCode OH_GamePad_AxisEvent_GetYAxisValue(const GamePad_AxisEvent*, double*);
GameController_ErrorCode OH_GamePad_AxisEvent_GetZAxisValue(const GamePad_AxisEvent*, double*);
GameController_ErrorCode OH_GamePad_AxisEvent_GetRZAxisValue(const GamePad_AxisEvent*, double*);

// 注册函数（dlsym 符号）；完整列表见 SDK game_pad.h。
GameController_ErrorCode OH_GamePad_ButtonA_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_ButtonB_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_ButtonX_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_ButtonY_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_LeftShoulder_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_RightShoulder_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_LeftTrigger_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_RightTrigger_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_ButtonMenu_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_ButtonHome_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_Dpad_LeftButton_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_Dpad_UpButton_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_Dpad_RightButton_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_Dpad_DownButton_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_LeftThumbstick_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_RightThumbstick_RegisterButtonInputMonitor(GamePad_ButtonInputMonitorCallback);
GameController_ErrorCode OH_GamePad_LeftThumbstick_RegisterAxisInputMonitor(GamePad_AxisInputMonitorCallback);
GameController_ErrorCode OH_GamePad_RightThumbstick_RegisterAxisInputMonitor(GamePad_AxisInputMonitorCallback);

#ifdef __cplusplus
}
#endif
