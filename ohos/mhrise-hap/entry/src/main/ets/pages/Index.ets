import { hilog } from '@kit.PerformanceAnalysisKit';
import { common, bundleManager } from '@kit.AbilityKit';
import { picker, fileIo as fs, fileUri, fileShare } from '@kit.CoreFileKit';
import { window, display } from '@kit.ArkUI';
import displaySync from '@ohos.graphics.displaySync';
import { preferences } from '@kit.ArkData';
import { vibrator, sensor } from '@kit.SensorServiceKit';
import { zlib, batteryInfo, thermal } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { i18n } from '@kit.LocalizationKit';
import mhrise from 'libmhrise.so';
import { SaveConvert } from '../utils/SaveConvert';
import { RisePak, PakEntry, pakHash } from '../utils/RisePak';
import { RiseRsz } from '../utils/RiseRsz';
import { ModPakSlots } from '../utils/ModPakSlots';
import { PcModConvert, PcConvertReport } from '../utils/PcModConvert';
// 逐行移植安卓 Glyphs.java / TouchPad.java 的触屏按键绘制与几何
import { PadGlyphs, Small, WINE, DEEP, BRONZE, GOLD, CREAM, COLOR_FILLS } from '../utils/PadGlyphs';
import { Ctl, HOME, radiusOf, unitOf, centerOf, dpadHalf, hitTest, hitTestAt, isWirebug, isCombo, comboIndex,
  DRAW_ORDER, Place, Point } from '../utils/PadGeometry';

const PREF_STORE: string = 'mhrise_prefs';
const K_GAME_DIR: string = 'game_dir';
const K_GAME_URI: string = 'game_uri';
const K_CFG_DIR: string = 'cfg_dir';
const K_CFG_URI: string = 'cfg_uri';

// MHRise NpadButton bits — authoritative layout from runtime android_main.cpp /
// napi_init.cpp: A=0,B=1,X=2,Y=3, L3(左摇杆按下)=4, R3(右摇杆按下)=5, L=6, R=7,
// ZL=8, ZR=9, ＋=10, −=11, 十字←12 ↑13 →14 ↓15. (The old table here had the
// shoulder/± /stick-click bits shuffled: pressing ZR sent R, ＋ sent ZR, …)
const NPAD_A: number = 0;
const NPAD_B: number = 1;
const NPAD_X: number = 2;
const NPAD_Y: number = 3;
const NPAD_LSTICK: number = 4;
const NPAD_RSTICK: number = 5;
const NPAD_L: number = 6;
const NPAD_R: number = 7;
const NPAD_ZL: number = 8;
const NPAD_ZR: number = 9;
const NPAD_PLUS: number = 10;
const NPAD_MINUS: number = 11;
const NPAD_DLEFT: number = 12;
const NPAD_DUP: number = 13;
const NPAD_DRIGHT: number = 14;
const NPAD_DDOWN: number = 15;
const BUILD_TAG: string = 'u104';   // 显示在设置标题旁，确认装的到底是哪一版

interface Opt {
  tag: string;
  label: string;
  flag: string;
}

const RES_OPTS: Opt[] = [
  { tag: '240', label: '240p', flag: 'resolution_240' },
  { tag: '360', label: '360p', flag: 'resolution_360' },
  { tag: '432', label: '432p', flag: 'resolution_432' },
  { tag: '480', label: '480p', flag: 'resolution_480' },
  { tag: '576', label: '576p', flag: 'resolution_576' },
  { tag: '648', label: '648p', flag: 'resolution_648' },
  { tag: '720', label: '720p', flag: 'resolution_720' }
];
const ASPECT_OPTS: Opt[] = [
  { tag: '4_3', label: '4:3', flag: 'aspect_4_3' },
  { tag: '16_10', label: '16:10', flag: 'aspect_16_10' },
  { tag: '21_9', label: '21:9', flag: 'aspect_21_9' },
  { tag: 'stretch', label: '拉伸', flag: 'aspect_stretch' }
];

interface FlagItem {
  key: string;
  label: string;
  section: number;
  group: string;
  inverted: boolean;
  on: boolean;
  defaultOn: boolean;   // 默认开（未写 ini 即为开），关闭时写 '0' 而非删行
}
interface FlagDef {
  key: string;
  label: string;
  section: number;
  group: string;
  inverted: boolean;
  help: string;   // 行帮助文案（抄自安卓 SettingsMenu 的 tr(...) 中文说明；未抄到的为 ''）
  defaultOn?: boolean;  // 默认开（仅 bc_astc 用）
}
interface ChoiceVal {
  value: string;
  label: string;
}
// @Builder 按引用传递（$$）：参数用对象传递，状态变化才能刷新 @Builder 内部的 UI（按值传递不会刷新）
interface ChipRef { label: string; on: boolean; tap: () => void; }
interface StepperRef { title: string; value: number; min: number; max: number; step: number; unit: string; which: string; }
interface ChoiceRowRef { title: string; key: string; values: ChoiceVal[]; }
interface ChoiceRowDefRef { title: string; key: string; values: ChoiceVal[]; defVal: string; }
interface RadioGroupRef { title: string; group: string; items: FlagItem[]; }
interface HelpRef { hk: string; }
// 滑动镜头触点采样（对齐安卓 TouchPad.Finger 的 camera 分支）
interface CameraFinger {
  lastX: number;
  lastY: number;
  lastT: number;
  axes: number;  // cameraSwipe 返回的 direct 轴掩码（bit0=x，bit1=y）
  x0: number;    // where it landed: tap-to-centre (CameraTapL) test
  y0: number;
  t0: number;
  moved: boolean;
}
// XTH edge swipe (左侧滑按键 / 右侧滑按键): swipe inward from a screen edge to tap L / R.
interface EdgeFinger {
  side: number;   // 0 left, 1 right
  x0: number;
  y0: number;
  fired: boolean;
}

const SECTION_NAMES: string[] = ['显示', '图形', '帧生成', '性能', '调试', '多人游戏', 'MOD 与金手指', '存档', '触控', '实体手柄', '组合键', '滑动组合'];
interface SectionGroup { label: string; ids: number[]; }
const SECTION_GROUPS: SectionGroup[] = [
  { label: '滑动组合', ids: [11] },
  { label: '操作', ids: [8, 9] },
  { label: '显示', ids: [0] },
  { label: '图形', ids: [1] },
  { label: '帧生成', ids: [2] },
  { label: '性能', ids: [3] },
  { label: '其它', ids: [5, 7, 6, 4] },
];
// 单选组/下拉行的 ? 说明（helpKey 传的是 group / key 名）
const GROUP_HELP: Record<string, string> = {
  'res': '游戏内部渲染的基础分辨率：240p~720p，越低 GPU 负载越小、画面越糊；720p 直接以 1280×720 绘制场景。底座模式按基础分辨率同比例调整。立即生效。',
  'aspect': '画面宽高比：4:3 / 16:10 / 21:9 会让游戏按所选比例渲染出更宽或更高的画面；「铺满」直接把 16:9 画面拉伸铺满屏幕。',
  'fpscap': '帧率上限：30（游戏默认）或 60。限制帧率可降低功耗与发热。',
  'dynres': '动态分辨率：负载高时自动降低渲染分辨率来稳住帧率；选择「关闭」则固定使用基础分辨率。',
  'shadowq': '阴影质量档位：越高阴影越细腻，GPU 负载也越高。',
  'tess': '曲面细分：让地形、物体表面更平滑的细分效果，关闭可省性能。',
  'effects': '特效分辨率：粒子、光效等的渲染清晰度，越低越省性能。',
  'model': '模型细节（LOD）：场景与怪物的模型精细度，越低越省性能。',
  'drawdist': '渲染距离：场景物体与植被的绘制距离百分比，越低越省 GPU。',
  'otherhunters': '多人游戏中其他玩家猎人和随从的显示方式：简化显示可减少绘制量、提升帧率。',
  'hud_pos': '性能悬浮窗（帧率/CPU/GPU/温度等）在屏幕上的位置。',
  'hud_size': '性能悬浮窗的文字大小。',
  'gpuocc': 'GPU 遮挡剔除：跳过被遮挡物体的绘制以提升帧率；若画面出现异常可关闭。',
  'countc': '精确绘制计数（旧驱动）：用更精确的方式统计绘制调用，旧驱动上更快或更稳。',
  'subgroups': '小于 32 通道的子组：在低于 32 的子组上使用子组操作。自动模式对 PanVK 启用、ARM 驱动关闭。',
  'texture': '贴图质量/纹理偏置：调整贴图采样精度与显存占用。',
  'bindless': 'bindless 数组：允许着色器无限制地索引贴图数组，可提速但部分驱动不支持。',
  'model_detail': '模型细节级别：调节模型多边形的取舍级别。',
};
// 触控/组合键等内联行（Row 直接写 Toggle/Chip）的说明
const INLINE_HELP: Record<string, string> = {
  'r:MOD 界面手柄快捷键': '在 MOD 界面（REFramework ImGui）中用实体手柄操作时的按键提示。',
  'r:触控按键显示/隐藏': '显示/隐藏屏幕虚拟触控按键；「自动」为连接实体手柄时隐藏。',
  'r:振动': '按键与摇杆操作时的手机振动强度（关/弱/中/强）。',
  'r:按键划动': '按住触屏按键后滑动：超范围划动组合键（滑到别的键/方向生成组合键）、拖动转镜头、或关闭。',
  'r:组合输入宽限时间': '多键组合的判定宽限：严格 250ms / 标准 300ms / 宽松 400ms。',
  'r:触控按键图标': '虚拟按键上的图标显示方式：图形或字母。',
  'r:组合键同时输入': '开启后组合键同时按下（忽略先后引线）；关闭则先按按键1，lead 毫秒后加入按键2。',
  'r:超范围划动蓝圈样式': '按住带滑动的按键时显示范围蓝圈和扇形方向提示。',
  'r:左侧滑按键（L）': '在屏幕左边缘向内滑动，触发 L 键。',
  'r:右侧滑按键（R）': '在屏幕右边缘向内滑动，触发 R 键。',
  'r:显示十字键': '显示屏幕上的十字方向键（D-pad）。',
  'r:浮动左摇杆': '在左下空白区域按下时，手指处生成浮动的左摇杆。',
  'r:滑动转动视角': '在屏幕空白处拖动来转动镜头。',
  'r:点击屏幕触发 L 切视角': '点击空白屏幕触发 L 键（切换目标视角），可选单击或双击。',
  'r:长按摇杆联动': '长按道具栏后手指变成摇杆时，由右摇杆还是十字键控制道具轮盘。',
  'r:单击使用当前道具': '在道具栏上单击（不滑动）时按 Y 使用当前选中的道具。',
  'r:村庄 / 任务自动切换布局': '进入村庄或任务时自动切换到对应的触控布局档。',
  'r:拉满摇杆自动跑步（收刀）': '左摇杆推到底且武器收鞘时，自动按住 R 奔跑。',
  'r:轻点摇杆触发 L3 / R3': '轻点左右摇杆区域时，模拟按下 L3 / R3。',
  'r:ZL 引线组合（A/X/B 一键组合技）': '按住 A/X/B 时自动先按 ZL 再按该键，一键触发翔虫/组合技。',
  'r:触发后保持源键按住': '滑动组合触发后，起滑的源键继续保持按住。',
  'r:连接手柄时隐藏触控按键': '检测到实体手柄连接时隐藏屏幕虚拟按键。',
  'r:游戏震动（战斗/受击马达反馈）': '让游戏自身的震动驱动手机马达反馈。',
  'r:陀螺仪镜头（体感转镜头）': '开启陀螺仪体感来转动镜头/瞄准。',
  'r:当前栏': '当前快捷栏档位（v1 仅基础栏）。',
};
// 显示顺序对齐安卓 SettingsMenu：显示 图形 帧生成 性能 触控 组合键 实体手柄 多人 存档 MOD 调试

// 语义对齐安卓 SettingsMenu：inverted=true 即 no_* 族（键存在=关闭）。
// group 相同的候选构成单选组（exclusive），''=默认全删行。
const ALL_FLAGS: FlagDef[] = [
  // 显示（0）
  { key: 'no_fps', help: '在屏幕角落显示帧率。', label: '帧率计数器', section: 0, group: '', inverted: true },
  { key: 'no_hud_frametime', help: '在帧率计数器旁显示每帧耗时与 1% Low 帧。', label: '帧时间', section: 0, group: '', inverted: true },
  { key: 'no_hud_cpu', help: '游戏使用的 CPU 比例，合计所有核心。', label: 'CPU 占用率', section: 0, group: '', inverted: true },
  { key: 'no_hud_gpu', help: '显示 GPU 占用百分比（部分手机无法读取时显示 N/A）。', label: 'GPU 占用率', section: 0, group: '', inverted: true },
  { key: 'no_hud_ram', help: '显示游戏内存，以及设备已用和总内存。', label: '内存', section: 0, group: '', inverted: true },
  { key: 'no_hud_shaders', help: '仅在后台构建管线时显示其数量：表示正在准备新区域或特效，此时可能出现短暂停顿。', label: '正在编译着色器', section: 0, group: '', inverted: true },
  { key: 'no_hud_power', help: 'EST 为电池端整机估算功耗，单位 W。插电显示 PWR PLUG，读数缺失显示 PWR N/A。', label: '整机功耗', section: 0, group: '', inverted: true },
  { key: 'no_hud_heat', help: 'BATT 为电池温度，可读取芯片传感器时另显示 SOC，单位为摄氏度。', label: '温度', section: 0, group: '', inverted: true },
  { key: 'resolution_240', help: '', label: '240p', section: 0, group: 'res', inverted: false },
  { key: 'resolution_360', help: '', label: '360p', section: 0, group: 'res', inverted: false },
  { key: 'resolution_432', help: '', label: '432p', section: 0, group: 'res', inverted: false },
  { key: 'resolution_480', help: '游戏默认 540p。调低可减少 GPU 负载；720p 以 1280×720 直接绘制场景。底座模式按其基础分辨率同比例调整。立即生效。', label: '480p', section: 0, group: 'res', inverted: false },
  { key: 'resolution_576', help: '', label: '576p', section: 0, group: 'res', inverted: false },
  { key: 'resolution_648', help: '', label: '648p', section: 0, group: 'res', inverted: false },
  { key: 'resolution_720', help: '', label: '720p', section: 0, group: 'res', inverted: false },
  { key: 'aspect_4_3', help: '', label: '4:3', section: 0, group: 'aspect', inverted: false },
  { key: 'aspect_16_10', help: '', label: '16:10', section: 0, group: 'aspect', inverted: false },
  { key: 'aspect_21_9', help: '', label: '21:9', section: 0, group: 'aspect', inverted: false },
  { key: 'aspect_stretch', help: '', label: '铺满', section: 0, group: 'aspect', inverted: false },
  { key: 'xeg', help: '画面放大至屏幕的方式。XEG 超分（华为 XEngine 空域超分，仅 HarmonyOS/Maleoon GPU 可用）：硬件放大并锐化，直接输出到屏幕。默认开启。', label: 'XEG 超分（华为）', section: 0, group: '', inverted: false, defaultOn: true },
  { key: 'dynres_wide', help: '加载结束后从最低档起步，再逐步升上来。关闭时加载后从满分辨率起步。立即生效。', label: '宽范围', section: 0, group: 'dynres', inverted: false },
  { key: 'resolution_extreme', help: '允许动态分辨率降到 0.44 / 0.40 两档（960p 基线下约 426×240 与 384×216）。再往下降能明显减轻 GPU 负载与发热，但放大到屏幕后会糊。默认关闭，只在你确认 0.5 档仍不够用时打开。立即生效。', label: '极限降分辨率', section: 0, group: 'dynres', inverted: false },
  { key: 'no_dynamic_resolution', help: '', label: '关闭', section: 0, group: 'dynres', inverted: false },
  { key: 'fps_30', help: '30 帧：游戏默认上限，省电、低发热。', label: '30', section: 0, group: 'fpscap', inverted: false },
  { key: '60fps', help: '最流畅的上限，功耗与发热最高。游戏默认 30 帧，加载画面请求 60 帧。', label: '60', section: 0, group: 'fpscap', inverted: false },
  // 图形（1）
  { key: 'no_shadows', help: '绘制猎人、怪物及场景的阴影。关闭可减少 GPU 负载；着色器模式随此设置在下次启动时切换。', label: '阴影', section: 1, group: '', inverted: true },
  { key: 'no_dynamic_shadows', help: '绘制猎人、怪物和摇曳植物等移动物体的阴影。关闭后仅保留场景阴影。立即生效。', label: '动态阴影', section: 1, group: '', inverted: true },
  { key: 'no_foliage_sway', help: '草木随风摆动。关闭可减少顶点处理。立即生效。', label: '植被摆动', section: 1, group: '', inverted: true },
  { key: 'no_ao', help: '在物体接触处添加柔和的暗部。关闭后画面更平，GPU 负载更低。立即生效。', label: '环境光遮蔽（实验性）', section: 1, group: '', inverted: true },
  { key: 'fast_depth', help: '在颜色绘制时提前剔除被遮挡的像素，部分 Adreno 设备可提升帧率。草木保留游戏的深度测试。立即生效。', label: '快速深度测试', section: 1, group: '', inverted: false },
  { key: 'no_readback_copies', help: '将 GPU 可见性结果提供给游戏，用于绘制环境生物、翔虫和部分光源。关闭后仍能采集不可见的对象。开销很小，立即生效。', label: '遮挡查询结果', section: 1, group: '', inverted: true },
  { key: 'no_af', help: '让远处倾斜的地面与墙面更清晰。关闭可降低 GPU 负载，游戏中切换即可生效。', label: '各向异性过滤', section: 1, group: '', inverted: true },
  { key: 'shadow_half', help: '相对于游戏默认值的阴影贴图大小。调低后阴影边缘更模糊，阴影绘制的 GPU 开销也会降低。立即生效。', label: '二分之一', section: 1, group: 'shadowq', inverted: false },
  { key: 'shadow_quarter', help: '相对于游戏默认值的阴影贴图大小。调低后阴影边缘更模糊，阴影绘制的 GPU 开销也会降低。立即生效。', label: '四分之一', section: 1, group: 'shadowq', inverted: false },
  { key: 'tess_accurate', help: '游戏为部分地面添加的额外细节。精确：保留游戏的细分等级，GPU 开销更高。关闭：不绘制，开销最低。下次启动生效。', label: '精确', section: 1, group: 'tess', inverted: false },
  { key: 'no_tess', help: '游戏为部分地面添加的额外细节。精确：保留游戏的细分等级，GPU 开销更高。关闭：不绘制，开销最低。下次启动生效。', label: '关闭', section: 1, group: 'tess', inverted: false },
  { key: 'effects_lower', help: '粒子、烟雾等半透明特效的绘制分辨率。继续调低会使特效变模糊，同时减轻大型战斗的 GPU 负载。立即生效。', label: '降低一级', section: 1, group: 'effects', inverted: false },
  { key: 'effects_lowest', help: '粒子、烟雾等半透明特效的绘制分辨率。继续调低会使特效变模糊，同时减轻大型战斗的 GPU 负载。立即生效。', label: '降低两级', section: 1, group: 'effects', inverted: false },
  { key: 'model_detail_low', help: '调整随距离切换低细节模型的时机。调低后，更近的模型也会简化，GPU 负载随之下降。立即生效。', label: '低', section: 1, group: 'model', inverted: false },
  { key: 'model_detail_lowest', help: '', label: '更低', section: 1, group: 'model', inverted: false },
  { key: 'model_detail_min', help: '', label: '最低', section: 1, group: 'model', inverted: false },
  { key: 'model_detail_high', help: '', label: '高', section: 1, group: 'model', inverted: false },
  { key: 'texture_bias_1', help: '跳过最高的若干级纹理。较小的纹理在近处更模糊，但可节省内存和带宽。加载纹理时生效。', label: '缩小一级', section: 1, group: 'texture', inverted: false },
  { key: 'texture_bias_2', help: '', label: '缩小两级', section: 1, group: 'texture', inverted: false },
  { key: 'bindless_arrays', help: '独立于阴影开关。自动模式使用驱动兼容策略；开、关可分别测试设备表现。重启游戏生效。', label: '开', section: 1, group: 'bindless', inverted: false },
  { key: 'no_bindless_arrays', help: '关闭 bindless 数组：使用普通绑定而非无限制数组索引（兼容性优先）。', label: '关', section: 1, group: 'bindless', inverted: false },
  { key: 'short_subgroups', help: '在小于 32 通道的子组上使用子组操作。自动模式对 PanVK 启用；ARM 驱动上关闭。', label: '开', section: 4, group: 'subgroups', inverted: false },
  { key: 'no_short_subgroups', help: '关闭子组操作（自动模式之外手动选择）。', label: '关', section: 4, group: 'subgroups', inverted: false },
  { key: 'precise_trig', help: '精确三角函数：着色器里的 sin/cos 用高精度实现，更准但略慢。', label: '精确三角函数', section: 1, group: '', inverted: false },
  { key: 'finite_colors', help: '有限浮点颜色：按 GPU 支持限制颜色输出范围，避免颜色异常。', label: '有限浮点颜色', section: 1, group: '', inverted: false },
  { key: 'pack_half_fix', help: '半精度打包修复：修正部分着色器的 half 打包错误。', label: '半精度打包修复', section: 1, group: '', inverted: false },
  { key: 'other_hunters_no_effects', help: '完整：保持原状；关闭特效：仅关闭其他玩家及其随从特效；简化：使用彩色猎人／猫／狗标记与可读取的玩家名。保留自己的猎人和随从。实时生效。', label: '关闭特效', section: 1, group: 'otherhunters', inverted: false },
  { key: 'other_hunters_hidden', help: '', label: '简化', section: 1, group: 'otherhunters', inverted: false },
  { key: 'widescreen_menu_map_disabled', help: '按游戏窗口已校验生效的比例适配加载画面、对话框、地图、结算背景及过场滤镜；16:9 保持原状。与显示→屏幕比例一起在下次启动游戏时生效。', label: '宽屏菜单／地图修正', section: 1, group: '', inverted: true },
  { key: 'hud_stretch', help: '让 HUD 和菜单整体随画面拉伸。更改后需完全退出并重新启动游戏。', label: '拉伸 HUD', section: 1, group: '', inverted: false },
  { key: 'demote_reorder', help: '着色器降级重排：允许把降级的 pass 重新排序以提升性能。', label: '着色器降级重排', section: 1, group: '', inverted: false },
  { key: 'bc_astc', help: '把游戏的 BC 压缩纹理在加载时转成 ASTC 4x4（本机 GPU 只认 ASTC，不认 BC）。默认开启：省一半以上显存、加载更快。关闭后改为解压成未压缩 RGBA8，显存翻 4-8 倍，可能更慢。启动时生效。', label: '使用 ASTC 纹理', section: 1, group: '', inverted: false, defaultOn: true },
  { key: 'draw_distance_75', help: '降低远处物体的绘制距离，减少远景几何处理；100% 恢复游戏原值。实时生效。', label: '75%', section: 1, group: 'drawdist', inverted: false },
  { key: 'draw_distance_50', help: '', label: '50%', section: 1, group: 'drawdist', inverted: false },
  { key: 'draw_distance_33', help: '', label: '33%', section: 1, group: 'drawdist', inverted: false },
  { key: 'draw_distance_25', help: '', label: '25%', section: 1, group: 'drawdist', inverted: false },
  { key: 'dynamic_state', help: '扩展动态状态：允许运行时动态设置管线状态；部分驱动不支持，可能导致异常。', label: '扩展动态状态', section: 1, group: '', inverted: false },
  { key: 'vertex_input_state', help: '动态顶点输入：运行时动态调整顶点输入布局，可减少状态切换开销。', label: '动态顶点输入', section: 1, group: '', inverted: false },
  // 帧生成（2）
  { key: 'framegen', help: '华为 GraphicsAccelerateKit 官方超帧（内插模式 + 游戏送显，仅 HarmonyOS 可用）：由系统算法在两帧真实画面之间生成中间帧。默认开启。', label: '官方超帧（华为）', section: 2, group: '', inverted: false, defaultOn: true },
  // 性能（3）
  { key: 'tight_barriers', help: '省略中间没有任务的连续 GPU 屏障，减少等待与发热。默认关闭，若开启后画面异常可关闭。立即生效。', label: '跳过空 GPU 屏障', section: 3, group: '', inverted: false },
  { key: 'barrier_bits', help: '狩猎中游戏的许多 GPU 屏障只要求先画完像素。开启后这些屏障只等待像素部分而不是整个 GPU，等待更少、发热略低。默认关闭，若开启后画面异常可关闭。立即生效。', label: '更轻的 GPU 屏障', section: 3, group: '', inverted: false },
  { key: 'fast_textures', help: '按存放位置查找纹理，减少 CPU 开销。可能出现粒子被放大等画面异常。立即生效。', label: '快速纹理', section: 3, group: '', inverted: false },
  { key: 'no_adpf', help: '向 Android 13+ 报告每帧目标/实际耗时，帮助及时调频。', label: '性能提示', section: 3, group: '', inverted: true },
  { key: 'thread_priority_map', help: '只降低游戏中最低优先级线程的调度权重。关闭后需重启游戏恢复。', label: '降低后台线程优先级', section: 3, group: '', inverted: false },
  { key: 'async_present', help: '使用独立线程呈现已完成的帧，让渲染器提前开始下一帧。部分设备可提高帧率。若出现抖动或撕裂可关闭，默认关闭。立即生效。', label: '异步呈现', section: 3, group: '', inverted: false },
  { key: 'gpu_unswizzle', help: '使用 GPU 将 Switch 的分块纹理重排为行布局，CPU 只需复制原始数据，可减轻区域或怪物加载时的卡顿。默认关闭，立即生效。', label: 'GPU 纹理重排', section: 3, group: '', inverted: false },
  { key: 'no_affinity', help: '将关键帧处理线程分配给高性能核心。支持分级的 2+6 处理器可将最繁忙的线程分配给最快的两个核心。关闭后由系统调度。', label: '将游戏线程绑定至大核', section: 3, group: '', inverted: true },
  { key: 'low_memory', help: '减小缓存。内存不足 5 GB 的设备默认启用。下次启动生效。', label: '低内存模式', section: 3, group: '', inverted: false },
  { key: 'memory_saver', help: '适用于连续狩猎几次后游戏被系统关闭的设备。立即生效。', label: '内存回收', section: 3, group: '', inverted: false },
  { key: 'no_warmup', help: '启动时编译之前用过的管线，减少它们再次出现时的卡顿。下次启动生效。', label: '着色器预热', section: 3, group: '', inverted: true },
  { key: 'no_async_shaders', help: '后台翻译首次出现的着色器，对应物体可能稍晚显示。关闭后游戏会等待翻译完成。', label: '异步着色器', section: 3, group: '', inverted: true },
  { key: 'sync_spirv_opt', help: '计算着色器先使用普通翻译，再由后台运行 spirv-opt；完成后切换到优化模块。若驱动对优化结果有问题可关闭。', label: '异步 SPIR-V 优化', section: 3, group: '', inverted: true },
  { key: 'no_cmd_thread', help: '在独立线程录制 Vulkan 命令；若驱动不稳定可关闭。', label: '命令录制线程', section: 3, group: '', inverted: true },
  { key: 'no_pso_stamp', help: '提交命令时复用未变化的管线状态。', label: '管线状态缓存', section: 3, group: '', inverted: true },
  { key: 'no_compute_skip', help: '连续计算调度时跳过兼容的无绑定描述符集重绑。', label: '计算绑定复用', section: 3, group: '', inverted: true },
  { key: 'no_mirror_memo', help: '复用已校验的 CPU 缓冲副本；若数据异常陈旧可关闭。', label: '缓冲镜像复用', section: 3, group: '', inverted: true },
  { key: 'single_thread_pipelines', help: '关闭后台编译及预热，可能增加卡顿，适用于并行编译会崩溃的驱动。下次启动生效。', label: '单线程管线编译', section: 3, group: '', inverted: false },
  { key: 'fast_pipeline_save', help: '管线缓存快速保存：用更快的方式写入管线缓存文件，减少退出/切换时的等待。', label: '管线缓存快速保存', section: 3, group: '', inverted: false },
  // 调试（4）
  { key: 'no_audio', help: '把游戏自身音频流音量置 0（只影响本应用，不动系统音量），用于夜间/测试。立即生效。', label: '静音游戏音频', section: 4, group: '', inverted: false },
  { key: 'verbose_log', help: '将每次绘制的状态、纹理等写入 log.txt，会降低性能。仅建议在收集报告时开启。', label: '详细日志', section: 4, group: '', inverted: false },
  { key: 'perf_stats', help: '每 10 秒将 CPU 耗时分布写入日志，开启后游玩一分钟再保存报告即可。', label: '性能统计', section: 4, group: '', inverted: false },
  { key: 'no_pipeline_skip', help: '忽略 pipeline_skip.txt 里的“驱动崩溃保护名单”，重新编译被跳过的管线。名单里的 8 个管线目前被永久跳过，对应材质（如随从/武器）会一直不加载；开启后重试，若驱动真崩溃会重新记入名单。', label: '重试被跳过的管线', section: 4, group: '', inverted: false },
  { key: 'quick_quest', help: '测试用：启动后自动跳过标题/菜单，进入村庄后自动打开任务柜台、选第一个任务并出发（类似 MHGU 的 QUICKHUNT）。下次启动生效。', label: '自动进任务（测试）', section: 4, group: '', inverted: false },
  { key: 'breadcrumbs', help: 'GPU 执行标记：写入 GPU 执行进度标记，便于定位驱动卡死的位置。', label: 'GPU 执行标记', section: 4, group: '', inverted: false },
  { key: 'keep_dead_functions', help: '在交给驱动前移除未调用的着色器代码。部分高通驱动曾因这些代码拒绝角色管线，导致角色变黑。', label: '移除未使用的着色器函数', section: 4, group: '', inverted: true },
  { key: 'no_spirv_opt_brx', help: '优化包含 switch（BRX）的着色器，解决部分驱动的编译问题。', label: '对含 switch 的着色器运行 spirv-opt', section: 4, group: '', inverted: true },
  { key: 'no_safe_translation', help: '驱动拒绝管线时，使用更保守的选项重新翻译着色器。', label: '重试被拒绝的管线', section: 4, group: '', inverted: true },
  { key: 'no_shader_warmup', help: '仅在内存充足时于小核后台翻译。关闭即暂停后台工作，立即生效。', label: '着色器包预热', section: 4, group: '', inverted: true },
  { key: 'gpu_occlusion', help: '', label: '开', section: 4, group: 'gpuocc', inverted: false },
  { key: 'no_gpu_occlusion', help: '', label: '关', section: 4, group: 'gpuocc', inverted: false },
  { key: 'count_check', help: '在缺少 draw-indirect-count 的驱动上，由顶点着色器丢弃超出实际计数的绘制。', label: '开', section: 4, group: 'countc', inverted: false },
  { key: 'no_count_check', help: '关闭计数校验（自动模式之外手动选择）。', label: '关', section: 4, group: 'countc', inverted: false },
  { key: 'upload_v1', help: '旧版贴图上传路径：改用旧的上传路径，若贴图异常可尝试。', label: '旧版贴图上传路径', section: 4, group: '', inverted: false },
  { key: 'return_by_value', help: '按值返回（调试）：调试用，一般不需要开启。', label: '按值返回（调试）', section: 4, group: '', inverted: false },
  { key: 'log_lines', help: '日志逐行刷新（启动生效）：每行日志立即刷出，便于调试；常开会略微降低性能。', label: '日志逐行刷新 (启动生效)', section: 4, group: '', inverted: false },
  { key: 'no_quest_loader_ui', help: '在 MOD 界面重新加载和开关任务，并导出游戏任务。下次启动生效。', label: 'MOD 界面中的 Quest Loader', section: 6, group: '', inverted: true },
  { key: 'capture_button', help: '屏幕上显示一个悬浮圆形按钮；点按即可捕获当前帧。', label: '悬浮捕获按钮', section: 4, group: '', inverted: false },
  { key: 'object_explorer', help: '在 MOD 界面加入 REFramework 对象浏览器（本版未启用）。', label: '对象浏览器', section: 4, group: '', inverted: false },
  { key: 'no_deferred_clear', help: '游戏请求清除时单独执行，不并入下一次渲染通道的开头。用于排查 Turnip 分块渲染时的闪烁，每项都会增加少许开销。立即生效。', label: '独立执行清除', section: 4, group: '', inverted: false },
  { key: 'no_store_ops', help: '将每次渲染的结果写回，即使预计不会再次读取也保存。用于排查 Turnip 分块渲染时的闪烁，每项都会增加少许开销。立即生效。', label: '保存所有图像', section: 4, group: '', inverted: false },
  { key: 'no_area', help: '每个渲染通道覆盖整张图像，而不是只覆盖实际绘制的部分。用于排查 Turnip 分块渲染时的闪烁，每项都会增加少许开销。立即生效。', label: '使用完整渲染区域', section: 4, group: '', inverted: false },
  { key: 'int_attribs', help: '将骨骼索引等整数顶点数据以整数传给着色器。关闭可能导致 Mali 上角色拉伸成尖刺。', label: '整数顶点属性', section: 4, group: '', inverted: false }
];

const FILTER_VALUES: ChoiceVal[] = [
  { value: '', label: '关闭' },
  { value: '1', label: '游戏清晰' },
  { value: '2', label: '电影' },
  { value: '3', label: '鲜艳' },
  { value: '4', label: '竞技' },
  { value: '5', label: '自适应锐化' },
  { value: '6', label: '胶片' },
  { value: '7', label: '街机' },
  { value: '8', label: '复古 CRT' },
  { value: '9', label: '放大锐化' },
  { value: '10', label: '像素净' },
  { value: '11', label: '动漫边缘' }
];
const FILTER_STRENGTH: ChoiceVal[] = [
  { value: '35', label: '弱' },
  { value: '', label: '中 (默认)' },
  { value: '100', label: '强' }
];
const VIB_OPTS: ChoiceVal[] = [
  { value: '0', label: '关' },
  { value: '1', label: '弱' },
  { value: '2', label: '中' },
  { value: '3', label: '强' }
];
const LANG_VALUES: ChoiceVal[] = [
  { value: 'zh', label: '简体中文' },
  { value: 'en', label: 'English' }
];
const TOUCH_FPS_VALUES: ChoiceVal[] = [
  { value: '', label: '15' },
  { value: '30', label: '30' },
  { value: '60', label: '60' }
];
const VIB_MS: number[] = [0, 10, 18, 30];  // 震动时长：弱 10ms / 中 18ms / 强 30ms

interface MapTarget {
  v: string;
  label: string;
}
// 目标位：与 NPAD_* 常数同表（0..15）；'' = 跟随默认，off = 停用该实体键。
const MAP_TARGETS: MapTarget[] = [
  { v: '', label: '默认' },
  { v: '0', label: 'A' }, { v: '1', label: 'B' }, { v: '2', label: 'X' }, { v: '3', label: 'Y' },
  { v: '4', label: 'L3' }, { v: '5', label: 'R3' }, { v: '6', label: 'L' }, { v: '7', label: 'R' },
  { v: '8', label: 'ZL' }, { v: '9', label: 'ZR' }, { v: '10', label: '＋' }, { v: '11', label: '−' },
  { v: '12', label: '←' }, { v: '13', label: '↑' }, { v: '14', label: '→' }, { v: '15', label: '↓' },
  { v: 'off', label: '关闭' }
];
const MAP_PHYS: MapTarget[] = [
  { v: 'A', label: 'A' }, { v: 'B', label: 'B' }, { v: 'X', label: 'X' }, { v: 'Y', label: 'Y' },
  { v: 'L', label: 'L' }, { v: 'R', label: 'R' }, { v: 'ZL', label: 'ZL' }, { v: 'ZR', label: 'ZR' },
  { v: 'PLUS', label: '＋' }, { v: 'MINUS', label: '−' },
  { v: 'LEFT', label: '十字←' }, { v: 'UP', label: '十字↑' }, { v: 'RIGHT', label: '十字→' }, { v: 'DOWN', label: '十字↓' },
  { v: 'STICK_L', label: 'L3（左摇杆按下）' }, { v: 'STICK_R', label: 'R3（右摇杆按下）' },
  { v: 'STICK_L_UP', label: '左摇杆↑' }, { v: 'STICK_L_DOWN', label: '左摇杆↓' },
  { v: 'STICK_L_LEFT', label: '左摇杆←' }, { v: 'STICK_L_RIGHT', label: '左摇杆→' },
  { v: 'STICK_R_UP', label: '右摇杆↑' }, { v: 'STICK_R_DOWN', label: '右摇杆↓' },
  { v: 'STICK_R_LEFT', label: '右摇杆←' }, { v: 'STICK_R_RIGHT', label: '右摇杆→' }
];

interface LayoutPos {
  label: string;
  x: number;
  y: number;
  w?: number;
  h?: number;
  s?: number;
  shown?: boolean;
  shape?: number;   // 0=默认 1=圆 2=圆角方 3=方
  icon?: number;    // 0=无 1..10
  color?: number;   // 底色索引（Controls.COLORS）
  outline?: number; // 描边倍率百分比 0..300，默认 100
  hold?: boolean;   // 点按切换（hold）
}
interface PadGeom {
  label: string;
  x: number;
  y: number;
  w: number;
  h: number;
}

// 着色器包扫描状态（native shaderPackStatus 的 JSON）。
interface ShaderScanStatus {
  running: boolean;
  phase: string;
  percent: number;
  rows: number;
  total: number;
  shaders: number;
  computes: number;
  skipped: number;
  bytes: number;
  error: string;
  skip_unsupported: number;
  skip_zstd: number;
  skip_trunc: number;
  skip_inflate: number;
  skip_open: number;
  skip_other: number;
  last_err: string;
}

// 已安装着色器包校验结果（native shaderPackInfo 的 JSON）。
interface ShaderPackInfo {
  valid: boolean;
  shaders: number;
  computes: number;
  warm: number;
  bytes: number;
  error: string;
}
// 声明式布局表：PadBtn 全部从这里取坐标（编辑器改这张表）。
// ---- 虚拟按键坐标：安卓 Controls.HOME 默认布局（非 layout1219 自定义预设）----
// 语义：x/y 是按键【中心点】占全屏宽高的比例（TouchPad.cx/cy = place.x*getWidth()）。
// 尺寸：radius(c)=系数*u*scale，u=getHeight()*size/100；L/R 绘制为 2r×0.9r 胶囊、ZL/ZR 为 2r×1.3r 扳机。
// 换算到 760×352 设计面（与安卓截图一致：L 左上、R 右上、ZL 左缘、ZR 右缘、−/+ 顶部、齿轮顶部中央）。
const PAD_GEOM: PadGeom[] = [
  { label: 'A', x: 688.8, y: 140.1, w: 43.65, h: 43.65 },
  { label: 'B', x: 643.2, y: 189.4, w: 43.65, h: 43.65 },
  { label: 'X', x: 643.2, y: 90.8, w: 43.65, h: 43.65 },
  { label: 'Y', x: 597.6, y: 140.1, w: 43.65, h: 43.65 },
  { label: 'L', x: 95.2, y: 23.3, w: 52.80, h: 23.76 },
  { label: 'R', x: 612.0, y: 23.3, w: 52.80, h: 23.76 },
  { label: 'ZL', x: 16.9, y: 60.2, w: 42.24, h: 27.46 },
  { label: 'ZR', x: 700.9, y: 60.2, w: 42.24, h: 27.46 },
  { label: '−', x: 304.4, y: 9.9, w: 29.57, h: 29.57 },
  { label: '+', x: 426.0, y: 9.9, w: 29.57, h: 29.57 },
  { label: 'L3', x: 19.4, y: 231.6, w: 29.57, h: 29.57 },
  { label: 'R3', x: 429.8, y: 302.0, w: 29.57, h: 29.57 },
  { label: '跑', x: 17.3, y: 159.1, w: 33.79, h: 33.79 },
  // 安卓 HOME 表补键：MOD=(0.34,0.07)；WIREBUG A/X/B=(0.8964,0.4571)/(0.8887,0.3139)/(0.8887,0.6000)
  // 半径 0.042u=14.78 → 29.57；WIREBUG 与 PALAMUTE 在安卓是覆盖游戏自绘 HUD 的透明区，这里同样只留命中框。
  { label: 'MOD', x: 243.6, y: 9.9, w: 29.57, h: 29.57 },
  { label: '翔A', x: 668.3, y: 147.9, w: 26, h: 26 },
  { label: '翔X', x: 662.4, y: 97.5, w: 26, h: 26 },
  { label: '翔B', x: 662.4, y: 198.2, w: 26, h: 26 },
  { label: '骑', x: 256.7, y: 159.1, w: 33.79, h: 33.79 },
  // 十字键：安卓 radius(DPAD)=0.13u=45.76 → 2r=91.52，中心 (0.26,0.79)*760x352=(197.6,278.1)
  { label: 'DPAD', x: 151.8, y: 232.3, w: 91.52, h: 91.52 }
];

// ---- Glyphs.java 调色板（ARGB；alpha 与安卓 plate()/inkColor() 的整数除法一致）----
const C_WINE_90: string = '#E54A1816';   // WINE 0xFF4A1816 * 9/10
const C_DEEP: string = '#FF281010';
const C_DEEP_70: string = '#B2281010';   // DEEP * 7/10（摇杆底盘）
const C_BRONZE: string = '#FFC49646';
const C_BRONZE_50: string = '#7FC49646'; // BRONZE / 2
const C_BRONZE_75: string = '#BFC49646'; // BRONZE * 3/4
const C_GOLD: string = '#FFE2B65C';

// 触控手势参数（对齐安卓 touch.patch 的 layout1219 默认值）

const WHEEL_RING: number = 210;       // 滑动轮盘半径 vp

interface ComboTarget {
  label: string;
  bit: number;
}
interface ComboDef {
  bits: number[];    // 输出位集合（NPAD 位号，存 'controles'/comboN 为逗号分隔位号）
  trigger: string;   // 触发键标签（A/B/X/Y/L/R/ZL/ZR 之一），'' = 未挂
}
// 组合键输出位候选（对齐安卓 Controls.BUTTONS/NAMES 前 16 项，位号同 NPAD_*：L3=LSTICK、R3=RSTICK）
const COMBO_TARGETS: ComboTarget[] = [
  { label: 'A', bit: NPAD_A }, { label: 'B', bit: NPAD_B }, { label: 'X', bit: NPAD_X }, { label: 'Y', bit: NPAD_Y },
  { label: 'L', bit: NPAD_L }, { label: 'R', bit: NPAD_R }, { label: 'ZL', bit: NPAD_ZL }, { label: 'ZR', bit: NPAD_ZR },
  { label: '＋', bit: NPAD_PLUS }, { label: '−', bit: NPAD_MINUS }, { label: 'L3', bit: NPAD_LSTICK }, { label: 'R3', bit: NPAD_RSTICK },
  { label: '↑', bit: NPAD_DUP }, { label: '↓', bit: NPAD_DDOWN }, { label: '←', bit: NPAD_DLEFT }, { label: '→', bit: NPAD_DRIGHT }
];
const COMBO_TRIGS: string[] = ['A', 'B', 'X', 'Y', 'L', 'R', 'ZL', 'ZR'];
const COMBO_IDX: number[] = [0, 1, 2, 3, 4, 5, 6, 7];
// 组合键页「当前栏」：v1 仅基础栏，自定义栏 1-20 后续版本实现。
// 模块设置：性能悬浮窗位置/字号（模块 performance_hud 读 hud_pos/hud_size）
const HUD_POS_VALUES: ChoiceVal[] = [
  { value: '0', label: '左上' }, { value: '1', label: '上中' }, { value: '2', label: '右上' },
  { value: '3', label: '左下' }, { value: '4', label: '下中' }, { value: '5', label: '右下' }];
const HUD_SIZE_VALUES: ChoiceVal[] = [{ value: '0', label: '小' }, { value: '1', label: '标准' }, { value: '2', label: '大' }];
const ITEM_BAR_MODE_VALUES: ChoiceVal[] = [{ value: '0', label: '右摇杆' }, { value: '1', label: '十字键' }];
// XTH 按键划动 (ButtonCamera): 超范围划动组合键 = RadiusCombo (default), 拖动转镜头 = CameraDrag, 关闭 = Disabled.
const BUTTON_DRAG_OPTS: ChoiceVal[] = [
  { value: '0', label: '超范围划动组合键' }, { value: '1', label: '拖动转镜头' }, { value: '2', label: '关闭' }
];
// XTH CameraTapL: tapping the blank screen presses L (centre camera).
const CAMERA_TAP_L_OPTS: ChoiceVal[] = [
  { value: '0', label: '关闭' }, { value: '1', label: '单击' }, { value: '2', label: '双击' }
];
// XTH 组合输入宽限时间 (ComboInputWindow): swipe-combo tolerance in ms.
const COMBO_WINDOW_OPTS: ChoiceVal[] = [
  { value: '250', label: '严格' }, { value: '300', label: '标准' }, { value: '400', label: '宽松' }
];
// XTH 触控按键显示/隐藏: Auto / On / Off.
const PAD_SHOW_OPTS: ChoiceVal[] = [
  { value: 'auto', label: '自动' }, { value: 'on', label: '显示' }, { value: 'off', label: '隐藏' }
];
const BUTTON_ICON_OPTS: ChoiceVal[] = [
  { value: '0', label: '图形' }, { value: '1', label: '字母' }
];
const COMBO_RING_OPTS: ChoiceVal[] = [
  { value: '1', label: '默认青蓝' }, { value: '0', label: '关闭' }
];
// HUD 调整（hud_adjustment）：part 序号与 Android RiseHudEditor.PARTS 一致（0 map,1 items,2 wirebug,3 scroll,4 radial,5 shortcut,6 ammo）
interface HudPartDef { idx: number; label: string; hx: number; hy: number; w: number; h: number; }
const HUD_PARTS: HudPartDef[] = [
  { idx: 0, label: '小地图', hx: 0.13, hy: 0.78, w: 0.18, h: 0.26 },
  { idx: 1, label: '道具袋', hx: 0.83, hy: 0.91, w: 0.08, h: 0.12 },
  { idx: 2, label: '翔虫', hx: 0.55, hy: 0.92, w: 0.06, h: 0.05 },
  { idx: 3, label: '武器卷轴', hx: 0.54, hy: 0.89, w: 0.22, h: 0.20 },
  { idx: 4, label: '轮盘', hx: 0.64, hy: 0.84, w: 0.12, h: 0.20 },
  { idx: 5, label: '快捷栏', hx: 0.55, hy: 0.66, w: 0.16, h: 0.14 },
  { idx: 6, label: '弹药', hx: 0.42, hy: 0.52, w: 0.16, h: 0.14 },
];

const COMBO_LANE_VALUES: ChoiceVal[] = [{ value: '0', label: '基础栏' }];
const ACTION_BAR_SLOTS: number = 21;
const ACTION_BAR_IDX: number[] = [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20];
// 控制器绑定（controller_bindings）：16 条独立物理绑定，存 'controles'/module_controller_bindings (JSON 数组)
interface CtlBinding { output: number; pad: number; key: number; }

interface SwipeKeyDef { key: string; label: string; }
interface SwipeBinding {
  src: string;   // control key the swipe starts on (runtime DEFS key)
  dir: number;   // 0 up, clockwise: 0 . 1 /. 2 -> 3 \ 4 down 5 /? 6 <- 7 up-left
  k1: string;    // first key pressed (runtime DEFS key)
  k2: string;    // second key pressed after lead ms ('none' = only k1)
  lead: number;  // ms before k2 joins
  hold: number;  // ms both held after k2 joins
  keep: boolean; // keep the base control pressed after the swipe
}
interface SwipeProfile { name: string; bindings: SwipeBinding[]; }

const SWIPE_KEYS: SwipeKeyDef[] = [
  { key: 'a', label: 'A' }, { key: 'x', label: 'X' }, { key: 'dodge', label: 'B' },
  { key: 'sheathe', label: 'Y' }, { key: 'zl', label: 'ZL' }, { key: 'zr', label: 'ZR' },
  { key: 'guard', label: 'R' }, { key: 'l', label: 'L' }, { key: 'menu', label: '+' },
  { key: 'minus', label: '-' }, { key: 'map', label: 'L3' }, { key: 'camup', label: 'R3' },
];
const SWIPE_TARGET_KEYS: SwipeKeyDef[] = [
  { key: 'none', label: '无' }, { key: 'a', label: 'A' }, { key: 'x', label: 'X' },
  { key: 'dodge', label: 'B' }, { key: 'sheathe', label: 'Y' }, { key: 'zl', label: 'ZL' },
  { key: 'zr', label: 'ZR' }, { key: 'guard', label: 'R' }, { key: 'l', label: 'L' },
  { key: 'menu', label: '+' }, { key: 'minus', label: '-' }, { key: 'map', label: 'L3' },
  { key: 'camup', label: 'R3' },
];
const SWIPE_DIRS: string[] = ['↑', '↗', '→', '↘', '↓', '↙', '←', '↖'];
const SWIPE_DIR_IDX: number[] = [0, 1, 2, 3, 4, 5, 6, 7];
const SWIPE_PRESETS: string[] = ['通用'];
const CTL_BINDING_SLOTS: number = 16;
const CTL_BINDING_TARGETS: ComboTarget[] = COMBO_TARGETS;
// 布局预设 20 槽（'controles'/layout_preset_<N>）。
const PRESET_SLOTS: number[] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19];

// 金手指文件（<gameDir>/mods/<MOD>/cheats/<name>.txt，关闭时文件名为 <name>.txt.off）
interface BlankTouch { x: number; y: number; t: number; moved: boolean; }
interface ItemBarTouchState { id: number; cx: number; cy: number; x: number; y: number; radius: number; joy: boolean; timer: number; }
// 快捷轮盘触摸（radial_item_touch）：按下显示中的快捷轮盘图标即接管该触点，松手按选中扇区发 L(+R3)
interface RadialTouch { id: number; phase: number; started: number; cx: number; cy: number; rx: number; ry: number; click: boolean; x: number; y: number; selected: boolean; released: boolean; }
interface QuestInfo { file: string; id: number; name: string; on: boolean; }
interface QuestPackInfo { dir: string; name: string; on: boolean; quests: QuestInfo[]; spawns: number; }

interface CheatFile {
  mod: string;   // 显示用 MOD 名（去掉停用前缀 #）
  dir: string;   // mods 下真实目录名（可能是 #xxx）
  file: string;  // 显示用文件名（不含 .off）
  off: boolean;
}

// ---- 最小 ZIP（store，不压缩）实现：zlib 不可用或调用失败时兜底 ----
// 只支持 store 解包；遇到 deflate 条目返回明确错误，由调用方提示格式不支持。
interface ZipEntryMeta {
  name: string;
  method: number;
  compSize: number;
  uncompSize: number;
  dataOffset: number;
}

const ZIP_CHUNK: number = 1 << 20;

function zipUtf8(s: string): Uint8Array {
  return new util.TextEncoder().encodeInto(s);
}

function zipDecode(b: Uint8Array): string {
  return new util.TextDecoder().decodeToString(b);
}

function zipU16(v: number): number[] {
  return [v & 0xFF, (v >>> 8) & 0xFF];
}

function zipU32(v: number): number[] {
  return [v & 0xFF, (v >>> 8) & 0xFF, (v >>> 16) & 0xFF, (v >>> 24) & 0xFF];
}

function zipPush(head: number[], tail: number[]): void {
  for (let i = 0; i < tail.length; i++) head.push(tail[i]);
}

function zipWriteBytes(fd: number, bytes: number[]): void {
  const ab: ArrayBuffer = new ArrayBuffer(bytes.length);
  const u8: Uint8Array = new Uint8Array(ab);
  for (let i = 0; i < bytes.length; i++) u8[i] = bytes[i];
  fs.writeSync(fd, ab);
}

function zipCrcUpdate(crc: number, data: Uint8Array, len: number): number {
  let c: number = crc;
  for (let i = 0; i < len; i++) {
    c = c ^ data[i];
    for (let j = 0; j < 8; j++) {
      if ((c & 1) === 1) c = (c >>> 1) ^ 0xEDB88320;
      else c = c >>> 1;
    }
  }
  return c >>> 0;
}

function zipFileCrc(path: string): number {
  let crc: number = 0xFFFFFFFF;
  const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
  try {
    const buf: ArrayBuffer = new ArrayBuffer(ZIP_CHUNK);
    while (true) {
      const n: number = fs.readSync(f.fd, buf);
      if (n <= 0) break;
      crc = zipCrcUpdate(crc, new Uint8Array(buf), n);
    }
  } finally {
    fs.closeSync(f.fd);
  }
  return (crc ^ 0xFFFFFFFF) >>> 0;
}

function zipWriteFileData(fd: number, path: string): void {
  const src: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
  try {
    const buf: ArrayBuffer = new ArrayBuffer(ZIP_CHUNK);
    while (true) {
      const n: number = fs.readSync(src.fd, buf);
      if (n <= 0) break;
      const out: ArrayBuffer = new ArrayBuffer(n);
      new Uint8Array(out).set(new Uint8Array(buf).subarray(0, n));
      fs.writeSync(fd, out);
    }
  } finally {
    fs.closeSync(src.fd);
  }
}

function zipReadFile(path: string): Uint8Array {
  const st = fs.statSync(path);
  const size: number = st.size;
  const out: Uint8Array = new Uint8Array(size);
  const f: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
  let off: number = 0;
  try {
    const buf: ArrayBuffer = new ArrayBuffer(ZIP_CHUNK);
    while (off < size) {
      const want: number = Math.min(ZIP_CHUNK, size - off);
      const n: number = fs.readSync(f.fd, buf, { length: want });
      if (n <= 0) break;
      out.set(new Uint8Array(buf).subarray(0, n), off);
      off += n;
    }
  } finally {
    fs.closeSync(f.fd);
  }
  return out;
}

// 把 srcDir 顶层文件打成 store ZIP（不压缩），返回文件数。
function zipWriteStore(srcDir: string, outPath: string): number {
  const names: string[] = fs.listFileSync(srcDir);
  const files: string[] = [];
  for (const n of names) {
    const p: string = srcDir + '/' + n;
    try {
      if (fs.statSync(p).isFile()) files.push(n);
    } catch (e) { /* skip */ }
  }
  if (files.length === 0) throw new Error('源目录没有可打包文件: ' + srcDir);
  files.sort();
  const fd: fs.File = fs.openSync(outPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    const central: number[] = [];
    let offset: number = 0;
    let count: number = 0;
    for (const name of files) {
      const p: string = srcDir + '/' + name;
      const size: number = fs.statSync(p).size;
      const crc: number = zipFileCrc(p);
      const nameBytes: Uint8Array = zipUtf8(name);
      const head: number[] = [];
      zipPush(head, zipU32(0x04034B50));
      zipPush(head, zipU16(20));
      zipPush(head, zipU16(0x0800));
      zipPush(head, zipU16(0));
      zipPush(head, zipU16(0));
      zipPush(head, zipU16(0));
      zipPush(head, zipU32(crc));
      zipPush(head, zipU32(size));
      zipPush(head, zipU32(size));
      zipPush(head, zipU16(nameBytes.length));
      zipPush(head, zipU16(0));
      for (let i = 0; i < nameBytes.length; i++) head.push(nameBytes[i]);
      zipWriteBytes(fd.fd, head);
      zipWriteFileData(fd.fd, p);
      const rec: number[] = [];
      zipPush(rec, zipU32(0x02014B50));
      zipPush(rec, zipU16(20));
      zipPush(rec, zipU16(20));
      zipPush(rec, zipU16(0x0800));
      zipPush(rec, zipU16(0));
      zipPush(rec, zipU16(0));
      zipPush(rec, zipU16(0));
      zipPush(rec, zipU32(crc));
      zipPush(rec, zipU32(size));
      zipPush(rec, zipU32(size));
      zipPush(rec, zipU16(nameBytes.length));
      zipPush(rec, zipU16(0));
      zipPush(rec, zipU16(0));
      zipPush(rec, zipU16(0));
      zipPush(rec, zipU16(0));
      zipPush(rec, zipU32(0));
      zipPush(rec, zipU32(offset));
      for (let i = 0; i < nameBytes.length; i++) rec.push(nameBytes[i]);
      zipPush(central, rec);
      offset += 30 + nameBytes.length + size;
      count++;
    }
    const cdOffset: number = offset;
    zipWriteBytes(fd.fd, central);
    const end: number[] = [];
    zipPush(end, zipU32(0x06054B50));
    zipPush(end, zipU16(0));
    zipPush(end, zipU16(0));
    zipPush(end, zipU16(count));
    zipPush(end, zipU16(count));
    zipPush(end, zipU32(central.length));
    zipPush(end, zipU32(cdOffset));
    zipPush(end, zipU16(0));
    zipWriteBytes(fd.fd, end);
    return count;
  } finally {
    fs.closeSync(fd.fd);
  }
}

function zipParseEntries(buf: Uint8Array): ZipEntryMeta[] {
  const len: number = buf.length;
  if (len < 22) throw new Error('不是有效的 ZIP（文件过小）');
  const dv: DataView = new DataView(buf.buffer);
  let eocd: number = -1;
  const first: number = Math.max(0, len - 65557);
  for (let i = len - 22; i >= first; i--) {
    if (dv.getUint32(i, true) === 0x06054B50) { eocd = i; break; }
  }
  if (eocd < 0) throw new Error('不是有效的 ZIP（缺少 EOCD）');
  const count: number = dv.getUint16(eocd + 10, true);
  const cdOff: number = dv.getUint32(eocd + 16, true);
  const out: ZipEntryMeta[] = [];
  let p: number = cdOff;
  for (let i = 0; i < count; i++) {
    if (p + 46 > len) throw new Error('ZIP 中央目录越界');
    if (dv.getUint32(p, true) !== 0x02014B50) throw new Error('ZIP 中央目录损坏');
    const method: number = dv.getUint16(p + 10, true);
    const comp: number = dv.getUint32(p + 20, true);
    const uncomp: number = dv.getUint32(p + 24, true);
    const nameLen: number = dv.getUint16(p + 28, true);
    const extraLen: number = dv.getUint16(p + 30, true);
    const commentLen: number = dv.getUint16(p + 32, true);
    const localOff: number = dv.getUint32(p + 42, true);
    if (p + 46 + nameLen > len) throw new Error('ZIP 文件名越界');
    const name: string = zipDecode(buf.subarray(p + 46, p + 46 + nameLen));
    if (localOff + 30 > len) throw new Error('ZIP 本地头越界');
    if (dv.getUint32(localOff, true) !== 0x04034B50) throw new Error('ZIP 本地头损坏');
    const lNameLen: number = dv.getUint16(localOff + 26, true);
    const lExtraLen: number = dv.getUint16(localOff + 28, true);
    const dataOffset: number = localOff + 30 + lNameLen + lExtraLen;
    if (dataOffset + comp > len) throw new Error('ZIP 数据越界');
    out.push({ name: name, method: method, compSize: comp, uncompSize: uncomp, dataOffset: dataOffset });
    p += 46 + nameLen + extraLen + commentLen;
  }
  return out;
}

// store ZIP 解包；flatten=true 时只取 basename（存档导入），否则保留相对目录（MOD 导入）。
function zipExtractStore(zipPath: string, destDir: string, flatten: boolean): number {
  const buf: Uint8Array = zipReadFile(zipPath);
  const entries: ZipEntryMeta[] = zipParseEntries(buf);
  let written: number = 0;
  for (const e of entries) {
    const name: string = e.name.split('\\').join('/');
    if (name.length === 0 || name.endsWith('/')) continue;
    if (e.method !== 0) throw new Error('ZIP 条目使用 deflate 压缩，当前环境不支持该格式');
    const parts: string[] = name.split('/');
    const safe: string[] = [];
    for (const part of parts) {
      if (part.length === 0 || part === '.') continue;
      if (part === '..') throw new Error('ZIP 包含非法路径: ' + e.name);
      safe.push(part);
    }
    if (safe.length === 0) continue;
    let dst: string;
    if (flatten) {
      dst = destDir + '/' + safe[safe.length - 1];
    } else {
      let cur: string = destDir;
      for (let i = 0; i < safe.length - 1; i++) {
        cur += '/' + safe[i];
        fs.mkdirSync(cur, true);
      }
      dst = cur + '/' + safe[safe.length - 1];
    }
    const data: Uint8Array = buf.subarray(e.dataOffset, e.dataOffset + e.compSize);
    const ab: ArrayBuffer = new ArrayBuffer(data.length);
    new Uint8Array(ab).set(data);
    const f: fs.File = fs.openSync(dst, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, ab);
    } finally {
      fs.closeSync(f.fd);
    }
    written++;
  }
  if (written === 0) throw new Error('ZIP 内没有文件');
  return written;
}

@Entry
@Component
struct Index {
  @State private surfaceId: string = 'not-created';
  @State private status: string = 'idle';
  @State private playing: boolean = false;
  private startedSid: string = '';
  @State private gameDir: string = '';
  @State private cfgDir: string = '';
  private gameUri: string = '';
  private cfgUri: string = '';
  private xc: XComponentController = new XComponentController();
  private ctx: common.UIAbilityContext | null = null;
  private busy: boolean = false;
  // Hidden TextInput bridge for nn::swkbd (NnsdkText/ask_text).
  private textTimer: number = -1;
  private kbdReplay: boolean = false;
  @State private textEntry: boolean = false;
  @State private typedName: string = '';

  // ---- 设置面板（对齐安卓版设置菜单：实时写 mhr.ini，runtime 每秒轮询生效）----
  @State private showSettings: boolean = false;
  @State private menuScale: number = 80;  // 安卓 SettingsMenu scale（menu/escala，60-130，默认 80）
  @State private menuLanguage: string = 'zh';  // 'menu'/language，仅记录偏好（不实现 UI 翻译）
  // 性能 HUD 位置/字号（写 mhr.ini: hud_x/hud_y/hud_scale，重启 runtime 生效）
  @State private hudX: number = 0;
  @State private hudY: number = 0;
  @State private hudScale: number = 100;
  @State private settingsSection: number = 11;
  @State private appVersion: string = '';   // 从 bundleInfo 读，见 aboutToAppear
  @State private flagItems: FlagItem[] = [];   // 全部开关与单选候选（数据驱动渲染）
  @State private iniRev: number = 0;            // 每次写 ini 自增：让依赖 ini 值的设置行（@Builder）刷新
  @State private warmText: string = '';
  @State private shaderCacheInfo: string = '';
  @State private gameDirStatus: string = '';
  // 启动器（对齐 SetupActivity 的扫描→展示→着色器准备→启动流程）
  @State private scanLines: string = '';      // 游戏目录扫描摘要（多行）
  @State private exefsMainMb: string = '';    // exefs/main 大小（MB 文本）
  @State private hasNpdm: boolean = false;    // exefs/main.npdm 是否存在
  @State private romfsItemCount: number = 0;  // romfs 顶层项数
  @State private aocItemCount: number = 0;    // aoc 子目录（DLC）数
  @State private gameVersionText: string = ''; // 由 ExeFS main 的 NSO build ID 识别（如 US 16.0.1）
  // 启动器阶段着色器准备（对齐安卓 ShaderPackBuildDialog/GameShaderPackBuilder）：
  // native 扫描游戏 RomFS/DLC 的 PAK 生成 rise_shaders.pack，可中断续做。
  @State private shaderDlg: boolean = false;
  @State private shaderPhase: string = 'idle';  // idle|index|scan|commit|done|failed|cancelled|ready
  @State private shaderPct: number = 0;
  @State private shaderRows: number = 0;
  @State private shaderTotalRows: number = 0;
  @State private shaderCount: number = 0;
  @State private shaderComputes: number = 0;
  @State private shaderSkipped: number = 0;
  @State private shaderErr: string = '';
  @State private shaderPackSummary: string = '';
  @State private shaderAuto: boolean = false;   // 从「进入游戏」触发：完成/跳过后自动进入
  @State private shaderStandalone: boolean = false;  // 从设置页发起：完成后只关闭对话框，不进入游戏
  private shaderTimer: number = -1;
  // 游戏内着色器预热进度（runtime shader_warmup 模块写 <cfg>/shader_warmup.status）
  @State private warmupDlg: boolean = false;
  @State private warmupRunId: string = '';
  @State private warmupTotal: number = 0;
  @State private warmupDone: number = 0;
  @State private warmupFailed: number = 0;
  @State private warmupState: string = '';
  @State private warmupReason: string = '';
  private warmupTick: number = 0;
  private warmupBgAt: number = 0;   // 「进入游戏，后台继续」点击时刻：短暂忽略旧 status，避免对话框闪回
  // ---- 多人 / MOD / 存档 ----
  @State private hubKey: string = '';
  @State private hubPort: string = '';
  @State private hubServers: string[] = [];
  @State private hubHosts: string[] = [];
  @State private newServer: string = '';
  @State private newHost: string = '';
  @State private modNames: string[] = [];
  @State private cheatFiles: CheatFile[] = [];
  @State private modMsg: string = '';
  @State private saveFiles: string[] = [];
  @State private saveSizes: string[] = [];
  @State private backups: string[] = [];
  @State private saveMsg: string = '';
  @State private steamIdText: string = '';   // mhr.ini steam_id（Switch↔Steam 存档转换的账户）
  @State private shaderPackMsg: string = '';
  @State private debugMsg: string = '';
  @State private portMsg: string = '';    // 「复制 port 文件」结果
  @State private modUiOpacity: number = 94;   // mhr.ini mod_ui_opacity (30-100, MOD UI 窗口透明度)
  @State private modUiHotkey: string = '';     // mhr.ini mod_ui_hotkey（Android 键码用 + 连接，空=默认 L3+R3）
  @State private questPacks: QuestPackInfo[] = [];
  @State private questMsg: string = '';
  @State private questsOpen: boolean = false;
  @State private questPackName: string = '';
  @State private restoreArmed: string = '';
  @State private restoreAllArmed: boolean = false;  // 恢复默认设置的两段确认
  @State private helpKey: string = '';              // 当前展开帮助文本的开关 key
  // 设置面板里正在展开选项的那一行（'' = 都收起）。整行点击是展开/收起，不再循环切换。
  @State private openRow: string = '';
  // 高级选项默认收起：191 项一屏铺满根本找不到东西。常用项常驻，其余收在开关后面。
  @State private advOpen: boolean = false;
  // ---- 调试：驱动环境变量 / 性能日志（'controles' store）----
  @State private envKeys: string[] = [];            // 'controles'/env_keys：已添加的 env 变量名（换行分隔）
  @State private envName: string = '';
  @State private envValue: string = '';
  @State private perfCsvOn: boolean = false;
  @State private hudOpacity: number = 100;   // performance_hud 的 hud_opacity (0-100)        // 'controles'/perf_csv，默认关
  @State private perfPresetMsg: string = '';         // 性能预设应用后的提示文本
  // ---- 窗口与触控偏好 ----
  @State private winCutout: boolean = false;
  @State private winBars: boolean = false;
  @State private padOpacity: number = 70;
  @State private padScale: number = 100;
  @State private padDead: number = 8;
  @State private showPad: boolean = true;          // 'controles'/tactil（安卓 touchOn），默认开
  // 触控层：'runtime' = libnnsdk 的 ImGui overlay（移植自 MHGU-XX 的 touch.cpp，默认）；
  // 'arkui' = 原来的 Canvas 层（回退，运行时没有 overlay 时自动用它）。
  @State private padLayer: string = 'runtime';
  @State private androidBackSettings: boolean = false;  // 'controles'/android_back_settings
  @State private stickTapOn: boolean = true;       // 'controles'/toque_stick，轻点摇杆触发 L3/R3
  @State private floatingStickOn: boolean = false; // 'controles'/floating_left_stick，左下空白按下处浮动左摇杆
  @State private floatCx: number = 0;              // 浮动左摇杆中心（屏幕 vp）
  @State private floatCy: number = 0;
  @State private floatStickVisible: boolean = false;
  @State private autoZr: boolean = false;          // 'controles'/auto_zr（v1 仅存档）
  @State private autoRunOn: boolean = false;       // 'controles'/auto_run_enabled（模块 auto_run）
  @State private loadingControlsOn: boolean = false; // 已取消：加载动画不再隐藏触控
  @State private questTouchAOn: boolean = true;     // 'controles'/module_quest_touch_a
  @State private itemBarSwipeMode: string = '0';    // 'controles'/item_bar_touch_mode 0=右摇杆 1=十字键
  @State private itemBarTapUse: boolean = true;     // 'controles'/item_bar_touch_tap_use
  @State private sceneLayoutOn: boolean = false;    // 'controles'/module_scene_layout
  @State private hudAdjustOpen: boolean = false;
  @State private activeActionBar: number = 0;              // 当前动作栏 0..20（action_bars 模块）
  @State private actionBarNames: string[] = [];            // 各栏自定义名（空=默认）
  @State private ctlBindings: CtlBinding[] = [];            // 控制器绑定 16 条
  @State private wheelEnabled: boolean[] = [false, false, false];   // A/X/ZR 轮盘开关
  @State private wheelCombo: number[][] = [[0,0,0,0],[0,0,0,0],[0,0,0,0]]; // 每主键 上右下左 对应的组合槽 1..8（0=空）
  private wheelOpenMain: number = -1;
  private wheelBranchBits: number[] = [];
  private wheelBranchX: number = 0;
  private wheelBranchY: number = 0;


  private quickQuestOn: boolean = false;
  private quickQuestDone: boolean = false;
  private quickQuestNext: number = 0;
  private hudPartPos: number[] = new Array<number>(14).fill(0);   // [x0,y0,x1,y1,...] 每 part 的屏幕归一化位置（0=默认）

  private autoRunPressed: boolean = false;          // 自动奔跑当前是否按住 R
  @State private wireLead: number = 70;            // 'controles'/wireLead，0-180ms
  @State private sprintDistance: number = 160;     // 'controles'/sprintDistance，110-240%
  @State private cancelRadius: number = 24;        // 'controles'/cancelRadius，15-40%
  @State private showDpad: boolean = true;
  @State private dpadDirs: number = 0;   // 十字键按下的臂位：bit0 上 1 下 2 左 3 右
  @State private mapValues: string[] = [];
  // ---- 实体手柄偏好（'controles' store）----
  @State private padDeadzone: number = 12;   // zona_mando，0-40%
  @State private trigger: number = 35;       // gatillo，10-90%
  @State private rightAxes: string = '';     // stick_derecho：''=按手柄识别，1=Z/RZ，2=RX/RY
  @State private hideOnPad: boolean = true;  // hide_on_pad，默认开
  @State private editLayout: boolean = false;
  @State private padGridOn: boolean = false;      // 编辑态网格
  @State private padSel: number = -1;             // 编辑态选中的 Ctl 枚举值（-1 = 无）
  @State private editHint: string = '';           // 编辑工具栏下方提示（安卓 hint）
  @State private editStyleOpen: boolean = false;
  private editDx: number = 0;                     // 拖动：触点 → 控件中心的偏移
  private editDy: number = 0;
  private editActive: boolean = false;            // 当前触点是否在拖控件
  @State private layoutPos: LayoutPos[] = [];
  @State private presetOpen: boolean = false;
  @State private presetSaved: boolean[] = [false, false, false, false, false, false, false, false, false, false,
    false, false, false, false, false, false, false, false, false, false];
  @State private layoutMsg: string = '';
  // ---- 手势：单指冲刺 / 滑动轮盘 / ZL 引线（对齐安卓 TouchPad）----
  @State private sprintOn: boolean = true;
  @State private runLockOn: boolean = true;
  @State private wheelSlideOn: boolean = true;
  @State private wireOn: boolean = false;
  @State private swipeProfiles: SwipeProfile[] = [];
  @State private swipeProfile: number = 0;
  @State private swSrc: string = 'a';
  @State private swDir: number = 0;
  @State private swK1: string = 'zl';
  @State private swK2: string = 'a';
  @State private swLead: number = 70;
  @State private swHold: number = 100;
  @State private swKeep: boolean = false;
  @State private swMsg: string = '';
  @State private vibLevel: number = 2;   // 按键震动反馈：0 关 1 弱 2 中 3 强（安卓默认 2）
  // ---- 游戏震动桥（对齐安卓 RiseGameRumbleModule：16ms 轮询 nativeRead 驱动手机马达）----
  @State private gameRumbleOn: boolean = false;     // 'controles'/game_rumble，默认关
  @State private gameRumbleStrength: number = 100;  // 'controles'/game_rumble_strength，50-200%
  // ---- 陀螺仪桥（对齐安卓 RiseGyroMotionModule：传感器样本喂 motionSample）----
  @State private gyroOn: boolean = false;           // 'controles'/gyro，默认关
  @State private gyroSensitivity: number = 100;     // 'controles'/gyro_sens，100-1000%
  @State private gyroDeadzone: number = 20;         // 'controles'/gyro_dead，0-100
  @State private gyroSmoothing: number = 50;        // 'controles'/gyro_smooth，0-100
  @State private gyroNote: string = '';             // 无陀螺仪等提示（开关自动回退时显示）
  // ---- 组合键（安卓 Controls.COMBO 简化版：触发键按下时叠加按下组合位集合）----
  @State private combos: ComboDef[] = [
    { bits: [], trigger: '' }, { bits: [], trigger: '' }, { bits: [], trigger: '' }, { bits: [], trigger: '' },
    { bits: [], trigger: '' }, { bits: [], trigger: '' }, { bits: [], trigger: '' }, { bits: [], trigger: '' }
  ];
  @State private comboOpen: number = -1;  // 展开编辑的组合索引，-1 全收起
  @State private sprintLocked: boolean = false;
  // ---- MOD 界面（Lua 脚本）/ Lua · TDB 报告：同一浮层，mode 区分子面板 ----
  @State private modUiOpen: boolean = false;
  @State private modUiMode: string = 'scripts'; // 'scripts' 脚本列表 | 'report' Lua/TDB 报告
  @State private luaScriptList: string[] = [];
  @State private luaErrorList: string[] = [];
  @State private luaReportText: string = '';
  @State private luaUnavailable: boolean = false;
  @State private wheelOpen: boolean = false;
  @State private wheelSector: number = -1;
  private sprint: boolean = false;
  private sprintArmed: boolean = false;
  private wheelReady: boolean = false;
  private wheelSelecting: boolean = false;
  private wheelCancelled: boolean = false;
  private wheelWX: number = 0;
  private wheelWY: number = 0;
  private wheelX0: number = 0;
  private wheelY0: number = 0;
  private wheelLX: number = 0;
  private wheelLY: number = 0;
  private wheelTimer: number = -1;
  private stickTapEligible: boolean = false;  // 本次左摇杆触摸未移动 → 抬手触发 L3
  private stickTapX: number = 0;
  private stickTapY: number = 0;
  private stickTapTimer: number = -1;
  private r3TapTimer: number = -1;
  // ---- 滑动镜头（对齐安卓 TouchPad.cameraSwipe：右半屏空白拖动转镜头）----
  @State private cameraSwipeOn: boolean = true;
  @State private touchButtonDrag: string = '0';   // XTH 按键划动 mode (mhr.ini touch_button_drag)
  @State private cameraTapL: string = '1';        // XTH 点击屏幕触发 L 切视角 (camera_tap_l)
  @State private leftEdgeOn: boolean = true;      // XTH 左侧滑按键 L
  @State private rightEdgeOn: boolean = true;     // XTH 右侧滑按键 R
  @State private comboWindow: string = '300';      // XTH 组合输入宽限时间 (touch_combo_window)
  @State private padShowMode: string = 'auto';     // XTH 触控按键显示/隐藏: auto / on / off
  @State private buttonIcons: string = '0';        // XTH 触控按键图标: 图形 / 字母 (touch_button_icons)
  @State private comboRing: string = '1';          // XTH 超范围划动蓝圈样式: 默认青蓝 / 关闭 (touch_combo_ring)
  @State private comboSimultaneous: boolean = false; // XTH 组合键同时输入 (touch_combo_simultaneous)  // 'controles'/camera_swipe，默认开
  @State private swipeSpeed: number = 100;   // 'controles'/swipe_speed（25-500%，默认 100）
  @State private slideSwitchOn: boolean = true;  // 'controles'/slide（按键滑动切换）
  private slideDst: string = '';   // 滑动切换后的当前按键标签（''=仍为原键）
  private surfW: number = 0;                     // XComponent 宽高（vp），onAreaChange 更新
  private surfH: number = 0;
  private winW: number = 0;                      // 屏幕逻辑宽（vp，横屏口径）——手柄坐标基准
  private winH: number = 0;                      // 屏幕逻辑高（vp）
  // Canvas 版虚拟按键（逐行移植 Glyphs.java）：一支画笔 + 现成的 context
  private padCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private padGlyphs: PadGlyphs = new PadGlyphs();
  // true: 用 Canvas 版绘制（与安卓 Glyphs.java 逐行对齐）；false: 旧的 arkui Path 版。
  // 两者并存便于真机对比，确认后把旧版删掉。
  @State private padUseCanvas: boolean = true;
  // 运行时 overlay（libnnsdk 的 ImGui 层）是否接管绘制与命中：探一次，没有就退回 ArkUI 层。
  private padRuntimeProbed: boolean = false;
  // @State: build() runs before the first frame, so a plain field would keep it false forever and the ArkUI layer
  // would stay mounted under the runtime one (both were on screen).
  @State private padRuntimeOn: boolean = false;
  private padVisPushed: boolean = true;   // 上次推给运行时 overlay 的可见性
  private touchIniSynced: boolean = false; // touch_* 只在游戏启动（g_data_dir 就绪）后写过一次
  // The runtime overlay only answers once libnnsdk.so is dlopen'd (inside MHRiseRunOnce), which is after
  // aboutToAppear. Poll a handful of times after launch instead of once at startup.
  private touchLayerTimer: number = -1;
  private devStatsTick: number = 0;  // pad-loop frames since the last battery/thermal poll (120 = ~2 s)
  private touchLayerTries: number = 0;
  private watchTouchLayer(): void {
    if (this.touchLayerTimer >= 0) clearInterval(this.touchLayerTimer);
    this.touchLayerTries = 0;
    this.touchLayerTimer = setInterval(() => {
      this.touchLayerTries++;
      this.padRuntime();  // flips padRuntimeOn (@State) -> build() drops the ArkUI layer
      if (this.padRuntimeOn || this.touchLayerTries >= 40) {  // ~20 s: plenty for the loader
        clearInterval(this.touchLayerTimer);
        this.touchLayerTimer = -1;
      }
    }, 500);
  }

  private padRuntime(): boolean {
    // libnnsdk.so is only dlopen'd once the game starts, so the very first probe (aboutToAppear) always fails and
    // the answer only becomes true later. Keep asking until it answers yes: a one-shot flag pinned "arkui" forever
    // and both layers stayed on screen.
    if (!this.padRuntimeOn && this.padLayer === 'runtime') {
      const support: boolean = this.padRuntimeSupport();
      if (support) {
        this.padRuntimeOn = true;  // @State: the rebuild unmounts the ArkUI layer
        this.pushPadVisible(true);
        hilog.info(0x4D485249, 'MHRisePad', 'touch layer: runtime');
      } else if (!this.padRuntimeProbed) {
        this.padRuntimeProbed = true;  // logged once, so the log is not flooded while the game loads
        hilog.info(0x4D485249, 'MHRisePad', 'touch layer: probing (runtime not loaded yet)');
      }
    } else if (this.padLayer !== 'runtime' && !this.padRuntimeProbed) {
      this.padRuntimeProbed = true;
      hilog.info(0x4D485249, 'MHRisePad', 'touch layer: arkui (padLayer=%{public}s)', this.padLayer);
    }
    return this.padRuntimeOn;
  }
  // 这个 runtime 是否带 ImGui overlay：nnsdk_touch_finger 解析到才有，NAPI 侧用 touchOverlay('support') 报告。
  private padRuntimeSupport(): boolean {
    try { return mhrise.touchOverlay('support') === 1; } catch (e) { return false; }
  }
  private padDiagDone: boolean = false;
  // ---- Canvas 版触屏命中（对应安卓 TouchPad 的 finders/ownerIds）----
  // 触点 id → 已认领的 Ctl（抬手按它释放）。val 是 Ctl 的枚举值。
  private padTouchCtl: Map<number, number> = new Map<number, number>();
  // 左摇杆触摸：圆心跟 Android 一样固定在控件中心，位移 = 触点 - 中心
  private stickTouchCx: number = 0;
  private stickTouchCy: number = 0;
  // 按住 L/R 滑动出的道具轮盘（安卓 slide_switch）
  private padWheelOpen: boolean = false;
  private padWheelLeft: boolean = true;
  private padWheelX0: number = 0;
  private padWheelY0: number = 0;
  // 翔虫组合键（Controls.wirebug）：安卓由可选模块开关，这里给个默认开的配置
  @State private wirebugControlsOn: boolean = true;
  // 自动 ZR（连发）：安卓 AUTO_ZR 常亮状态，这里保留字段供 padActive/绘制使用
  @State private autoZrOn: boolean = false;
  // Canvas 组件自己的尺寸（vp）：在 onAreaChange 里量，绘制与命中判定共用这两个值
  private padCvW: number = 0;
  private padCvH: number = 0;
  private padSizeW: number = 0;
  private padSizeH: number = 0;
  // 逐帧重画（安卓 onDraw + invalidate 的等价物）
  private padSync: displaySync.DisplaySync | undefined = undefined;
  private padLoop: number = -1;
  private camFingers: Map<number, CameraFinger> = new Map<number, CameraFinger>();
  private camRx: number = 0;                     // 平滑右摇杆（屏幕系，y 向下为正；setStick 前取反）
  private camRy: number = 0;
  private camStopTimer: number = -1;             // 70ms 无滑动 → 右摇杆回中（安卓 cameraStop）
  private camTapTimer: number = -1;              // CameraTapL L pulse
  private lastCamTapAt: number = 0;              // double-tap window
  private edgeFingers: Map<number, EdgeFinger> = new Map<number, EdgeFinger>();
  private wireTimers: number[] = [];  // 'done/total' while the runtime warms pipelines
  // ---- 游戏震动 / 陀螺仪桥运行时字段（见 rumbleSync / gyroSync）----
  private rumbleTimer: number = -1;        // 16ms 游戏震动轮询定时器
  private lastGameVib: number = 0;         // 上次游戏震动时刻（触屏微震 50ms 去重基准）
  private gyroActive: boolean = false;     // sensor.on(GYROSCOPE) 已挂
  private pageVisible: boolean = true;     // onPageHide 置 false：后台停震动/传感器

  aboutToAppear(): void {
    this.ctx = getContext(this) as common.UIAbilityContext;
    // 版本号（设置页标题旁显示）：装的是哪一版一眼能看到。
    try {
      const info = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      if (info && info.versionName) this.appVersion = info.versionName;
    } catch (eV) { /* 取不到就不显示 */ }
    // 手柄以整块屏幕为基准（安卓 TouchPad 铺满全屏）。XComponent 的 surface 实测只有屏幕的 90%，
    // 用它换算会让按键整体缩小并偏移，所以单独取 display 的逻辑尺寸。
    try {
      const d: display.Display = display.getDefaultDisplaySync();
      const wVp: number = d.width / d.densityPixels;
      const hVp: number = d.height / d.densityPixels;
      this.winW = Math.max(wVp, hVp);
      this.winH = Math.min(wVp, hVp);
      hilog.info(0x4D485249, 'MHRiseShell', 'DISPLAY px=%{public}d x %{public}d density=%{public}f vp=%{public}f x %{public}f',
        d.width, d.height, d.densityPixels, this.winW, this.winH);
    } catch (e) { /* display unavailable */ }
    // Which touch layer this runtime has: the NAPI module knows, and @State settles it before the game starts.
    this.padRuntime();
    // 安卓对齐：HUD 面板语言跟随系统语言（安卓读 persist.sys.locale），runtime 的 spanish()
    // 在 OHOS 读 NIER_LANG；mods 目录也按安卓语义设成 <数据目录>/mods（lua_data/fs.cpp 读 NIER_MODS）。
    try {
      const lang: string = i18n.System.getSystemLanguage();
      const mapped: string = lang.startsWith('es') ? 'es' : (lang.startsWith('zh') ? 'zh' : 'en');
      mhrise.setEnv('NIER_LANG', mapped);
    } catch (e) { mhrise.setEnv('NIER_LANG', 'en'); }
    try {
      mhrise.setEnv('NIER_MODS', this.cfgDir + '/mods');
      if (!fs.accessSync(this.cfgDir + '/mods')) fs.mkdirSync(this.cfgDir + '/mods', true);
    } catch (e) { /* cfg not ready yet */ }
    // Create the game-data tree in our own filesDir so hdc -b can push into it
    // (hdc cannot create intermediate directories). startRuntime uses this as root.
    try {
      const root = this.ctx.filesDir + '/mhrise';
      // The RomFS's own subfolders are listed too: hdc -b (the shell user) may not create folders inside the sandbox,
      // so the app has to make every folder the game data goes into before a push.
      for (const sub of ['', '/exefs', '/romfs', '/aoc', '/romfs/natives', '/romfs/natives/NSW',
                         '/romfs/nsw_sys', '/romfs/nsw_sys/customizedDictionary']) {
        const dir = root + sub;
        if (!fs.accessSync(dir)) fs.mkdirSync(dir, true);
      }
      const cfgRoot = this.ctx.filesDir + '/config';
      if (!fs.accessSync(cfgRoot)) fs.mkdirSync(cfgRoot, true);
      this.cfgDir = cfgRoot;
      let bytes: number = 0;
      const names: string[] = fs.listFileSync(cfgRoot);
      for (const n of names) {
        if (n.startsWith('pipelines')) {
          try { bytes += fs.statSync(cfgRoot + '/' + n).size; } catch (e1) { /* gone */ }
        }
      }
      this.shaderCacheInfo = bytes > 0
        ? (bytes / 1048576).toFixed(1) + ' MB · 启动后台预热'
        : '暂无，游玩时自动记录';
    } catch (e) { /* ignore */ }
    void this.bootstrap();
    void this.loadMenuScale();
    void this.loadWindowPrefs();
    void this.loadPadPrefs();
    void this.loadSwipeProfiles();
    void this.loadLayout();
    void this.loadPresetFlags();
    // Poll native for a pending text request; mount a 1x1 focused TextInput when asked.
    this.textTimer = setInterval(() => {
      try {
        const active: number = mhrise.isTextInput();
        if (active === 1 && !this.textEntry) {
          this.textEntry = true;
          let seed: string = '';
          try { seed = mhrise.currentText(); } catch (e0) { seed = ''; }
          this.typedName = seed;
        } else if (active === 0 && this.textEntry) {
          this.textEntry = false;
          this.typedName = '';
        }
        // Shader warm-up progress: the runtime writes <cfg>/shader_warm_status
        // ("done total finished") atomically while it pre-builds pipelines.
        if (this.cfgDir.length > 0) {
          try {
            const raw: string = fs.readTextSync(this.cfgDir + '/shader_warm_status');
            const parts: string[] = raw.trim().split(' ');
            if (parts.length >= 3 && parts[2] === '0' && Number(parts[1]) > 0) {
              this.warmText = '预热着色器 ' + parts[0] + '/' + parts[1] + ' · 后台进行中';
            } else if (this.warmText.length > 0) {
              this.warmText = '';
            }
          } catch (e2) {
            if (this.warmText.length > 0) this.warmText = '';
          }
        }
        // 游戏内着色器预热进度（每 ~500ms 读一次 <cfg>/shader_warmup.status）
        this.warmupTick++;
        if (this.warmupTick >= 5) {
          this.warmupTick = 0;
          if (this.playing) this.pollWarmupStatus();
          else if (this.warmupDlg) this.warmupDlg = false;
        }
      } catch (e) { /* native not loaded yet */ }
    }, 100);
  }

  aboutToDisappear(): void {
    try { mhrise.diagSummary('leaving'); } catch (eDs) { /* no probe */ }
    if (this.textTimer >= 0) { clearInterval(this.textTimer); this.textTimer = -1; }
    if (this.stateTimer >= 0) { clearInterval(this.stateTimer); this.stateTimer = -1; }
    this.closeShaderTimer();
    this.pageVisible = false;
    this.rumbleSync();
    void this.gyroSync();
  }

  onPageShow(): void {
    this.pageVisible = true;
    this.rumbleSync();
    void this.gyroSync();
  }

  onPageHide(): void {
    // 退到后台：停震动轮询并停马达 / 停传感器（安卓前台才震的语义）。
    this.pageVisible = false;
    this.rumbleSync();
    void this.gyroSync();
  }

  private err(e: Error): string {
    return e.message;
  }

  private async bootstrap(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null) return;
    try {
      const pref = await preferences.getPreferences(ctx, PREF_STORE);
      const gDir = await pref.get(K_GAME_DIR, '') as string;
      const gUri = await pref.get(K_GAME_URI, '') as string;
      const cDir = await pref.get(K_CFG_DIR, '') as string;
      const cUri = await pref.get(K_CFG_URI, '') as string;
      if (gDir.length > 0) { this.gameDir = gDir; this.checkGameDir(); }
      if (gUri.length > 0) this.gameUri = gUri;
      // Xth order: activate the persisted grant FIRST, then run the write probe.
      // (Probing before activate: after a restart the permission is not active
      // yet -> probe fails -> we wrongly "fall back" to sandbox config and
      // overwrite the saved cfg_dir/cfg_uri, so the setting never persists.)
      if (cUri.length > 0) {
        this.cfgUri = cUri;
        await this.activateGrant(cUri, true);
      }
      if (cDir.length > 0) {
        this.cfgDir = cDir;
        let writable: boolean = true;
        try {
          const probe: string = cDir + '/.mhrise_write_probe';
          const f: fs.File = fs.openSync(probe, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          fs.writeSync(f.fd, 'ok');
          fs.closeSync(f.fd);
          fs.unlinkSync(probe);
        } catch (e) { writable = false; }
        if (!writable && !cDir.startsWith(ctx.filesDir)) {
          this.cfgDir = ctx.filesDir + '/config';
          this.cfgUri = '';  // stale grant for the unwritable folder
          await this.savePref();  // persist the fallback so it stops reappearing
          this.status = 'saved config folder is not writable, using sandbox config';
        }
      }
      this.refreshShaderCacheInfo();
      // 夜间/测试静音：沙盒里放一个 audio_mute 文件，就把数据目录 mhr.ini 写成 no_audio=1
      // （只静音本应用音频流，不动系统音量）。运行中改 ini 也会被 LiveFlag 每秒读到。
      try {
        const mute: boolean = fs.accessSync(ctx.filesDir + '/audio_mute');
        const iniPath: string = this.cfgDir + '/mhr.ini';
        let text: string = '';
        try { if (fs.accessSync(iniPath)) text = fs.readTextSync(iniPath); } catch (e1) { /* new file */ }
        const lines: string[] = text.length > 0 ? text.split('\n') : [];
        const out: string[] = [];
        let found: boolean = false;
        for (const ln of lines) {
          if (ln.trim().startsWith('no_audio')) {
            if (mute) { out.push('no_audio = 1'); }
            found = true;
          } else if (ln.length > 0) {
            out.push(ln);
          }
        }
        if (mute && !found) out.push('no_audio = 1');
        const f: fs.File = fs.openSync(iniPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        fs.writeSync(f.fd, out.join('\n') + '\n');
        fs.closeSync(f.fd);
        hilog.info(0x4D485249, 'MHRiseShell', 'audio mute=%{public}s ini=%{public}s', mute ? 'on' : 'off', iniPath);
      } catch (e0) { /* ignore */ }

      if (gUri.length > 0) {
        const alive = await this.grantAlive(gUri);
        if (!alive) this.status = 'game folder authorization expired, please reselect';
      }
      if (this.gameDir.length > 0) {
        this.status += (this.status.length > 0 ? ' | ' : '') + 'game: ' + this.gameDir + ' config: ' + this.cfgDir;
      }
      hilog.info(0x4D485249, 'MHRiseShell', 'restored game=%{public}s cfg=%{public}s', this.gameDir, this.cfgDir);
    } catch (e) {
      hilog.warn(0x4D485249, 'MHRiseShell', 'bootstrap failed: %{public}s', this.err(e));
    }
  }

  private async savePref(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null) return;
    try {
      const pref = await preferences.getPreferences(ctx, PREF_STORE);
      await pref.put(K_GAME_DIR, this.gameDir);
      await pref.put(K_GAME_URI, this.gameUri);
      await pref.put(K_CFG_DIR, this.cfgDir);
      await pref.put(K_CFG_URI, this.cfgUri);
      await pref.flush();
    } catch (e) {
      hilog.warn(0x4D485249, 'MHRiseShell', 'savePref failed: %{public}s', this.err(e));
    }
  }

  private mode(write: boolean): fileShare.OperationMode {
    return write
      ? (fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE)
      : fileShare.OperationMode.READ_MODE;
  }

  private async activateGrant(uri: string, write: boolean): Promise<void> {
    const pol: fileShare.PolicyInfo[] = [{ uri: uri, operationMode: this.mode(write) }];
    try { await fileShare.activatePermission(pol); } catch (e) { /* persisted grant may still work */ }
  }

  private async grantAlive(uri: string): Promise<boolean> {
    if (uri.length === 0) return false;
    const pol: fileShare.PolicyInfo[] = [{ uri: uri, operationMode: this.mode(false) }];
    try {
      const st = await fileShare.checkPersistentPermission(pol) as boolean[];
      if (st.length > 0 && st[0]) {
        await this.activateGrant(uri, false);
        return true;
      }
    } catch (e) { /* ignore */ }
    return false;
  }

  // Hidden TextInput reports the WHOLE buffer; forward only the delta to native
  // (insert = new tail, delete = backspaces, rewrite = clear + retype).
  private onKbdChange(v: string): void {
    const prev: string = this.typedName;
    if (v === prev) return;
    try {
      if (this.kbdReplay) { this.typedName = v; return; }
      if (v.length > prev.length && v.startsWith(prev)) {
        mhrise.textInput(v.substring(prev.length), 0);
      } else if (v.length < prev.length && prev.startsWith(v)) {
        for (let i: number = 0; i < prev.length - v.length; i++) mhrise.textInput('', 2);
      } else if (v.length > 0) {
        this.kbdReplay = true;
        for (let i: number = 0; i < prev.length; i++) mhrise.textInput('', 2);
        mhrise.textInput(v, 0);
        this.kbdReplay = false;
      } else {
        for (let i: number = 0; i < prev.length; i++) mhrise.textInput('', 2);
      }
    } catch (e) { hilog.warn(0x4D485249, 'MHRiseShell', 'kbd forward failed: %{public}s', this.err(e)); }
    this.typedName = v;
  }

  private onKbdSubmit(): void {
    try { mhrise.textInput('', 1); } catch (e) { /* ignore */ }
    try { this.typedName = mhrise.currentText(); } catch (e0) { /* ignore */ }
  }

  // dirKind=true selects the game folder (exefs/romfs/aoc, read-only);
  // dirKind=false selects the config folder (saves/settings, read-write) and probes writability.
  private async pick(dirKind: boolean): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null || this.busy) return;
    this.busy = true;
    try {
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FOLDER;
      const uris = await new picker.DocumentViewPicker(ctx).select(opt);
      if (uris.length === 0) {
        this.status = 'pick cancelled';
        return;
      }
      const uri = uris[0];
      let mapped: string = '';
      try { mapped = new fileUri.FileUri(uri).path; } catch (e0) { /* ignore */ }
      if (mapped.length === 0) {
        this.status = 'cannot resolve folder path';
        return;
      }
      const policies: fileShare.PolicyInfo[] = [{ uri: uri, operationMode: this.mode(!dirKind) }];
      try {
        await fileShare.persistPermission(policies);
        await fileShare.activatePermission(policies);
      } catch (e) {
        hilog.warn(0x4D485249, 'MHRiseShell', 'persist grant failed: %{public}s', this.err(e));
        await this.activateGrant(uri, !dirKind);
      }
      if (dirKind) {
        this.gameDir = mapped;
        this.gameUri = uri;
        this.checkGameDir();
        this.status = 'game dir: ' + mapped;
      } else {
        let writable: boolean = false;
        try {
          const probe: string = mapped + '/.mhrise_write_probe';
          const f: fs.File = fs.openSync(probe, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          fs.writeSync(f.fd, 'ok');
          fs.closeSync(f.fd);
          fs.unlinkSync(probe);
          writable = true;
        } catch (e0) { /* ignore */ }
        if (!writable) {
          this.status = 'config folder is not writable: ' + mapped;
          return;
        }
        this.cfgDir = mapped;
        this.cfgUri = uri;
        this.status = 'config dir: ' + mapped;
        this.refreshShaderCacheInfo();
      }
      await this.savePref();
      hilog.info(0x4D485249, 'MHRiseShell', 'folder selected: %{public}s', mapped);
    } catch (e) {
      this.status = 'pick failed: ' + this.err(e);
      hilog.error(0x4D485249, 'MHRiseShell', 'pick failed: %{public}s', this.err(e));
    } finally {
      this.busy = false;
    }
  }

  // Map a hardware key to an NpadButton bit. Arrow keys / Enter / Space cover the
  // minimal navigation set; the full gamepad mapping is TODO (GameControllerKit).
  // OHOS KeyCode values (@ohos.multimodalInput.keyCode).
  private keyToNpad(keyCode: number): number {
    switch (keyCode) {
      case 2054: return NPAD_A;       // KEYCODE_ENTER -> A (confirm)
      case 2050: return NPAD_A;       // KEYCODE_SPACE -> A
      case 2070: return NPAD_B;       // KEYCODE_ESCAPE -> B (back)
      case 2012: return NPAD_DUP;     // KEYCODE_DPAD_UP
      case 2013: return NPAD_DDOWN;   // KEYCODE_DPAD_DOWN
      case 2014: return NPAD_DLEFT;   // KEYCODE_DPAD_LEFT
      case 2015: return NPAD_DRIGHT;  // KEYCODE_DPAD_RIGHT
      case 2301: return NPAD_A;       // KEYCODE_BUTTON_A
      case 2302: return NPAD_B;       // KEYCODE_BUTTON_B
      case 2304: return NPAD_X;       // KEYCODE_BUTTON_X
      case 2305: return NPAD_Y;       // KEYCODE_BUTTON_Y
      case 2311: return NPAD_MINUS;   // KEYCODE_BUTTON_SELECT
      case 2312: return NPAD_PLUS;    // KEYCODE_BUTTON_START
      default: return -1;
    }
  }

  // Extract surface id + pixel size, then start the native loader (Xth-style:
  // the launcher page is replaced by a fullscreen XComponent first, then start).
  private onSurface(): void {
    if (!this.playing) return;
    try {
      const sid = this.xc.getXComponentSurfaceId();
      if (sid.length === 0) return;
      if (sid === this.startedSid) return;   // onLoad + onAreaChange both fire
      const rect = this.xc.getXComponentSurfaceRect();
      const w = rect.surfaceWidth;
      const h = rect.surfaceHeight;
      if (w <= 0 || h <= 0) return;
      this.startedSid = sid;
      this.surfaceId = sid;
      mhrise.setSurface(sid);
      hilog.info(0x4D485249, 'MHRiseShell', 'onSurface sid=%{public}s %{public}dx%{public}d',
        sid, w, h);
      this.status = 'starting | ' + w + 'x' + h;
      mhrise.startRuntime(this.gameDir, sid, this.cfgDir)
        .then((rc: number) => { this.status = 'rc=' + rc; })
        .catch((e: Error) => { this.status = 'error: ' + e.message; });
    } catch (e) {
      this.status = 'surface error: ' + this.err(e);
    }
  }

  private enterGame(): void {
    if (this.ctx === null) return;
    if (this.gameDir.length === 0 || !fs.accessSync(this.gameDir + '/exefs')) {
      this.status = 'game folder invalid: missing exefs/';
      return;
    }
    // 安卓 beforeLaunch：没有有效着色器包时在启动器阶段先准备（可「跳过并启动」）。
    if (this.beforeLaunchShader()) return;
    this.doEnterGame();
  }

  private doEnterGame(): void {
    if (this.ctx === null) return;
    if (this.gameDir.length === 0 || !fs.accessSync(this.gameDir + '/exefs')) {
      this.status = 'game folder invalid: missing exefs/';
      return;
    }
    this.startedSid = '';
    this.status = 'loading...';
    this.playing = true;   // -> Stack swaps Launcher for fullscreen XComponent -> onSurface()
    this.startPadLoop();   // 触屏按键逐帧重画（对应安卓 onDraw + invalidate）
    this.watchTouchLayer();  // 运行时 overlay 只有在 libnnsdk 加载后才探得到，见 padRuntime()
    // PC 资源 MOD 的 patch 槽按导入顺序重排（ModPakSlots.prepareForLaunch）。
    try {
      const romfs: string = this.gameDir + '/romfs';
      let hasRomfs: boolean = false;
      try { hasRomfs = fs.statSync(romfs).isDirectory(); } catch (eR0) { hasRomfs = false; }
      if (hasRomfs) {
        const moved: number = ModPakSlots.prepareForLaunch(this.modsDir(), romfs);
        if (moved > 0) this.status = 'PC MOD patch 槽已重排 ' + moved + ' 个';
      }
    } catch (eSL) { /* no managed mods: nothing to renumber */ }
    // 告诉鸿蒙游戏服务这是什么应用、要什么规格（设备无 libgame_performance 时内部直接返回）。
    try { mhrise.gperfInit('com.mhrise.relink.ohos', '0.1.1'); } catch (eGP) { /* 库不存在 */ }
    this.loadHudAdjust();
    this.loadQuickQuest();
    this.rumbleSync();     // 游戏震动 / 陀螺仪桥随进入游戏启动（开启时）
    void this.gyroSync();
    if (this.stateTimer < 0) this.stateTimer = setInterval(() => this.stateTick(), 250);
  }

  // ---- Virtual gamepad overlay (touch -> NnsdkInput buttons/sticks) ----
  // Left/right virtual sticks (x,y in -1..1); stick index 0=left, 1=right.
  @State private leftStickDown: boolean = false;
  @State private stickX: number = 0;
  @State private stickY: number = 0;
  private stickRadius: number = 52.8;   // HOME LSTICK r=0.15*352≈52.8
  private stickCenterX: number = 91;   // HOME LSTICK 中心 (0.12*760, 0.46*352)
  private stickCenterY: number = 162;

  private updateStick(dx: number, dy: number): void {
    const r = this.stickRadius;
    let x = dx / r; let y = dy / r;
    const len = Math.sqrt(x * x + y * y);
    if (len > 1) { x /= len; y /= len; }
    // Dead zone (setup section, 0-30%): rescale so the edge keeps reaching 1.0.
    const dz = this.padDead / 100;
    if (len > 0 && len < dz) {
      this.stickX = 0; this.stickY = 0;
      try { mhrise.setStick(0, 0, 0); } catch (e) { /* ignore */ }
      return;
    }
    const span = 1 - dz;
    this.stickX = Math.abs(x) > 0 ? (Math.abs(x) - dz * (Math.abs(x) / (len > 0 ? len : 1))) / span * (x < 0 ? -1 : 1) : 0;
    this.stickY = Math.abs(y) > 0 ? (Math.abs(y) - dz * (Math.abs(y) / (len > 0 ? len : 1))) / span * (y < 0 ? -1 : 1) : 0;
    if (this.stickX > 1) this.stickX = 1; else if (this.stickX < -1) this.stickX = -1;
    if (this.stickY > 1) this.stickY = 1; else if (this.stickY < -1) this.stickY = -1;
    // 游戏侧 Y 正方向朝上（host.h），屏幕 Y 朝下：发送取反。
    try { mhrise.setStick(0, this.stickX, -this.stickY); } catch (e) { /* ignore */ }
    // 单指冲刺（TouchPad sprint）：前推过阈值进入，回程 68% 或横偏退出；
    // runLock：推满且几乎纯向前时武装，抬手后锁跑。
    if (this.sprintOn) {
      const travel = (-y) * 0.8;
      const th = this.sprintDistance / 100;
      const next = this.sprint
        ? (travel >= th * 0.68 && Math.abs(x) < -y * 1.75)
        : (travel >= th && Math.abs(x) < -y * 0.80);
      this.sprintArmed = this.runLockOn && next && travel >= th + 0.5 && Math.abs(x) < -y * 0.40;
      if (next !== this.sprint) {
        this.sprint = next;
        if (this.sprint) this.pressQuiet(NPAD_R); else this.release(NPAD_R);
      }
    }
    // 自动奔跑（模块 auto_run）：前推超过 30% 按 R，回到 20% 以下松开
    if (this.autoRunOn) {
      const push = -y;
      if (!this.autoRunPressed && push > 0.30) {
        this.autoRunPressed = true;
        this.pressQuiet(NPAD_R);
      } else if (this.autoRunPressed && push < 0.20) {
        this.autoRunPressed = false;
        this.release(NPAD_R);
      }
    }
  }

  // 轻点摇杆（未移动超过 8vp）触发 L3：按下 70ms 后松开。
  private tapLeftStick(): void {
    if (this.stickTapTimer >= 0) clearTimeout(this.stickTapTimer);
    this.press(NPAD_LSTICK);
    this.stickTapTimer = setTimeout(() => {
      this.release(NPAD_LSTICK);
      this.stickTapTimer = -1;
    }, 70);
  }

  // 右下角 R3 触控区轻点触发 R3（与左摇杆 L3 同款 70ms 脉冲）。
  private tapRightStick(): void {
    if (this.r3TapTimer >= 0) clearTimeout(this.r3TapTimer);
    this.press(NPAD_RSTICK);
    this.r3TapTimer = setTimeout(() => {
      this.release(NPAD_RSTICK);
      this.r3TapTimer = -1;
    }, 70);
  }

  // 浮动左摇杆捕获区：屏幕左下 x<40%、y>55%（vp）。
  private floatZoneY(): number {
    return (this.surfH > 0 ? this.surfH : 352) * 0.55;
  }

  private floatZoneW(): number {
    return (this.surfW > 0 ? this.surfW : 760) * 0.40;
  }

  private floatZoneH(): number {
    return (this.surfH > 0 ? this.surfH : 352) * 0.45;
  }

  private stickPosX(): number {
    return (this.floatingStickOn && this.floatStickVisible ? this.floatCx : this.stickCenterX) - this.stickRadius;
  }

  private stickPosY(): number {
    return (this.floatingStickOn && this.floatStickVisible ? this.floatCy : this.stickCenterY) - this.stickRadius;
  }

  private onFloatStickTouch(e: TouchEvent): void {
    const t = e.touches[0];
    if (t === undefined) return;
    if (e.type === TouchType.Down) {
      this.floatCx = t.x;
      this.floatCy = t.y + this.floatZoneY();
      this.floatStickVisible = true;
      this.leftStickDown = true;
      this.stickTapEligible = this.stickTapOn;
      this.stickTapX = t.x;
      this.stickTapY = t.y;
      if (this.sprintLocked) this.sprintLocked = false;
      this.updateStick(0, 0);
    } else if (e.type === TouchType.Move && this.floatStickVisible) {
      if (this.stickTapEligible && Math.hypot(t.x - this.stickTapX, t.y - this.stickTapY) > 8) {
        this.stickTapEligible = false;
      }
      this.updateStick(t.x - this.floatCx, t.y + this.floatZoneY() - this.floatCy);
    } else if (e.type === TouchType.Up) {
      const tap: boolean = this.stickTapEligible && this.stickTapOn;
      this.stickTapEligible = false;
      this.releaseStick();
      this.floatStickVisible = false;
      if (tap) this.tapLeftStick();
    } else if (e.type === TouchType.Cancel) {
      this.stickTapEligible = false;
      this.releaseStick();
      this.floatStickVisible = false;
    }
  }

  private releaseStick(): void {
    this.leftStickDown = false;
    // 抬手：runLock 武装过则锁定前推（游戏继续收到前推），下一次触摸摇杆解除。
    if (this.sprint) { this.sprint = false; this.release(NPAD_R); }
    if (this.autoRunPressed) { this.autoRunPressed = false; this.release(NPAD_R); }
    this.sprintLocked = this.runLockOn && this.sprintArmed;
    this.sprintArmed = false;
    this.stickX = 0; this.stickY = 0;
    try { mhrise.setStick(0, 0, this.sprintLocked ? 1 : 0); } catch (e) { /* ignore */ }
  }

  // ---- 滑动道具轮盘（按住 L 滑动，抬手朝扇区给右摇杆脉冲）----
  private beginWheel(e: TouchEvent): void {
    if (!this.wheelSlideOn) return;
    const g = this.padGeom('L');
    this.wheelLX = this.padX('L', g.x) + g.w / 2;
    this.wheelLY = this.padY('L', g.y) + g.h / 2;
    this.wheelX0 = e.touches[0].x;
    this.wheelY0 = e.touches[0].y;
    this.wheelCancelled = false;
    this.wheelSector = -1;
    this.wheelWX = 0; this.wheelWY = 0;
    this.wheelOpen = true;
    this.wheelSelecting = false;
    this.wheelReady = false;
    this.wheelTimer = setTimeout(() => { this.wheelReady = true; }, 65);
  }

  private aimWheel(px: number, py: number): void {
    if (!this.wheelOpen || this.wheelCancelled) return;
    if (Math.hypot(px - this.wheelLX, py - this.wheelLY) > WHEEL_RING) {
      // 出圈：取消（安卓同款，视为误触，L 抬起）
      this.wheelCancelled = true;
      this.wheelSector = -1; this.wheelWX = 0; this.wheelWY = 0;
      this.wheelOpen = false; this.wheelReady = false; this.wheelSelecting = false;
      return;
    }
    if (Math.hypot(px - this.wheelX0, py - this.wheelY0) < this.cancelRadius) return;
    const dx = px - this.wheelLX, dy = py - this.wheelLY;
    const d = Math.hypot(dx, dy);
    if (d < WHEEL_RING * 0.16) return;
    const step = Math.PI / 4;
    const next = Math.round(Math.atan2(dy, dx) / step) & 7;
    if (next === this.wheelSector) return;
    this.wheelSector = next;
    this.wheelSelecting = true;
    this.wheelWX = Math.cos(step * next);
    this.wheelWY = Math.sin(step * next);
  }

  private endWheel(): void {
    if (!this.wheelOpen) return;
    if (this.wheelCancelled || (!this.wheelSelecting && !this.wheelReady)) { this.stopWheel(); return; }
    if (this.wheelSelecting && this.wheelReady) {
      // 提交：右摇杆朝所选扇区倾斜一个脉冲（游戏 Y 向上，取反）
      try { mhrise.setStick(1, this.wheelWX, -this.wheelWY); } catch (e) { /* ignore */ }
      this.wheelTimer = setTimeout(() => {
        try { mhrise.setStick(1, 0, 0); } catch (e0) { /* ignore */ }
        this.stopWheel();
      }, 180);
    } else {
      // 未选中即中点确认：保持片刻后关闭
      this.wheelTimer = setTimeout(() => { this.stopWheel(); }, 95);
    }
  }

  private stopWheel(): void {
    if (this.wheelTimer >= 0) { clearTimeout(this.wheelTimer); this.wheelTimer = -1; }
    this.wheelOpen = false;
    this.wheelReady = false;
    this.wheelSelecting = false;
    this.wheelSector = -1;
    this.wheelWX = 0; this.wheelWY = 0;
  }

  // ---- ZL 引线组合（一键组合技）：按下先出 ZL，WIRE_LEAD 后补上本键，抬手后按最短时长收尾 ----
  private beginWire(label: string, bit: number): void {
    try { mhrise.setButton(NPAD_ZL, true); } catch (e) { /* ignore */ }
    const t1 = setTimeout(() => { try { mhrise.setButton(bit, true); } catch (e0) { /* ignore */ } }, this.wireLead);
    const t2 = setTimeout(() => { try { mhrise.setButton(bit, false); } catch (e1) { /* ignore */ } }, this.wireLead + 100);
    const t3 = setTimeout(() => { try { mhrise.setButton(NPAD_ZL, false); } catch (e2) { /* ignore */ } }, this.wireLead + 145);
    this.wireTimers.push(t1, t2, t3);
  }

  // 触点落在哪个虚拟按键上（含布局编辑后的位置覆盖；摇杆不算）。
  private hitPad(px: number, py: number, skip: string): string {
    for (const g of PAD_GEOM) {
      if (g.label === skip || g.label === '跑' || g.label === 'DPAD') continue;
      const x = this.padX(g.label, g.x);
      const y = this.padY(g.label, g.y);
      const cx = x + g.w / 2;
      const cy = y + g.h / 2;
      const r = Math.max(g.w, g.h) / 2 + 6;
      if (Math.abs(px - cx) <= r && Math.abs(py - cy) <= r) return g.label;
    }
    return '';
  }

  private padGeom(label: string): PadGeom {
    for (const g of PAD_GEOM) {
      if (g.label === label) return g;
    }
    return { label: label, x: 0, y: 0, w: 44, h: 44 };
  }

  private press(bit: number): void {
    try { mhrise.setButton(bit, true); } catch (e) { /* ignore */ }
    // 游戏震动优先：本轮已由游戏震动驱动（50ms 内）时跳过触屏微震，避免两路重叠。
    if (this.vibLevel > 0 && Date.now() - this.lastGameVib >= 50) {
      try { vibrator.startVibration({ type: 'time', duration: VIB_MS[this.vibLevel] }, { id: 0, usage: 'touch' }); } catch (e) { /* ignore */ }
    }
  }
  // 手势触发的按键（单指冲刺自动按 R）不震动。
  private pressQuiet(bit: number): void {
    try { mhrise.setButton(bit, true); } catch (e) { /* ignore */ }
  }
  private release(bit: number): void {
    try { mhrise.setButton(bit, false); } catch (e) { /* ignore */ }
  }

  // ---- 组合键（安卓 Controls.combo 简化版）----
  // 触发键 label 绑定的全部组合位并集（多个组合挂同一触发键时合并、去重）。
  private wheelComboLabel(w: number, d: number): string {
    const slot: number = this.wheelCombo[w][d];
    if (slot < 1) return '无';
    const bits: number[] = this.combos[slot - 1].bits;
    if (bits.length === 0) return '空';
    const names: string[] = [];
    for (const t of COMBO_TARGETS) {
      if (bits.indexOf(t.bit) >= 0) names.push(t.label);
    }
    return names.length > 0 ? names.join('+') : '空';
  }

  private wheelMainIndex(label: string): number {
    if (label === 'A') return 0;
    if (label === 'X') return 1;
    if (label === 'ZR') return 2;
    return -1;
  }

  private wheelAssignedSlot(slot: number): boolean {
    for (let w = 0; w < 3; w++) {
      if (!this.wheelEnabled[w]) continue;
      for (let d = 0; d < 4; d++) {
        if (this.wheelCombo[w][d] === slot + 1) return true;
      }
    }
    return false;
  }

  private comboBitsFor(label: string): number[] {
    const out: number[] = [];
    for (const c of this.combos) {
      if (c.trigger === label) {
        for (const b of c.bits) {
          if (out.indexOf(b) < 0) out.push(b);
        }
      }
    }
    return out;
  }
  // 'controles'/comboN（"8,0" 这类逗号分隔位号）→ 位数组；越界/非数字忽略。
  private parseBits(s: string): number[] {
    const out: number[] = [];
    for (const p of s.split(',')) {
      const b: number = Number(p);
      if (p.length > 0 && !Number.isNaN(b) && b >= 0 && b <= 15) out.push(b);
    }
    return out;
  }
  // 整元素替换（@State 数组元素属性不触发刷新）。
  private comboToggleBit(i: number, bit: number): void {
    const bits: number[] = this.combos[i].bits.slice();
    const at: number = bits.indexOf(bit);
    if (at >= 0) { bits.splice(at, 1); } else { bits.push(bit); }
    this.combos[i] = { bits: bits, trigger: this.combos[i].trigger };
    this.padPref('combo' + i, bits.join(','));
  }
  private comboSetTrig(i: number, t: string): void {
    this.combos[i] = { bits: this.combos[i].bits, trigger: t };
    this.padPref('combo_trig' + i, t);
  }
  // 摘要按 COMBO_TARGETS 顺序展示，如 "ZL+A"；未配置显示占位。
  // 动作栏名（action_bars：最多 24 字符，空=默认「基础栏 / 自定义栏 N」）
  actionBarLabel(i: number): string {
    const n: string = this.actionBarNames[i] || '';
    if (n.length > 0) return n.substring(0, 24);
    return i === 0 ? '基础栏' : ('自定义栏 ' + i);
  }

  private setActionBarName(i: number, name: string): void {
    const arr: string[] = this.actionBarNames.slice();
    while (arr.length < ACTION_BAR_SLOTS) arr.push('');
    arr[i] = name.substring(0, 24);
    this.actionBarNames = arr;
    this.padPref('action_bar_names', JSON.stringify(arr));
  }

  private async switchActionBar(i: number): Promise<void> {
    if (this.ctx === null) { this.activeActionBar = i; return; }
    if (i === this.activeActionBar) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      // 保存当前栏（0 = 基础栏沿用旧键 layout / comboN）
      const cur: number = this.activeActionBar;
      const layoutKey: string = cur === 0 ? 'layout' : ('layout_bar_' + cur);
      await store.put(layoutKey, this.layoutJson());
      for (let k = 0; k < 8; k++) {
        const ck: string = cur === 0 ? ('combo' + k) : ('combo_bar_' + cur + '_' + k);
        await store.put(ck, this.combos[k].bits.join(','));
        const tk: string = cur === 0 ? ('combo_trig' + k) : ('combo_trig_bar_' + cur + '_' + k);
        await store.put(tk, this.combos[k].trigger);
      }
      await store.flush();
      // 载入目标栏
      const tLayoutKey: string = i === 0 ? 'layout' : ('layout_bar_' + i);
      const raw: string = await store.get(tLayoutKey, '') as string;
      this.layoutPos = raw.length > 0 ? this.parseLayout(raw) : [];
      for (let k = 0; k < 8; k++) {
        const ck: string = i === 0 ? ('combo' + k) : ('combo_bar_' + i + '_' + k);
        const tk: string = i === 0 ? ('combo_trig' + k) : ('combo_trig_bar_' + i + '_' + k);
        const bs: string = await store.get(ck, '') as string;
        const tg: string = await store.get(tk, '') as string;
        this.combos[k] = { bits: this.parseBits(bs), trigger: tg };
      }
      this.activeActionBar = i;
      await store.put('action_bar_active', '' + i);
      await store.flush();
    } catch (e) {
      this.activeActionBar = i;
    }
  }

  // 控制器绑定（16 条）存取
  private ensureBindings(): CtlBinding[] {
    const out: CtlBinding[] = [];
    for (let i = 0; i < CTL_BINDING_SLOTS; i++) {
      const b: CtlBinding | undefined = this.ctlBindings[i];
      out.push(b === undefined ? { output: 0, pad: 0, key: 0 } : { output: b.output, pad: b.pad, key: b.key });
    }
    return out;
  }

  private bindingOutLabel(slot: number): string {
    const b: CtlBinding | undefined = this.ctlBindings[slot];
    if (b === undefined || b.output === 0) return '无';
    for (const t of COMBO_TARGETS) {
      if (t.bit === b.output) return t.label;
    }
    return '#' + b.output;
  }

  private cycleBindingOutput(slot: number): void {
    const arr: CtlBinding[] = this.ensureBindings();
    const cur: number = arr[slot].output;
    let at: number = 0;
    for (let i = 0; i < COMBO_TARGETS.length; i++) {
      if (COMBO_TARGETS[i].bit === cur) { at = (i + 1) % COMBO_TARGETS.length; break; }
    }
    arr[slot].output = COMBO_TARGETS[at].bit;
    this.saveBindings(arr);
  }

  private saveBindings(arr: CtlBinding[]): void {
    this.ctlBindings = arr;
    this.padPref('module_controller_bindings', JSON.stringify(arr));
  }

  private setBindingPad(slot: number, mask: number): void {
    const arr: CtlBinding[] = this.ensureBindings();
    for (let i = 0; i < arr.length; i++) {
      if (i !== slot && arr[i].pad === mask && mask !== 0) arr[i].pad = 0;
    }
    arr[slot].pad = mask;
    this.saveBindings(arr);
  }

  private setBindingOutput(slot: number, mask: number): void {
    const arr: CtlBinding[] = this.ensureBindings();
    arr[slot].output = mask;
    this.saveBindings(arr);
  }

  private clearBinding(slot: number): void {
    const arr: CtlBinding[] = this.ensureBindings();
    arr[slot] = { output: 0, pad: 0, key: 0 };
    this.saveBindings(arr);
  }

  // 导出触控偏好 XML（controls_export）：把当前触控设置写成 XML 到数据目录。
  private exportControlsXml(): void {
    const ctx = this.ctx;
    if (ctx === null) return;
    if (this.cfgDir.length === 0) { this.padPref('msg', 'no cfg'); return; }
    try {
      const stamp: string = this.stampNow();
      const lines: string[] = [];
      lines.push('<?xml version="1.0" encoding="utf-8"?>');
      lines.push('<map>');
      lines.push('  <boolean name="touch_on" value="' + (this.showPad ? 'true' : 'false') + '" />');
      lines.push('  <int name="opacity" value="' + this.padOpacity + '" />');
      lines.push('  <int name="size" value="' + this.padScale + '" />');
      lines.push('  <int name="deadzone" value="' + this.padDead + '" />');
      lines.push('  <int name="vibration" value="' + this.vibLevel + '" />');
      lines.push('  <boolean name="slide" value="' + (this.slideSwitchOn ? 'true' : 'false') + '" />');
      lines.push('  <boolean name="show_dpad" value="' + (this.showDpad ? 'true' : 'false') + '" />');
      lines.push('  <boolean name="camera_swipe" value="' + (this.cameraSwipeOn ? 'true' : 'false') + '" />');
      lines.push('  <boolean name="auto_run_enabled" value="' + (this.autoRunOn ? 'true' : 'false') + '" />');
      lines.push('  <boolean name="module_loading_controls" value="' + (this.loadingControlsOn ? 'true' : 'false') + '" />');
      lines.push('  <boolean name="module_quest_touch_a" value="' + (this.questTouchAOn ? 'true' : 'false') + '" />');
      lines.push('  <boolean name="module_scene_layout" value="' + (this.sceneLayoutOn ? 'true' : 'false') + '" />');
      lines.push('  <int name="action_bar_active" value="' + this.activeActionBar + '" />');
      lines.push('</map>');
      const path: string = this.cfgDir + '/controles_export_' + stamp + '.xml';
      this.writeLines(path, lines);
      this.padPref('last_xml', path);
    } catch (e) { /* ignore */ }
  }

  private comboAbbr(i: number): string {
    const c: ComboDef = this.combos[i];
    if (c.bits.length === 0) return '未配置';
    const parts: string[] = [];
    for (const t of COMBO_TARGETS) {
      if (c.bits.indexOf(t.bit) >= 0) parts.push(t.label);
    }
    return parts.join('+');
  }

  private checkGameDir(): void {
    if (this.gameDir.length === 0) { this.gameDirStatus = ''; return; }
    const ok = (p: string): boolean => {
      try { return fs.accessSync(p); } catch (e) { return false; }
    };
    const hasExefs: boolean = ok(this.gameDir + '/exefs/main');
    const hasRomfs: boolean = ok(this.gameDir + '/romfs');
    if (hasExefs && hasRomfs) { this.gameDirStatus = '\u2714 游戏数据完整 (exefs+romfs)'; }
    else if (!hasExefs && !hasRomfs) { this.gameDirStatus = '\u2718 未找到 exefs/ 与 romfs/'; }
    else if (!hasExefs) { this.gameDirStatus = '\u26a0 缺少 exefs/main（无法启动）'; }
    else { this.gameDirStatus = '\u26a0 缺少 romfs/（无资源）'; }
    this.scanGameDir();
  }

  // 对齐 SetupActivity.showResult 的目录信息展示：ExeFS 大小、RomFS/AoC 一层子项计数与顶层体积。
  // 只遍历一层（顶层文件 + 各子目录内一层文件不计入全部递归），避免大目录卡 UI。
  private scanGameDir(): void {
    this.exefsMainMb = '';
    this.hasNpdm = false;
    this.romfsItemCount = 0;
    this.aocItemCount = 0;
    this.gameVersionText = '';
    if (this.gameDir.length === 0) { this.scanLines = ''; return; }
    const lines: string[] = [];
    try {
      const st = fs.statSync(this.gameDir + '/exefs/main');
      this.exefsMainMb = (st.size / 1048576).toFixed(1) + ' MB';
      lines.push('ExeFS main: ' + this.exefsMainMb);
    } catch (e) {
      lines.push('ExeFS main: 未找到');
    }
    try { this.hasNpdm = fs.accessSync(this.gameDir + '/exefs/main.npdm'); } catch (e0) { this.hasNpdm = false; }
    try { this.romfsItemCount = fs.listFileSync(this.gameDir + '/romfs').length; } catch (e1) { this.romfsItemCount = 0; }
    this.aocItemCount = this.subDirCount(this.gameDir + '/aoc');
    this.gameVersionText = this.detectGameVersion();
    lines.push(this.dirSummary(this.gameDir + '/romfs', 'RomFS'));
    lines.push(this.dirSummary(this.gameDir + '/aoc', 'DLC (aoc)'));
    this.scanLines = lines.join('\n');
  }

  // 扫描当前数据目录里的管线缓存（pipelines_estado.bin / pipelines-*.bin），
  // 显示大小与条数——安卓同样的文件，重启后直接加载而不是重新编译。
  private refreshShaderCacheInfo(): void {
    let bytes: number = 0;
    let files: number = 0;
    try {
      const names: string[] = fs.listFileSync(this.cfgDir);
      for (const n of names) {
        if (n.startsWith('pipelines')) {
          files++;
          try { bytes += fs.statSync(this.cfgDir + '/' + n).size; } catch (e1) { /* raced */ }
        }
      }
    } catch (e) { /* dir not there yet */ }
    this.shaderCacheInfo = bytes > 0
      ? (bytes / 1048576).toFixed(1) + ' MB · 启动时自动加载（免重编）'
      : '暂无，游玩时自动记录';
  }

  private subDirCount(dir: string): number {
    try {
      if (!fs.accessSync(dir)) return 0;
      const names: string[] = fs.listFileSync(dir);
      let dirs: number = 0;
      for (const n of names) {
        try { if (fs.statSync(dir + '/' + n).isDirectory()) dirs++; } catch (e0) { /* raced delete */ }
      }
      return dirs;
    } catch (e) { return 0; }
  }

  // 与安卓 DumpScanner 一致：读 exefs/main 前 0x60 字节，NSO0 头 0x40..0x60 是 build ID。
  // 已知版本表来自 android/.../Game.java 的 US_1601 / JP_1602。
  private detectGameVersion(): string {
    const v: string = this.detectGameVersionFromExefs();
    return v.length > 0 ? v : this.versionFromRuntimeLog();
  }

  // 兜底：runtime 启动日志里有「[nvn] reloj del juego: us-16.0.1」，直接读出来显示。
  private versionFromRuntimeLog(): string {
    try {
      // 日志现在写在设置文件夹（cfgDir）里，先读它，旧版沙箱路径作为兜底。
      const cfgLog: string = this.cfgDir.length > 0 ? this.cfgDir + '/loader_stdout.log' : '';
      const sandboxLog: string = this.ctx === null ? '' : this.ctx.filesDir + '/loader_stdout.log';
      let logPath: string = '';
      if (cfgLog.length > 0) { try { if (fs.accessSync(cfgLog)) logPath = cfgLog; } catch (eC) { /* ignore */ } }
      if (logPath.length === 0) { try { if (sandboxLog.length > 0 && fs.accessSync(sandboxLog)) logPath = sandboxLog; } catch (eS) { /* ignore */ } }
      if (logPath.length === 0) return '';
      const f: fs.File = fs.openSync(logPath, fs.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(262144);
      const n: number = fs.readSync(f.fd, buf);
      fs.closeSync(f.fd);
      const text: string = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf.slice(0, n)));
      const m: RegExpMatchArray | null = text.match(/reloj del juego:\s*([a-z]{2})-([0-9.]+)/);
      if (m !== null && m.length >= 3) {
        const tag: string = m[1].toLowerCase() === 'us' ? 'US' : (m[1].toLowerCase() === 'jp' ? 'Japan' : m[1].toUpperCase());
        return tag + ' ' + m[2];
      }
    } catch (e) { /* ignore */ }
    return '';
  }

  private detectGameVersionFromExefs(): string {
    if (this.gameDir.length === 0) return '';
    try {
      const f: fs.File = fs.openSync(this.gameDir + '/exefs/main', fs.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(0x60);
      const n: number = fs.readSync(f.fd, buf);
      fs.closeSync(f.fd);
      if (n < 0x60) return this.versionByPatchMarker();
      const bytes: Uint8Array = new Uint8Array(buf);
      if (bytes[0] !== 0x4E || bytes[1] !== 0x53 || bytes[2] !== 0x4F || bytes[3] !== 0x30) return this.versionByPatchMarker();
      let hex: string = '';
      for (let k: number = 0x40; k < 0x60; k++) {
        const v: number = bytes[k];
        hex += (v < 16 ? '0' : '') + v.toString(16);
      }
      if (hex === '55d50ca1805e9c5bba508d601add852f255a32ba000000000000000000000000') return 'US 16.0.1';
      if (hex === 'd2fd97779381fb9a836c674192d0133adbf4acac000000000000000000000000') return 'Japan 16.0.2';
    } catch (e) { /* fall through to patch marker */ }
    return this.versionByPatchMarker();
  }

  // 兜底：按 romfs 的 updateMarker（Game.java）识别版本，main 不可读时仍能显示。
  private versionByPatchMarker(): string {
    try {
      const names: string[] = fs.listFileSync(this.gameDir + '/romfs');
      for (const n of names) {
        if (n === 're_chunk_000.pak.patch_015.pak') return 'US 16.0.1';
        if (n === 're_chunk_000.pak.patch_016.pak') return 'Japan 16.0.2';
      }
    } catch (e) { /* ignore */ }
    return '';
  }

  private dirSummary(dir: string, name: string): string {
    try {
      if (!fs.accessSync(dir)) return name + ': 未找到（可选）';
      const names: string[] = fs.listFileSync(dir);
      let dirs: number = 0;
      let bytes: number = 0;
      for (const n of names) {
        const p = dir + '/' + n;
        try {
          const st = fs.statSync(p);
          if (st.isDirectory()) { dirs++; } else { bytes += st.size; }
        } catch (e0) { /* raced delete */ }
      }
      const size = bytes > 0 ? ' · ' + (bytes / 1048576).toFixed(1) + ' MB（顶层）' : '';
      return name + ': ' + names.length + ' 项 / ' + dirs + ' 个子目录' + size;
    } catch (e) {
      return name + ': 读取失败';
    }
  }

  // ---- 启动器阶段着色器准备（对齐安卓 ShaderPackBuildDialog + GameShaderPackBuilder）----
  // native 扫描游戏 RomFS/DLC 的 PAK 生成 <data>/rise_shaders.pack（RSPK），可中断续做。
  private iniSwitch(key: string): boolean {
    try { const v: string = mhrise.getIni(key); return v.length > 0 && v !== '0'; } catch (e) { return false; }
  }

  private shaderPackInfo(): ShaderPackInfo {
    try {
      return JSON.parse(mhrise.shaderPackInfo(this.cfgDir)) as ShaderPackInfo;
    } catch (e) {
      return { valid: false, shaders: 0, computes: 0, warm: 0, bytes: 0, error: '' };
    }
  }

  private shaderPackSummaryText(info: ShaderPackInfo): string {
    return '着色器包：' + info.shaders + ' 个变体（含 ' + info.computes + ' 个计算着色器）· ' +
      (info.bytes / 1048576).toFixed(1) + ' MB';
  }

  // autoEnter=true：来自「进入游戏」的无包自动准备（安卓 beforeLaunch）；
  // standalone=true：来自设置页「扫描当前游戏和 DLC」（完成后不进入游戏）。
  private openShaderDlg(autoEnter: boolean = false, standalone: boolean = false): void {
    this.shaderAuto = autoEnter;
    this.shaderStandalone = standalone;
    this.shaderDlg = true;
    this.shaderErr = '';
    this.shaderPct = 0;
    this.shaderRows = 0;
    this.shaderTotalRows = 0;
    this.shaderCount = 0;
    this.shaderComputes = 0;
    this.shaderSkipped = 0;
    try {
      const cur: ShaderScanStatus = JSON.parse(mhrise.shaderPackStatus()) as ShaderScanStatus;
      if (cur.running) {   // 已有扫描在跑：接上进度
        this.applyShaderStatus(cur);
        if (cur.phase === 'done') this.shaderPhase = 'done';
        this.startShaderTimer();
        return;
      }
    } catch (e0) { /* native not loaded */ }
    const info: ShaderPackInfo = this.shaderPackInfo();
    if (info.valid) {
      this.shaderPackSummary = this.shaderPackSummaryText(info);
      this.shaderCount = info.shaders;
      this.shaderComputes = info.computes;
      if (autoEnter) {   // 已有有效包：直接进入游戏（由 runtime 预热）
        this.shaderDlg = false;
        this.shaderAuto = false;
        this.doEnterGame();
        return;
      }
      this.shaderPhase = 'ready';   // 手动打开：显示现成包，可「重新生成」或「进入游戏」
      return;
    }
    this.startShaderScan();
  }

  private startShaderScan(): void {
    this.shaderPhase = 'index';
    this.shaderPct = 0;
    this.shaderErr = '';
    try {
      const r: string = mhrise.shaderPackStart(this.gameDir, this.cfgDir);
      if (r.length > 0) this.shaderErr = r;
    } catch (e) {
      this.shaderErr = this.err(e as Error);
      this.shaderPhase = 'failed';
      return;
    }
    this.startShaderTimer();
  }

  private applyShaderStatus(st: ShaderScanStatus): void {
    this.shaderPhase = st.phase;
    if (st.percent >= 0) this.shaderPct = st.percent;
    this.shaderRows = st.rows;
    this.shaderTotalRows = st.total;
    this.shaderCount = st.shaders;
    this.shaderComputes = st.computes;
    this.shaderSkipped = st.skipped;
    if (st.phase === 'failed' && st.error.length > 0) {
      let d: string = st.error;
      if (st.skipped > 0) {
        d += ' [skipped=' + st.skipped + ' flags=' + st.skip_unsupported + ' zstd=' + st.skip_zstd +
          ' trunc=' + st.skip_trunc + ' inflate=' + st.skip_inflate + ' open=' + st.skip_open +
          ' other=' + st.skip_other + ' last=' + (st.last_err.length > 0 ? st.last_err : '-') + ']';
      }
      this.shaderErr = d;
    }
  }

  private startShaderTimer(): void {
    if (this.shaderTimer >= 0) return;
    this.shaderTimer = setInterval(() => { this.shaderTick(); }, 250);
    this.shaderTick();
  }

  private shaderTick(): void {
    let st: ShaderScanStatus;
    try { st = JSON.parse(mhrise.shaderPackStatus()) as ShaderScanStatus; } catch (e) { return; }
    this.applyShaderStatus(st);
    if (st.running) return;
    this.closeShaderTimer();
    if (st.phase === 'done' && this.shaderAuto) {
      this.shaderDlg = false;
      this.shaderAuto = false;
      this.refreshShaderPack();
      this.doEnterGame();
    } else if (st.phase === 'cancelled' && this.shaderAuto) {
      this.shaderDlg = false;
      this.shaderAuto = false;
      this.doEnterGame();
    }
  }

  private closeShaderTimer(): void {
    if (this.shaderTimer >= 0) { clearInterval(this.shaderTimer); this.shaderTimer = -1; }
  }

  // 「取消」/「跳过并启动」：取消扫描（.building 保留可续做）；自动触发时继续进入游戏。
  private cancelShaderDlg(): void {
    try { mhrise.shaderPackCancel(); } catch (e) { /* ignore */ }
    this.closeShaderTimer();
    this.shaderDlg = false;
    this.shaderStandalone = false;
    if (this.shaderAuto) {
      this.shaderAuto = false;
      this.doEnterGame();
    }
  }

  // 对话框「进入游戏」：结束对话框并进入游戏。
  private finishShaderDlg(): void {
    this.closeShaderTimer();
    this.shaderDlg = false;
    this.shaderAuto = false;
    this.shaderStandalone = false;
    this.refreshShaderPack();
    this.doEnterGame();
  }

  // 对话框「关闭」：结束对话框，留在启动器/设置页。
  private closeShaderDlg(): void {
    this.closeShaderTimer();
    this.shaderDlg = false;
    this.shaderAuto = false;
    this.shaderStandalone = false;
    this.refreshShaderPack();
  }

  private retryShaderScan(): void {
    this.shaderErr = '';
    // 「重试 / 重新生成」：丢弃旧扫描检查点，从第 0 行重新扫描（取消后重新打开仍会续做）。
    try { mhrise.shaderPackClear(this.cfgDir); } catch (e) { /* ignore */ }
    this.shaderRows = 0;
    this.shaderTotalRows = 0;
    this.shaderCount = 0;
    this.shaderComputes = 0;
    this.shaderSkipped = 0;
    this.startShaderScan();
  }

  // 安卓 beforeLaunch：没有有效着色器包时，在启动器阶段先扫描生成（可「跳过并启动」）。
  // 返回 true 表示已打开准备对话框（调用方不要再进入游戏）。
  private beforeLaunchShader(): boolean {
    if (this.ctx === null || this.cfgDir.length === 0) return false;
    if (this.iniSwitch('no_shader_warmup') || this.iniSwitch('no_spirv_cache')) return false;
    try {
      const pak: string = this.gameDir + '/romfs/re_chunk_000.pak';
      if (!fs.statSync(pak).isFile()) return false;
      const info: ShaderPackInfo = this.shaderPackInfo();
      if (info.valid) return false;
    } catch (e) {
      return false;
    }
    this.openShaderDlg(true);
    return true;
  }

  // ---- 游戏内着色器预热进度（runtime shader_warmup 模块，协议同安卓 ShaderWarmupProtocol）----
  // 读 <cfg>/shader_warmup.status；「进入游戏，后台继续」写 <cfg>/shader_warmup.control。
  private pollWarmupStatus(): void {
    if (this.warmupBgAt > 0 && Date.now() - this.warmupBgAt < 2500) {
      if (this.warmupDlg) this.warmupDlg = false;
      return;
    }
    try {
      const p: string = this.cfgDir + '/shader_warmup.status';
      const raw: string = fs.readTextSync(p);
      let version: string = ''; let runId: string = ''; let holding: string = '';
      let state: string = ''; let reason: string = '';
      let total: number = 0; let done: number = 0; let failed: number = 0;
      for (const line of raw.split('\n')) {
        const eq: number = line.indexOf('=');
        if (eq <= 0) continue;
        const k: string = line.substring(0, eq);
        const v: string = line.substring(eq + 1).trim();
        if (k === 'version') version = v;
        else if (k === 'run_id') runId = v;
        else if (k === 'holding') holding = v;
        else if (k === 'state') state = v;
        else if (k === 'reason') reason = v;
        else if (k === 'total') total = Number(v);
        else if (k === 'done') done = Number(v);
        else if (k === 'failed') failed = Number(v);
      }
      let fresh: boolean = false;
      try {
        const st = fs.statSync(p);
        fresh = st.mtime > 0 && (Date.now() / 1000 - st.mtime) < 10;
      } catch (eS) { fresh = false; }
      if (version === '1' && holding === '1' && fresh && state !== 'complete' && state !== 'failed') {
        this.warmupDlg = true;
        this.warmupRunId = runId;
        this.warmupState = state;
        this.warmupReason = reason;
        this.warmupTotal = total;
        this.warmupDone = done;
        this.warmupFailed = failed;
      } else if (this.warmupDlg) {
        this.warmupDlg = false;
      }
    } catch (e) {
      if (this.warmupDlg) this.warmupDlg = false;
    }
  }

  private warmupMessage(): string {
    const total: number = this.warmupTotal;
    if (total <= 0) return '读取着色器包和缓存…';
    let s: string = (this.warmupDone + this.warmupFailed) + ' / ' + total;
    if (this.warmupFailed > 0) s += ' · 失败 ' + this.warmupFailed;
    if (this.warmupReason === 'low_memory') s += ' · 等待可用内存';
    return s;
  }

  private warmupBackground(): void {
    try {
      const p: string = this.cfgDir + '/shader_warmup.control';
      const tmp: string = p + '.tmp';
      const f: fs.File = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, 'version=1\nrun_id=' + this.warmupRunId + '\ncommand=background\n');
      fs.closeSync(f.fd);
      fs.renameSync(tmp, p);
    } catch (e) { /* ignore */ }
    this.warmupBgAt = Date.now();
    this.warmupDlg = false;
  }

  private applyPreset(fast: boolean): void {
    for (const r of RES_OPTS) {
      try { mhrise.setIni(r.flag, fast && r.tag === '480' ? '1' : ''); } catch (e0) { /* ignore */ }
    }
    try {
      mhrise.setIni('effects_lower', fast ? '1' : '');
      mhrise.setIni('shadow_half', fast ? '1' : '');
    } catch (e1) { /* ignore */ }
    this.loadSettings();
  }

  // 性能预设：批量写启动期/立即生效的性能键（键名已在 runtime NVN_FLAG 核对存在）。
  // perf = 全部 7 键；balanced = 仅 shader_preload + pipeline_threads_3；reset = 全部写空。
  private applyPerfPreset(kind: string): void {
    const ALL: string[] = ['shader_preload', 'pipeline_threads_3',
                           'async_present', 'gpu_unswizzle', 'tight_barriers'];
    const BALANCED: string[] = ['shader_preload', 'pipeline_threads_3'];
    let on: string[] = [];
    if (kind === 'perf') on = ALL;
    else if (kind === 'balanced') on = BALANCED;
    for (const k of ALL) {
      try { mhrise.setIni(k, on.indexOf(k) >= 0 ? '1' : ''); } catch (e) { /* ignore */ }
    }
    this.loadSettings();
    if (kind === 'perf') {
      this.perfPresetMsg = '已应用「性能优先」（5 项）。启动期读取、下次启动生效：shader_preload、pipeline_threads_3；立即生效：async_present、gpu_unswizzle、tight_barriers。';
    } else if (kind === 'balanced') {
      this.perfPresetMsg = '已应用「均衡」（shader_preload、pipeline_threads_3）。启动期读取，下次启动生效。';
    } else {
      this.perfPresetMsg = '已还原默认：性能预设涉及的 5 个键全部清空。启动期开关下次启动生效。';
    }
  }

  private iniOn(v: string): boolean {
    return v.length > 0 && v != '0';
  }

  // Compact translucent button. `bit` is the NpadButton index.
  private dragLastX: number = 0;
  private dragLastY: number = 0;
  // 按压态：按下中的按键 label 列表（@Builder 无法持有状态，用 @State 数组 + slice 触发刷新）。
  @State private pressedLabels: string[] = [];

  private padPressed(label: string): boolean {
    return this.pressedLabels.indexOf(label) >= 0;
  }

  private setPadPressed(label: string, down: boolean): void {
    const i = this.pressedLabels.indexOf(label);
    if (down && i < 0) {
      this.pressedLabels.push(label);
      this.pressedLabels = this.pressedLabels.slice();
    } else if (!down && i >= 0) {
      this.pressedLabels.splice(i, 1);
      this.pressedLabels = this.pressedLabels.slice();
    }
  }

  // 图形分类（语义对齐 Glyphs.java 的矢量绘制）：
  // face=圆盘+内环+字母（A/B/X/Y）；shoulder=胶囊圆角矩形（L/R）；
  // trigger=外侧单侧大圆角的扳机形（ZL/ZR）；small=小圆盘+符号（−/＋）；
  // stickclick=小圆盘（L3/R3，Glyphs.small 的 L3/R3 变体）；text=自定义键兜底。
  private padShape(label: string): string {
    if (label === 'A' || label === 'B' || label === 'X' || label === 'Y') return 'face';
    if (label === 'L' || label === 'R') return 'shoulder';
    if (label === 'ZL' || label === 'ZR') return 'trigger';
    if (label === '−' || label === '+') return 'small';
    if (label === 'L3' || label === 'R3') return 'stickclick';
    if (label === '翔A' || label === '翔X' || label === '翔B' || label === '骑') return 'roundicon';
    return 'text';
  }

  // plate()：按下整体提亮成金（GOLD），平时酒色 WINE*0.9；编辑态青铜高亮。
  private plateFill(label: string): string {
    if (this.padPressed(label)) return C_GOLD;
    if (this.editLayout) return '#99C49646';
    return C_WINE_90;
  }

  // inkColor()：按下换 DEEP，平时是金色（不是奶油色）。
  private padInk(label: string): string {
    if (this.padPressed(label)) return C_DEEP;
    return C_GOLD;
  }

  private padStroke(label: string): string {
    return this.editLayout ? C_GOLD : C_BRONZE;
  }

  // ---- Glyphs.java 矢量路径（ArkUI Path.commands，局部坐标）----
  // 扳机形，逐点对齐 Glyphs.shoulder(trigger=true)：
  //   moveTo(inner, b) / lineTo(outer + dir*h*0.45, b) / quadTo(outer,b → outer, b-h*0.45)
  //   lineTo(outer, t + h*0.1) / quadTo(outer, t-lift → outer+dir*w*0.45, t-lift*0.4)
  //   quadTo(inner-dir*w*0.1, t → inner, t+h*0.15)      (lift = h*0.35)
  // 局部坐标：t=lift（顶边下移 lift 给抬起的圆弧留空间），b=lift+h。totalH = lift + h。
  private triggerPath(w: number, h: number, left: boolean): string {
    const lift: number = h * 0.35;
    const t: number = lift;
    const b: number = lift + h;
    const outer: number = left ? 0 : w;
    const inner: number = left ? w : 0;
    const dir: number = left ? 1 : -1;
    let d: string = 'M' + this.pathNum(inner) + ' ' + this.pathNum(b);
    d += ' L' + this.pathNum(outer + dir * h * 0.45) + ' ' + this.pathNum(b);
    d += ' Q' + this.pathNum(outer) + ' ' + this.pathNum(b) + ' ' + this.pathNum(outer) + ' ' + this.pathNum(b - h * 0.45);
    d += ' L' + this.pathNum(outer) + ' ' + this.pathNum(t + h * 0.1);
    d += ' Q' + this.pathNum(outer) + ' ' + this.pathNum(t - lift) + ' ' + this.pathNum(outer + dir * w * 0.45) +
      ' ' + this.pathNum(t - lift * 0.4);
    d += ' Q' + this.pathNum(inner - dir * w * 0.1) + ' ' + this.pathNum(t) + ' ' + this.pathNum(inner) +
      ' ' + this.pathNum(t + h * 0.15);
    return d + ' Z';
  }

  // 扳机 Path 容器高度：安卓的几何从 t-lift 一直到 b，所以总高是 h + lift（不是 h）。
  private triggerBoxH(h: number): number {
    return h * 1.35;
  }

  // 摇杆边缘 8 个小菱形（Glyphs.stick：i*45°，位置 r*0.86，半对角 r*0.06 / r*0.04 交替——
  // 交替才有安卓那种「长短刻度」的观感，统一大小会变成一圈均质小方块）。
  private stickTicks(r: number): string {
    let d: string = '';
    for (let i = 0; i < 8; i++) {
      const a: number = Math.PI / 4 * i;
      const mx: number = r + Math.cos(a) * r * 0.86;
      const my: number = r + Math.sin(a) * r * 0.86;
      const k: number = r * (i % 2 === 0 ? 0.06 : 0.04);
      d += 'M' + this.pathNum(mx) + ' ' + this.pathNum(my - k) + ' L' + this.pathNum(mx + k) + ' ' + this.pathNum(my);
      d += ' L' + this.pathNum(mx) + ' ' + this.pathNum(my + k) + ' L' + this.pathNum(mx - k) + ' ' + this.pathNum(my) + ' Z ';
    }
    return d;
  }

  private pathNum(v: number): string {
    return (Math.round(v * 1000) / 1000).toString();
  }

  // 十字键外轮廓：arm=half*0.36 的十二点十字。
  private dpadPath(half: number): string {
    const arm: number = half * 0.36;
    const c: number = half;
    let d: string = 'M' + this.pathNum(c - arm) + ' 0 L' + this.pathNum(c + arm) + ' 0 L' + this.pathNum(c + arm) + ' ' + this.pathNum(c - arm);
    d += ' L' + this.pathNum(c + half) + ' ' + this.pathNum(c - arm) + ' L' + this.pathNum(c + half) + ' ' + this.pathNum(c + arm);
    d += ' L' + this.pathNum(c + arm) + ' ' + this.pathNum(c + arm) + ' L' + this.pathNum(c + arm) + ' ' + this.pathNum(c + half);
    d += ' L' + this.pathNum(c - arm) + ' ' + this.pathNum(c + half) + ' L' + this.pathNum(c - arm) + ' ' + this.pathNum(c + arm);
    d += ' L0 ' + this.pathNum(c + arm) + ' L0 ' + this.pathNum(c - arm) + ' L' + this.pathNum(c - arm) + ' ' + this.pathNum(c - arm);
    return d + ' Z';
  }

  // 十字键单臂箭头三角形（dir: 0 上 1 下 2 左 3 右；tip=half*0.82, base=half*0.52, w=arm*0.62）。
  private dpadArrowPath(half: number, dir: number): string {
    const tip: number = half * 0.82;
    const base: number = half * 0.52;
    const w: number = half * 0.36 * 0.62;
    const sx: number = dir === 2 ? -1 : dir === 3 ? 1 : 0;
    const sy: number = dir === 0 ? -1 : dir === 1 ? 1 : 0;
    const x1: number = half + sx * tip;
    const y1: number = half + sy * tip;
    const x2: number = half + sx * base + sy * w;
    const y2: number = half + sy * base + sx * w;
    const x3: number = half + sx * base - sy * w;
    const y3: number = half + sy * base - sx * w;
    return 'M' + this.pathNum(x1) + ' ' + this.pathNum(y1) + ' L' + this.pathNum(x2) + ' ' + this.pathNum(y2)
      + ' L' + this.pathNum(x3) + ' ' + this.pathNum(y3) + ' Z';
  }

  // 齿轮（Glyphs.gear）：8 齿 = 16 个交替半径的顶点（外 r、内 r*0.76），
  // 每个顶点带半个齿宽的圆弧；中心挖 r*0.34 的孔。安卓是 Canvas 路径，这里生成等价的 commands。
  // cx/cy 是容器中心，size = 2r。
  private gearPath(size: number): string {
    const r: number = size / 2;
    const c: number = r;
    const teeth: number = 8;
    let d: string = '';
    for (let i = 0; i < teeth * 2; i++) {
      const a0: number = Math.PI * 2 * i / (teeth * 2) - Math.PI / (teeth * 2);
      const a1: number = a0 + Math.PI / teeth;
      const rr: number = i % 2 === 0 ? r : r * 0.76;
      const x0: number = c + Math.cos(a0) * rr;
      const y0: number = c + Math.sin(a0) * rr;
      const x1: number = c + Math.cos(a1) * rr;
      const y1: number = c + Math.sin(a1) * rr;
      d += (i === 0 ? 'M' : 'L') + this.pathNum(x0) + ' ' + this.pathNum(y0);
      d += ' L' + this.pathNum(x1) + ' ' + this.pathNum(y1);
    }
    return d + ' Z';
  }

  private knobOffX(): number {
    return this.stickX * (this.stickRadius - this.stickRadius * 0.42 * 0.6);
  }

  private knobOffY(): number {
    return this.stickY * (this.stickRadius - this.stickRadius * 0.42 * 0.6);
  }

  // 安卓里 WIREBUG_A/X/B 与 PALAMUTE 是覆盖在游戏自绘 HUD 图标上的透明触摸区（不画盘、不写字）。
  private padGhost(label: string): boolean {
    return label === '翔A' || label === '翔X' || label === '翔B' || label === '骑';
  }

  @Builder
  PadBtn(label: string, bit: number, x: number, y: number, w: number, h: number, fs: number) {
    Stack() {
      if (this.padGhost(label)) {
        // 透明命中区：只接收触摸，视觉交给游戏 HUD（编辑态给个浅框便于拖动）
        Rect({ width: w, height: h })
          .fill(this.editLayout ? '#33C49646' : '#00000000')
          .stroke(this.editLayout ? C_GOLD : '#00000000')
          .strokeWidth(1)
      } else
      if (this.padShape(label) === 'face') {
        // Glyphs.face：圆盘 + 内环（0.82r，BRONZE 半透明）+ 字母
        Circle({ width: w, height: w })
          .fill(this.plateFill(label))
          .stroke(this.padStroke(label))
          .strokeWidth(w / 2 * 0.07)
        Circle({ width: w * 0.82, height: w * 0.82 })
          .fill('#00000000')
          .stroke(C_BRONZE_50)
          .strokeWidth(w / 2 * 0.025)
        Text(label)
          .fontSize(w / 2 * 1.05)
          .fontColor(this.padInk(label))
          .textAlign(TextAlign.Center)
          .hitTestBehavior(HitTestMode.None)
      } else if (this.padShape(label) === 'shoulder') {
        // Glyphs.shoulder：胶囊 w×0.9r（h 即 0.9r），描边 h*0.08，字高 h*0.62
        Rect({ width: w, height: h })
          .radius(h / 2)
          .fill(this.plateFill(label))
          .stroke(this.padStroke(label))
          .strokeWidth(h * 0.08)
        Text(label)
          .fontSize(h * 0.62)
          .fontColor(this.padInk(label))
          .textAlign(TextAlign.Center)
          .hitTestBehavior(HitTestMode.None)
      } else if (this.padShape(label) === 'trigger') {
        // Glyphs.shoulder(trigger)：h=1.3r 的扳机，外侧抬起 h*0.35 的圆弧。
        // 之前把几何压成 h/1.35 迁就外层裁剪，结果是整个扳机被压扁、圆弧变形；
        // 现在路径按安卓原始点算，容器给足 h*1.35，形状不再失真。
        Path({ width: w, height: this.triggerBoxH(h) }).commands(this.triggerPath(w, h, label === 'ZL'))
          .fill(this.plateFill(label))
          .stroke(this.padStroke(label))
          .strokeWidth(h * 0.08)
          .position({ x: 0, y: 0 })
        Text(label)
          .fontSize(h * 0.62)
          .fontColor(this.padInk(label))
          .textAlign(TextAlign.Center)
          .width(w)
          // 文字按扳机「可见主体」居中：容器高 h*1.35，主体从 y=h*0.35 到 y=h*1.35，
          // 所以主体中心在 h*0.85，而 Text 默认在容器中心 h*0.675 —— 下移 h*0.175。
          .translate({ y: h * 0.175 })
          .hitTestBehavior(HitTestMode.None)
      } else if (this.padShape(label) === 'small') {
        // Glyphs.small：圆盘 + −/＋ 横竖杠（bar=r*0.5, thick=r*0.16）
        Circle({ width: w, height: w })
          .fill(this.plateFill(label))
          .stroke(this.padStroke(label))
          .strokeWidth(w / 2 * 0.09)
        if (label === '−') {
          Rect({ width: w / 2, height: w / 2 * 0.16 })
            .radius(w / 2 * 0.08)
            .fill(this.padInk(label))
        } else if (label === '+') {
          Rect({ width: w / 2, height: w / 2 * 0.16 })
            .radius(w / 2 * 0.08)
            .fill(this.padInk(label))
          Rect({ width: w / 2 * 0.16, height: w / 2 })
            .radius(w / 2 * 0.08)
            .fill(this.padInk(label))
        }
      } else if (this.padShape(label) === 'stickclick') {
        // Glyphs.small(L3/R3)，逐项对齐：外环 0.36r（描边 r*0.08）居中上移 0.22r，实心圆心 0.14r 同位置，
        // 名字在 cy + r*0.45、字号 r*0.46。之前把外环当成实心圆再加一个内环，画出来是一枚「纽扣」而不是摇杆俯视。
        Circle({ width: w, height: w })
          .fill(this.plateFill(label))
          .stroke(this.padStroke(label))
          .strokeWidth(w / 2 * 0.09)
        Circle({ width: w * 0.36, height: w * 0.36 })
          .fill('#00000000')
          .stroke(this.padInk(label))
          .strokeWidth(w / 2 * 0.08)
          .translate({ y: -w / 2 * 0.22 })
        Circle({ width: w * 0.14, height: w * 0.14 })
          .fill(this.padInk(label))
          .translate({ y: -w / 2 * 0.22 })
        Text(label)
          .fontSize(w / 2 * 0.46)
          .fontColor(this.padInk(label))
          .textAlign(TextAlign.Center)
          .translate({ y: w / 2 * 0.45 })
          .hitTestBehavior(HitTestMode.None)
      } else if (this.padShape(label) === 'roundicon') {
        // 安卓 WIREBUG/PALAMUTE 图标样式：小圆盘 + 小字（翔A/翔X/翔B/骑）
        Circle({ width: w, height: w })
          .fill(this.plateFill(label))
          .stroke(this.padStroke(label))
          .strokeWidth(w / 2 * 0.08)
        Text(label)
          .fontSize(w * 0.30)
          .fontColor(this.padInk(label))
          .textAlign(TextAlign.Center)
          .hitTestBehavior(HitTestMode.None)
      } else {
        // 自定义键（跑等）：圆角矩形
        Text(label)
          .fontSize(fs)
          .fontColor(this.padInk(label))
          .textAlign(TextAlign.Center)
          .width(w)
          .height(h)
          .backgroundColor(this.plateFill(label))
          .borderRadius(8)
          .borderWidth(1.5)
          .borderColor(this.padStroke(label))
      }
    }
    .width(w)
    // 扳机的 Path 比可视高（外侧圆弧抬到 h*1.35），Stack 若按 h 裁剪会把圆弧切掉。
    .height(this.padShape(label) === 'trigger' ? this.triggerBoxH(h) : h)
    .clip(false)
    .position({ x: this.padX(label, x), y: this.padY(label, y) })
    .onTouch((e: TouchEvent) => {
        if (this.editLayout) {
          if (e.type === TouchType.Down) {
            this.dragLastX = e.touches[0].x;
            this.dragLastY = e.touches[0].y;
          } else if (e.type === TouchType.Move) {
            const dx = e.touches[0].x - this.dragLastX;
            const dy = e.touches[0].y - this.dragLastY;
            this.dragLastX = e.touches[0].x;
            this.dragLastY = e.touches[0].y;
            this.movePad(label, this.padX(label, x) + dx, this.padY(label, y) + dy);
          }
          return;
        }
        if (label === 'L' && this.wheelSlideOn) {
          if (e.type === TouchType.Down) { this.press(bit); this.setPadPressed(label, true); this.beginWheel(e); }
          else if (e.type === TouchType.Move && this.wheelOpen) this.aimWheel(e.touches[0].x, e.touches[0].y);
          else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
            this.release(bit); this.setPadPressed(label, false); this.endWheel();
          }
          return;
        }
        // HOME 表补键：MOD / WIREBUG A/X/B / PALAMUTE（PALAMUTE 为按住 A，见 padDownLabel）。
        if (label === 'MOD' || label === '翔A' || label === '翔X' || label === '翔B' || label === '骑') {
          if (e.type === TouchType.Down) {
            this.padDownLabel(label);
            this.slideDst = '';
          } else if (e.type === TouchType.Move && this.slideSwitchOn && this.slideDst !== 'STOP') {
            const st = e.touches[0];
            if (st !== undefined) {
              const sh = this.hitPad(st.x, st.y, label);
              const scur = this.slideDst === '' ? label : this.slideDst;
              if (sh.length > 0 && sh !== scur) {
                this.padUpLabel(scur);
                this.padDownLabel(sh);
                this.slideDst = sh;
              }
            }
          } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
            const ecur = this.slideDst === '' || this.slideDst === 'STOP' ? label : this.slideDst;
            this.padUpLabel(ecur);
            if (ecur !== label) this.setPadPressed(label, false);
            else if (e.type === TouchType.Up && label === 'MOD') this.openSettings();
            this.slideDst = '';
          }
          return;
        }
        // 动作轮盘（action_wheel）：A/X/ZR 启用且该键按下时展开 4 分支（轻点主键仍走原键位）。
        const wi: number = this.wheelMainIndex(label);
        if (wi >= 0 && this.wheelEnabled[wi] && e.type === TouchType.Down) {
          this.wheelOpenMain = wi;
          this.wheelBranchX = 0; this.wheelBranchY = 0;
        }
        if (wi >= 0 && this.wheelOpenMain === wi && e.type === TouchType.Move) {
          const t0 = e.touches[0];
          if (t0 !== undefined) {
            const g = PAD_GEOM.find((p: PadGeom) => p.label === label);
            if (g !== undefined) {
              const dx = t0.x - (g.x + g.w / 2), dy = t0.y - (g.y + g.h / 2);
              const dist = Math.hypot(dx, dy);
              if (dist > 30) {
                const ang = Math.atan2(dy, dx);
                const dir: number = Math.round(ang / (Math.PI / 2)) & 3;   // 0 右 1 下 2 左 3 上
                const dmap: number[] = [1, 2, 3, 0];   // → 右, 下, 左, 上（我们的顺序 上右下左）
                const slot: number = this.wheelCombo[wi][dmap[dir]];
                if (slot >= 1) {
                  const bits: number[] = this.combos[slot - 1].bits;
                  if (bits.length > 0) {
                    for (const b of bits) this.pressQuiet(b);
                    this.wheelBranchBits = bits;
                  }
                }
              }
            }
          }
        }
        if (wi >= 0 && this.wheelOpenMain === wi && (e.type === TouchType.Up || e.type === TouchType.Cancel)) {
          if (this.wheelBranchBits.length > 0) {
            for (const b of this.wheelBranchBits) this.release(b);
            this.wheelBranchBits = [];
            this.wheelOpenMain = -1;
            this.setPadPressed(label, false);
            return;
          }
          this.wheelOpenMain = -1;
        }
        // 组合键路径：绑定了组合的触发键，原键位 + 组合位集合一起按/一起抬。
        // 优先于 ZL 引线（A/X/B 绑了组合时走组合、引线跳过）。
        const cbits: number[] = this.comboBitsFor(label);
        if (cbits.length > 0) {
          if (e.type === TouchType.Down) {
            this.press(bit);
            for (const b of cbits) this.pressQuiet(b);
            this.setPadPressed(label, true);
          } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
            this.release(bit);
            for (const b of cbits) this.release(b);
            this.setPadPressed(label, false);
          }
          return;
        }
        if (this.wireOn && (label === 'A' || label === 'X' || label === 'B')) {
          if (e.type === TouchType.Down) { this.setPadPressed(label, true); this.beginWire(label, bit); }
          else if (e.type === TouchType.Up || e.type === TouchType.Cancel) this.setPadPressed(label, false);
          return;
        }
        if (e.type === TouchType.Down) {
          this.press(bit); this.setPadPressed(label, true);
          this.slideDst = '';
        } else if (e.type === TouchType.Move && this.slideSwitchOn && this.slideDst !== 'STOP') {
          const t = e.touches[0];
          if (t !== undefined) {
            const hit = this.hitPad(t.x, t.y, label);
            const cur = this.slideDst === '' ? label : this.slideDst;
            if (hit.length > 0 && hit !== cur) {
              // 离开当前键 → 松开它；落到新键 → 按下它（安卓 TouchPad.move 的换键语义）
              this.padUpLabel(cur);
              this.padDownLabel(hit);
              this.slideDst = hit;
            }
          }
        } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
          const cur = this.slideDst === '' || this.slideDst === 'STOP' ? label : this.slideDst;
          this.padUpLabel(cur);
          if (cur !== label) this.setPadPressed(label, false);
          this.slideDst = '';
        }
      })
  }

  @Builder
  StickBase() {
    // Glyphs.stick，逐项对齐：
    //   底盘 roundRect(round = r*0.34，近似安卓 shape=1 的圆) fill DEEP*0.7，edge BRONZE 宽 r*0.035
    //   内环 r*0.70，edge BRONZE/2 宽 r*0.015
    //   8 向菱形刻度（长短交替）
    //   旋钮 knob=r*0.42：fill WINE*0.9（按下 GOLD），edge 宽 knob*0.1，内圈 knob*0.62 宽 knob*0.06，圆心 knob*0.12
    // 旋钮位移 = kx*(r - knob*0.6)，与安卓一致（见 knobOffX/knobOffY）。
    Stack() {
      Circle({ width: this.stickRadius * 2, height: this.stickRadius * 2 })
        .fill(C_DEEP_70)
        .stroke(C_BRONZE)
        .strokeWidth(this.stickRadius * 0.035)
      Circle({ width: this.stickRadius * 1.4, height: this.stickRadius * 1.4 })
        .fill('#00000000')
        .stroke(C_BRONZE_50)
        .strokeWidth(this.stickRadius * 0.015)
      Path({ width: this.stickRadius * 2, height: this.stickRadius * 2 }).commands(this.stickTicks(this.stickRadius))
        .fill(C_BRONZE_75)
      // knob = r*0.42 → 直径 0.84r
      Circle({ width: this.stickRadius * 0.84, height: this.stickRadius * 0.84 })
        .fill(this.leftStickDown ? C_GOLD : C_WINE_90)
        .stroke(C_BRONZE)
        .strokeWidth(this.stickRadius * 0.42 * 0.1)
        .translate({ x: this.knobOffX(), y: this.knobOffY() })
      // 内圈 knob*0.62 = 0.42r*0.62 = 0.2604r → 直径 0.5208r；线宽 knob*0.06
      Circle({ width: this.stickRadius * 0.5208, height: this.stickRadius * 0.5208 })
        .fill('#00000000')
        .stroke(this.leftStickDown ? C_DEEP : C_GOLD)
        .strokeWidth(this.stickRadius * 0.42 * 0.06)
        .translate({ x: this.knobOffX(), y: this.knobOffY() })
      // 圆心 knob*0.12 = 0.0504r → 直径 0.1008r
      Circle({ width: this.stickRadius * 0.1008, height: this.stickRadius * 0.1008 })
        .fill(this.leftStickDown ? C_DEEP : C_GOLD)
        .translate({ x: this.knobOffX(), y: this.knobOffY() })
    }
    .width(this.stickRadius * 2)
    .height(this.stickRadius * 2)
    .position({ x: this.stickPosX(), y: this.stickPosY() })
    .visibility(this.floatingStickOn && !this.floatStickVisible ? Visibility.Hidden : Visibility.Visible)
    .onTouch((e: TouchEvent) => {
      const t = e.touches[0];
      if (t === undefined) return;
      if (e.type === TouchType.Down) {
        this.leftStickDown = true;
        this.stickTapEligible = this.stickTapOn;
        this.stickTapX = t.x;
        this.stickTapY = t.y;
        if (this.sprintLocked) this.sprintLocked = false;
        this.updateStick(t.x - this.stickCenterX, t.y - this.stickCenterY);
      } else if (e.type === TouchType.Move && this.leftStickDown) {
        if (this.stickTapEligible && Math.hypot(t.x - this.stickTapX, t.y - this.stickTapY) > 8) {
          this.stickTapEligible = false;
        }
        this.updateStick(t.x - this.stickCenterX, t.y - this.stickCenterY);
      } else if (e.type === TouchType.Up) {
        const tap: boolean = this.stickTapEligible && this.stickTapOn;
        this.stickTapEligible = false;
        this.releaseStick();
        if (tap) this.tapLeftStick();
      } else if (e.type === TouchType.Cancel) {
        this.stickTapEligible = false;
        this.releaseStick();
      }
    })
  }

  // 十字键整体控件（Glyphs.dpad）：十字 plate + 四臂金色按下块 + 四个箭头 + 中心点。
  @Builder
  DpadView() {
    Stack() {
      Path({ width: this.dpadR() * 2, height: this.dpadR() * 2 }).commands(this.dpadPath(this.dpadR()))
        .fill(this.editLayout ? '#99C49646' : C_WINE_90)
      // 按下臂块：Glyphs.dpad 里是 cx±arm / cy-half → cx±arm / cy-arm 的矩形（arm=half*0.36）。
      // 局部坐标里 half=half、arm=0.36*half，于是块宽=2*arm、块高=half-arm。
      if ((this.dpadDirs & 1) !== 0) {
        Rect({ width: this.dpadR() * 0.72, height: this.dpadR() * 0.64 })
          .fill(C_GOLD)
          .position({ x: this.dpadR() * 0.64, y: 0 })
      }
      if ((this.dpadDirs & 2) !== 0) {
        Rect({ width: this.dpadR() * 0.72, height: this.dpadR() * 0.64 })
          .fill(C_GOLD)
          .position({ x: this.dpadR() * 0.64, y: this.dpadR() * 1.36 })
      }
      if ((this.dpadDirs & 4) !== 0) {
        Rect({ width: this.dpadR() * 0.64, height: this.dpadR() * 0.72 })
          .fill(C_GOLD)
          .position({ x: 0, y: this.dpadR() * 0.64 })
      }
      if ((this.dpadDirs & 8) !== 0) {
        Rect({ width: this.dpadR() * 0.64, height: this.dpadR() * 0.72 })
          .fill(C_GOLD)
          .position({ x: this.dpadR() * 1.36, y: this.dpadR() * 0.64 })
      }
      Path({ width: this.dpadR() * 2, height: this.dpadR() * 2 }).commands(this.dpadPath(this.dpadR()))
        .fill('#00000000')
        .stroke(this.editLayout ? C_GOLD : C_BRONZE)
        .strokeWidth(this.dpadR() * 0.05)
      Path({ width: this.dpadR() * 2, height: this.dpadR() * 2 }).commands(this.dpadArrowPath(this.dpadR(), 0))
        .fill(this.dpadInk(0))
      Path({ width: this.dpadR() * 2, height: this.dpadR() * 2 }).commands(this.dpadArrowPath(this.dpadR(), 1))
        .fill(this.dpadInk(1))
      Path({ width: this.dpadR() * 2, height: this.dpadR() * 2 }).commands(this.dpadArrowPath(this.dpadR(), 2))
        .fill(this.dpadInk(2))
      Path({ width: this.dpadR() * 2, height: this.dpadR() * 2 }).commands(this.dpadArrowPath(this.dpadR(), 3))
        .fill(this.dpadInk(3))
      // 中心铜点：安卓 c.drawCircle(cx, cy, arm*0.35)。arm=0.36half → 直径 0.252half（=现在的 0.252R，正确）
      Circle({ width: this.dpadR() * 0.252, height: this.dpadR() * 0.252 })
        .fill(C_BRONZE)
    }
    .width(this.dpadR() * 2)
    .height(this.dpadR() * 2)
    .position({ x: this.padX('DPAD', this.padGeom('DPAD').x), y: this.padY('DPAD', this.padGeom('DPAD').y) })
    .onTouch((e: TouchEvent) => {
      if (this.editLayout) {
        if (e.type === TouchType.Down) {
          this.dragLastX = e.touches[0].x;
          this.dragLastY = e.touches[0].y;
        } else if (e.type === TouchType.Move) {
          const dx = e.touches[0].x - this.dragLastX;
          const dy = e.touches[0].y - this.dragLastY;
          this.dragLastX = e.touches[0].x;
          this.dragLastY = e.touches[0].y;
          this.movePad('DPAD', this.padX('DPAD', this.padGeom('DPAD').x) + dx,
            this.padY('DPAD', this.padGeom('DPAD').y) + dy);
        }
        return;
      }
      const t = e.touches[0];
      if (t === undefined) return;
      if (e.type === TouchType.Down || e.type === TouchType.Move) {
        this.dpadApply(this.dpadDirsAt(t.x, t.y));
      } else if (e.type === TouchType.Up || e.type === TouchType.Cancel) {
        this.dpadApply(0);
      }
    })
  }

  private dpadR(): number {
    return this.padGeom('DPAD').w / 2;
  }

  // 触点 → 手臂位（bit0 上 1 下 2 左 3 右）；中心 arm*0.35 内无方向，其余按 45° 扇区（斜向同时两臂）。
  private dpadDirsAt(px: number, py: number): number {
    const half: number = this.dpadR();
    const arm: number = half * 0.36;
    // ArkUI 的 onTouch 在不同版本可能给「组件内坐标」或「父容器坐标」：数值超出 2.5 倍半径
    // 就按父容器（760×352 设计面）解读，减去十字键左上角。
    let lx: number = px;
    let ly: number = py;
    if (lx > half * 2.5 || ly > half * 2.5 || lx < -half || ly < -half) {
      lx = px - this.padX('DPAD', this.padGeom('DPAD').x);
      ly = py - this.padY('DPAD', this.padGeom('DPAD').y);
    }
    const dx: number = lx - half;
    const dy: number = ly - half;
    if (Math.sqrt(dx * dx + dy * dy) < arm * 0.35) return 0;
    const a: number = Math.atan2(dy, dx) * 180 / Math.PI;
    const sector: number = Math.floor(((a + 360 + 22.5) % 360) / 45);
    if (sector === 0) return 8;
    if (sector === 1) return 8 | 2;
    if (sector === 2) return 2;
    if (sector === 3) return 4 | 2;
    if (sector === 4) return 4;
    if (sector === 5) return 4 | 1;
    if (sector === 6) return 1;
    return 8 | 1;
  }

  private dpadInk(dir: number): string {
    return (this.dpadDirs & (1 << dir)) !== 0 ? C_DEEP : C_GOLD;
  }

  private dpadApply(dirs: number): void {
    const prev: number = this.dpadDirs;
    if (prev === dirs) return;
    if ((prev & 1) !== 0 && (dirs & 1) === 0) this.release(NPAD_DUP);
    if ((prev & 2) !== 0 && (dirs & 2) === 0) this.release(NPAD_DDOWN);
    if ((prev & 4) !== 0 && (dirs & 4) === 0) this.release(NPAD_DLEFT);
    if ((prev & 8) !== 0 && (dirs & 8) === 0) this.release(NPAD_DRIGHT);
    if ((dirs & 1) !== 0 && (prev & 1) === 0) this.press(NPAD_DUP);
    if ((dirs & 2) !== 0 && (prev & 2) === 0) this.press(NPAD_DDOWN);
    if ((dirs & 4) !== 0 && (prev & 4) === 0) this.press(NPAD_DLEFT);
    if ((dirs & 8) !== 0 && (prev & 8) === 0) this.press(NPAD_DRIGHT);
    this.dpadDirs = dirs;
  }

  // 一个触屏控件按下时对应的 NpadButton 位集合（Controls.java:747 buttons()）：
  // 翔虫键是组合键，ZL|A / ZL|X / ZL|B / ZL|X|A，必须同时按、同时松。
  private ctlBits(c: Ctl): number[] {
    switch (c) {
      case Ctl.A: return [NPAD_A];
      case Ctl.B: return [NPAD_B];
      case Ctl.X: return [NPAD_X];
      case Ctl.Y: return [NPAD_Y];
      case Ctl.L: return [NPAD_L];
      case Ctl.R: return [NPAD_R];
      case Ctl.ZL: return [NPAD_ZL];
      case Ctl.ZR: return [NPAD_ZR];
      case Ctl.MINUS: return [NPAD_MINUS];
      case Ctl.PLUS: return [NPAD_PLUS];
      case Ctl.L3: return [NPAD_LSTICK];
      case Ctl.R3: return [NPAD_RSTICK];
      case Ctl.WIREBUG_A: return [NPAD_ZL, NPAD_A];
      case Ctl.WIREBUG_X: return [NPAD_ZL, NPAD_X];
      case Ctl.WIREBUG_B: return [NPAD_ZL, NPAD_B];
      case Ctl.WIREBUG_XA: return [NPAD_ZL, NPAD_X, NPAD_A];
      case Ctl.AUTO_RUN_R: return [NPAD_R];
      case Ctl.PALAMUTE: return [NPAD_A];
      default:
        if (isCombo(c)) {
          const ci: number = comboIndex(c);
          if (ci >= 0 && ci < this.combos.length) return this.combos[ci].bits;
        }
        return [];
    }
  }

  // 按下/释放一组位（翔虫键是两个甚至三个键一起按，安卓同样是整组下、整组上）
  private holdBits(bits: number[], down: boolean): void {
    for (const b of bits) {
      if (down) this.press(b); else this.release(b);
    }
  }

  private padBit(label: string): number {
    if (label === 'A') return NPAD_A;
    if (label === 'B') return NPAD_B;
    if (label === 'X') return NPAD_X;
    if (label === 'Y') return NPAD_Y;
    if (label === 'L') return NPAD_L;
    if (label === 'R') return NPAD_R;
    if (label === 'ZL') return NPAD_ZL;
    if (label === 'ZR') return NPAD_ZR;
    if (label === '−') return NPAD_MINUS;
    if (label === '+') return NPAD_PLUS;
    if (label === 'L3') return NPAD_LSTICK;
    if (label === 'R3') return NPAD_RSTICK;
    if (label === '▲') return NPAD_DUP;
    if (label === '▼') return NPAD_DDOWN;
    if (label === '◀') return NPAD_DLEFT;
    if (label === '▶') return NPAD_DRIGHT;
    if (label === '跑') return NPAD_LSTICK;
    if (label === '翔A' || label === '骑') return NPAD_A;
    if (label === '翔X') return NPAD_X;
    if (label === '翔B') return NPAD_B;
    return 0;
  }

  private padFs(label: string): number {
    if (label === 'A' || label === 'B' || label === 'X' || label === 'Y') return 18;
    if (label === 'L' || label === 'R') return 13;
    if (label === 'ZL' || label === 'ZR') return 13;
    if (label === '▲' || label === '▼' || label === '◀' || label === '▶') return 14;
    if (label === '跑') return 12;
    if (label === 'MOD') return 9;
    return 13;
  }

  // 特殊键按/抬：MOD 打开设置；翔A/X/B 先 ZL 再对应键，抬起一起释放；
  // PALAMUTE 对齐 modules/palamute_ride/RisePalamuteRide.rideButtons：按住输出 A。
  private padDownLabel(label: string): void {
    if (label === 'MOD') {
      this.setPadPressed(label, true);
      return;
    }
    if (label === '翔A' || label === '翔X' || label === '翔B') {
      this.press(NPAD_ZL);
      this.pressQuiet(label === '翔A' ? NPAD_A : label === '翔X' ? NPAD_X : NPAD_B);
      this.setPadPressed(label, true);
      return;
    }
    if (label === '骑') {
      this.press(NPAD_A);
      this.setPadPressed(label, true);
      return;
    }
    this.press(this.padBit(label));
    this.setPadPressed(label, true);
  }

  private padUpLabel(label: string): void {
    if (label === 'MOD') {
      this.setPadPressed(label, false);
      return;
    }
    if (label === '翔A' || label === '翔X' || label === '翔B') {
      this.release(NPAD_ZL);
      this.release(label === '翔A' ? NPAD_A : label === '翔X' ? NPAD_X : NPAD_B);
      this.setPadPressed(label, false);
      return;
    }
    if (label === '骑') {
      this.release(NPAD_A);
      this.setPadPressed(label, false);
      return;
    }
    this.release(this.padBit(label));
    this.setPadPressed(label, false);
  }

  // 按安卓 TouchPad.draw()（TouchPad.java:1667）的顺序逐控件绘制。
  // 参数与安卓一一对应：x/y 是中心、r 是半径、alpha 是整体透明度（这里固定 255）。
  // cw/ch：Canvas 组件的实际尺寸（vp）。不能拿 winW/winH 顶替——那两者是屏幕逻辑尺寸，
  // 一旦 Canvas 的父容器不是整屏，画出来的坐标和触点坐标就对不上，命中判定必然落空。
  private drawPadCanvas(cw: number, ch: number): void {
    const w: number = cw;
    const h: number = ch;
    if (w <= 0 || h <= 0) return;
    const ctx: CanvasRenderingContext2D = this.padCtx;
    ctx.clearRect(0, 0, w, h);
    // unit() = 屏高 * size/100；size = Controls.size（'controles'/size，默认 100）
    const u: number = unitOf(h, this.padScale);
    // 安卓 TouchPad:1552  int alpha = round(255 * cfg.opacity / 100f)
    // 这是绘制参数，不是组件不透明度：alpha 会传进每个 Glyphs 调用，同时决定底色浓淡和描边强度。
    const a0: number = Math.round((255 * this.padOpacity) / 100);
    const g: PadGlyphs = this.padGlyphs;
    // 一次性诊断：确认 Canvas 坐标系与 winW/winH 同量纲（vp），以及 A 键的实际半径
    if (!this.padDiagDone) {
      this.padDiagDone = true;
      hilog.info(0x4D485249, 'MHRisePad', 'canvas w=%{public}f h=%{public}f unit=%{public}f rA=%{public}f rDPAD=%{public}f screen=%{public}f x %{public}f',
        w, h, u, radiusOf(Ctl.A, u, 1), radiusOf(Ctl.DPAD, u, 1), this.winW, this.winH);
    }

    // 左摇杆：安卓在触点不在控件原位时是把整个摇杆"搬"到手指下（TouchPad:1576 translate）。
    // 这里同构：触点认领了 LSTICK，就以触点落点为圆心重画，并补上 R / LOCK 两个提示。
    const stickOwner: number = this.padStickTouch();
    // 编辑态画网格（安卓 TouchPad:1552 gridStep = 高/40），置于所有控件之下
    if (this.editLayout && this.padGridOn) {
      ctx.strokeStyle = 'rgba(196,150,70,0.18)';
      ctx.lineWidth = 1;
      const gs: number = h / 40;
      for (let gx = gs; gx < w; gx += gs) {
        ctx.beginPath(); ctx.moveTo(gx, 0); ctx.lineTo(gx, h); ctx.stroke();
      }
      for (let gy = gs; gy < h; gy += gs) {
        ctx.beginPath(); ctx.moveTo(0, gy); ctx.lineTo(w, gy); ctx.stroke();
      }
    }
    for (const c of DRAW_ORDER) {
      const p: Place = HOME[c as number];
      let x: number = this.padCx(c, w, h);
      let y: number = this.padCy(c, w, h);
      const sc: number = this.padScaleOf(c);
      const r: number = radiusOf(c, u, sc);
      const editHidden: boolean = this.editLayout && !this.padUserShown(c);
      // 安卓：editing 时未显示的 alpha/3、选中的强制 255（TouchPad:1572-1575）
      const A: number = this.editLayout && this.padSel === (c as number) ? 255
        : editHidden ? Math.round(a0 / 3) : a0;
      if (c === Ctl.LSTICK && stickOwner >= 0) {
        x = this.stickTouchCx;
        y = this.stickTouchCy;
        const kx: number = this.stickX;
        const ky: number = this.stickY;
        g.stick(ctx, x, y, r, kx, ky, this.leftStickDown, this.padPressed('L3'), A, 0, 0, 1.0);
        const dist: number = (r * this.sprintDistance) / 100;
        this.padMarker(x, y - dist, r, 'R', this.sprint);
        if (this.runLockOn) this.padMarker(x, y - dist - 0.5 * r, r, 'LOCK', this.sprintArmed);
        continue;
      }
      // 编辑态：隐藏的控件仍画出来（安卓 alpha/3），否则选不中、也拖不动
      if (!this.padShownAt(c) && !this.editLayout) continue;
      const down: boolean = c === Ctl.AUTO_ZR ? this.autoZrOn
        : c === Ctl.DPAD_TOGGLE ? this.showDpad
        : this.padPressed(this.ctlLabel(c));
      // outline 默认 100(%)，即 1.0（Controls.outline）
      const outline: number = this.padOutlineOf(c) / 100;

      // 单键外观（安卓 draw(): Controls.isButton(ctl) && cfg.styled(ctl) → drawButton → custom）
      // 摇杆、十字键、菜单齿轮的默认外观保持原样；其余按钮有自定义样式就走 custom。
      const isStylable: boolean = c !== Ctl.LSTICK && c !== Ctl.RSTICK && c !== Ctl.DPAD && c !== Ctl.MENU;
      if (isStylable && this.padStyled(c)) {
        const txt: string = this.ctlLabel(c);
        g.custom(ctx, x, y, r, this.padShapeOf(c) === 0 ? 1 : this.padShapeOf(c), this.padIconOf(c),
          txt, this.padHoldOf(c), down, A, COLOR_FILLS[this.padColorOf(c)], outline);
        continue;
      }

      if (c === Ctl.LSTICK) {
        // 已在上面的专属分支画过（跟随触点）；这里只在没被认领时画原位那只。
        const kx: number = this.stickX;
        const ky: number = this.stickY;
        g.stick(ctx, x, y, r, kx, ky, this.leftStickDown, down, A, 0, 0, outline);
      } else if (c === Ctl.RSTICK) {
        g.stick(ctx, x, y, r, this.camRx, this.camRy, this.camRx !== 0 || this.camRy !== 0, down, A, 0, 0, outline);
      } else if (c === Ctl.DPAD) {
        const dirs: number = this.padDpadDirs();
        g.dpad(ctx, x, y, dpadHalf(w, h, u, p.s), dirs, A, 0, outline);
      } else if (c === Ctl.A || c === Ctl.B || c === Ctl.X || c === Ctl.Y) {
        g.face(ctx, x, y, r, this.ctlLabel(c), down, A);
      } else if (c === Ctl.L || c === Ctl.R) {
        // shoulder(非扳机)：w = r*2, h = r*0.9
        g.shoulder(ctx, x, y, r * 2, r * 0.9, this.ctlLabel(c), false, c === Ctl.L, down, A);
      } else if (c === Ctl.ZL || c === Ctl.ZR) {
        // shoulder(扳机)：w = r*2, h = r*1.3
        g.shoulder(ctx, x, y, r * 2, r * 1.3, this.ctlLabel(c), true, c === Ctl.ZL, down, A);
      } else if (c === Ctl.MINUS) {
        g.small(ctx, x, y, r, Small.MINUS, down, A);
      } else if (c === Ctl.PLUS) {
        g.small(ctx, x, y, r, Small.PLUS, down, A);
      } else if (c === Ctl.MENU) {
        g.small(ctx, x, y, r, Small.MENU, down, A);
      } else if (c === Ctl.L3) {
        g.small(ctx, x, y, r, Small.L3, down, A);
      } else if (c === Ctl.R3) {
        g.small(ctx, x, y, r, Small.R3, down, A);
      } else if (c === Ctl.MOD) {
        // 安卓：MOD 走 custom(shape 1, icon, 文字 "MOD")
        g.custom(ctx, x, y, r, 1, 0, 'MOD', false, down, A, 0, outline);
      } else if (isWirebug(c)) {
        // 翔虫组合键（TouchPad:1676）：custom + 下方 keyLabel 标出实际按的键（ZL+A 等）
        const txt: string = this.ctlLabel(c);
        g.custom(ctx, x, y, r, 1, 0, txt, false, down, A, 0, outline);
        g.keyLabel(ctx, txt, x, y + r * 0.55, r, A);
      } else if (isCombo(c)) {
        // 组合键（TouchPad:1739）：两个交错的环 + 键名
        g.combo(ctx, x, y, r, this.ctlComboText(c), down, A);
      } else if (c === Ctl.AUTO_ZR || c === Ctl.AUTO_RUN_R || c === Ctl.PALAMUTE) {
        // 安卓 TouchPad:1685 这一组统一走 custom(shape 1, icon 0, 文字)；AUTO_* 是按"开关态"亮，
        // 不是按下态 —— 安卓用 cfg.autoZr / autoRunState 直接喂 down，语义等价于这里的 autoZrOn。
        g.custom(ctx, x, y, r, 1, 0, this.ctlLabel(c), false, down, A, 0, outline);
        // 骑乘键安卓默认给一张 controlIcon（没有图时退回字母），文字再标在下方
        if (c === Ctl.PALAMUTE) g.keyLabel(ctx, '骑', x, y + r * 0.55, r, A);
      }
    }
    // 编辑态：选中控件金色虚线圈（TouchPad.java:1574-1594 半径 ×1.25）
    if (this.editLayout && this.padSel >= 0) {
      const sc: Ctl = this.padSel as Ctl;
      const sx: number = this.padCx(sc, w, h);
      const sy: number = this.padCy(sc, w, h);
      const sr: number = radiusOf(sc, u, this.padScaleOf(sc)) * 1.25;
      ctx.save();
      ctx.setLineDash([sr * 0.22, sr * 0.16]);
      ctx.strokeStyle = 'rgba(226,182,92,0.95)';
      ctx.lineWidth = Math.max(1.5, sr * 0.035);
      ctx.beginPath();
      ctx.arc(sx, sy, sr, 0, Math.PI * 2);
      ctx.stroke();
      ctx.restore();
    }
    // 安卓 onDraw 末尾：if (!editing && wheel != null) drawWheel(c)
    if (this.wheelOpen) this.padDrawWheel();
  }

  // active（TouchPad.java:373）精简版：决定这个控件画不画、能不能按。
  // ---- 编辑布局（Canvas 版也能拖动）----
  // layoutPos 沿用旧版 760×352 设计坐标（左上角），Canvas 用实时 vp 与中心点：
  // 统一在这里换算，drawPadCanvas 与 hitTestAt 共用同一份。
  private ctlOf(c: Ctl): string {
    return this.ctlLabel(c);
  }

  // label 在 layoutPos 里的记录（找不到返回 null）
  private layoutFor(label: string): LayoutPos | null {
    for (const p of this.layoutPos) {
      if (p.label === label) return p;
    }
    return null;
  }

  // 控件在 canvas 上的中心（vp）：有布局用布局（760×352 左上角 → vp 中心），否则 HOME 比例。
  private padCx(c: Ctl, w: number, h: number): number {
    const lp: LayoutPos | null = this.layoutFor(this.ctlLabel(c));
    if (lp !== null) return (lp.x + (lp.w !== undefined ? lp.w : this.padGeomByLabel(lp.label).w) / 2) * (w / 760);
    return HOME[c as number].x * w;
  }
  private padCy(c: Ctl, w: number, h: number): number {
    const lp: LayoutPos | null = this.layoutFor(this.ctlLabel(c));
    if (lp !== null) return (lp.y + (lp.h !== undefined ? lp.h : this.padGeomByLabel(lp.label).h) / 2) * (h / 352);
    return HOME[c as number].y * h;
  }
  // 控件在 canvas 上的缩放（布局里存了就覆盖 HOME.s）
  private padScaleOf(c: Ctl): number {
    const lp: LayoutPos | null = this.layoutFor(this.ctlLabel(c));
    if (lp !== null && lp.s !== undefined && lp.s > 0) return lp.s;
    return HOME[c as number].s;
  }
  // 控件在 canvas 上是否显示。
  // 安卓 active(): 功能条件两种模式都生效；cfg.shown 仅非编辑态生效（editing 时 || editing 全画）。
  private padShownAt(c: Ctl): boolean {
    if (!this.padActive(c)) return false;
    if (this.editLayout) return true;
    return this.padUserShown(c);
  }
  // 用户设定（layout 的 shown 标记；无记录 = 显示）
  private padUserShown(c: Ctl): boolean {
    const lp: LayoutPos | null = this.layoutFor(this.ctlLabel(c));
    if (lp !== null && lp.shown === false) return false;
    return true;
  }
  // 单键外观（Controls.shape/icon/color/outline/hold/alpha，默认 0/0/0/100/false/100）
  private padShapeOf(c: Ctl): number {
    const lp: LayoutPos | null = this.layoutFor(this.ctlLabel(c));
    return lp !== null && lp.shape !== undefined ? lp.shape : 0;
  }
  private padIconOf(c: Ctl): number {
    const lp: LayoutPos | null = this.layoutFor(this.ctlLabel(c));
    return lp !== null && lp.icon !== undefined ? lp.icon : 0;
  }
  private padColorOf(c: Ctl): number {
    const lp: LayoutPos | null = this.layoutFor(this.ctlLabel(c));
    return lp !== null && lp.color !== undefined ? lp.color : 0;
  }
  private padOutlineOf(c: Ctl): number {
    const lp: LayoutPos | null = this.layoutFor(this.ctlLabel(c));
    return lp !== null && lp.outline !== undefined ? lp.outline : 100;
  }
  private padHoldOf(c: Ctl): boolean {
    const lp: LayoutPos | null = this.layoutFor(this.ctlLabel(c));
    return lp !== null && lp.hold === true;
  }
  private padStyled(c: Ctl): boolean {
    return this.padShapeOf(c) !== 0 || this.padIconOf(c) !== 0 || this.padColorOf(c) !== 0
      || this.padOutlineOf(c) !== 100 || this.padHoldOf(c);
  }

  // 拖动时把 vp 中心写回 layoutPos（存 760×352 左上角口径，w/h 取 PAD_GEOM 缺省）
  private movePadToVp(c: Ctl, cxVp: number, cyVp: number, w: number, h: number): void {
    const label: string = this.ctlLabel(c);
    const g: PadGeom = this.padGeomByLabel(label);
    const gw: number = g.w > 0 ? g.w : 0;
    const gh: number = g.h > 0 ? g.h : 0;
    // 安卓 TouchPad:709 把中心比例 clamp 到 0.02..0.98，再换回左上角设计面坐标
    const cxr: number = Math.max(0.02, Math.min(0.98, cxVp / w));
    const cyr: number = Math.max(0.03, Math.min(0.97, cyVp / h));
    const lx: number = cxr * 760 - gw / 2;
    const ly: number = cyr * 352 - gh / 2;
    const cur: LayoutPos | null = this.layoutFor(label);
    const nx: number = Math.max(0, Math.min(760 - gw, lx));
    const ny: number = Math.max(0, Math.min(352 - gh, ly));
    const ns: number = cur !== null && cur.s !== undefined ? cur.s : 1;
    const nshown: boolean = cur !== null && cur.shown !== undefined ? cur.shown : true;
    this.movePadFull(label, nx, ny, gw, gh, ns, nshown);
  }

  private padGeomByLabel(label: string): PadGeom {
    for (const g of PAD_GEOM) {
      if (g.label === label) return g;
    }
    // 不在 PAD_GEOM 里的控件（AUTO_ZR/COMBO/DPAD_TOGGLE/AUTO_RUN_R…）：
    // 按 HOME 比例反推设计面中心与尺寸（半径公式 unit=352 口径 → 2r）
    for (let i = 0; i < DRAW_ORDER.length; i++) {
      if (this.ctlLabel(DRAW_ORDER[i]) === label) {
        const p: Place = HOME[DRAW_ORDER[i] as number];
        const rr: number = radiusOf(DRAW_ORDER[i], 352, p.s);
        return { label: label, x: p.x * 760 - rr, y: p.y * 352 - rr, w: rr * 2, h: rr * 2 };
      }
    }
    return { label: label, x: 0, y: 0, w: 0, h: 0 };
  }

  // 控件当前的设计面矩形（760×352 左上角）：有布局用布局，否则几何表/HOME 推导。
  private padBoxOf(c: Ctl): PadGeom {
    const label: string = this.ctlLabel(c);
    const lp: LayoutPos | null = this.layoutFor(label);
    if (lp !== null) {
      const g: PadGeom = this.padGeomByLabel(label);
      return {
        label: label, x: lp.x, y: lp.y,
        w: lp.w !== undefined ? lp.w : g.w,
        h: lp.h !== undefined ? lp.h : g.h,
      };
    }
    return this.padGeomByLabel(label);
  }

  // 选中控件（编辑态）— 用来做金色虚线圈和预期拖动目标
  private padHitEdit(t: TouchObject, w: number, h: number): Ctl | null {
    const u: number = unitOf(h, this.padScale);
    for (let i = DRAW_ORDER.length - 1; i >= 0; i--) {
      const c: Ctl = DRAW_ORDER[i];
      const ctr: Point = { x: this.padCx(c, w, h), y: this.padCy(c, w, h) };
      if (hitTestAt(c, t.x, t.y, ctr, u, this.padScaleOf(c))) return c;
    }
    return null;
  }

  private padActive(c: Ctl): boolean {
    if (isWirebug(c) && !this.wirebugControlsOn) return false;
    if (isCombo(c) && this.ctlComboText(c).length === 0) return false;
    if (c === Ctl.DPAD_TOGGLE) return false;      // 由 VirtualPad 的 D-pad ± 按钮代替
    if (c === Ctl.PALAMUTE) return false;          // 骑乘按钮当前不开放
    if (c === Ctl.AUTO_RUN_R) return this.runLockOn;
    return true;
  }

  // 组合键的按钮名（Controls.names），空串 = 这个槽没配组合
  private ctlComboText(c: Ctl): string {
    const i: number = comboIndex(c);
    if (i < 0 || i >= this.combos.length) return '';
    const bits: number[] = this.combos[i].bits;
    if (bits.length === 0) return '';
    const names: string[] = [];
    for (const t of COMBO_TARGETS) {
      if (bits.indexOf(t.bit) >= 0) names.push(t.label);
    }
    return names.join('+');
  }

  // drawWheel（TouchPad.java:1619）：按住 L 拖出的道具轮盘。8 个扇区圆点，
  // 当前扇区高亮（绿 0xff67ffb2，半径 0.157r、描边 0.022r），其余 0.139r / 0.009r（0xbffad084）；
  // 取消时整环变红并打一个大 X。
  private padDrawWheel(): void {
    const w: number = this.padW();
    const h: number = this.padH();
    if (w <= 0 || h <= 0) return;
    const u: number = unitOf(h, this.padScale);
    const r: number = 0.15 * u;
    const x: number = this.wheelLX;
    const y: number = this.wheelLY;
    const ctx: CanvasRenderingContext2D = this.padCtx;
    ctx.beginPath();
    ctx.arc(x, y, r, 0, Math.PI * 2);
    ctx.lineWidth = h * 0.004;
    ctx.strokeStyle = this.wheelCancelled ? 'rgba(250,97,93,1)' : 'rgba(250,208,132,0.749)';
    ctx.stroke();
    if (this.wheelCancelled) {
      const d: number = r * 0.25;
      ctx.beginPath();
      ctx.moveTo(x - d, y - d);
      ctx.lineTo(x + d, y + d);
      ctx.moveTo(x + d, y - d);
      ctx.lineTo(x - d, y + d);
      ctx.lineWidth = h * 0.004;
      ctx.stroke();
      return;
    }
    for (let i = 0; i < 8; i++) {
      const a: number = (i * Math.PI) / 4;
      const on: boolean = i === this.wheelSector;
      ctx.beginPath();
      ctx.arc(x + r * 0.84 * Math.cos(a), y + r * 0.84 * Math.sin(a),
        r * (on ? 0.157 : 0.139), 0, Math.PI * 2);
      ctx.lineWidth = r * (on ? 0.022 : 0.009);
      ctx.strokeStyle = on ? 'rgba(103,255,178,1)' : 'rgba(250,208,132,0.749)';
      ctx.stroke();
    }
  }

  // MENU 的点击热区直径：与 Canvas 里 small(MENU) 的 r 同源，放大 1.6 倍方便手指
  private padMenuHit(): number {
    const h: number = this.padH();
    return radiusOf(Ctl.MENU, unitOf(h > 0 ? h : 352, this.padScale), this.padScaleOf(Ctl.MENU)) * 1.6;
  }

  // marker（TouchPad.java:1607）：摇杆上方的 R（冲刺已触发）/ LOCK（冲刺已锁）小药丸。
  private padMarker(cx: number, cy: number, r: number, label: string, on: boolean): void {
    const ctx: CanvasRenderingContext2D = this.padCtx;
    const w: number = label.length > 1 ? 0.38 * r : 0.215 * r;
    ctx.fillStyle = on ? 'rgba(62,170,114,0.878)' : 'rgba(90,56,30,0.690)';
    const x: number = cx - w, y: number = cy - 0.21 * r;
    const rw: number = w * 2, rh: number = 0.42 * r, rad: number = 0.20 * r;
    ctx.beginPath();
    ctx.moveTo(x + rad, y);
    ctx.lineTo(x + rw - rad, y);
    ctx.quadraticCurveTo(x + rw, y, x + rw, y + rad);
    ctx.lineTo(x + rw, y + rh - rad);
    ctx.quadraticCurveTo(x + rw, y + rh, x + rw - rad, y + rh);
    ctx.lineTo(x + rad, y + rh);
    ctx.quadraticCurveTo(x, y + rh, x, y + rh - rad);
    ctx.lineTo(x, y + rad);
    ctx.quadraticCurveTo(x, y, x + rad, y);
    ctx.closePath();
    ctx.fill();
    ctx.font = `${(label.length > 1 ? 0.20 : 0.25) * r}px HarmonyOS Sans SC, sans-serif`;
    ctx.fillStyle = 'rgba(255,234,192,1)';
    ctx.textAlign = 'center';
    const m: TextMetrics = ctx.measureText(label);
    const asc: number = m.fontBoundingBoxAscent !== undefined ? m.fontBoundingBoxAscent : 0;
    const dsc: number = m.fontBoundingBoxDescent !== undefined ? m.fontBoundingBoxDescent : 0;
    ctx.fillText(label, cx, cy + (asc - dsc) / 2);
  }

  // Ctl → Index.ets 里沿用的中文/符号标签
  private ctlLabel(c: Ctl): string {
    switch (c) {
      case Ctl.LSTICK: return 'L3';
      case Ctl.RSTICK: return 'R3';
      case Ctl.DPAD: return 'DPAD';
      case Ctl.A: return 'A';
      case Ctl.B: return 'B';
      case Ctl.X: return 'X';
      case Ctl.Y: return 'Y';
      case Ctl.L: return 'L';
      case Ctl.R: return 'R';
      case Ctl.ZL: return 'ZL';
      case Ctl.ZR: return 'ZR';
      case Ctl.MINUS: return '−';
      case Ctl.PLUS: return '+';
      case Ctl.L3: return 'L3';
      case Ctl.R3: return 'R3';
      case Ctl.MENU: return 'MENU';
      case Ctl.MOD: return 'MOD';
      case Ctl.AUTO_ZR: return '自动ZR';
      case Ctl.DPAD_TOGGLE: return 'D-pad';
      case Ctl.WIREBUG_A: return 'ZL+A';
      case Ctl.WIREBUG_X: return 'ZL+X';
      case Ctl.WIREBUG_B: return 'ZL+B';
      case Ctl.WIREBUG_XA: return 'ZL+XA';
      case Ctl.PALAMUTE: return '骑';
      case Ctl.AUTO_RUN_R: return '跑';
      default:
        if (isCombo(c)) return '组合' + (comboIndex(c) + 1);
        return '';
    }
  }

  // 十字键被按下的臂（bit0 上、1 下、2 左、3 右），对齐 Controls 的方向位
  private padDpadDirs(): number {
    let d: number = 0;
    if (this.padPressed('十字↑')) d |= 1;
    if (this.padPressed('十字↓')) d |= 2;
    if (this.padPressed('十字←')) d |= 4;
    if (this.padPressed('十字→')) d |= 8;
    return d;
  }

  // ---- 编辑态工具栏（对齐安卓 TouchPad.drawBar / barItem）----
  // 9 项：− + Edit Add Delete Hide Grid Reset Done；h = H*0.085, w = H*0.17, gap = h*0.3, y = H*0.18
  private editBarH(): number { return this.padH() * 0.085; }
  private editBarW(): number { return this.padH() * 0.17; }
  private editBarX(idx: number, total: number): number {
    const h: number = this.editBarH();
    const w: number = this.editBarW();
    const gap: number = h * 0.3;
    const all: number = total * w + (total - 1) * gap;
    const x0: number = (this.padW() - all) / 2;
    return x0 + idx * (w + gap);
  }
  private editBarY(): number { return this.padH() * 0.18; }

  // 工具栏动作（对齐 TouchPad.toolbar）
  private editBarAct(i: number): void {
    const sel: number = this.padSel;
    const c: number = i;
    void c;
    // 0=− 1=+ 2=Edit 3=Add 4=Delete 5=Hide 6=Grid 7=Reset 8=Done
    if (i === 0 || i === 1) {
      if (sel >= 0) {
        const ct: Ctl = sel as Ctl;
        const bx: PadGeom = this.padBoxOf(ct);
        const nowS: number = this.padScaleOf(ct);
        const ns: number = Math.max(0.5, Math.min(2.5, nowS + (i === 1 ? 0.1 : -0.1)));
        this.movePadFull(this.ctlLabel(ct), bx.x, bx.y, bx.w, bx.h, ns, this.padUserShown(ct));
      }
    } else if (i === 2) {
      // Edit = 单键外观编辑（安卓 SettingsMenu.editControl）：打开外观面板
      if (sel >= 0) this.editStyleOpen = !this.editStyleOpen;
    } else if (i === 3) {
      // Add = 找第一个空闲组合槽（安卓 Controls.freeCombo）：显示它并居中选中
      let free: number = -1;
      for (let k = 0; k < this.combos.length; k++) {
        if (this.combos[k].bits.length === 0) { free = k; break; }
      }
      if (free < 0) {
        this.editHint = '没有空闲组合槽（见设置 → 组合键）';
      } else {
        const cc: Ctl = ((Ctl.COMBO1 as number) + free) as Ctl;
        const label: string = this.ctlLabel(cc);
        const g: PadGeom = this.padGeomByLabel(label);
        this.movePadFull(label, (760 - g.w) / 2, (352 - g.h) / 2, g.w, g.h, 1, true);
        this.padSel = cc as number;
        this.editHint = '已选空闲槽 ' + label + '，请在设置 → 组合键绑定输出';
      }
    } else if (i === 4) {
      if (sel >= 0) {
        const ct: Ctl = sel as Ctl;
        if (isCombo(ct)) {
          // 删除已添加组合：清位置与显示，恢复默认
          const label: string = this.ctlLabel(ct);
          const out: LayoutPos[] = this.layoutPos.slice().filter((p: LayoutPos) => p.label !== label);
          this.layoutPos = out;
          this.padSel = -1;
        } else {
          this.editHint = '普通键不能删除，用「隐藏」';
        }
      }
    } else if (i === 5) {
      if (sel >= 0) {
        const ct: Ctl = sel as Ctl;
        if (ct !== Ctl.MENU) {
          const bx: PadGeom = this.padBoxOf(ct);
          this.movePadFull(this.ctlLabel(ct), bx.x, bx.y, bx.w, bx.h, this.padScaleOf(ct), !this.padUserShown(ct));
        }
      }
    } else if (i === 6) {
      this.padGridOn = !this.padGridOn;
    } else if (i === 7) {
      this.resetLayout(true);
    } else if (i === 8) {
      this.editLayout = false;
      this.padSel = -1;
      this.editHint = '';
      this.editStyleOpen = false;
      void this.saveLayout();
    }
  }

  @Builder
  PadEditBar() {
    // 工具栏（9 项）以绝对坐标叠在 Canvas 之上（Canvas 为全屏 100%）
    ForEach([0, 1, 2, 3, 4, 5, 6, 7, 8], (i: number) => {
      Text(this.editBarLabel(i))
        .fontSize(Math.max(9, this.padH() * 0.034))
        .fontColor(i === 8 ? '#281010' : '#F0E4C8')
        .textAlign(TextAlign.Center)
        .width(this.editBarW())
        .height(this.editBarH())
        .backgroundColor(i === 8 ? '#F0E2B65C' : '#F0281010')
        .borderRadius(4)
        .borderWidth(1)
        .borderColor('#C49646')
        .position({ x: this.editBarX(i, 9), y: this.editBarY() })
        .hitTestBehavior(HitTestMode.Block)
        .onClick(() => { this.editBarAct(i); })
    }, (i: number) => '' + i)
    // 下方提示（安卓 hint：工具栏下方一条，按需显示）
    if (this.editLayout && this.editStyleOpen && this.padSel >= 0) { this.PadEditStylePanel() }
    if (this.editHint.length > 0) {
      Text(this.editHint)
        .fontSize(Math.max(9, this.padH() * 0.03))
        .fontColor('#F0E4C8')
        .textAlign(TextAlign.Center)
        .width('100%')
        .position({ x: 0, y: this.editBarY() + this.editBarH() * 1.25 })
    }
  }

  private editStyleLabel(kind: number): string {
    const c: Ctl = this.padSel as Ctl;
    if (kind === 0) return ['默认', '圆', '圆角方', '方'][this.padShapeOf(c)];
    if (kind === 1) return ['无', '↑', '↓', '←', '→', '★', '◆', '盾', '刃', '准星', '−'][this.padIconOf(c)];
    if (kind === 2) return ['默认', '黑', '红', '蓝', '绿', '紫', '灰', '透明'][this.padColorOf(c)];
    return (this.padHoldOf(c) ? '按住' : '点按');
  }
  private editStyleCycle(kind: number): void {
    if (this.padSel < 0) return;
    const c: Ctl = this.padSel as Ctl;
    let sh: number = this.padShapeOf(c);
    let ic: number = this.padIconOf(c);
    let cl: number = this.padColorOf(c);
    let ho: boolean = this.padHoldOf(c);
    if (kind === 0) sh = (sh + 1) % 4;
    else if (kind === 1) ic = (ic + 1) % 11;
    else if (kind === 2) cl = (cl + 1) % 8;
    else ho = !ho;
    this.setPadStyle(c, sh, ic, cl, this.padOutlineOf(c), ho);
  }
  private editOutlineStep(delta: number): void {
    if (this.padSel < 0) return;
    const c: Ctl = this.padSel as Ctl;
    const no: number = Math.max(0, Math.min(300, this.padOutlineOf(c) + delta));
    this.setPadStyle(c, this.padShapeOf(c), this.padIconOf(c), this.padColorOf(c), no, this.padHoldOf(c));
  }

  @Builder
  PadEditStylePanel() {
    Column({ space: 4 }) {
      Text(this.padSel >= 0 ? ('外观：' + this.ctlLabel(this.padSel as Ctl)) : '外观')
        .fontSize(12).fontColor('#E2B65C')
      Row({ space: 6 }) {
        this.Chip({label: '形状 ' + this.editStyleLabel(0), on: false, tap: () => { this.editStyleCycle(0); }})
        this.Chip({label: '图标 ' + this.editStyleLabel(1), on: false, tap: () => { this.editStyleCycle(1); }})
      }
      Row({ space: 6 }) {
        this.Chip({label: '底色 ' + this.editStyleLabel(2), on: false, tap: () => { this.editStyleCycle(2); }})
        this.Chip({label: this.editStyleLabel(3), on: false, tap: () => { this.editStyleCycle(3); }})
      }
      Row({ space: 6 }) {
        this.Chip({label: '描边 −', on: false, tap: () => { this.editOutlineStep(-10); }})
        this.Chip({label: '描边 ' + this.padOutlineOf(this.padSel as Ctl), on: false, tap: () => { /* display */ }})
        this.Chip({label: '描边 +', on: false, tap: () => { this.editOutlineStep(10); }})
      }
    }
    .padding(8)
    .backgroundColor('#CC281010')
    .borderRadius(6)
    .borderWidth(1)
    .borderColor('#C49646')
    .position({ x: 16, y: this.editBarY() + this.editBarH() * 1.8 })
    // 阻断触摸穿透到下层 Canvas（否则点 chip 会顺带选中/拖动画布上的控件）
    .hitTestBehavior(HitTestMode.Block)
  }

  private editBarLabel(i: number): string {
    switch (i) {
      case 0: return '−';
      case 1: return '+';
      case 2: return '编辑';
      case 3: return '添加';
      case 4: return '删除';
      case 5: return (this.padSel >= 0 && !this.padUserShown(this.padSel as Ctl)) ? '显示' : '隐藏';
      case 6: return this.padGridOn ? '网格✓' : '网格';
      case 7: return '重置';
      default: return '完成';
    }
  }

  // ---- Canvas 版虚拟按键：逐行移植 Glyphs.java -------------------------------------------
  // 与旧的 Path 组件版本并存（旧版保留在 VirtualPad 里作对照）。
  // 为什么用 Canvas：ArkUI 的 Path 不支持 lineJoin/lineCap，描边宽度会被外层 scale 放大，
  // 也无法真正挖孔（齿轮内圈）。Canvas 的 arc/quadraticCurveTo/fill/stroke 与安卓 Canvas 一一对应。
  @Builder
  PadCanvas() {
    Canvas(this.padCtx)
      .width('100%')
      .height('100%')
      .hitTestBehavior(HitTestMode.Transparent)
      .onReady(() => {
        // onReady 时量一次真实尺寸：Canvas 自己的 vp 尺寸才是绘制与命中的共同基准
        this.padSizeW = this.padCvW;
        this.padSizeH = this.padCvH;
        this.drawPadCanvas(this.padSizeW, this.padSizeH);
      })
      // 触摸必须由 Canvas 自己接管：Canvas 没有子组件，子组件级 onTouch（旧 VirtualPad）一旦
      // 不渲染，按键就只剩图画、没有任何触点落到 mhrise.setButton 上。
      // 命中判定走 PadGeometry.hitTest（TouchPad.java:406 逐行移植），未命中交给 XComponent。
      .onTouch((event: TouchEvent) => { this.onPadCanvasTouch(event); })
      .onAreaChange((o: Area, n: Area) => {
        this.padCvW = this.areaLen(n.width);
        this.padCvH = this.areaLen(n.height);
        if (Math.abs(this.padCvW - this.padSizeW) > 0.5 || Math.abs(this.padCvH - this.padSizeH) > 0.5) {
          this.padSizeW = this.padCvW;
          this.padSizeH = this.padCvH;
        }
        this.drawPadCanvas(this.padCvW, this.padCvH);
      })
  }

  // 按下态会变，Canvas 必须每帧重画一次；否则按键永远停在"没按"的画面（读者看到的"点了没反应"）。
  // 安卓是 onDraw + invalidate，这里用 60fps 的 DisplaySync 循环，画面与输入同步。
  private startPadLoop(): void {
    if (this.padLoop >= 0) return;
    try {
      const ds: displaySync.DisplaySync = displaySync.create();
      ds.setExpectedFrameRateRange({ expected: 60, min: 30, max: 120 });
      ds.on('frame', () => {
        // 运行时层的齿轮点按请求：打开设置面板（旧 ArkUI 热区已拆除，这是唯一的设置入口）。
        if (this.playing) {
          try {
            if (mhrise.touchOverlay('pollSettings') === 1) this.openSettings();
          } catch (eP) { /* older runtime */ }
          try {
            if (mhrise.touchOverlay('pollVibrate') === 1 && this.vibLevel > 0 &&
                Date.now() - this.lastGameVib >= 50) {
              vibrator.startVibration({ type: 'time', duration: VIB_MS[this.vibLevel] }, { id: 0, usage: 'touch' });
            }
          } catch (eV) { /* older runtime */ }
          // 编辑器里拖动 ITEM BAR 框：运行时回报新的 HUD 偏移 -> 应用到游戏原生道具栏（hud part 1）。
          try {
            const hs: string = mhrise.touchHudPoll() as string;
            if (hs.length > 0) {
              const pp: string[] = hs.split(',');
              const dxv: number = Number(pp[0]);
              const dyv: number = Number(pp[1]);
              if (!Number.isNaN(dxv) && !Number.isNaN(dyv)) {
                if (this.hudPartPos.length < 14) this.hudPartPos = new Array<number>(14).fill(0);
                this.hudPartPos[2] = Math.max(-1, Math.min(1, dxv));
                this.hudPartPos[3] = Math.max(-1, Math.min(1, dyv));
                this.hudPartPos = this.hudPartPos.slice();
                this.publishHudAdjust();
                this.saveHudAdjust();
              }
            }
          } catch (eH) { /* older runtime */ }
          // 温度/热等级：batteryInfo/thermal 是同步系统查询，每 2 秒一次，推给运行时 HUD（XTH 同款）。
          this.devStatsTick++;
          if (this.devStatsTick >= 120) {
            this.devStatsTick = 0;
            let temp: number = -2147483648;
            let level: number = -1;
            let uv: number = 0;
            let ma: number = 0;
            try {
              const t: number = batteryInfo.batteryTemperature;
              if (typeof t === 'number' && !isNaN(t)) temp = Math.round(t);
              const v: number = batteryInfo.voltage;         // µV
              if (typeof v === 'number' && !isNaN(v)) uv = Math.round(v);
              const c: number = batteryInfo.nowCurrent;      // mA, 负数 = 充电
              if (typeof c === 'number' && !isNaN(c)) ma = Math.round(c);
            } catch (eT) { /* ignore */ }
            try {
              const lv: number = thermal.getLevel();
              if (typeof lv === 'number') level = lv;
            } catch (eL) { /* ignore */ }
            try { mhrise.setDeviceStats(temp, level, uv, ma); } catch (eD) { /* older runtime */ }
          }
        }
      });
      ds.start();
      this.padSync = ds;
      this.padLoop = 0;
    } catch (e) {
      this.padLoop = -1;
    }
  }

  private stopPadLoop(): void {
    if (this.padSync !== undefined) {
      try { this.padSync.stop(); } catch (e) { /* ignore */ }
      this.padSync = undefined;
    }
    this.padLoop = -1;
  }

  // 安卓 TouchPad.java 的触点状态机精简版：按下认领控件，抬起按认领的控件释放。
  // key 用 TouchObject.id（以手指 id 区分多点）。
  private onPadCanvasTouch(event: TouchEvent): void {
    const now: number = Date.now();
    const pts: TouchObject[] = event.changedTouches.length > 0 ? event.changedTouches : event.touches;
    // 编辑布局：按下选控件/开始拖，移动改位置，抬手存盘；期间不向游戏送任何按键。
    if (this.editLayout) {
      for (const t of pts) {
        if (event.type === TouchType.Down) this.padEditDown(t);
        else if (event.type === TouchType.Move) this.padEditMove(t);
        else if (event.type === TouchType.Up || event.type === TouchType.Cancel) this.padEditUp(t, event.type === TouchType.Cancel);
      }
      return;
    }
    if (event.type === TouchType.Down) {
      for (const t of pts) this.padCanvasDown(t, now);
    } else if (event.type === TouchType.Move) {
      for (const t of event.touches) this.padCanvasMove(t, now);
    } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      for (const t of pts) this.padCanvasUp(t, event.type === TouchType.Cancel);
    }
  }

  // 进入编辑布局：先把正在按的触屏键全部松掉（安卓 startEditing: pad.releaseAll()）
  private enterEditLayout(): void {
    this.padTouchCtl.forEach((c: number) => {
      this.holdBits(this.ctlBits(c as Ctl), false);
    });
    this.padTouchCtl.clear();
    this.leftStickDown = false;
    this.dpadApply(0);
    this.ifWheelEndWheel();
    this.pressedLabels = [];
    this.editLayout = true;
    this.padSel = -1;
    this.editHint = '';
    this.editStyleOpen = false;
    this.editActive = false;
  }

  private ifWheelEndWheel(): void {
    if (this.padWheelOpen) this.endWheel();
  }

  // ---- 编辑布局触摸（安卓 TouchPad.pointerDown 的 editing 分支）----
  private padEditDown(t: TouchObject): void {
    const w: number = this.padW();
    const h: number = this.padH();
    const c: Ctl | null = this.padHitEdit(t, w, h);
    hilog.info(0x4D485249, 'MHRisePad', 'editDown x=%{public}f y=%{public}f w=%{public}f h=%{public}f hit=%{public}s sel=%{public}d',
      t.x, t.y, w, h, c === null ? '-' : this.ctlLabel(c), this.padSel);
    if (c === null) { this.editActive = false; return; }
    this.padSel = c as number;
    this.editActive = true;
    const ctr = this.padCx(c, w, h);
    const ctrY = this.padCy(c, w, h);
    this.editDx = ctr - t.x;
    this.editDy = ctrY - t.y;
    // 拖动期间不向游戏送按键（安卓 editing 下 pointerDown 直接 return）
  }

  private padEditMove(t: TouchObject): void {
    if (!this.editActive || this.padSel < 0) return;
    const w: number = this.padW();
    const h: number = this.padH();
    if (w <= 0 || h <= 0) return;
    const c: Ctl = this.padSel as Ctl;
    let nx: number = t.x + this.editDx;
    let ny: number = t.y + this.editDy;
    if (this.padGridOn) {
      const g: number = h / 40;
      nx = Math.round(nx / g) * g;
      ny = Math.round(ny / g) * g;
    }
    this.movePadToVp(c, nx, ny, w, h);
  }

  private padEditUp(t: TouchObject, cancel: boolean): void {
    if (!this.editActive) return;
    this.editActive = false;
    // 抬手立即存盘（TouchPad.java:753 if (editing) host.layoutChanged()）
    void t; void cancel;
    void this.saveLayout();
  }

  // 当前有没有触点认领了左摇杆（-1 = 没有）。用来决定摇杆画在原位还是画在手指下。
  private padStickTouch(): number {
    for (const e of this.padTouchCtl.entries()) {
      if (e[1] === Ctl.LSTICK) return e[0];
    }
    return -1;
  }

  // 屏幕尺寸（vp）：Canvas 的 CSS 坐标系与 winW/winH 同量纲，命中判定统一用这一套。
  private padW(): number {
    if (this.padCvW > 0) return this.padCvW;
    return this.winW > 0 ? this.winW : this.surfW;
  }
  private padH(): number {
    if (this.padCvH > 0) return this.padCvH;
    return this.winH > 0 ? this.winH : this.surfH;
  }

  // 安卓 TouchPad.pointerDown：从后往前（后画的在上层）找第一个命中的控件。
  private padCanvasDown(t: TouchObject, now: number): void {
    if (this.padTouchCtl.has(t.id)) return;
    const w: number = this.padW();
    const h: number = this.padH();
    if (w <= 0 || h <= 0) return;
    const u: number = unitOf(h, this.padScale);
    for (let i = DRAW_ORDER.length - 1; i >= 0; i--) {
      const c: Ctl = DRAW_ORDER[i];
      if (c === Ctl.DPAD && !this.showDpad) continue;
      if (!this.padShownAt(c)) continue;
      const sc: number = this.padScaleOf(c);
      const ctr: Point = { x: this.padCx(c, w, h), y: this.padCy(c, w, h) };
      if (!hitTestAt(c, t.x, t.y, ctr, u, sc)) continue;
      this.padTouchCtl.set(t.id, c as number);
      this.padHoldCtl(c, sc, u, t.x, t.y, t.id, now);
      return;
    }
    this.padMissDown(t, now);
  }

  // 命中控件后按下对应按键（bit 全走 Index 里已有的 padBit，与旧 VirtualPad 完全一致）
  private padHoldCtl(c: Ctl, scale: number, u: number, x: number, y: number, id: number, now: number): void {
    if (c === Ctl.LSTICK) {
      this.stickTouchCx = this.padCx(Ctl.LSTICK, this.padW(), this.padH());
      this.stickTouchCy = this.padCy(Ctl.LSTICK, this.padW(), this.padH());
      this.leftStickDown = true;
      this.stickTapEligible = this.stickTapOn;
      this.stickTapX = x;
      this.stickTapY = y;
      if (this.sprintLocked) this.sprintLocked = false;
      this.updateStick(0, 0);
      return;
    }
    if (c === Ctl.RSTICK) {
      // 右摇杆按下 = R3 键（安卓 RSTICK 的点击语义），不做位移摇杆
      this.press(NPAD_RSTICK);
      this.setPadPressed('R3', true);
      return;
    }
    if (c === Ctl.DPAD) {
      this.dpadDirs = -1;   // 强制 dpadApply 认为"上一态未知"，先释放再按下
      this.padDpadAt(x, y, u, scale, true);
      return;
    }
    const label: string = this.ctlLabel(c);
    this.holdBits(this.ctlBits(c), true);
    this.setPadPressed(label, true);
    // 按住 L/R 滑动道具轮盘（安卓 slide_switch）
    if ((c === Ctl.L || c === Ctl.R) && this.slideSwitchOn) {
      this.padWheelDown(x, y, c === Ctl.L);
    }
    void now;
  }

  private padCanvasMove(t: TouchObject, now: number): void {
    const c: number | undefined = this.padTouchCtl.get(t.id);
    if (c === undefined) {
      // 没认领控件的触点 = 背景（镜头滑动 / 原来送原生触点那一路）
      const f: CameraFinger | undefined = this.camFingers.get(t.id);
      if (f !== undefined) this.camSwipeMove(f, t.x, t.y, now);
      else this.sendTouchEx(t.id, t.x, t.y, 3);
      const bt: BlankTouch | undefined = this.blankTouches.get(t.id);
      if (bt === undefined) return;
      if (Math.hypot(t.x - bt.x, t.y - bt.y) > 14) bt.moved = true;
      return;
    }
    if (c === Ctl.LSTICK) {
      if (this.stickTapEligible && Math.hypot(t.x - this.stickTapX, t.y - this.stickTapY) > 8) {
        this.stickTapEligible = false;
      }
      this.updateStick(t.x - this.stickTouchCx, t.y - this.stickTouchCy);
      return;
    }
    if (c === Ctl.DPAD) {
      const h: number = this.padH();
      this.padDpadAt(t.x, t.y, unitOf(h, this.padScale), this.padScaleOf(Ctl.DPAD), false);
      return;
    }
    if ((c === Ctl.L || c === Ctl.R) && this.padWheelOpen) this.aimWheel(t.x, t.y);
  }

  private padCanvasUp(t: TouchObject, cancel: boolean): void {
    const c: number | undefined = this.padTouchCtl.get(t.id);
    if (c === undefined) { this.padMissUp(t, cancel); return; }
    this.padTouchCtl.delete(t.id);
    if (c === Ctl.LSTICK) {
      const tap: boolean = this.stickTapEligible && this.stickTapOn;
      this.stickTapEligible = false;
      this.releaseStick();
      if (tap && !cancel) this.tapLeftStick();
      return;
    }
    if (c === Ctl.RSTICK) {
      this.release(NPAD_RSTICK);
      this.setPadPressed('R3', false);
      return;
    }
    if (c === Ctl.DPAD) {
      this.dpadApply(0);
      return;
    }
    const label: string = this.ctlLabel(c);
    this.holdBits(this.ctlBits(c), false);
    this.setPadPressed(label, false);
    if (this.padWheelOpen) this.endWheel();
  }

  // 十字键：触点落在半宽内 → 按 45° 扇区求臂位（复用 VirtualPad 的 dpadDirsAt 公式）
  private padDpadAt(px: number, py: number, u: number, scale: number, force: boolean): void {
    const ctr: Point = { x: this.padCx(Ctl.DPAD, this.padW(), this.padH()), y: this.padCy(Ctl.DPAD, this.padW(), this.padH()) };
    const half: number = radiusOf(Ctl.DPAD, u, scale);
    const arm: number = half * 0.36;
    const dx: number = px - ctr.x;
    const dy: number = py - ctr.y;
    if (Math.sqrt(dx * dx + dy * dy) < arm * 0.35) {
      if (force) this.dpadDirs = 0;
      this.dpadApply(0);
      return;
    }
    const a: number = Math.atan2(dy, dx) * 180 / Math.PI;
    const sector: number = Math.floor(((a + 360 + 22.5) % 360) / 45);
    let d: number = 0;
    if (sector === 0) d = 8;
    else if (sector === 1) d = 8 | 2;
    else if (sector === 2) d = 2;
    else if (sector === 3) d = 4 | 2;
    else if (sector === 4) d = 4;
    else if (sector === 5) d = 4 | 1;
    else if (sector === 6) d = 1;
    else d = 8 | 1;
    if (force && this.dpadDirs === d) this.dpadDirs = 0;
    this.dpadApply(d);
  }

  // 按住 L/R 起轮盘：中心取该键中心（安卓 beginWheel 用按键中心）
  private padWheelDown(x: number, y: number, left: boolean): void {
    if (!this.wheelSlideOn) return;
    const c: Ctl = left ? Ctl.L : Ctl.R;
    this.wheelLX = this.padCx(c, this.padW(), this.padH());
    this.wheelLY = this.padCy(c, this.padW(), this.padH());
    this.padWheelX0 = x;
    this.padWheelY0 = y;
    this.padWheelLeft = left;
    this.padWheelOpen = true;
  }

  // 没砸到任何控件 → 当成背景：走原来 XComponent 上的那套逻辑（镜头滑动 / 轻点 A / 送原生触点）
  private padMissDown(t: TouchObject, now: number): void {
    if (this.radialDown(t.id, t.x, t.y)) return;
    if (this.itemBarHits(t.x, t.y) && this.itemBarDown(t.id, t.x, t.y)) return;
    if (!this.camFingerDown(t.id, t.x, t.y, now)) this.sendTouchEx(t.id, t.x, t.y, 1);
    if (this.blankAEnabled()) this.blankTouches.set(t.id, { x: t.x, y: t.y, t: now, moved: false });
  }

  private padMissUp(t: TouchObject, cancel: boolean): void {
    if (this.itemBarTouch !== null && this.itemBarTouch.id === t.id) {
      if (cancel) this.itemBarCancel(); else this.itemBarUp(t.id, t.x, t.y);
      return;
    }
    if (this.camFingers.delete(t.id)) this.camFingerUp();
    else this.sendTouchEx(t.id, t.x, t.y, cancel ? 2 : 0);
    // 轻点空白 = 短促按 A（安卓 blank_area_as_A）；拖动过、超时或取消都不算轻点
    const bt: BlankTouch | undefined = this.blankTouches.get(t.id);
    this.blankTouches.delete(t.id);
    if (cancel || bt === undefined) return;
    if (!bt.moved && this.blankAEnabled() && Date.now() - bt.t < 1000) {
      this.pressQuiet(NPAD_A);
      if (this.blankATimer >= 0) clearTimeout(this.blankATimer);
      this.blankATimer = setTimeout(() => { this.release(NPAD_A); this.blankATimer = -1; }, 90);
    }
  }

  @Builder
  VirtualPad() {
    // Layout in vp; designed for a 2848x1320 landscape surface (~760x352 vp).
    // Geometry comes from PAD_GEOM (Android layout1219: centre-fraction × screen, radius formula).
    Stack() {
      // 浮动左摇杆捕获区：左下空白按下时在该点显示摇杆（安卓 floating_left_stick）。
      // 放在 Stack 底层，按键/D-pad 仍优先接收自己的触控。
      if (this.floatingStickOn && !this.editLayout) {
        Row()
          .width(this.floatZoneW())
          .height(this.floatZoneH())
          .backgroundColor('#01000000')
          .position({ x: 0, y: this.floatZoneY() })
          .onTouch((e: TouchEvent) => { this.onFloatStickTouch(e); })
      }
      this.StickBase()
      ForEach(PAD_GEOM, (g: PadGeom) => {
        if (g.label !== 'DPAD') {
          this.PadBtn(g.label, this.padBit(g.label), g.x, g.y, g.w, g.h, this.padFs(g.label))
        }
      }, (g: PadGeom) => g.label)
      // 十字键是一个整体控件（Glyphs.dpad），不是四个按钮
      if (this.showDpad) {
        this.DpadView()
      }
      // 右下空白 44×44 R3 区：轻点触发 NPAD_RSTICK（无右摇杆控件，用触控区补 R3）。
      if (this.stickTapOn) {
        Row()
          .width(44)
          .height(44)
          .borderRadius(22)
          .backgroundColor('#22000000')
          .position({
            x: (this.surfW > 0 ? this.surfW : 760) * 0.88 - 22,
            y: (this.surfH > 0 ? this.surfH : 352) * 0.88 - 22
          })
          .onClick(() => { this.tapRightStick(); })
      }
      // 安卓 DPAD_TOGGLE（屏幕上小黄圆「D-pad ±」）：切换十字键显示
      Text('D-pad ±')
        .fontSize(10).fontColor('#E2B65C').textAlign(TextAlign.Center)
        .width(56).height(28)
        .backgroundColor('#7A4A1816')
        .borderRadius(14).borderWidth(1).borderColor('#C49646')
        .position({ x: 200, y: 196 })
        .onClick(() => {
          this.dpadApply(0);
          this.showDpad = !this.showDpad;
          this.padPref('show_dpad', this.showDpad ? '1' : '0');
        })
      // 动作轮盘分支（action_wheel）：主键按下后显示 4 方向分支（仅启用时）
      if (this.wheelOpenMain >= 0 && this.wheelEnabled[this.wheelOpenMain]) {
        ForEach([0,1,2,3], (d: number) => {
          if (this.wheelCombo[this.wheelOpenMain][d] >= 1) {
            Text(this.wheelComboLabel(this.wheelOpenMain, d))
              .fontSize(11).fontColor('#E2B65C').textAlign(TextAlign.Center)
              .width(52).height(26)
              .backgroundColor('#7A4A1816').borderRadius(13).borderWidth(1).borderColor('#C49646')
              .position({
                x: (this.wheelOpenMain === 0 ? 689 : this.wheelOpenMain === 1 ? 643 : 698) + [0, 40, 0, -40][d] - 4,
                y: (this.wheelOpenMain === 0 ? 140 : this.wheelOpenMain === 1 ? 91 : 57) + [-40, 0, 40, 0][d] + 8
              })
              .hitTestBehavior(HitTestMode.None)
          }
        }, (d: number) => '' + d)
      }
      if (this.wheelOpen) {
        Stack() {
          Circle({ width: WHEEL_RING * 2, height: WHEEL_RING * 2 })
            .fill('#22000000')
            .stroke('#99C49646')
            .strokeWidth(2)
          if (this.wheelSector >= 0) {
            Circle({ width: 18, height: 18 })
              .fill('#E2B65C')
              .position({
                x: WHEEL_RING + Math.cos(this.wheelSector * Math.PI / 4) * WHEEL_RING - 9,
                y: WHEEL_RING + Math.sin(this.wheelSector * Math.PI / 4) * WHEEL_RING - 9
              })
          }
        }
        .width(WHEEL_RING * 2)
        .height(WHEEL_RING * 2)
        .position({
          x: this.wheelLX - WHEEL_RING,
          y: Math.max(this.wheelLY, WHEEL_RING) - WHEEL_RING
        })
        .hitTestBehavior(HitTestMode.None)
      }
      if (this.sprintLocked) {
        Text('LOCK')
          .fontSize(11)
          .fontColor('#E2B65C')
          .backgroundColor('#992A1E1E')
          .borderRadius(6)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .position({ x: this.stickCenterX - 24, y: this.stickCenterY - 96 })
          .hitTestBehavior(HitTestMode.None)
      }
    }
    .width(760)
    .height(352)
    .opacity(this.padOpacity / 100)
    .scale({
      x: this.padScale / 100 * (this.winW > 0 ? this.winW / 760 : 1),
      y: this.padScale / 100 * (this.winH > 0 ? this.winH / 352 : 1),
      centerX: 0, centerY: 0
    })
    .position({ x: 0, y: 0 })
    .hitTestBehavior(HitTestMode.None)   // buttons still hit-test, the empty area passes through to XComponent
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.playing) {
        XComponent({
          id: 'mhrise_surface',
          type: XComponentType.SURFACE,
          controller: this.xc
        })
          .onLoad(() => {
            this.onSurface();
            try { this.getUIContext().getFocusController().requestFocus('mhrise_surface'); } catch (e) { /* ignore */ }
          })
          .onAreaChange((o: Area, n: Area) => {
            this.surfW = this.areaLen(n.width);
            this.surfH = this.areaLen(n.height);
            hilog.info(0x4D485249, 'MHRiseShell', 'SURFACE vp w=%{public}f h=%{public}f scaleX=%{public}f scaleY=%{public}f',
              this.surfW, this.surfH, this.surfW / 760, this.surfH / 352);
            // The runtime's own touch overlay places its controls in fractions of the surface: it needs the
            // surface's size in these same units (vp) to turn a finger's position into one.
            try { mhrise.setSurfaceSize(this.surfW, this.surfH); } catch (eS) { /* older runtime */ }
            this.onSurface();
          })
          .onDestroy(() => {
            this.surfaceId = 'not-created';
            this.startedSid = '';
            mhrise.setSurface('');
          })
          // XComponent 放在最底层：套了 .hitTestBehavior(HitTestMode.Transparent) 后触点仍从顶层
          // Canvas 向下穿透过来，未被按键认领的触点在这里按原逻辑处理（镜头滑动 / 轻点 A / 送原生触点）。
          .hitTestBehavior(HitTestMode.Transparent)
          // 多指触控：右半屏空白触点归滑动镜头（cameraSwipe），其余触点逐指送 setTouchEx
          // （面板触控状态：1 down，3 move，0 up，2 cancel —— 安卓 touch_point 语义）。
          .onTouch((event: TouchEvent) => {
            const now: number = Date.now();
            const pts: TouchObject[] = event.changedTouches.length > 0 ? event.changedTouches : event.touches;
            if (event.type === TouchType.Down) {
              for (const t of pts) this.onTouchPoint(t, now, 0);
            } else if (event.type === TouchType.Move) {
              for (const t of event.touches) this.onTouchPoint(t, now, 1);
            } else if (event.type === TouchType.Up) {
              for (const t of pts) this.onTouchPoint(t, now, 2);
            } else if (event.type === TouchType.Cancel) {
              for (const t of pts) this.onTouchPoint(t, now, 3);
            }
          })
          .onKeyEvent((event: KeyEvent): boolean => {
            const bit = this.keyToNpad(event.keyCode);
            console.info('MHRiseShell keyEvent code=' + event.keyCode + ' type=' + event.type + ' bit=' + bit);
            if (bit < 0) return false;
            const down = event.type === KeyType.Down;
            try { mhrise.setButton(bit, down); } catch (e) { /* native not loaded */ }
            return true;
          })
          .id('mhrise_surface')
          .focusable(true)
          .defaultFocus(true)
          .width('100%')
          .height('100%')
      } else {
        this.Launcher()
      }
      if (this.playing) {
        // 长按道具栏时的摇杆圈：青色圆圈 + 线条（只画不碰，命中由道具栏触摸逻辑处理）。
        if (this.itemJoyOn) {
          Canvas(this.itemJoyCtx)
            .width('100%')
            .height('100%')
            .hitTestBehavior(HitTestMode.None)
            .onReady(() => { this.drawItemJoy(); })
        }
        // 触控层只有一层：libnnsdk 的 ImGui overlay（nvn/rise_touch_pad.cpp）。
        // 旧的 ArkUI Canvas/Path 层已拆除 —— 不再挂载、不再参与命中；绘制、输入、编辑全部在运行时层。
        // （padVisible/padUseCanvas/enterEditLayout 等旧层代码保留在文件里但无挂载点，随后可删。）
        // 齿轮（设置/长按编辑）由运行时层绘制与命中（nvn/rise_touch_pad.cpp 的 C_SETTINGS）：
        // 点按 → pollSettings → openSettings()；长按 → 运行时编辑器。ArkUI 热区已拆除。
        if (this.warmText.length > 0) {
          Text(this.warmText)
            .fontSize(9)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: 220 })
            .fontColor('#F0E4C8')
            .backgroundColor('#992A1E1E')
            .borderRadius(12)
            .borderWidth(1)
            .borderColor('#C49646')
            .padding({ left: 10, right: 10, top: 5, bottom: 5 })
            .position({ x: 64, y: 16 })
        }
        if (this.gperfLine.length > 0) {
          Text(this.gperfLine)
            .fontSize(9)
            .maxLines(1)
            .fontColor('#E2B65C')
            .backgroundColor('#992A1E1E')
            .borderRadius(12)
            .borderWidth(1)
            .borderColor('#C49646')
            .padding({ left: 10, right: 6, top: 5, bottom: 5 })
            .position({ x: 64, y: 40 })
        }
        if (this.flagOn('capture_button')) {
          Button('◉')
            .fontSize(14 * (this.winH > 0 ? this.winH / 352 : 1))
            .width(28 * (this.winH > 0 ? this.winH / 352 : 1))
            .height(28 * (this.winH > 0 ? this.winH / 352 : 1))
            .backgroundColor('#994A1816')
            .borderRadius(14 * (this.winH > 0 ? this.winH / 352 : 1))
            .borderWidth(1)
            .borderColor('#C49646')
            .fontColor('#E2B65C')
            .position({
              x: 700 * (this.winW > 0 ? this.winW / 760 : 1),
              y: 280 * (this.winH > 0 ? this.winH / 352 : 1)
            })
            .onClick(() => { this.requestCfg('trazar', 'completa'); this.debugMsg = '已请求捕获下一帧'; })
        }
      }
      if (this.showSettings) {
        this.SettingsPanel()
      }
      if (this.modUiOpen) {
        this.ModUiPanel()
      }
      if (this.shaderDlg) {
        // 对话框遮罩：点击空白处不关闭（两按钮都进入游戏）
        Column() {
          this.ShaderDialog()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor('#66000000')
      }
      if (this.playing && this.warmupDlg) {
        // 游戏内着色器预热进度（安卓 RiseShaderWarmupModule 对话框）：可转入后台继续
        Column() {
          this.WarmupDialog()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor('#66000000')
      }
      if (this.textEntry) {
        // 1x1 near-transparent TextInput outside the visible area: the system
        // IME anchor for nn::swkbd requests. Mounted only while text is needed.
        TextInput({ text: this.typedName })
          .id('mhriseKbd')
          .width(1)
          .height(1)
          .opacity(0.01)
          .position({ x: -8, y: -8 })
          .caretColor(Color.Transparent)
          .onAppear(() => {
            try { this.getUIContext().getFocusController().requestFocus('mhriseKbd'); } catch (e) { /* ignore */ }
          })
          .onChange((v: string) => { this.onKbdChange(v); })
          .onSubmit(() => { this.onKbdSubmit(); })
      }
    }
    .width('100%')
    .height('100%')
  }

  // ---- 数据驱动的设置面板（对齐安卓 SettingsMenu.java 的可移植项）----
  // 语义与安卓一致：inverted=true 表示 ini 键存在=功能关闭（no_* 族）；
  // 单选组（radios）每个候选是独立键，选中写 1、其余删行；valueKeys 是值键。
  loadSettings(): void {
    const items: FlagItem[] = [];
    for (const f of ALL_FLAGS) {
      let v = '';
      try { v = mhrise.getIni(f.key); } catch (e) { /* ignore */ }
      const def = f.defaultOn === true;
      const base = v.length > 0 ? (v !== '0') : def;   // 未写行：用默认值（bc_astc 默认开）
      items.push({ key: f.key, label: f.label, section: f.section, group: f.group,
                   inverted: f.inverted, on: base !== f.inverted, defaultOn: def });
    }
    this.flagItems = items;
    void this.loadDebugPrefs();
  }

  private helpFor(key: string): string {
    for (const f of ALL_FLAGS) {
      if (f.key === key) return f.help;
    }
    if (key === 'menu_language') return '首次设置和齿轮菜单使用的语言。';
    if (key === 'touch_fps') return '虚拟手柄（触控 overlay）界面每秒重绘的次数，不影响输入即时发送。较低刷新率可减少触控界面的 CPU/GPU 占用。默认 15，立即生效。';
    const gh: string = GROUP_HELP[key];
    if (gh !== undefined) return gh;
    const rh: string = INLINE_HELP[key];
    if (rh !== undefined) return rh;
    return '';
  }

  // 恢复默认设置（两段确认，风格同 restoreArmed）：删除每个开关/单选候选的 ini 行后刷新。
  restoreAllDefaults(): void {
    if (!this.restoreAllArmed) {
      this.restoreAllArmed = true;
      return;
    }
    this.restoreAllArmed = false;
    for (const f of ALL_FLAGS) {
      try { mhrise.setIni(f.key, ''); } catch (e) { /* ignore */ }
    }
    this.loadSettings();
  }

  // 安卓 dp(v)=round(v*scale)，scale=escala/100（默认 0.8）；1dp 规则永不消失。
  private mdp(v: number): number {
    const x = v * this.menuScale / 100;
    return v > 0 ? Math.max(1, Math.round(x)) : Math.round(x);
  }

  // 安卓 text(sp)=sp*scale。
  private msp(v: number): number {
    return Math.round(v * this.menuScale / 100 * 10) / 10;
  }

  private async loadMenuScale(): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'menu');
      const raw = await store.get('escala', '80') as string;
      const n = Number(raw);
      if (!Number.isNaN(n) && n >= 60 && n <= 130) this.menuScale = Math.round(n);
      const lang = await store.get('language', 'zh') as string;
      this.menuLanguage = lang === 'en' ? 'en' : 'zh';
    } catch (e) { /* ignore */ }
  }

  private async saveMenuLanguage(): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'menu');
      await store.put('language', this.menuLanguage);
      await store.flush();
    } catch (e) { /* ignore */ }
  }

  private async saveMenuScale(): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'menu');
      await store.put('escala', '' + this.menuScale);
      await store.flush();
    } catch (e) { /* ignore */ }
  }

  setIniValue(name: string, value: string): void {
    try {
      mhrise.setIni(name, value);
      this.iniRev = this.iniRev + 1;
      console.info('[MHRisePanel] setIni ' + name + '=' + value);
    } catch (e) {
      console.error('[MHRisePanel] setIni threw: ' + JSON.stringify(e));
    }
  }

  private groupOfSection(sec: number): number {
    for (let i = 0; i < SECTION_GROUPS.length; i++) {
      if (SECTION_GROUPS[i].ids.indexOf(sec) >= 0) return i;
    }
    return 0;
  }

  private currentGroupIds(): number[] {
    const gi: number = this.groupOfSection(this.settingsSection);
    return SECTION_GROUPS[gi].ids;
  }

  private openSection(idx: number): void {
    this.settingsSection = idx;
    this.restoreArmed = '';
    this.restoreAllArmed = false;
    this.helpKey = '';
    if (idx === 4) void this.loadDebugPrefs();
    else if (idx === 3) this.refreshShaderPack();
    else if (idx === 5) this.loadHub();
    else if (idx === 6) this.loadMods();
    else if (idx === 7) this.loadSaves();
    else if (idx === 8) { void this.loadPadPrefs(); void this.loadSwipeProfiles(); void this.loadLayout(); void this.loadPresetFlags(); }
    else if (idx === 9) this.loadMapping();
    else if (idx === 11) { void this.loadSwipeProfiles(); }
  }

  openSettings(): void {
    this.loadSettings();
    this.showSettings = true;
    if (this.settingsSection === 6) this.loadMods();
    else if (this.settingsSection === 7) this.loadSaves();
    else if (this.settingsSection === 8) { void this.loadPadPrefs(); void this.loadSwipeProfiles(); }
    else if (this.settingsSection === 9) this.loadMapping();
    else if (this.settingsSection === 11) void this.loadSwipeProfiles();
  }

  // 开关翻转；inverted 时实际写入取反。
  toggleFlag(item: FlagItem): void {
    const on = !item.on;
    const write = item.inverted ? !on : on;
    // 默认开的开关关掉时写 '0'（删行会回到默认开）；其余仍用删行表示关。
    this.setIniValue(item.key, write ? '1' : (item.defaultOn ? '0' : ''));
    const items = this.flagItems.slice();
    for (let i = 0; i < items.length; i++) {
      if (items[i].key === item.key) {
        items[i] = { key: item.key, label: item.label, section: item.section,
                     group: item.group, inverted: item.inverted, on: on, defaultOn: item.defaultOn };
      }
    }
    this.flagItems = items;
  }

  // 单选组：选中的候选写 1，同组其余删行；'' = 全部删行（默认）。
  pickRadio(group: string, tag: string): void {
    const items = this.flagItems.slice();
    for (let i = 0; i < items.length; i++) {
      if (items[i].group !== group) continue;
      const chosen = items[i].key === tag;
      this.setIniValue(items[i].key, chosen ? '1' : '');
      items[i] = { key: items[i].key, label: items[i].label, section: items[i].section,
                   group: items[i].group, inverted: false, on: chosen, defaultOn: items[i].defaultOn };
    }
    this.flagItems = items;
    // 帧生成算法默认项 = Lossless Scaling（仅目录标记，不是 ini 键；runtime 侧未接）。
    if (group === 'fgalgo') this.padPref('fg_lossless', tag === '' ? '1' : '0');
  }

  radioCurrent(group: string): string {
    let cur = '';
    for (const it of this.flagItems) {
      if (it.group === group && it.on) cur = it.key;
    }
    return cur;
  }

  currentValue(key: string): string {
    // 读 iniRev 让用到它的 @Builder 在任意设置写入后重新求值（getIni 是原生调用，本身不会被状态系统跟踪）
    const rev: number = this.iniRev;
    void rev;
    try { return mhrise.getIni(key); } catch (e) { return ''; }
  }

  setChoice(key: string, value: string): void {
    this.setIniValue(key, value);
    this.flagItems = this.flagItems.slice();  // 触发重渲染
  }

  // 安卓 row(title,value)：左标签 16sp 奶油、右值 16sp 金、行尾圆形 ? 按钮；点行切换。
  @Builder
  HelpDot($$: HelpRef) {
    Text('?')
      .fontSize(this.msp(13)).fontColor('#E2B65C').fontWeight(FontWeight.Bold)
      .width(this.mdp(22)).height(this.mdp(22)).textAlign(TextAlign.Center)
      .borderRadius(this.mdp(11)).borderWidth(this.mdp(1)).borderColor('#C49646')
      .margin({ left: this.mdp(4), right: this.mdp(2) })
      .onClick(() => { this.helpKey = this.helpKey === $$.hk ? '' : $$.hk; })
  }

  @Builder
  InlineHelp($$: HelpRef) {
    if (this.helpKey === $$.hk) {
      Text(this.helpFor($$.hk))
        .fontSize(this.msp(13)).fontColor('#B09C84').width('100%')
        .padding({ left: this.mdp(14), right: this.mdp(14), top: this.mdp(2), bottom: this.mdp(6) })
    }
  }

  @Builder
  FlagRow(item: FlagItem) {
    Column() {
      Row() {
        Text(item.label).fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
        Text(item.on ? '开' : '关').fontSize(this.msp(16)).fontColor('#E2B65C')
          .margin({ right: this.mdp(10) })
        if (this.helpFor(item.key).length > 0) {
          Text('?')
            .fontSize(this.msp(13)).fontColor('#E2B65C').fontWeight(FontWeight.Bold)
            .width(this.mdp(22)).height(this.mdp(22)).textAlign(TextAlign.Center)
            .borderRadius(this.mdp(11)).borderWidth(this.mdp(1)).borderColor('#C49646')
            .onClick(() => { this.helpKey = this.helpKey === item.key ? '' : item.key; })
        }
      }
      .width('100%')
      .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(10), bottom: this.mdp(10) })
      .onClick(() => { this.toggleFlag(item); })
      if (this.helpKey === item.key) {
        Text(this.helpFor(item.key))
          .fontSize(this.msp(13))
          .fontColor('#B09C84')
          .width('100%')
          .padding({ left: this.mdp(14), right: this.mdp(14), bottom: this.mdp(10) })
      }
    }
    .width('100%')
    .margin({ top: this.mdp(4) })
    .backgroundColor('#FF2C1614')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(1))
    .borderColor('#C49646')
  }

  @Builder
  Chip($$: ChipRef) {
    Text($$.label)
      .fontSize(this.msp(15))
      .fontColor($$.on ? '#E2B65C' : '#F0E4C8')
      .backgroundColor($$.on ? '#66C49646' : '#FF2C1614')
      .borderRadius(this.mdp(2))
      .borderWidth(this.mdp(1))
      .borderColor($$.on ? '#E2B65C' : '#C49646')
      .padding({ left: this.mdp(10), right: this.mdp(10), top: this.mdp(6), bottom: this.mdp(6) })
      .onClick(() => { $$.tap(); })
  }

  // 安卓 action()：左标签 + 右侧动作按钮；desc 由按钮展开说明（v1 无文件选择器的提示行也用它）。
  @Builder
  ActionRow(title: string, btn: string, desc: string, tap: () => void) {
    Column({ space: this.mdp(2) }) {
      Row() {
        Text(title).fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
        this.Chip({label: btn, on: this.helpKey === 'act:' + title, tap: () => { tap(); }})
      }.width('100%')
      if (this.helpKey === 'act:' + title) {
        Text(desc).fontSize(this.msp(12)).fontColor('#B09C84').width('100%')
      }
    }
    .width('100%')
    .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(8), bottom: this.mdp(8) })
    .margin({ top: this.mdp(4) })
    .backgroundColor('#FF2C1614')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(1))
    .borderColor('#C49646')
  }

  @Builder
  NoteRow(title: string, desc: string) {
    Column({ space: this.mdp(2) }) {
      Text(title).fontSize(this.msp(15)).fontColor('#F0E4C8').width('100%')
      Text(desc).fontSize(this.msp(11)).opacity(0.65).fontColor('#C49646').width('100%')
    }
    .width('100%')
    .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(8), bottom: this.mdp(8) })
    .margin({ top: this.mdp(4) })
    .backgroundColor('#FF2C1614')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(1))
    .borderColor('#C49646')
  }

  // 安卓 choice/exclusive：行内显示当前值 + ▾，点行循环切换。
  @Builder
  // 选项行：点一下原地展开成按钮组（XTH 的做法），选完自动收起。
  // 之前整行 onClick 是 cycleRadio——每点一次就切到下一个值，所以永远弹不出列表。
  // 高级选项的折叠开关：点一下展开/收起本分类里的进阶项。
  @Builder
  AdvToggle() {
    Row() {
      Text(this.advOpen ? '⌃' : '⌄').fontSize(this.msp(15)).fontColor('#E2B65C')
      Text(this.advOpen ? '收起高级选项' : '展开高级选项（更多参数）')
        .fontSize(this.msp(14)).fontColor('#E2B65C').margin({ left: this.mdp(6) })
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
    .padding({ top: this.mdp(10), bottom: this.mdp(10) })
    .margin({ top: this.mdp(8) })
    .backgroundColor('#FF241010')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(1))
    .borderColor('#C49646')
    .onClick(() => { this.advOpen = !this.advOpen; })
  }

  @Builder
  RadioGroup($$: RadioGroupRef) {
    Column() {
      Row() {
        Text($$.title).fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
        Text(this.radioLabel($$.group, $$.items)).fontSize(this.msp(16)).fontColor('#E2B65C')
        Text(this.openRow === 'r:' + $$.group ? '⌃' : '⌄')
          .fontSize(this.msp(16)).fontColor('#E2B65C').margin({ left: this.mdp(6) })
        Text('?')
          .fontSize(this.msp(13)).fontColor('#E2B65C').fontWeight(FontWeight.Bold)
          .width(this.mdp(22)).height(this.mdp(22)).textAlign(TextAlign.Center)
          .borderRadius(this.mdp(11)).borderWidth(this.mdp(1)).borderColor('#C49646')
          .margin({ left: this.mdp(10) })
          .onClick(() => { this.helpKey = this.helpKey === $$.group ? '' : $$.group; })
      }
      .width('100%')
      .onClick(() => { this.openRow = this.openRow === 'r:' + $$.group ? '' : 'r:' + $$.group; })
      if (this.openRow === 'r:' + $$.group) {
        Flex({ wrap: FlexWrap.Wrap }) {
          Button('默认')
            .fontSize(this.msp(14)).height(this.mdp(34)).margin({ right: this.mdp(6), bottom: this.mdp(6) })
            .backgroundColor(this.radioCurrent($$.group) === '' ? '#C49646' : '#3A2A1A')
            .fontColor(this.radioCurrent($$.group) === '' ? '#281010' : '#F0E4C8')
            .borderRadius(this.mdp(2))
            .onClick(() => { this.pickRadio($$.group, ''); this.openRow = ''; })
          ForEach($$.items, (it: FlagItem) => {
            Button(it.label)
              .fontSize(this.msp(14)).height(this.mdp(34)).margin({ right: this.mdp(6), bottom: this.mdp(6) })
              .backgroundColor(this.radioCurrent($$.group) === it.key ? '#C49646' : '#3A2A1A')
              .fontColor(this.radioCurrent($$.group) === it.key ? '#281010' : '#F0E4C8')
              .borderRadius(this.mdp(2))
              .onClick(() => { this.pickRadio($$.group, it.key); this.openRow = ''; })
          }, (it: FlagItem) => it.key)
        }
        .width('100%').margin({ top: this.mdp(6) })
      }
    }
    .width('100%')
    .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(10), bottom: this.mdp(10) })
    .margin({ top: this.mdp(4) })
    .backgroundColor('#FF2C1614')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(1))
    .borderColor('#C49646')
  }

  @Builder
  // 同 RadioGroup：展开成按钮组而不是每点一次换一个值。
  @Builder
  ChoiceRow($$: ChoiceRowRef) {
    Column() {
      Row() {
        Text($$.title).fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
        Text(this.choiceLabel($$.key, $$.values)).fontSize(this.msp(16)).fontColor('#E2B65C')
        Text(this.openRow === 'c:' + $$.key ? '⌃' : '⌄')
          .fontSize(this.msp(16)).fontColor('#E2B65C').margin({ left: this.mdp(6) })
        Text('?')
          .fontSize(this.msp(13)).fontColor('#E2B65C').fontWeight(FontWeight.Bold)
          .width(this.mdp(22)).height(this.mdp(22)).textAlign(TextAlign.Center)
          .borderRadius(this.mdp(11)).borderWidth(this.mdp(1)).borderColor('#C49646')
          .margin({ left: this.mdp(10) })
          .onClick(() => { this.helpKey = this.helpKey === $$.key ? '' : $$.key; })
      }
      .width('100%')
      .onClick(() => { this.openRow = this.openRow === 'c:' + $$.key ? '' : 'c:' + $$.key; })
      if (this.openRow === 'c:' + $$.key) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach($$.values, (c: ChoiceVal) => {
            Button(c.label)
              .fontSize(this.msp(14)).height(this.mdp(34)).margin({ right: this.mdp(6), bottom: this.mdp(6) })
              .backgroundColor(this.currentValue($$.key) === c.value ? '#C49646' : '#3A2A1A')
              .fontColor(this.currentValue($$.key) === c.value ? '#281010' : '#F0E4C8')
              .borderRadius(this.mdp(2))
              .onClick(() => { this.setChoice($$.key, c.value); this.openRow = ''; })
          }, (c: ChoiceVal) => c.value)
        }
        .width('100%').margin({ top: this.mdp(6) })
      }
    }
    .width('100%')
    .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(10), bottom: this.mdp(10) })
    .margin({ top: this.mdp(4) })
    .backgroundColor('#FF2C1614')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(1))
    .borderColor('#C49646')
  }

  private radioLabel(group: string, items: FlagItem[]): string {
    const cur = this.radioCurrent(group);
    if (cur === '') {
      return '默认';
    }
    for (const it of items) {
      if (it.key === cur) return it.label;
    }
    return '默认';
  }

  private cycleRadio(group: string, items: FlagItem[]): void {
    const cur = this.radioCurrent(group);
    if (cur === '') {
      if (items.length > 0) this.pickRadio(group, items[0].key);
      return;
    }
    for (let i = 0; i < items.length; i++) {
      if (items[i].key === cur) {
        this.pickRadio(group, i + 1 < items.length ? items[i + 1].key : '');
        return;
      }
    }
    this.pickRadio(group, '');
  }

  // ChoiceRow 带默认值版本：ini 未写时显示并采用 defVal（如 hud_size 默认 "1" 标准）。
  private choiceDefValue(key: string, defVal: string): string {
    const cur = this.currentValue(key);
    return cur.length > 0 ? cur : defVal;
  }

  private choiceLabelDef(key: string, values: ChoiceVal[], defVal: string): string {
    const cur = this.choiceDefValue(key, defVal);
    for (const c of values) {
      if (c.value === cur) return c.label;
    }
    return values.length > 0 ? values[0].label : '';
  }

  private cycleChoiceDef(key: string, values: ChoiceVal[], defVal: string): void {
    const cur = this.choiceDefValue(key, defVal);
    let next = 0;
    for (let i = 0; i < values.length; i++) {
      if (values[i].value === cur) { next = (i + 1) % values.length; break; }
    }
    this.setChoice(key, values[next].value);
  }

  @Builder
  // 同上：展开成按钮组（带默认值版本）。
  @Builder
  ChoiceRowDef($$: ChoiceRowDefRef) {
    Column() {
      Row() {
        Text($$.title).fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
        Text(this.choiceLabelDef($$.key, $$.values, $$.defVal)).fontSize(this.msp(16)).fontColor('#E2B65C')
        Text(this.openRow === 'c:' + $$.key ? '⌃' : '⌄')
          .fontSize(this.msp(16)).fontColor('#E2B65C').margin({ left: this.mdp(6) })
      }
      .width('100%')
      .onClick(() => { this.openRow = this.openRow === 'c:' + $$.key ? '' : 'c:' + $$.key; })
      if (this.openRow === 'c:' + $$.key) {
        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach($$.values, (c: ChoiceVal) => {
            Button(c.label)
              .fontSize(this.msp(14)).height(this.mdp(34)).margin({ right: this.mdp(6), bottom: this.mdp(6) })
              .backgroundColor(this.choiceDefValue($$.key, $$.defVal) === c.value ? '#C49646' : '#3A2A1A')
              .fontColor(this.choiceDefValue($$.key, $$.defVal) === c.value ? '#281010' : '#F0E4C8')
              .borderRadius(this.mdp(2))
              .onClick(() => { this.setChoice($$.key, c.value); this.openRow = ''; })
          }, (c: ChoiceVal) => c.value)
        }
        .width('100%').margin({ top: this.mdp(6) })
      }
    }
    .width('100%')
    .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(10), bottom: this.mdp(10) })
    .margin({ top: this.mdp(4) })
    .backgroundColor('#FF2C1614')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(1))
    .borderColor('#C49646')
  }

  private choiceLabel(key: string, values: ChoiceVal[]): string {
    const cur = this.currentValue(key);
    for (const c of values) {
      if (c.value === cur) return c.label;
    }
    return values.length > 0 ? values[0].label : '';
  }

  private cycleChoice(key: string, values: ChoiceVal[]): void {
    const cur = this.currentValue(key);
    let next = 0;
    for (let i = 0; i < values.length; i++) {
      if (values[i].value === cur) { next = (i + 1) % values.length; break; }
    }
    this.setChoice(key, values[next].value);
  }

  // 安卓 number()：[-] 值 [+] 步进行（值行样式 + 圆形 ?）。
  @Builder
  StepperRow($$: StepperRef) {
    Row() {
      Text($$.title).fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
      Text('−')
        .fontSize(this.msp(20)).fontColor('#E2B65C')
        .width(this.mdp(26)).height(this.mdp(26)).textAlign(TextAlign.Center)
        .borderRadius(this.mdp(2)).borderWidth(this.mdp(1)).borderColor('#C49646')
        .onClick(() => { this.applyStep($$.which, $$.value, $$.min, $$.max, $$.step, -1); })
      Text($$.value + ' ' + $$.unit).fontSize(this.msp(16)).fontColor('#E2B65C')
        .width(this.mdp(64)).textAlign(TextAlign.Center)
      Text('＋')
        .fontSize(this.msp(20)).fontColor('#E2B65C')
        .width(this.mdp(26)).height(this.mdp(26)).textAlign(TextAlign.Center)
        .borderRadius(this.mdp(2)).borderWidth(this.mdp(1)).borderColor('#C49646')
        .onClick(() => { this.applyStep($$.which, $$.value, $$.min, $$.max, $$.step, 1); })
      Text('?')
        .fontSize(this.msp(13)).fontColor('#E2B65C').fontWeight(FontWeight.Bold)
        .width(this.mdp(22)).height(this.mdp(22)).textAlign(TextAlign.Center)
        .borderRadius(this.mdp(11)).borderWidth(this.mdp(1)).borderColor('#C49646')
        .margin({ left: this.mdp(10) })
        .onClick(() => { this.helpKey = this.helpKey === $$.which ? '' : $$.which; })
    }
    .width('100%')
    .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(8), bottom: this.mdp(8) })
    .margin({ top: this.mdp(4) })
    .backgroundColor('#FF2C1614')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(1))
    .borderColor('#C49646')
  }

  private applyStep(which: string, value: number, min: number, max: number, step: number, dir: number): void {
    let v = value + dir * step;
    if (v < min) v = min;
    if (v > max) v = max;
    if (which === 'menuScale') { this.menuScale = v; void this.saveMenuScale(); }
    else if (which === 'padOpacity') { this.padOpacity = v; this.padPref('opacidad', '' + v); }
    else if (which === 'padScale') { this.padScale = v; this.padPref('tamano', '' + v); }
    else if (which === 'swipeSpeed') { this.swipeSpeed = v; this.padPref('swipe_speed', '' + v); }
    else if (which === 'wireLead') { this.wireLead = v; this.padPref('wireLead', '' + v); }
    else if (which === 'sprintDistance') { this.sprintDistance = v; this.padPref('sprintDistance', '' + v); }
    else if (which === 'cancelRadius') { this.cancelRadius = v; this.padPref('cancelRadius', '' + v); }
    else if (which === 'padDead') { this.padDead = v; this.padPref('zona_tactil', '' + v); }
    else if (which === 'swipeLead') { this.swLead = v; }
    else if (which === 'swipeHold') { this.swHold = v; }
    else if (which === 'padDeadzone') { this.padDeadzone = v; this.padPref('zona_mando', '' + v); }
    else if (which === 'trigger') { this.trigger = v; this.padPref('gatillo', '' + v); }
    else if (which === 'hudX') { this.hudX = v; this.setIniValue('hud_x', '' + v); }
    else if (which === 'hudY') { this.hudY = v; this.setIniValue('hud_y', '' + v); }
    else if (which === 'hudScale') { this.hudScale = v; this.setIniValue('hud_scale', '' + v); }
    else if (which === 'hudOpacity') { this.hudOpacity = v; this.setIniValue('hud_opacity', '' + v); }
    else if (which === 'modUiOpacity') { this.modUiOpacity = v; this.setIniValue('mod_ui_opacity', '' + v); try { mhrise.setModUiOpacity(v); } catch (eM) { /* ignore */ } }
    else if (which === 'gameRumbleStrength') { this.gameRumbleStrength = v; this.padPref('game_rumble_strength', '' + v); }
    else if (which === 'gyroSensitivity') { this.gyroSensitivity = v; this.padPref('gyro_sens', '' + v); }
    else if (which === 'gyroDeadzone') { this.gyroDeadzone = v; this.padPref('gyro_dead', '' + v); }
    else if (which === 'gyroSmoothing') { this.gyroSmoothing = v; this.padPref('gyro_smooth', '' + v); }
  }

  // 安卓 header()：金色粗体分区标题 + 1dp 下划线。
  @Builder
  SecTitle(t: string) {
    Column({ space: this.mdp(3) }) {
      Text(t).fontSize(this.msp(17)).fontWeight(FontWeight.Bold).fontColor('#E2B65C').width('100%')
      Divider().color('#C49646').strokeWidth(this.mdp(1)).width('100%')
    }
    .width('100%')
    .margin({ top: this.mdp(8), bottom: this.mdp(2) })
  }

  @Builder
  SectionFlagList(section: number) {
    Column({ space: 8 }) {
      ForEach(this.flagItems, (f: FlagItem) => {
        if (f.section === section && f.group === '') {
          this.FlagRow(f)
        }
      }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
    }
    .width('100%')
  }

  @Builder
  SettingsPanel() {
    Column() {
      // 顶部栏（安卓：padding 18/10/10/10；标题 22sp 金 SERIF 粗体；副标题 17sp 奶油；✕ 22sp 带 plate）
      Row() {
        Text('设置').fontSize(this.msp(22)).fontWeight(FontWeight.Bold).fontColor('#E2B65C')
        // 版本号就在标题旁：装的是哪一版，一眼能看到，不用去翻 app.json5。
        Text('v' + this.appVersion + ' · ' + BUILD_TAG).fontSize(this.msp(13)).fontColor('#B89A6A').margin({ left: this.mdp(8) })
        Text('◆ ' + SECTION_NAMES[this.settingsSection])
          .fontSize(this.msp(17)).fontColor('#F0E4C8').layoutWeight(1).margin({ left: this.mdp(8) })
        Text('✕').fontSize(this.msp(22)).fontColor('#F0E4C8')
          .padding({ left: this.mdp(14), right: this.mdp(14), top: this.mdp(4), bottom: this.mdp(4) })
          .backgroundColor('#FF1A0C09').borderRadius(this.mdp(2))
          .borderWidth(this.mdp(1)).borderColor('#C49646')
          .onClick(() => { this.showSettings = false; })
      }
      .width('100%')
      .padding({ left: this.mdp(18), right: this.mdp(10), top: this.mdp(10), bottom: this.mdp(10) })
      // 红/绿双线（rule(RED,2) + rule(GREEN,1)）
      Divider().color('#B0221E').strokeWidth(this.mdp(2)).width('100%')
      Divider().color('#508E36').strokeWidth(this.mdp(1)).width('100%')

      Row() {
        // 左列：分类（安卓：宽 176dp，padding 10/8/6/10，每项 topMargin 4；ScrollView 保证可滑动）
        Scroll() {
        Column({ space: this.mdp(4) }) {
          ForEach(SECTION_GROUPS, (g: SectionGroup, gi: number) => {
            Text(g.label)
              .fontSize(this.msp(15))
              .fontColor(this.groupOfSection(this.settingsSection) === gi ? '#E2B65C' : '#F0E4C8')
              .backgroundColor(this.groupOfSection(this.settingsSection) === gi ? '#FF3E2616' : '#FF2C1614')
              .borderRadius(this.mdp(2))
              .borderWidth(this.mdp(this.groupOfSection(this.settingsSection) === gi ? 2 : 1))
              .borderColor('#C49646')
              .padding({ left: this.mdp(12), right: this.mdp(8), top: this.mdp(11), bottom: this.mdp(11) })
              .width('100%')
              .onClick(() => { this.openSection(g.ids[0]); })
          }, (g: SectionGroup, gi: number) => g.label + gi)
        }
        .width('100%')
        .padding({ left: this.mdp(10), right: this.mdp(6), top: this.mdp(8), bottom: this.mdp(10) })
        .alignItems(HorizontalAlign.Start)
        }
        .width(this.mdp(176))
        .scrollBar(BarState.Off)

        // 分隔线 1dp
        Divider().vertical(true).color('#C49646').strokeWidth(this.mdp(1)).height('100%')

        // 右侧：当前分类内容（安卓：padding 12/6/12/12）
        Column() {
          if (this.currentGroupIds().length > 1) {
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.currentGroupIds(), (sid: number) => {
                this.Chip({label: SECTION_NAMES[sid], on: this.settingsSection === sid, tap: () => { this.openSection(sid); }})
              }, (sid: number) => 'sub-' + sid)
            }.width('100%').padding({ left: this.mdp(12), right: this.mdp(12), top: this.mdp(8) })
          }
          Scroll() {
            Column({ space: this.mdp(4) }) {
            if (this.settingsSection === 0) {
              this.SecTitle('菜单')
              // 菜单语言（Android buildDisplay 第一条：row + dropDown）
              Column() {
                Row() {
                  Text('菜单语言').fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
                  Text((this.menuLanguage === 'en' ? 'English' : '简体中文') + ' ▾').fontSize(this.msp(16)).fontColor('#E2B65C')
                  Text('?')
                    .fontSize(this.msp(13)).fontColor('#E2B65C').fontWeight(FontWeight.Bold)
                    .width(this.mdp(22)).height(this.mdp(22)).textAlign(TextAlign.Center)
                    .borderRadius(this.mdp(11)).borderWidth(this.mdp(1)).borderColor('#C49646')
                    .margin({ left: this.mdp(10) })
                    .onClick(() => { this.helpKey = this.helpKey === 'menu_language' ? '' : 'menu_language'; })
                }
                .width('100%')
                .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(10), bottom: this.mdp(10) })
                .onClick(() => {
                  this.menuLanguage = this.menuLanguage === 'zh' ? 'en' : 'zh';
                  void this.saveMenuLanguage();
                })
                if (this.helpKey === 'menu_language') {
                  Text(this.helpFor('menu_language'))
                    .fontSize(this.msp(13)).fontColor('#B09C84').width('100%')
                    .padding({ left: this.mdp(14), right: this.mdp(14), bottom: this.mdp(10) })
                }
              }
              .width('100%').margin({ top: this.mdp(4) })
              .backgroundColor('#FF2C1614').borderRadius(this.mdp(2))
              .borderWidth(this.mdp(1)).borderColor('#C49646')
              this.StepperRow({title: '菜单大小', value: this.menuScale, min: 60, max: 130, step: 5, unit: '%', which: 'menuScale'})
              Row({ space: 8 }) {
                this.Chip({label: this.restoreAllArmed ? '再点一次恢复默认设置' : '恢复默认设置', on: this.restoreAllArmed, tap: () => { this.restoreAllDefaults(); }})
                Text('重置图形、性能、调试及驱动变量。保留触控布局、组合键和按键映射。部分设置重启后生效。')
                  .fontSize(10).opacity(0.6).fontColor('#F0E4C8').layoutWeight(1)
              }.width('100%')

              this.SecTitle('分辨率')
              this.NoteRow('掌机模式原本以 960×540 绘制 3D 场景，再将 720p 输出缩放至屏幕。提高分辨率会让画面更清晰，也会增加 GPU 负载。', '')
              this.RadioGroup({title: '基础分辨率', group: 'res', items: this.groupItems('res')})
              this.RadioGroup({title: '宽高比', group: 'aspect', items: this.groupItems('aspect')})
              this.ChoiceRow({title: '虚拟手柄刷新率', key: 'touch_fps', values: TOUCH_FPS_VALUES})
              this.NoteRow('V6.6 固定使用所选基础分辨率，不随负载降低。', '')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'xeg') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.ChoiceRow({title: '画面滤镜', key: 'filter', values: FILTER_VALUES})
              this.ChoiceRow({title: '滤镜强度', key: 'filter_strength', values: FILTER_STRENGTH})

              this.SecTitle('图像')
              this.RadioGroup({title: '帧率上限', group: 'fpscap', items: this.groupItems('fpscap')})
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_fps') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))


              this.AdvToggle()
              if (this.advOpen) {
                this.SecTitle('性能监视')
                this.NoteRow('各项独立显示，关闭帧率计数器不影响性能监视。开启计数器并使用插帧时，REAL 表示实际渲染帧率。', '')
                ForEach(this.flagItems, (f: FlagItem) => {
                  if (f.key === 'no_hud_frametime' || f.key === 'no_hud_cpu' || f.key === 'no_hud_gpu'
                    || f.key === 'no_hud_ram' || f.key === 'no_hud_shaders' || f.key === 'no_hud_power'
                    || f.key === 'no_hud_heat') { this.FlagRow(f) }
                }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
                this.SecTitle('动态分辨率（OHOS 扩展）')
                this.RadioGroup({title: '动态分辨率', group: 'dynres', items: this.groupItems('dynres')})
              }
            } else if (this.settingsSection === 1) {
              this.SecTitle('画质')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_shadows') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.RadioGroup({title: '阴影质量', group: 'shadowq', items: this.groupItems('shadowq')})
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_dynamic_shadows') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.RadioGroup({title: '曲面细分', group: 'tess', items: this.groupItems('tess')})
              this.RadioGroup({title: '特效分辨率', group: 'effects', items: this.groupItems('effects')})
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_ao') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.SecTitle('细节与距离')
              this.RadioGroup({title: '模型细节', group: 'model', items: this.groupItems('model')})
              this.RadioGroup({title: '渲染距离', group: 'drawdist', items: this.groupItems('drawdist')})
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_af' || f.key === 'bc_astc') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.ActionRow('清除 ASTC 缓存', '清除', '删除应用内已编码的纹理（下次加载重新编码）。',
                () => { this.clearAstcCache(); })
              this.SecTitle('多人')
              this.RadioGroup({title: '其他玩家猎人／随从显示', group: 'otherhunters', items: this.groupItems('otherhunters')})
            } else if (this.settingsSection === 2) {
              this.SecTitle('帧生成')
              this.NoteRow('华为 GraphicsAccelerateKit 官方超帧（内插模式 + 游戏送显）：在相邻两帧之间生成中间帧，例如将 30 帧提升至 60 帧。默认开启。', '')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'framegen') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
            } else if (this.settingsSection === 3) {
              this.SecTitle('GPU 负载')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'tight_barriers' || f.key === 'barrier_bits') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'async_present' || f.key === 'gpu_unswizzle') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.SecTitle('CPU 与内存')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_affinity' || f.key === 'low_memory' || f.key === 'memory_saver') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.SecTitle('着色器')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_warmup' || f.key === 'no_async_shaders') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              // 扩展：保留原有预设按钮
              Divider().color('#55C49646')
              this.SecTitle('预设')
              Row({ space: 6 }) {
                this.Chip({label: '流畅 (480p+低特效+半阴影)', on: false, tap: () => { this.applyPreset(true); }})
                this.Chip({label: '还原画质', on: false, tap: () => { this.applyPreset(false); }})
              }.width('100%')
              Divider().color('#55C49646')
              this.SecTitle('性能预设')
              Row({ space: 6 }) {
                this.Chip({label: '性能优先', on: false, tap: () => { this.applyPerfPreset('perf'); }})
                this.Chip({label: '均衡', on: false, tap: () => { this.applyPerfPreset('balanced'); }})
                this.Chip({label: '还原默认', on: false, tap: () => { this.applyPerfPreset('reset'); }})
              }.width('100%')
              if (this.perfPresetMsg.length > 0) {
                Text(this.perfPresetMsg)
                  .fontSize(this.msp(11)).opacity(0.7).fontColor('#C49646').width('100%')
              }
              // Android 性能页的模块注入项（cfg.optional().settings(page=4)）
              this.SecTitle('性能悬浮窗')
              this.ChoiceRowDef({title: '性能悬浮窗位置', key: 'hud_pos', values: HUD_POS_VALUES, defVal: '0'})
              this.ChoiceRowDef({title: '性能悬浮窗字号', key: 'hud_size', values: HUD_SIZE_VALUES, defVal: '1'})
              this.StepperRow({title: '性能悬浮窗背景透明度', value: this.hudOpacity, min: 0, max: 100, step: 5, unit: '%', which: 'hudOpacity'})
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_hud_power' || f.key === 'no_hud_heat') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.SecTitle('着色器包')
              if (this.shaderPackMsg.length > 0) {
                this.NoteRow(this.shaderPackMsg, '')
              } else {
                this.NoteRow('尚无着色器包。可扫描当前游戏与 DLC 生成，或在下方导入。', '')
              }
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_shader_warmup') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.ActionRow('扫描当前游戏和 DLC', '生成',
                '扫描当前游戏 RomFS 与 DLC 生成着色器包（从下次启动生效）。中断后可续做；成功后替换着色器包，已编译缓存保留。',
                () => { this.openShaderDlg(false, true); })
              this.ActionRow('导入着色器（.pack 或 .zip）', '选择',
                '只有本次安装导出且通过校验的备份才能恢复。导入 rise_shaders.pack，重启后生效。',
                () => { void this.importShaderPack(); })
              this.ActionRow('导出着色器（.zip）', '导出',
                '将着色器包 rise_shaders.pack 导出为 ZIP。', () => { void this.exportShaderPack(); })
              this.ActionRow('清除 SPIR-V 缓存', '清除',
                '删除已翻译的着色器与管线缓存（spirv.bin / pipelines_*.bin）。重启后生效，之后由预热重新生成。',
                () => { this.clearShaderCache(); })
              this.ActionRow('移除着色器包', '移除',
                '移除 rise_shaders.pack 与进度标记，保留已编译的 SPIR-V 缓存。',
                () => { this.removeShaderPack(); })
            } else if (this.settingsSection === 4) {
              this.ActionRow('Lua / TDB 报告', '打开', '查看启动时脚本的运行结果。',
                () => { this.openModUi('report'); })
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'object_explorer') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.NoteRow('用于测试驱动和收集日志。画面正常时可保留默认设置。', '')

              this.SecTitle('日志')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'verbose_log' || f.key === 'breadcrumbs' || f.key === 'no_pipeline_skip' || f.key === 'quick_quest') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.ActionRow('分析一帧 GPU 耗时', '执行',
                '将一帧各渲染阶段耗时写入日志。请在性能差的位置使用。',
                () => { this.requestCfg('profile_gpu', '1'); })
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'perf_stats') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))

              this.SecTitle('问题报告')
              this.NoteRow('在能看到问题的位置点「捕获当前帧」。保存报告会把日志、设置与捕获帧打包到下载目录。', '')
              this.ActionRow('捕获当前帧', '执行',
                '保存下一帧所有 render target、深度、阴影纹理和绘制记录；捕获时短暂停顿。',
                () => { this.requestCfg('trazar', 'completa'); })
              this.ActionRow('捕获加载插画', '执行',
                '捕获下一次绑定加载插画时的绘制状态及缩放前像素。',
                () => { this.requestCfg('trazar', 'loading_iam'); })
              this.ActionRow('保存报告', '保存',
                '把 log.txt、mhr.ini 等日志与设置打包为 mhrise-report.zip，并选择保存位置。',
                () => { void this.saveBugReport(); })
              if (this.debugMsg.length > 0) {
                Text(this.debugMsg).fontSize(11).fontColor('#E2B65C').width('100%')
              }
              this.ActionRow('自检：PAK / RSZ 移植部件', '运行',
                '在内存里构造 PAK 与 RSZ 数据，验证哈希、索引、解压与 CRC 改写。',
                () => {
                  let r: string = '';
                  try { r = this.pakRszSelfTest(); } catch (e) { r = '异常: ' + this.err(e as Error); }
                  this.debugMsg = r.length === 0 ? 'PAK / RSZ 自检通过' : r;
                })
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'capture_button') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))

              this.SecTitle('着色器')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'keep_dead_functions' || f.key === 'int_attribs'
                  || f.key === 'no_spirv_opt_brx' || f.key === 'no_safe_translation') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.RadioGroup({title: 'GPU 遮挡剔除', group: 'gpuocc', items: this.groupItems('gpuocc')})
              this.RadioGroup({title: '精确绘制计数（旧驱动）', group: 'countc', items: this.groupItems('countc')})
              this.RadioGroup({title: '小于 32 的子组', group: 'subgroups', items: this.groupItems('subgroups')})

              this.SecTitle('驱动兼容选项')
              this.NoteRow('用于排查 Turnip 分块渲染时的闪烁等驱动问题。仅 Adreno 生效。', '')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_deferred_clear' || f.key === 'no_store_ops' || f.key === 'no_area') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))

              this.SecTitle('驱动环境变量')
              this.NoteRow('按 NAME=value 设置，下次驱动启动前生效。Mesa 读 TU_DEBUG / FD_DEV_FEATURES / PANVK_DEBUG。', '')
              Row({ space: 6 }) {
                TextInput({ text: this.envName, placeholder: 'NAME' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.envName = v; })
                TextInput({ text: this.envValue, placeholder: 'value' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.envValue = v; })
                this.Chip({label: '添加', on: false, tap: () => {
                  this.addEnvVar(this.envName, this.envValue);
                  this.envName = '';
                  this.envValue = '';
                }})
              }.width('100%')
              Row({ space: 6 }) {
                this.Chip({label: 'TU_DEBUG=nolrz', on: this.hasEnvToken('TU_DEBUG', 'nolrz'), tap: () => { this.toggleEnvToken('TU_DEBUG', 'nolrz'); }})
                this.Chip({label: 'TU_DEBUG=sysmem', on: this.hasEnvToken('TU_DEBUG', 'sysmem'), tap: () => { this.toggleEnvToken('TU_DEBUG', 'sysmem'); }})
                this.Chip({label: 'TU_DEBUG=noubwc', on: this.hasEnvToken('TU_DEBUG', 'noubwc'), tap: () => { this.toggleEnvToken('TU_DEBUG', 'noubwc'); }})
              }.width('100%')
              Row({ space: 6 }) {
                this.Chip({label: 'FD_DEV_FEATURES=enable_tp_ubwc_flag_hint=1', on: this.hasEnvToken('FD_DEV_FEATURES', 'enable_tp_ubwc_flag_hint=1'), tap: () => { this.toggleEnvToken('FD_DEV_FEATURES', 'enable_tp_ubwc_flag_hint=1'); }})
              }.width('100%')
              ForEach(this.envKeys, (n: string, idx: number) => {
                Row({ space: 6 }) {
                  Text(n + '=' + this.envCurrent(n)).fontSize(11).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  this.Chip({label: '删', on: false, tap: () => { this.removeEnvVar(idx); }})
                }.width('100%')
              }, (n: string, idx: number) => idx + ':' + n + '=' + this.envCurrent(n))

              Divider().color('#55C49646')
              this.SecTitle('性能日志（OHOS 扩展）')
              Row() {
                Text('性能日志（CSV）').fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.perfCsvOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => {
                    this.perfCsvOn = v;
                    void this.padPref('perf_csv', v ? '1' : '0');
                  })
              }.width('100%').height(34)
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_audio'
                  || f.key === 'upload_v1' || f.key === 'return_by_value' || f.key === 'log_lines') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
            } else if (this.settingsSection === 5) {
              this.SecTitle('匹配')
              this.NoteRow('本机可在同一 Wi-Fi 下本地联机；使用集会区域服务器时也可经互联网匹配。匹配密钥用于将同一密钥的玩家聚在同一个集会，留空则使用公开大厅。', '')
              Row({ space: 6 }) {
                Text('匹配密钥').fontSize(this.msp(16)).fontColor('#F0E4C8').width(this.mdp(84))
                TextInput({ text: this.hubKey, placeholder: '公开匹配请留空' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.hubKey = v; })
                  .onSubmit(() => { this.saveHubKey(); })
                this.Chip({label: '保存密钥', on: false, tap: () => { this.saveHubKey(); }})
              }.width('100%')

              this.SecTitle('集会区域服务器')
              if (this.hubServers.length === 0) {
                this.NoteRow('没有服务器，仅使用下方的直连主机。', '')
              }
              this.NoteRow('点按服务器可切换开/关（以 # 开头停用）；即改即读，无需重启。', '')
              ForEach(this.hubServers, (sv: string, idx: number) => {
                Row({ space: 6 }) {
                  Text(sv).fontSize(11).fontColor(sv.indexOf('#') === 0 ? '#88F0E4C8' : '#F0E4C8')
                    .layoutWeight(1).maxLines(1)
                  this.Chip({label: sv.indexOf('#') === 0 ? '启用' : '停用', on: false, tap: () => { this.toggleHubServer(idx); }})
                  this.Chip({label: '移除', on: false, tap: () => { this.removeHubServer(idx); }})
                }.width('100%')
              }, (sv: string, idx: number) => idx + ':' + sv)
              Row({ space: 6 }) {
                TextInput({ text: this.newServer, placeholder: '主机或主机:端口' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.newServer = v; })
                this.Chip({label: '添加集会区域服务器', on: false, tap: () => { this.addHubServer(); }})
              }.width('100%')
              Row({ space: 6 }) {
                this.Chip({label: '恢复默认服务器', on: false, tap: () => { this.resetHubServers(); }})
                Text('恢复预置服务器列表。')
                  .fontSize(10).opacity(0.6).fontColor('#F0E4C8').layoutWeight(1)
              }.width('100%')

              this.SecTitle('直接连接')
              this.NoteRow('同一 Wi-Fi 或热点下的手机自动互相发现；也可用下方主机列表直连。', '')
              ForEach(this.hubHosts, (h: string, idx: number) => {
                Row({ space: 6 }) {
                  Text(h).fontSize(11).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  this.Chip({label: '移除', on: false, tap: () => { this.removeHubHost(idx); }})
                }.width('100%')
              }, (h: string, idx: number) => idx + ':' + h)
              Row({ space: 6 }) {
                TextInput({ text: this.newHost, placeholder: 'IP 或 IP:端口' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.newHost = v; })
                this.Chip({label: '添加搜索主机', on: false, tap: () => { this.addHubHost(); }})
              }.width('100%')
              Row({ space: 6 }) {
                Text('端口').fontSize(this.msp(16)).fontColor('#F0E4C8').width(this.mdp(84))
                TextInput({ text: this.hubPort, placeholder: '0 表示关闭' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.hubPort = v; })
                this.Chip({label: '保存端口', on: false, tap: () => { this.saveHubPort(); }})
              }.width('100%')
              this.NoteRow('直连时本机集会区域监听的 TCP 端口，0 表示关闭。使用集会区域服务器时无需设置。', '')

            } else if (this.settingsSection === 6) {
              this.SecTitle('MOD')
              this.ActionRow('MOD 界面', '打开', '打开 MOD 脚本的控制界面。', () => { this.openModUi('scripts'); })
              this.StepperRow({title: 'MOD 界面不透明度', value: this.modUiOpacity, min: 30, max: 100, step: 5, unit: '%', which: 'modUiOpacity'})
              Row({ space: 6 }) {
                Text('MOD 界面手柄快捷键').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:MOD 界面手柄快捷键'})
                TextInput({ text: this.modUiHotkey, placeholder: '空=L3+R3（键码用 + 连接）' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.modUiHotkey = v; this.setIniValue('mod_ui_hotkey', v); })
              }.width('100%')
              if (this.gameDir.length === 0) {
                this.NoteRow('请先选择游戏目录。', '')
              }
              Row({ space: 8 }) {
                this.Chip({label: this.restoreArmed === 'restart' ? '再点一次确认重启' : '重启以应用更改', on: this.restoreArmed === 'restart', tap: () => { this.restartRuntime(); }})
                Text('已添加、移除或启停含游戏资源的 MOD，这些资源在游戏启动时加载。')
                  .fontSize(10).opacity(0.6).fontColor('#F0E4C8').layoutWeight(1)
              }.width('100%')
              this.NoteRow('每个 MOD 的目录位于 ' + this.modsDir(), '')
              this.ActionRow('添加 MOD 压缩包', '选择',
                '支持 ZIP、7z、RAR 和 TAR。可导入游戏资源、REFramework 脚本及数据。重启游戏生效。',
                () => { void this.importModZip(); })
              if (this.modMsg.length > 0) {
                Text(this.modMsg).fontSize(11).fontColor('#E2B65C').width('100%')
              }
              if (this.modNames.length === 0) {
                this.NoteRow('（还没有 MOD）', '')
              }
              ForEach(this.modNames, (m: string) => {
                Row({ space: 6 }) {
                  Text(this.modEnabled(m) ? m : m.substring(1) + '（已停用）')
                    .fontSize(12).fontColor(this.modEnabled(m) ? '#F0E4C8' : '#88F0E4C8')
                    .layoutWeight(1).maxLines(1)
                  this.Chip({label: this.modEnabled(m) ? '停用' : '启用', on: false, tap: () => { this.toggleMod(m); }})
                  this.Chip({label: this.restoreArmed === 'mod:' + m ? '再点确认' : '移除 MOD', on: false, tap: () => { this.deleteMod(m); }})
                }.width('100%')
              }, (m: string) => m)

              this.SecTitle('自定义任务')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.key === 'no_quest_loader_ui') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.ActionRow('任务加载器', this.questsOpen ? '收起' : '打开',
                '自定义任务位于 <数据目录>/quests/<任务包>/*.json，可在 MOD 界面中启用或查看。',
                () => { this.questsOpen = !this.questsOpen; this.questPackName = ''; if (this.questsOpen) this.refreshQuests(); })
              if (this.questsOpen) {
                if (this.questPackName.length > 0) {
                  this.ActionRow('‹ 全部任务包', '返回', '自定义任务。', () => { this.questPackName = ''; })
                  this.NoteRow('任务包：' + this.questPackName + '（点按任务切换开/关）', '')
                  ForEach(this.questPacks, (pk: QuestPackInfo) => {
                    if (pk.name === this.questPackName) {
                      ForEach(pk.quests, (q: QuestInfo) => {
                        Row({ space: 6 }) {
                          Text('[' + q.id + '] ' + q.name + (q.on ? '' : '（已停用）'))
                            .fontSize(12).fontColor(q.on ? '#F0E4C8' : '#88F0E4C8').layoutWeight(1).maxLines(1)
                          this.Chip({label: q.on ? '开' : '关', on: q.on, tap: () => { this.questToggleQuest(pk.dir, q.file); }})
                        }.width('100%')
                      }, (q: QuestInfo) => q.file)
                    }
                  }, (pk: QuestPackInfo) => pk.dir)
                  this.ActionRow('移除此任务包', '移除', '删除该任务包及其中所有文件。', () => {
                    this.questDeletePack(this.questPackName);
                    this.questPackName = '';
                  })
                } else {
                  this.NoteRow('自定义任务（共 ' + this.questPacks.length + ' 个任务包）', '')
                  if (this.questPacks.length === 0) {
                    this.NoteRow('尚无任务包。', '')
                  }
                  ForEach(this.questPacks, (pk: QuestPackInfo) => {
                    Row({ space: 6 }) {
                      Text(pk.name + '（' + pk.quests.length + ' 任务 / ' + pk.spawns + ' 刷怪点）')
                        .fontSize(12).fontColor(pk.on ? '#F0E4C8' : '#88F0E4C8').layoutWeight(1).maxLines(1)
                        .onClick(() => { this.questPackName = pk.name; })
                      this.Chip({label: pk.on ? '开' : '关', on: pk.on, tap: () => { this.questTogglePack(pk.dir); }})
                      this.Chip({label: '查看', on: false, tap: () => { this.questPackName = pk.name; }})
                    }.width('100%')
                  }, (pk: QuestPackInfo) => pk.dir)
                  this.ActionRow('添加任务', '选择', '导入任务包 ZIP（内含任务/刷怪点 JSON）。', () => { void this.importQuestZip(); })
                }
                if (this.questMsg.length > 0) {
                  Text(this.questMsg).fontSize(11).fontColor('#E2B65C').width('100%')
                }
              }

              this.SecTitle('金手指')
              this.NoteRow('使用与 Eden 兼容的 Atmosphère 金手指。游戏的构建 ID 为 <buildId>，对应金手指文件为 cheats/<buildId>.txt。', '')
              this.ActionRow('添加金手指文件（.txt）', '说明',
                '把 Atmosphère 金手指 .txt 放到 mods/<MOD>/cheats/，文件名用游戏的构建 ID。',
                () => { this.helpKey = this.helpKey === 'act:添加金手指文件（.txt）' ? '' : 'act:添加金手指文件（.txt）'; })
              if (this.cheatFiles.length === 0) {
                this.NoteRow('尚无金手指。可添加金手指文件，或包含 cheats 目录的 MOD。', '')
              }
              ForEach(this.cheatFiles, (c: CheatFile) => {
                Row({ space: 6 }) {
                  Text(c.mod + ' / ' + c.file).fontSize(12).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  this.Chip({label: c.off ? '关' : '开', on: !c.off, tap: () => { this.toggleCheat(c); }})
                }.width('100%')
              }, (c: CheatFile) => c.dir + '/' + c.file)
            } else if (this.settingsSection === 7) {
              if (this.gameDir.length === 0) {
                this.NoteRow('请先选择游戏目录。', '')
              }
              if (this.saveMsg.length > 0) {
                Text(this.saveMsg).fontSize(11).fontColor('#E2B65C').width('100%')
              }
              this.SecTitle('当前存档')
              this.NoteRow('本移植版使用 Switch 存档格式，导出的存档可直接用于 Switch（JKSV 或 Checkpoint）、Eden 和 Yuzu。', '')
              ForEach(this.saveFiles, (f: string, idx: number) => {
                Row({ space: 6 }) {
                  Text(f).fontSize(12).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  Text(this.saveSizes[idx]).fontSize(11).opacity(0.6).fontColor('#C49646')
                }.width('100%')
              }, (f: string) => f)
              this.ActionRow('导出（Switch、Eden）', '导出',
                '将含有 data001Slot.bin、data00-1.bin 的存档目录打包为 ZIP。',
                () => { void this.exportSaveZip(); })
              this.ActionRow('导出至 Steam', '转换',
                '转换为 PC 版格式，并按下方 Steam 账户加密。解压到 Steam 的 ...\\1446780\\remote\\win64_save（先关游戏，并关闭 Steam 云同步）。',
                () => { void this.exportSteamSave(); })

              this.SecTitle('Steam 账户')
              this.NoteRow(this.steamIdText.length > 0
                ? ('Steam 存档将为以下账户加密：' + this.steamIdText)
                : '尚未识别账户，导出的 Steam 存档不会加密。请用该账户在 PC 版创建角色并保存，然后在此选择该存档以读取加密信息。', '')
              this.ActionRow('从 Steam 存档识别账户', '选择',
                '选择该账户的存档 ZIP（或包含 win64_save 的目录 ZIP）。仅识别账户密钥和存档结构，不导入存档。',
                () => { void this.identifySteamAccount(); })

              this.SecTitle('导入')
              this.NoteRow('导入会替换当前存档，当前存档会先自动备份。', '')
              this.ActionRow('导入存档', '选择',
                '选择 Switch 存档 ZIP 替换当前存档；导入前自动备份当前存档。',
                () => { void this.importSaveZip(); })
              Row({ space: 6 }) {
                this.Chip({label: '立即备份', on: false, tap: () => { this.backupNow(); }})
                Text('备份保存在 config/backups/')
                  .fontSize(10).opacity(0.6).fontColor('#F0E4C8').layoutWeight(1)
              }.width('100%')
              if (this.backups.length === 0) {
                this.NoteRow('（暂无备份）', '')
              }
              ForEach(this.backups, (b: string) => {
                Row({ space: 6 }) {
                  Text(b).fontSize(12).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  this.Chip({label: this.restoreArmed === 'bak:' + b ? '再点确认恢复' : '恢复备份', on: false, tap: () => { this.restoreBackup(b); }})
                  this.Chip({label: this.restoreArmed === 'del:' + b ? '再点确认删' : '删', on: false, tap: () => { this.deleteBackup(b); }})
                }.width('100%')
              }, (b: string) => b)
              this.ActionRow('恢复备份', '说明', '恢复备份前会先确认；备份列表见上方。',
                () => { this.helpKey = this.helpKey === 'act:恢复备份' ? '' : 'act:恢复备份'; })

              this.SecTitle('转换')
              this.NoteRow('选择 Steam 或 Switch 存档以转换到另一平台，然后选择 ZIP 的保存位置。', '')
              this.ActionRow('转换存档', '选择',
                '选择 Steam 或 Switch 存档 ZIP 转换到另一平台，然后选择 ZIP 的保存位置。',
                () => { void this.convertSaveZip(); })
            } else if (this.settingsSection === 8) {
              this.SecTitle('触控 · 外观')
              Row({ space: 6 }) {
                Text('触控按键显示/隐藏').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:触控按键显示/隐藏'})
                ForEach(PAD_SHOW_OPTS, (c: ChoiceVal) => {
                  this.Chip({label: c.label, on: this.padShowMode === c.value, tap: () => { this.setPadShowMode(c.value); }})
                }, (c: ChoiceVal) => c.value)
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:触控按键显示/隐藏'})
              this.StepperRow({title: '不透明度', value: this.padOpacity, min: 20, max: 100, step: 5, unit: '%', which: 'padOpacity'})
              this.StepperRow({title: '大小', value: this.padScale, min: 60, max: 160, step: 5, unit: '%', which: 'padScale'})
              Row({ space: 6 }) {
                Text('振动').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:振动'})
                ForEach(VIB_OPTS, (c: ChoiceVal) => {
                  this.Chip({label: c.label, on: this.vibLevel.toString() === c.value, tap: () => {
                    this.vibLevel = Number(c.value);
                    this.padPref('vibracion', c.value);
                  }})
                }, (c: ChoiceVal) => c.value)
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:振动'})
              // 翔虫组合键（Controls.java:48 WIREBUG_A/X/B/XA）：安卓由可选模块开关，默认开
              Row() {
              this.SecTitle('手势')
              Row({ space: 6 }) {
                Text('按键划动').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:按键划动'})
                ForEach(BUTTON_DRAG_OPTS, (c: ChoiceVal) => {
                  this.Chip({label: c.label, on: this.touchButtonDrag === c.value, tap: () => {
                    this.touchButtonDrag = c.value;
                    this.pushTouchIniValue('touch_button_drag', c.value);
                  }})
                }, (c: ChoiceVal) => c.value)
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:按键划动'})
              Row({ space: 6 }) {
                Text('组合输入宽限时间').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:组合输入宽限时间'})
                ForEach(COMBO_WINDOW_OPTS, (c: ChoiceVal) => {
                  this.Chip({label: c.label, on: this.comboWindow === c.value, tap: () => {
                    this.comboWindow = c.value;
                    this.pushTouchIniValue('touch_combo_window', c.value);
                  }})
                }, (c: ChoiceVal) => c.value)
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:组合输入宽限时间'})
              Row({ space: 6 }) {
                Text('触控按键图标').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:触控按键图标'})
                ForEach(BUTTON_ICON_OPTS, (c: ChoiceVal) => {
                  this.Chip({label: c.label, on: this.buttonIcons === c.value, tap: () => {
                    this.buttonIcons = c.value;
                    this.pushTouchIniValue('touch_button_icons', c.value);
                  }})
                }, (c: ChoiceVal) => c.value)
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:触控按键图标'})
              Row() {
                Text('组合键同时输入').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:组合键同时输入'})
                Toggle({ type: ToggleType.Switch, isOn: this.comboSimultaneous })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.comboSimultaneous = v; this.pushTouchIniValue('touch_combo_simultaneous', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:组合键同时输入'})
              Row({ space: 6 }) {
                Text('超范围划动蓝圈样式').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:超范围划动蓝圈样式'})
                ForEach(COMBO_RING_OPTS, (c: ChoiceVal) => {
                  this.Chip({label: c.label, on: this.comboRing === c.value, tap: () => {
                    this.comboRing = c.value;
                    this.pushTouchIniValue('touch_combo_ring', c.value);
                  }})
                }, (c: ChoiceVal) => c.value)
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:超范围划动蓝圈样式'})
              Row() {
                Text('左侧滑按键（L）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:左侧滑按键（L）'})
                Toggle({ type: ToggleType.Switch, isOn: this.leftEdgeOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.leftEdgeOn = v; this.pushTouchIniValue('touch_left_edge', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:左侧滑按键（L）'})
              Row() {
                Text('右侧滑按键（R）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:右侧滑按键（R）'})
                Toggle({ type: ToggleType.Switch, isOn: this.rightEdgeOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.rightEdgeOn = v; this.pushTouchIniValue('touch_right_edge', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:右侧滑按键（R）'})
                Text('显示十字键').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:显示十字键'})
                Toggle({ type: ToggleType.Switch, isOn: this.showDpad })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.showDpad = v; this.padPref('show_dpad', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:显示十字键'})
              Row() {
                Text('浮动左摇杆').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:浮动左摇杆'})
                Toggle({ type: ToggleType.Switch, isOn: this.floatingStickOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.floatingStickOn = v; this.padPref('floating_left_stick', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:浮动左摇杆'})
              Row() {
                Text('滑动转动视角').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:滑动转动视角'})
                Toggle({ type: ToggleType.Switch, isOn: this.cameraSwipeOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.cameraSwipeOn = v; this.padPref('camera_swipe', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:滑动转动视角'})
              Row({ space: 6 }) {
                Text('点击屏幕触发 L 切视角').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:点击屏幕触发 L 切视角'})
                ForEach(CAMERA_TAP_L_OPTS, (c: ChoiceVal) => {
                  this.Chip({label: c.label, on: this.cameraTapL === c.value, tap: () => {
                    this.cameraTapL = c.value;
                    this.pushTouchIniValue('camera_tap_l', c.value);
                  }})
                }, (c: ChoiceVal) => c.value)
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:点击屏幕触发 L 切视角'})
              this.SecTitle('道具栏')
              Row({ space: 6 }) {
                Text('长按摇杆联动').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:长按摇杆联动'})
                ForEach(ITEM_BAR_MODE_VALUES, (c: ChoiceVal) => {
                  this.Chip({label: c.label, on: this.itemBarSwipeMode === c.value, tap: () => {
                    this.itemBarSwipeMode = c.value;
                    this.padPref('item_bar_touch_mode', c.value);
                  }})
                }, (c: ChoiceVal) => c.value)
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:长按摇杆联动'})
              Row() {
                Text('单击使用当前道具').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:单击使用当前道具'})
                Toggle({ type: ToggleType.Switch, isOn: this.itemBarTapUse })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.itemBarTapUse = v; this.padPref('item_bar_touch_tap_use', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:单击使用当前道具'})
              this.SecTitle('布局')
              Row() {
                Text('村庄 / 任务自动切换布局').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:村庄 / 任务自动切换布局'})
                Toggle({ type: ToggleType.Switch, isOn: this.sceneLayoutOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.sceneLayoutOn = v; this.padPref('module_scene_layout', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:村庄 / 任务自动切换布局'})
              this.SecTitle('参数')
              this.StepperRow({title: '触控视角速度', value: this.swipeSpeed, min: 25, max: 500, step: 25, unit: '%', which: 'swipeSpeed'})
              this.StepperRow({title: '翔虫组合键 ZL 提前量', value: this.wireLead, min: 0, max: 180, step: 10, unit: 'ms', which: 'wireLead'})
              this.SecTitle('摇杆')
              this.StepperRow({title: '摇杆死区', value: this.padDead, min: 0, max: 30, step: 1, unit: '%', which: 'padDead'})
              Row() {
                Text('拉满摇杆自动跑步（收刀）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:拉满摇杆自动跑步（收刀）'})
                Toggle({ type: ToggleType.Switch, isOn: this.sprintOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.sprintOn = v; this.padPref('touch_sprint', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:拉满摇杆自动跑步（收刀）'})
              Row() {
                Text('轻点摇杆触发 L3 / R3').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:轻点摇杆触发 L3 / R3'})
                Toggle({ type: ToggleType.Switch, isOn: this.stickTapOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.stickTapOn = v; this.padPref('toque_stick', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:轻点摇杆触发 L3 / R3'})

              // 以下为扩展手势（安卓无对应行）
              Row() {
                Text('ZL 引线组合（A/X/B 一键组合技）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:ZL 引线组合（A/X/B 一键组合技）'})
                Toggle({ type: ToggleType.Switch, isOn: this.wireOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.wireOn = v; this.padPref('touch_wire', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:ZL 引线组合（A/X/B 一键组合技）'})

              this.ActionRow('自定义触控按键', '打开',
                '在游戏画面里直接拖动触屏按键、调大小、显隐；长按齿轮同样可进入。',
                () => {
                  this.showSettings = false;
                  try { mhrise.touchOverlay('edit'); } catch (e) { /* older runtime */ }
                })
              this.ActionRow('调整 HUD', this.hudAdjustOpen ? '完成' : '打开',
                '独立移动小地图、道具袋、翔虫、武器卷轴、轮盘、快捷栏 HUD 框。',
                () => { this.hudAdjustOpen = !this.hudAdjustOpen; if (this.hudAdjustOpen) this.loadHudAdjust(); else this.saveHudAdjust(); })
              if (this.hudAdjustOpen) {
                this.NoteRow('点按方向键移动对应 HUD；「归位」恢复该项默认位置。', '')
                ForEach(HUD_PARTS, (hp: HudPartDef) => {
                  Row({ space: 4 }) {
                    Text(hp.label).fontSize(12).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                    this.Chip({label: '←', on: false, tap: () => { this.moveHudPart(hp, -1, 0); }})
                    this.Chip({label: '→', on: false, tap: () => { this.moveHudPart(hp, 1, 0); }})
                    this.Chip({label: '↑', on: false, tap: () => { this.moveHudPart(hp, 0, -1); }})
                    this.Chip({label: '↓', on: false, tap: () => { this.moveHudPart(hp, 0, 1); }})
                    this.Chip({label: '归位', on: false, tap: () => { this.resetHudPart(hp); }})
                  }.width('100%')
                }, (hp: HudPartDef) => '' + hp.idx)
              }
              this.ActionRow('布局预设（20 套）', '打开', '保存并切换 20 套独立触控布局。',
                () => { this.presetOpen = !this.presetOpen; })
              if (this.presetOpen) {
                Column({ space: 4 }) {
                  Row({ space: 6 }) {
                    this.Chip({label: '保存', on: false, tap: () => { void this.saveLayoutPreset(0); }})
                    this.Chip({label: '导出布局', on: false, tap: () => { this.exportLayout(); }})
                    this.Chip({label: '导入布局', on: false, tap: () => { this.importLayout(); }})
                  }.width('100%')
                  ForEach(PRESET_SLOTS, (i: number) => {
                    Row({ space: 6 }) {
                      Text('预设 ' + (i + 1)).fontSize(12).fontColor('#F0E4C8').layoutWeight(1)
                      this.Chip({label: '保存', on: false, tap: () => { void this.saveLayoutPreset(i); }})
                      this.Chip({label: '应用', on: false, tap: () => { void this.applyLayoutPreset(i); }})
                      this.Chip({label: '删除', on: false, tap: () => { void this.deleteLayoutPreset(i); }})
                    }.width('100%')
                  }, (i: number) => '' + i)
                }.width('100%')
              }
              this.ActionRow('导入布局', '执行', '用导出文件替换当前布局。', () => { this.importLayout(); })
              this.ActionRow('重置布局', '执行', '所有控件恢复到默认位置与大小。', () => { this.resetLayout(); })
              this.ActionRow('导出触控偏好 XML（诊断）', '导出',
                '仅导出触控偏好；完整图片请使用布局 ZIP。',
                () => { this.exportControlsXml(); })
              if (this.layoutMsg.length > 0) {
                Text(this.layoutMsg).fontSize(10).opacity(0.7).fontColor('#C49646').width('100%')
              }
            } else if (this.settingsSection === 11) {
              this.SecTitle('滑动组合（8 向 · 扇形区域）')
              this.NoteRow('按住原键：8 个方向各占一个 45° 扇形（按键上会显示彩色扇形区域与动效），滑入某扇形即触发该组合；或滑到另一个屏上按键直接组成组合键。默认组合键1先按，lead 毫秒后组合键2加入，再按住 hold 毫秒。', '')
              Row({ space: 6 }) {
                this.Chip({label: '◀', on: false, tap: () => { this.swSelectProfile(-1); }})
                Text(this.swipeProfiles.length > 0 && this.swipeProfile < this.swipeProfiles.length
                  ? '方案 ' + (this.swipeProfile + 1) + ' · ' + this.swipeProfiles[this.swipeProfile].name : '方案')
                  .fontSize(15).fontColor('#E2B65C').layoutWeight(1).textAlign(TextAlign.Center)
                this.Chip({label: '▶', on: false, tap: () => { this.swSelectProfile(1); }})
              }.width('100%')
              Flex({ wrap: FlexWrap.Wrap }) {
                this.Chip({label: '新建（复制当前）', on: false, tap: () => { this.swAddProfile(); }})
                this.Chip({label: '加一套默认', on: false, tap: () => { this.swAddDefaultProfile(); }})
                this.Chip({label: '删除当前', on: false, tap: () => { this.swDeleteProfile(); }})
              }.width('100%')
              if (this.swMsg.length > 0) {
                Text(this.swMsg).fontSize(11).fontColor('#E2B65C').width('100%')
              }
              ForEach(this.swActiveBindings(), (b: SwipeBinding, idx: number) => {
                Row({ space: 6 }) {
                  Text(this.swKeyLabel(b.src) + ' ' + SWIPE_DIRS[b.dir] + ' → ' +
                    this.swKeyLabel(b.k1) + (b.k2 === 'none' ? '' : '+' + this.swKeyLabel(b.k2)) +
                    '  lead ' + b.lead + ' / hold ' + b.hold + (b.keep ? ' / 原键保持' : ''))
                    .fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                  this.Chip({label: '删', on: false, tap: () => { this.swDeleteBinding(idx); }})
                }.width('100%')
              }, (b: SwipeBinding, idx: number) => b.src + ':' + b.dir + ':' + idx)
              Divider().color('#55C49646')
              Text('编辑绑定').fontSize(13).fontColor('#E2B65C').width('100%')
              Text('源键（从哪个键起滑）').fontSize(11).fontColor('#B09C84').width('100%')
              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach(SWIPE_KEYS, (k: SwipeKeyDef) => {
                  this.Chip({label: k.label, on: this.swSrc === k.key, tap: () => { this.swSrc = k.key; }})
                }, (k: SwipeKeyDef) => k.key)
              }.width('100%')
              Text('方向').fontSize(11).fontColor('#B09C84').width('100%')
              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach(SWIPE_DIR_IDX, (d: number) => {
                  this.Chip({label: SWIPE_DIRS[d], on: this.swDir === d, tap: () => { this.swDir = d; }})
                }, (d: number) => '' + d)
              }.width('100%')
              Text('组合键 1（先按）').fontSize(11).fontColor('#B09C84').width('100%')
              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach(SWIPE_KEYS, (k: SwipeKeyDef) => {
                  this.Chip({label: k.label, on: this.swK1 === k.key, tap: () => { this.swK1 = k.key; }})
                }, (k: SwipeKeyDef) => 'k1-' + k.key)
              }.width('100%')
              Text('组合键 2（可选，lead 后加入）').fontSize(11).fontColor('#B09C84').width('100%')
              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach(SWIPE_TARGET_KEYS, (k: SwipeKeyDef) => {
                  this.Chip({label: k.label, on: this.swK2 === k.key, tap: () => { this.swK2 = k.key; }})
                }, (k: SwipeKeyDef) => 'k2-' + k.key)
              }.width('100%')
              this.StepperRow({title: '组合引线（按键2延迟）', value: this.swLead, min: 0, max: 300, step: 10, unit: 'ms', which: 'swipeLead'})
              this.StepperRow({title: '组合按住时长', value: this.swHold, min: 40, max: 400, step: 20, unit: 'ms', which: 'swipeHold'})
              Row() {
                Text('触发后保持源键按住').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:触发后保持源键按住'})
                Toggle({ type: ToggleType.Switch, isOn: this.swKeep })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.swKeep = v; })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:触发后保持源键按住'})
              this.ActionRow('添加 / 更新绑定', '保存', '同一源键 + 方向会替换旧绑定。', () => { this.swAddBinding(); })
            } else if (this.settingsSection === 9) {
              this.SecTitle('实体手柄')
              this.StepperRow({title: '死区', value: this.padDeadzone, min: 0, max: 40, step: 1, unit: '%', which: 'padDeadzone'})
              this.StepperRow({title: '模拟扳机', value: this.trigger, min: 10, max: 90, step: 5, unit: '%', which: 'trigger'})
              Column() {
                Row() {
                  Text('右摇杆').fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
                  Text((this.rightAxes === '1' ? 'Z / RZ' : this.rightAxes === '2' ? 'RX / RY' : '按手柄识别') + ' ▾')
                    .fontSize(this.msp(16)).fontColor('#E2B65C')
                  Text('?')
                    .fontSize(this.msp(13)).fontColor('#E2B65C').fontWeight(FontWeight.Bold)
                    .width(this.mdp(22)).height(this.mdp(22)).textAlign(TextAlign.Center)
                    .borderRadius(this.mdp(11)).borderWidth(this.mdp(1)).borderColor('#C49646')
                    .margin({ left: this.mdp(10) })
                    .onClick(() => { this.helpKey = this.helpKey === 'stick_derecho' ? '' : 'stick_derecho'; })
                }
                .width('100%')
                .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(10), bottom: this.mdp(10) })
                .onClick(() => {
                  this.rightAxes = this.rightAxes === '' ? '1' : this.rightAxes === '1' ? '2' : '';
                  this.padPref('stick_derecho', this.rightAxes === '' ? '0' : this.rightAxes);
                })
                if (this.helpKey === 'stick_derecho') {
                  Text('选择读取右摇杆的轴。按手柄识别时，Android 和 Xbox 手柄使用 Z/RZ，部分通用手柄使用 RX/RY。镜头不动或自行移动时可调整。')
                    .fontSize(this.msp(12)).fontColor('#B09C84').width('100%')
                    .padding({ left: this.mdp(14), right: this.mdp(14), bottom: this.mdp(10) })
                }
              }
              .width('100%').margin({ top: this.mdp(4) })
              .backgroundColor('#FF2C1614').borderRadius(this.mdp(2))
              .borderWidth(this.mdp(1)).borderColor('#C49646')
              Row() {
                Text('连接手柄时隐藏触控按键').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:连接手柄时隐藏触控按键'})
                Toggle({ type: ToggleType.Switch, isOn: this.hideOnPad })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.hideOnPad = v; this.padPref('hide_on_pad', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:连接手柄时隐藏触控按键'})
              Text('当前已连接：' + this.padStatusText())
                .fontSize(11).opacity(0.7).fontColor('#C49646').width('100%')

              this.SecTitle('按键映射')
              this.NoteRow('点按一个 Switch 按键，再按要绑定的实体手柄按键。要交换两个键，需分别映射。', '')
              ForEach(MAP_PHYS, (p: MapTarget, idx: number) => {
                Row({ space: 6 }) {
                  Text(p.label).fontSize(12).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  this.Chip({label: this.mapTargetLabel(this.mapValues[idx] === undefined ? '' : this.mapValues[idx]), on: (this.mapValues[idx] === undefined ? '' : this.mapValues[idx]) !== '', tap: () => { this.cycleMap(idx); }})
                }.width('100%')
              }, (p: MapTarget) => p.v)
              this.ActionRow('重置映射', '执行', '恢复所有实体手柄按键的默认映射。', () => {
                for (let i = 0; i < MAP_PHYS.length; i++) {
                  try { mhrise.setIni('map_' + MAP_PHYS[i].v, ''); } catch (e0) { /* ignore */ }
                }
                this.loadMapping();
              })

              this.SecTitle('自定义按键和组合键')
              this.NoteRow('可以用手柄或键盘的任意键触发已添加的按键或组合键。点选一项后按下要绑定的键。', '')
              this.NoteRow('尚无自定义按键。可在「组合键」或「编辑布局」中添加。', '')

              this.SecTitle('独立实体手柄绑定（16 条）')
              this.NoteRow('与 8 个触屏组合键槽独立保存。每条可设输出按键；点选目标键循环切换。', '')
              ForEach([0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15], (slot: number) => {
                Row({ space: 4 }) {
                  Text('绑定 ' + (slot + 1)).fontSize(12).fontColor('#F0E4C8').width(this.mdp(56))
                  this.Chip({label: this.bindingOutLabel(slot), on: false, tap: () => { this.cycleBindingOutput(slot); }})
                  this.Chip({label: '清空', on: false, tap: () => { this.clearBinding(slot); }})
                }.width('100%')
              }, (slot: number) => '' + slot)
              Row() {
                Text('游戏震动（战斗/受击马达反馈）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:游戏震动（战斗/受击马达反馈）'})
                Toggle({ type: ToggleType.Switch, isOn: this.gameRumbleOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.gameRumbleOn = v; this.padPref('game_rumble', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:游戏震动（战斗/受击马达反馈）'})
              this.StepperRow({title: '游戏震动强度', value: this.gameRumbleStrength, min: 50, max: 200, step: 10, unit: '%', which: 'gameRumbleStrength'})
              Row() {
                Text('陀螺仪镜头（体感转镜头）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:陀螺仪镜头（体感转镜头）'})
                Toggle({ type: ToggleType.Switch, isOn: this.gyroOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.gyroOn = v; this.padPref('gyro', v ? '1' : '0'); })
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:陀螺仪镜头（体感转镜头）'})
              this.StepperRow({title: '陀螺仪灵敏度', value: this.gyroSensitivity, min: 100, max: 1000, step: 25, unit: '%', which: 'gyroSensitivity'})
              this.StepperRow({title: '陀螺仪死区', value: this.gyroDeadzone, min: 0, max: 100, step: 5, unit: '%', which: 'gyroDeadzone'})
              this.StepperRow({title: '陀螺仪平滑', value: this.gyroSmoothing, min: 0, max: 100, step: 5, unit: '%', which: 'gyroSmoothing'})
            } else if (this.settingsSection === 10) {
              this.SecTitle('自定义栏')
              Text('每套触控布局内有 1 个基础栏和 20 个自定义栏；每栏分别保存按键位置和组合键。')
                .fontSize(11).opacity(0.7).fontColor('#C49646').width('100%')
              Row({ space: 6 }) {
                Text('当前栏').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.HelpDot({hk: 'r:当前栏'})
                this.Chip({label: this.actionBarLabel(this.activeActionBar) + ' ▾', on: false, tap: () => {
                  void this.switchActionBar((this.activeActionBar + 1) % ACTION_BAR_SLOTS);
                }})
              }.width('100%').height(34)
                this.InlineHelp({hk: 'r:当前栏'})
              Row({ space: 6 }) {
                TextInput({ text: this.actionBarNames[this.activeActionBar] || '', placeholder: '重命名当前栏（留空=默认）' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.setActionBarName(this.activeActionBar, v); })
              }.width('100%')
              Flex({ wrap: FlexWrap.Wrap }) {
                ForEach(ACTION_BAR_IDX, (i: number) => {
                  this.Chip({label: this.actionBarLabel(i), on: this.activeActionBar === i, tap: () => { void this.switchActionBar(i); }})
                }, (i: number) => '' + i)
              }.width('100%')
              this.ActionRow('重命名当前栏', '说明',
                'v1 仅提供基础栏；自定义栏 1-20 与重命名后续版本实现。',
                () => { this.helpKey = this.helpKey === 'act:重命名当前栏' ? '' : 'act:重命名当前栏'; })
              Divider().color('#55C49646')
              this.SecTitle('组合键')
              Text('选好按键并保存，组合键就会自动显示。可在「编辑布局」中移动或隐藏，也可绑定实体手柄。')
                .fontSize(11).opacity(0.7).fontColor('#C49646').width('100%')
              Text('组合优先于 ZL 引线：A/X/B 绑定组合时该键引线不触发；建议把触发键自身也选入输出位（原键位总会照常发送）。')
                .fontSize(10).opacity(0.6).fontColor('#F0E4C8').width('100%')
              ForEach(COMBO_IDX, (i: number) => {
                Column({ space: 4 }) {
                  Row({ space: 6 }) {
                    Text('组合' + (i + 1)).fontSize(13).fontColor('#F0E4C8')
                    Text(this.comboAbbr(i) + (this.combos[i].trigger === '' ? '' : ' ← ' + this.combos[i].trigger))
                      .fontSize(12).opacity(0.85).fontColor('#C49646').layoutWeight(1)
                      .maxLines(1)
                    this.Chip({label: this.comboOpen === i ? '收起' : '编辑', on: this.comboOpen === i, tap: () => {
                      this.comboOpen = this.comboOpen === i ? -1 : i;
                    }})
                  }.width('100%')
                  if (this.comboOpen === i) {
                    Flex({ wrap: FlexWrap.Wrap }) {
                      ForEach(COMBO_TARGETS, (t: ComboTarget) => {
                        this.Chip({label: t.label, on: this.combos[i].bits.indexOf(t.bit) >= 0, tap: () => {
                          this.comboToggleBit(i, t.bit);
                        }})
                      }, (t: ComboTarget) => '' + t.bit)
                    }.width('100%')
                    Row({ space: 6 }) {
                      Text('触发键').fontSize(12).fontColor('#F0E4C8')
                      ForEach(COMBO_TRIGS, (t: string) => {
                        this.Chip({label: t, on: this.combos[i].trigger === t, tap: () => {
                          this.comboSetTrig(i, this.combos[i].trigger === t ? '' : t);
                        }})
                      }, (t: string) => t)
                    }.width('100%')
                  }
                }.width('100%')
              }, (i: number) => '' + i)
            }
            Text('改动写入 mhr.ini，runtime 每秒轮询实时生效；标注"启动生效"的项下次启动读取。')
              .fontSize(10).opacity(0.6).fontColor('#F0E4C8').width('100%')
          }
          .width('100%')
            .padding({ bottom: this.mdp(12) })
          }
          .layoutWeight(1)
        }
        .layoutWeight(1)
        .padding({ left: this.mdp(12), right: this.mdp(12), top: this.mdp(6), bottom: this.mdp(12) })
        .alignItems(HorizontalAlign.Start)
      }
      .layoutWeight(1)
    }
    // 安卓：宽 min(940dp, 屏宽*0.94)，高 屏高*0.92（panel 底 + 2dp 边框）
    .width(this.mdp(940))
    .constraintSize({ maxWidth: '94%' })
    .height('92%')
    .backgroundColor('#F0201010')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(2))
    .borderColor('#C49646')
  }

  // ---- MOD 界面（Lua 脚本）/ Lua·TDB 报告：浮层，居中由根 Stack(alignContent: Center) 提供 ----
  @Builder
  ModUiPanel() {
    Column() {
      Row() {
        Text(this.modUiMode === 'report' ? 'Lua / TDB 报告' : 'MOD UI · Lua 脚本')
          .fontSize(this.msp(22)).fontWeight(FontWeight.Bold).fontColor('#E2B65C').layoutWeight(1)
        Text('✕').fontSize(this.msp(22)).fontColor('#F0E4C8')
          .padding({ left: this.mdp(14), right: this.mdp(14), top: this.mdp(4), bottom: this.mdp(4) })
          .backgroundColor('#FF1A0C09').borderRadius(this.mdp(2))
          .borderWidth(this.mdp(1)).borderColor('#C49646')
          .onClick(() => { this.modUiOpen = false; })
      }
      .width('100%')
      .padding({ left: this.mdp(18), right: this.mdp(10), top: this.mdp(10), bottom: this.mdp(10) })
      Divider().color('#B0221E').strokeWidth(this.mdp(2)).width('100%')
      Divider().color('#508E36').strokeWidth(this.mdp(1)).width('100%')

      Scroll() {
        Column({ space: this.mdp(6) }) {
          if (this.luaUnavailable) {
            Text('此版本未启用 Lua').fontSize(this.msp(15)).fontColor('#E2B65C').width('100%')
          } else if (this.modUiMode === 'report') {
            Text(this.luaReportText.length > 0 ? this.luaReportText : '（报告为空）')
              .fontSize(this.msp(11)).fontFamily('monospace').fontColor('#F0E4C8')
              .width('100%').textAlign(TextAlign.Start)
          } else {
            this.SecTitle('已加载脚本（' + this.luaScriptList.length + '）')
            if (this.luaScriptList.length === 0) {
              Text('尚无脚本（把 .lua 放到 数据目录/reframework/autorun/）')
                .fontSize(this.msp(13)).fontColor('#F0E4C8').width('100%')
              Text('目录：' + this.autorunDir())
                .fontSize(this.msp(11)).opacity(0.7).fontColor('#C49646').width('100%')
            }
            ForEach(this.luaScriptList, (name: string) => {
              Text(name).fontSize(this.msp(13)).fontColor('#F0E4C8').width('100%')
                .padding({ left: this.mdp(6), right: this.mdp(6), top: this.mdp(3), bottom: this.mdp(3) })
                .backgroundColor('#FF2C1614').borderRadius(this.mdp(2))
            }, (name: string) => name)
            if (this.luaErrorList.length > 0) {
              this.SecTitle('脚本错误（' + this.luaErrorList.length + '）')
              ForEach(this.luaErrorList, (msg: string) => {
                Text(msg).fontSize(this.msp(11)).fontColor('#F08070').width('100%')
              }, (msg: string) => msg)
            }
            Row({ space: 8 }) {
              this.Chip({label: '重新加载脚本', on: false, tap: () => { this.reloadLuaScripts(); }})
              this.Chip({label: '刷新', on: false, tap: () => { this.refreshLuaState(); }})
            }.width('100%').margin({ top: this.mdp(8) })
          }
        }
        .width('100%')
        .padding({ left: this.mdp(12), right: this.mdp(12), top: this.mdp(8), bottom: this.mdp(12) })
        .alignItems(HorizontalAlign.Start)
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .align(Alignment.TopStart)
    }
    .width(this.mdp(760))
    .constraintSize({ maxWidth: '92%' })
    .height('86%')
    .backgroundColor('#F0201010')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(2))
    .borderColor('#C49646')
  }

  // ---- 窗口偏好（'window' store；EntryAbility 启动时读取应用）----
  private async loadWindowPrefs(): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'window');
      const cut = await store.get('win_cutout', '0') as string;
      const bars = await store.get('win_system_bars', '0') as string;
      this.winCutout = cut === '1';
      this.winBars = bars === '1';
      // 首次启动落盘默认值（'0'），EntryAbility 下次启动直接读到关；并立即应用当前值。
      await store.put('win_cutout', this.winCutout ? '1' : '0');
      await store.put('win_system_bars', this.winBars ? '1' : '0');
      await store.flush();
      this.applyWindow(this.winCutout, this.winBars);
    } catch (e) { /* ignore */ }
  }

  private async winPref(key: string, v: string): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'window');
      await store.put(key, v);
      await store.flush();
    } catch (e) { /* ignore */ }
  }

  private async applyWindow(cutout: boolean, bars: boolean): Promise<void> {
    if (this.ctx === null) return;
    try {
      const win = await window.getLastWindow(this.ctx);
      await win.setWindowLayoutFullScreen(cutout);
      await win.setWindowSystemBarEnable(bars ? ['status', 'navigation'] : []);
    } catch (e) { /* ignore */ }
  }

  private setWinCutout(v: boolean): void {
    this.winCutout = v;
    this.winPref('win_cutout', v ? '1' : '0');
    this.applyWindow(v, this.winBars);
  }

  private setWinBars(v: boolean): void {
    this.winBars = v;
    this.winPref('win_system_bars', v ? '1' : '0');
    this.applyWindow(this.winCutout, v);
  }

  // ---- 游戏震动桥（对齐安卓 RiseGameRumbleModule：开启且前台游戏时 16ms 轮询）----
  private stateTimer: number = -1;

  private stateTick(): void {
    try { this.gameStateNow = mhrise.gameTouchState(); } catch (e) { /* ignore */ }
    // 自动进任务（测试）：跳过标题/菜单阶段，当画面还不是村庄(32)/任务中(2)时每 0.9 秒按一下 A；
    // 进入村庄后停止，由运行时 Lua 自动接任务并出发。
    if (this.quickQuestOn && !this.quickQuestDone) {
      const st: number = this.gameStateNow;
      if ((st & 32) !== 0 || (st & 2) !== 0) {
        this.quickQuestDone = true;
      } else if (Date.now() >= this.quickQuestNext) {
        this.quickQuestNext = Date.now() + 900;
        this.pressQuiet(NPAD_A);
        setTimeout(() => { this.release(NPAD_A); }, 120);
      }
    }
    // 把当前道具栏 HUD 偏移推给运行时（编辑器里的 ITEM BAR 框从当前位置开始拖）。
    try { mhrise.touchHudSet(this.hudPartPos[2] || 0, this.hudPartPos[3] || 0); } catch (eHud) { /* older runtime */ }
    if (!this.touchIniSynced && this.cfgDir.length > 0) {
      // 游戏启动（g_data_dir 就绪）后再写：以真实数据目录的 mhr.ini 是否已含 touch_ 键为准。
      let written: boolean = false;
      try {
        const iniPath: string = this.cfgDir + '/mhr.ini';
        written = fs.accessSync(iniPath) && fs.readTextSync(iniPath).indexOf('touch_opacity') >= 0;
      } catch (eI) { written = false; }
      if (written) {
        this.touchIniSynced = true;
        this.writeSwipeFile();
      } else this.syncTouchIni();
    }
    this.pushPadVisible();
    // TEMP: report why the pad may be hidden. Remove once the display chain is confirmed.
    if (this.padDebugTick++ % 8 === 0) {
      console.info('MHRisePad probe playing=' + this.playing + ' showPad=' + this.showPad +
        ' loadingControls=' + this.loadingControlsOn + ' state=' + this.gameStateNow +
        ' visible=' + this.padVisible());
    }
    this.gperfSample();
    if (this.radialTouch !== null) this.radialPush();
    if (this.sceneLayoutOn) this.sceneTick();
  }

  // scene_layout：按 state 判定场景（村庄 32 → 0；HUNT_HUD|CAN_RUN → 1；LOADING 保持）
  private sceneOf(state: number, prev: number): number {
    if ((state & 64) !== 0) return prev;
    if ((state & 32) !== 0) return 0;
    return (state & 6) !== 0 ? 1 : prev;
  }

  private sceneSnapJson(): string {
    const combos: string[] = [];
    for (let i = 0; i < 8; i++) combos.push(this.combos[i].bits.join(',') + '|' + this.combos[i].trigger);
    return this.layoutJson() + '\n' + combos.join(';');
  }

  private applySceneSnap(raw: string): void {
    if (raw.length === 0) return;
    const nl: number = raw.indexOf('\n');
    if (nl < 0) return;
    this.layoutPos = this.parseLayout(raw.substring(0, nl));
    const cs: string[] = raw.substring(nl + 1).split(';');
    for (let i = 0; i < 8 && i < cs.length; i++) {
      const parts: string[] = cs[i].split('|');
      this.combos[i] = { bits: this.parseBits(parts[0] || ''), trigger: parts[1] || '' };
    }
  }

  private sceneTick(): void {
    const next: number = this.sceneOf(this.gameStateNow, this.sceneActive);
    if (next < 0 || next === this.sceneActive) return;
    if (this.sceneActive >= 0 && this.sceneActive <= 1) {
      this.sceneSnap[this.sceneActive] = this.sceneSnapJson();
      this.padPref(this.sceneActive === 0 ? 'scene_layout_village' : 'scene_layout_quest', this.sceneSnap[this.sceneActive]);
    }
    this.sceneActive = next;
    this.applySceneSnap(this.sceneSnap[next]);
  }

  private rumbleTick(): void {
    let s = '';
    try { s = mhrise.rumbleRead(); } catch (e) { s = ''; }
    if (s.length === 0) return;
    const comma = s.indexOf(',');
    if (comma <= 0) return;
    const l = parseFloat(s.substring(0, comma));
    const r = parseFloat(s.substring(comma + 1));
    const amp = Math.max(Number.isNaN(l) ? 0 : l, Number.isNaN(r) ? 0 : r) * this.gameRumbleStrength / 100;
    if (amp <= 0.05) return;
    try {
      vibrator.startVibration({ type: 'time', duration: Math.round(8 + amp * 20) }, { id: 0, usage: 'touch' });
      this.lastGameVib = Date.now();
    } catch (e) { /* ignore */ }
  }

  private rumbleSync(): void {
    if (this.gameRumbleOn && this.playing && this.pageVisible) {
      if (this.rumbleTimer < 0) this.rumbleTimer = setInterval(() => this.rumbleTick(), 16);
    } else if (this.rumbleTimer >= 0) {
      clearInterval(this.rumbleTimer);
      this.rumbleTimer = -1;
      try { vibrator.stopVibration(vibrator.VibratorStopMode.VIBRATOR_STOP_MODE_PRESET); } catch (e) { /* ignore */ }
    }
  }

  // ---- 陀螺仪桥（对齐安卓 RiseGyroMotionModule：样本喂 motionSample，暂停时 motionReset）----
  // 加速度计先不做：固定传重力近似 (0,0,-9.8)，姿态主要吃陀螺仪角速度。
  private async gyroSync(): Promise<void> {
    const want = this.gyroOn && this.playing && this.pageVisible;
    if (want && !this.gyroActive) {
      try {
        await sensor.getSingleSensor(sensor.SensorId.GYROSCOPE);
        sensor.on(sensor.SensorId.GYROSCOPE, (data: sensor.GyroscopeResponse) => {
          try {
            mhrise.motionSample(data.timestamp, 0, 0, -9.8, data.x, data.y, data.z,
              0, this.gyroSensitivity, this.gyroDeadzone, this.gyroSmoothing, true, true, true);
          } catch (e) { /* native not loaded */ }
        });
        this.gyroActive = true;
        this.gyroNote = '';
      } catch (e) {
        // 本机无陀螺仪（getSingleSensor 抛 14500101 等）：开关回退并提示。
        this.gyroOn = false;
        this.gyroActive = false;
        this.gyroNote = '本机无陀螺仪';
        void this.padPref('gyro', '0');
      }
    } else if (!want && this.gyroActive) {
      try { sensor.off(sensor.SensorId.GYROSCOPE); } catch (e) { /* ignore */ }
      this.gyroActive = false;
      try { mhrise.motionReset(); } catch (e) { /* ignore */ }
    }
  }

  // ---- 触控偏好（'controles' store；对齐安卓 Controls.java 的可移植项）----
  private async padPref(key: string, v: string): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      await store.put(key, v);
      await store.flush();
      const iniName: string = this.touchIniName(key);
      if (iniName.length > 0) this.pushTouchIniValue(iniName, v);
    } catch (e) { /* ignore */ }
  }

  // ---- 运行时触控 overlay（ImGui 绘制）的设置通道：写 mhr.ini 的 touch_* 键，runtime 250ms 内热更新 ----
  private touchIniName(key: string): string {
    if (key === 'opacidad') return 'touch_opacity';
    if (key === 'tamano') return 'touch_scale';
    if (key === 'zona_tactil') return 'touch_deadzone';
    if (key === 'show_dpad') return 'touch_show_dpad';
    if (key === 'floating_left_stick') return 'touch_floating';
    if (key === 'toque_stick') return 'touch_stick_tap';
    if (key === 'slide') return 'touch_slide';
    if (key === 'touch_sprint') return 'touch_sprint';
    if (key === 'touch_runlock') return 'touch_runlock';
    if (key === 'sprintDistance') return 'touch_sprint_dist';
    if (key === 'auto_run_enabled') return 'touch_auto_run';
    if (key === 'auto_zr') return 'touch_auto_zr';
    if (key === 'touch_wire') return 'touch_wire';
    if (key === 'wireLead') return 'touch_wire_lead';
    return '';
  }

  private pushTouchIniValue(name: string, value: string): void {
    if (name.length === 0) return;
    try { mhrise.setIni(name, value); this.iniRev = this.iniRev + 1; } catch (e) { /* older runtime */ }
  }

  private syncTouchIni(): void {
    this.pushTouchIniValue('touch_opacity', '' + this.padOpacity);
    this.pushTouchIniValue('touch_scale', '' + this.padScale);
    this.pushTouchIniValue('touch_deadzone', '' + this.padDead);
    this.pushTouchIniValue('touch_show_dpad', this.showDpad ? '1' : '0');
    this.pushTouchIniValue('touch_floating', this.floatingStickOn ? '1' : '0');
    this.pushTouchIniValue('touch_stick_tap', this.stickTapOn ? '1' : '0');
    this.pushTouchIniValue('touch_slide', this.slideSwitchOn ? '1' : '0');
    this.pushTouchIniValue('touch_sprint', this.sprintOn ? '1' : '0');
    this.pushTouchIniValue('touch_runlock', this.runLockOn ? '1' : '0');
    this.pushTouchIniValue('touch_sprint_dist', '' + this.sprintDistance);
    this.pushTouchIniValue('touch_auto_run', this.autoRunOn ? '1' : '0');
    this.pushTouchIniValue('touch_auto_zr', this.autoZr ? '1' : '0');
    this.pushTouchIniValue('touch_wire', this.wireOn ? '1' : '0');
    this.pushTouchIniValue('touch_wire_lead', '' + this.wireLead);
    this.pushTouchIniValue('touch_profile', '' + this.swipeProfile);
  }

  // XTH 触控按键显示/隐藏: auto = hide while a controller is in use (NAPI showmode 0), on = always, off = hidden.
  private setPadShowMode(mode: string): void {
    this.padShowMode = mode;
    this.showPad = mode !== 'off';
    this.padPref('tactil', this.showPad ? '1' : '0');
    try { mhrise.touchOverlay('showmode', mode === 'auto' ? 0 : (mode === 'on' ? 1 : 2)); } catch (e) { /* older runtime */ }
    this.pushPadVisible();
  }

  // 显示虚拟手柄 + 加载中隐藏常规虚拟键（module_loading_controls）：合成后推给 runtime overlay。
  private pushPadVisible(force: boolean = false): void {
    // 加载动画不再自动隐藏触控按键（之前 LOADING 位会隐藏整层，并遮掉齿轮/按键入口）。
    const on: boolean = this.showPad;
    if (!force && on === this.padVisPushed) return;
    this.padVisPushed = on;
    try { mhrise.touchOverlay('visible', on ? 1 : 0); } catch (e) { /* older runtime */ }
  }

  // ---- 滑动组合（8 向、多套方案）：保存在 controles/swipe_profiles，写成 <cfgDir>/touch_combos.txt ----
  private swKeyLabel(key: string): string {
    for (const k of SWIPE_TARGET_KEYS) {
      if (k.key === key) return k.label;
    }
    return key;
  }

  private defaultSwipeProfiles(): SwipeProfile[] {
    const b: SwipeBinding[] = [
      { src: 'a', dir: 0, k1: 'zl', k2: 'a', lead: 70, hold: 100, keep: false },
      { src: 'x', dir: 0, k1: 'zl', k2: 'x', lead: 70, hold: 100, keep: false },
      { src: 'dodge', dir: 0, k1: 'zl', k2: 'dodge', lead: 70, hold: 100, keep: false },
    ];
    const p: SwipeProfile = { name: '通用', bindings: b };
    return [p];
  }

  private swActiveBindings(): SwipeBinding[] {
    if (this.swipeProfiles.length === 0 || this.swipeProfile < 0 ||
        this.swipeProfile >= this.swipeProfiles.length) return [];
    return this.swipeProfiles[this.swipeProfile].bindings;
  }

  private async loadSwipeProfiles(): Promise<void> {
    if (this.ctx === null) return;
    let arr: SwipeProfile[] = [];
    let act: number = 0;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      const raw: string = await store.get('swipe_profiles', '') as string;
      const actRaw: string = await store.get('swipe_active', '0') as string;
      if (raw.length > 0) {
        try { arr = JSON.parse(raw) as SwipeProfile[]; } catch (eJ) { arr = []; }
      }
      const n: number = Number(actRaw);
      if (!Number.isNaN(n)) act = Math.round(n);
    } catch (e) { arr = []; }
    if (!Array.isArray(arr) || arr.length === 0) arr = this.defaultSwipeProfiles();
    this.swipeProfiles = arr;
    this.swipeProfile = (act >= 0 && act < arr.length) ? act : 0;
    this.writeSwipeFile();
  }

  private writeSwipeFile(): void {
    if (this.swipeProfiles.length === 0) this.swipeProfiles = this.defaultSwipeProfiles();
    if (this.swipeProfile < 0) this.swipeProfile = 0;
    if (this.swipeProfile >= this.swipeProfiles.length) this.swipeProfile = this.swipeProfiles.length - 1;
    this.pushTouchIniValue('touch_profile', '' + this.swipeProfile);
    if (this.cfgDir.length === 0) return;
    const out: string[] = ['# combos1'];
    for (let i = 0; i < this.swipeProfiles.length; i++) {
      const p: SwipeProfile = this.swipeProfiles[i];
      out.push('profile ' + i + ' ' + p.name);
      for (const b of p.bindings) {
        const k2: string = b.k2.length > 0 ? b.k2 : 'none';
        out.push('b ' + i + ' ' + b.src + ' ' + b.dir + ' ' + b.k1 + ' ' + k2 + ' ' +
          b.lead + ' ' + b.hold + ' ' + (b.keep ? '1' : '0'));
      }
    }
    try {
      const path: string = this.cfgDir + '/touch_combos.txt';
      const f: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, out.join('\n') + '\n'); } finally { fs.closeSync(f.fd); }
    } catch (e) { /* ignore */ }
  }

  private async saveSwipeProfiles(): Promise<void> {
    this.writeSwipeFile();
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      await store.put('swipe_profiles', JSON.stringify(this.swipeProfiles));
      await store.put('swipe_active', '' + this.swipeProfile);
      await store.flush();
    } catch (e) { /* ignore */ }
  }

  private swSelectProfile(delta: number): void {
    if (this.swipeProfiles.length === 0) return;
    let i: number = this.swipeProfile + delta;
    if (i < 0) i = this.swipeProfiles.length - 1;
    if (i >= this.swipeProfiles.length) i = 0;
    this.swipeProfile = i;
    void this.saveSwipeProfiles();
  }

  private swAddProfile(): void {
    if (this.swipeProfiles.length === 0) this.swipeProfiles = this.defaultSwipeProfiles();
    let bindings: SwipeBinding[] = [];
    if (this.swipeProfile >= 0 && this.swipeProfile < this.swipeProfiles.length) {
      bindings = this.swipeProfiles[this.swipeProfile].bindings.slice();
    }
    const all: SwipeProfile[] = this.swipeProfiles.slice();
    all.push({ name: '方案 ' + (all.length + 1), bindings: bindings });
    this.swipeProfiles = all;
    this.swipeProfile = all.length - 1;
    this.swMsg = '已新建方案 ' + (all.length);
    void this.saveSwipeProfiles();
  }

  private swAddDefaultProfile(): void {
    const def: SwipeProfile = this.defaultSwipeProfiles()[0];
    const all: SwipeProfile[] = this.swipeProfiles.slice();
    all.push({ name: '通用 ' + (all.length + 1), bindings: def.bindings.slice() });
    this.swipeProfiles = all;
    this.swipeProfile = all.length - 1;
    this.swMsg = '已添加默认方案';
    void this.saveSwipeProfiles();
  }

  private swDeleteProfile(): void {
    if (this.swipeProfiles.length <= 1) { this.swMsg = '至少保留一套方案'; return; }
    const all: SwipeProfile[] = this.swipeProfiles.slice();
    all.splice(this.swipeProfile, 1);
    this.swipeProfiles = all;
    if (this.swipeProfile >= all.length) this.swipeProfile = all.length - 1;
    this.swMsg = '已删除当前方案';
    void this.saveSwipeProfiles();
  }

  private swAddBinding(): void {
    if (this.swipeProfiles.length === 0) this.swipeProfiles = this.defaultSwipeProfiles();
    if (this.swipeProfile < 0 || this.swipeProfile >= this.swipeProfiles.length) this.swipeProfile = 0;
    if (this.swK1 === 'none') { this.swMsg = '请选择组合键 1'; return; }
    const prof: SwipeProfile = this.swipeProfiles[this.swipeProfile];
    const list: SwipeBinding[] = prof.bindings.slice();
    const nb: SwipeBinding = {
      src: this.swSrc, dir: this.swDir, k1: this.swK1, k2: this.swK2,
      lead: this.swLead, hold: this.swHold, keep: this.swKeep
    };
    let replaced: boolean = false;
    for (let i = 0; i < list.length; i++) {
      if (list[i].src === nb.src && list[i].dir === nb.dir) { list[i] = nb; replaced = true; break; }
    }
    if (!replaced) list.push(nb);
    const all: SwipeProfile[] = this.swipeProfiles.slice();
    all[this.swipeProfile] = { name: prof.name, bindings: list };
    this.swipeProfiles = all;
    this.swMsg = (replaced ? '已更新 ' : '已添加 ') + this.swKeyLabel(nb.src) + ' ' + SWIPE_DIRS[nb.dir] + ' 绑定';
    void this.saveSwipeProfiles();
  }

  private swDeleteBinding(idx: number): void {
    if (this.swipeProfiles.length === 0 || this.swipeProfile < 0 ||
        this.swipeProfile >= this.swipeProfiles.length) return;
    const prof: SwipeProfile = this.swipeProfiles[this.swipeProfile];
    const list: SwipeBinding[] = prof.bindings.slice();
    if (idx < 0 || idx >= list.length) return;
    list.splice(idx, 1);
    const all: SwipeProfile[] = this.swipeProfiles.slice();
    all[this.swipeProfile] = { name: prof.name, bindings: list };
    this.swipeProfiles = all;
    this.swMsg = '已删除绑定';
    void this.saveSwipeProfiles();
  }

  private async loadPadPrefs(): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      const op = await store.get('opacidad', '70') as string;
      const sc = await store.get('tamano', '100') as string;
      const dz = await store.get('zona_tactil', '8') as string;
      const dp = await store.get('show_dpad', '1') as string;
      const sp = await store.get('touch_sprint', '1') as string;
      const rl = await store.get('touch_runlock', '1') as string;
      const ws = await store.get('touch_wheel', '1') as string;
      const wr = await store.get('touch_wire', '0') as string;
      const wbc = await store.get('wirebug_controls', '1') as string;
      const vb = await store.get('vibracion', '2') as string;
      const cs = await store.get('camera_swipe', '1') as string;
      const tp = await store.get('tactil', '1') as string;
      const ab = await store.get('android_back_settings', '0') as string;
      const ts = await store.get('toque_stick', '1') as string;
      const fl = await store.get('floating_left_stick', '0') as string;
      const az = await store.get('auto_zr', '0') as string;
      const ar = await store.get('auto_run_enabled', '0') as string;
      const wl = await store.get('wireLead', '70') as string;
      const sd = await store.get('sprintDistance', '160') as string;
      const cr = await store.get('cancelRadius', '24') as string;
      const pdz = await store.get('zona_mando', '12') as string;
      const trg = await store.get('gatillo', '35') as string;
      const rax = await store.get('stick_derecho', '0') as string;
      const hop = await store.get('hide_on_pad', '1') as string;
      this.sprintOn = sp !== '0';
      this.runLockOn = rl !== '0';
      this.wheelSlideOn = ws !== '0';
      this.wireOn = wr === '1';
      try {
        const tbd: string = mhrise.getIni('touch_button_drag') as string;
        this.touchButtonDrag = tbd === '1' ? '1' : (tbd === '2' ? '2' : '0');
        const ctl: string = mhrise.getIni('camera_tap_l') as string;
        this.cameraTapL = ctl === '0' ? '0' : (ctl === '2' ? '2' : '1');
        const led: string = mhrise.getIni('touch_left_edge') as string;
        this.leftEdgeOn = led !== '0';
        const red: string = mhrise.getIni('touch_right_edge') as string;
        this.rightEdgeOn = red !== '0';
        const cw: string = mhrise.getIni('touch_combo_window') as string;
        this.comboWindow = (cw === '250' || cw === '400') ? cw : '300';
        const bi: string = mhrise.getIni('touch_button_icons') as string;
        this.buttonIcons = bi === '1' ? '1' : '0';
        this.comboRing = (mhrise.getIni('touch_combo_ring') as string) !== '0' ? '1' : '0';
        this.comboSimultaneous = (mhrise.getIni('touch_combo_simultaneous') as string) === '1';
      } catch (eTbd) { /* older runtime */ }
      this.wirebugControlsOn = wbc !== '0';
      this.padOpacity = Number(op);
      this.padScale = Number(sc);
      this.padDead = Number(dz);
      this.showDpad = dp !== '0';
      this.showPad = tp !== '0';
      try {
        const psm = await store.get('touch_show_mode', this.showPad ? 'auto' : 'off') as string;
        this.padShowMode = psm === 'on' ? 'on' : (psm === 'off' ? 'off' : 'auto');
        this.showPad = this.padShowMode !== 'off';
        try { mhrise.touchOverlay('showmode', this.padShowMode === 'auto' ? 0 : (this.padShowMode === 'on' ? 1 : 2)); } catch (eSm) { /* older */ }
      } catch (ePsm) { /* keep defaults */ }
      this.androidBackSettings = ab === '1';
      this.stickTapOn = ts !== '0';
      this.floatingStickOn = fl === '1';
      this.autoZr = az === '1';
      this.autoRunOn = ar === '1';
      const lc = await store.get('module_loading_controls', '1') as string;
      const qt = await store.get('module_quest_touch_a', '1') as string;
      const ibm = await store.get('item_bar_touch_mode', '0') as string;
      const ibt = await store.get('item_bar_touch_tap_use', '1') as string;
      const scl = await store.get('module_scene_layout', '0') as string;
      this.loadingControlsOn = lc !== '0';
      this.questTouchAOn = qt !== '0';
      this.itemBarSwipeMode = ibm === '1' ? '1' : '0';
      this.itemBarTapUse = ibt !== '0';
      this.sceneLayoutOn = scl === '1';
      try {
        const s0 = await store.get('scene_layout_village', '') as string;
        const s1 = await store.get('scene_layout_quest', '') as string;
        this.sceneSnap = [s0, s1];
      } catch (eSL) { this.sceneSnap = ['', '']; }
      try {
        const we = await store.get('wheel_enabled', '0,0,0') as string;
        const wp = we.split(',');
        this.wheelEnabled = [wp[0] === '1', wp[1] === '1', wp[2] === '1'];
        const wcRaw = await store.get('wheel_combo', '') as string;
        if (wcRaw.length > 0) {
          const arr = JSON.parse(wcRaw) as number[][];
          if (Array.isArray(arr) && arr.length === 3) this.wheelCombo = arr;
        }
      } catch (eW) { /* keep defaults */ }
      try {
        const ab = Number(await store.get('action_bar_active', '0') as string);
        this.activeActionBar = Number.isNaN(ab) ? 0 : Math.max(0, Math.min(20, Math.round(ab)));
        const namesRaw = await store.get('action_bar_names', '[]') as string;
        const arr = JSON.parse(namesRaw) as string[];
        this.actionBarNames = Array.isArray(arr) ? arr : [];
      } catch (eAB) { this.actionBarNames = []; }
      try {
        const cbRaw = await store.get('module_controller_bindings', '[]') as string;
        const cb = JSON.parse(cbRaw) as CtlBinding[];
        this.ctlBindings = Array.isArray(cb) ? cb : [];
      } catch (eCB) { this.ctlBindings = []; }
      const wln = Number(wl);
      if (!Number.isNaN(wln) && wln >= 0 && wln <= 180) this.wireLead = Math.round(wln);
      const sdn = Number(sd);
      if (!Number.isNaN(sdn) && sdn >= 110 && sdn <= 240) this.sprintDistance = Math.round(sdn);
      const crn = Number(cr);
      if (!Number.isNaN(crn) && crn >= 15 && crn <= 40) this.cancelRadius = Math.round(crn);
      const pdn = Number(pdz);
      if (!Number.isNaN(pdn) && pdn >= 0 && pdn <= 40) this.padDeadzone = Math.round(pdn);
      const trn = Number(trg);
      if (!Number.isNaN(trn) && trn >= 10 && trn <= 90) this.trigger = Math.round(trn);
      this.rightAxes = rax === '1' || rax === '2' ? rax : '';
      this.hideOnPad = hop !== '0';
      this.cameraSwipeOn = cs !== '0';
      const ss = await store.get('swipe_speed', '100') as string;
      const sl = await store.get('slide', '1') as string;
      const ssn = Number(ss);
      if (!Number.isNaN(ssn) && ssn >= 25 && ssn <= 500) this.swipeSpeed = Math.round(ssn);
      this.slideSwitchOn = sl !== '0';
      this.vibLevel = Math.min(3, Math.max(0, Number(vb)));
      // 游戏震动 / 陀螺仪（对齐安卓 RiseGameRumbleModule / RiseGyroMotionModule 偏好）
      const gr = await store.get('game_rumble', '0') as string;
      const gs = await store.get('game_rumble_strength', '100') as string;
      const gy = await store.get('gyro', '0') as string;
      const gsn = await store.get('gyro_sens', '100') as string;
      const gd = await store.get('gyro_dead', '20') as string;
      const gsm = await store.get('gyro_smooth', '50') as string;
      this.gameRumbleOn = gr === '1';
      const gsnNum = Number(gs);
      if (!Number.isNaN(gsnNum) && gsnNum >= 50 && gsnNum <= 200) this.gameRumbleStrength = Math.round(gsnNum);
      this.gyroOn = gy === '1';
      const gsn2 = Number(gsn);
      if (!Number.isNaN(gsn2) && gsn2 >= 100 && gsn2 <= 1000) this.gyroSensitivity = Math.round(gsn2);
      const gdNum = Number(gd);
      if (!Number.isNaN(gdNum) && gdNum >= 0 && gdNum <= 100) this.gyroDeadzone = Math.round(gdNum);
      const gsmNum = Number(gsm);
      if (!Number.isNaN(gsmNum) && gsmNum >= 0 && gsmNum <= 100) this.gyroSmoothing = Math.round(gsmNum);
      // 组合键：comboN=逗号分隔位号，combo_trigN=触发键标签（空=未挂）
      for (let i = 0; i < 8; i++) {
        const curBar: number = this.activeActionBar;
        const bs = await store.get( curBar === 0 ? ('combo' + i) : ('combo_bar_' + curBar + '_' + i), '') as string;
        const tg = await store.get( curBar === 0 ? ('combo_trig' + i) : ('combo_trig_bar_' + curBar + '_' + i), '') as string;
        this.combos[i] = { bits: this.parseBits(bs), trigger: tg };
      }
      this.syncTouchIni();
    } catch (e) { /* ignore */ }
  }

  // ---- 调试：驱动环境变量（mhr.ini 的 env.NAME=value，runtime 加载驱动前读取）----
  // 清除 ASTC 缓存（对齐安卓「清除 ASTC 缓存」：删除应用内已编码纹理，下次加载重新编码）。
  private clearAstcCache(): void {
    try {
      const dirs: string[] = [this.cfgDir + '/astc_cache', this.ctx === null ? '' : this.ctx.filesDir + '/astc_cache'];
      let removed: number = 0;
      for (const d of dirs) {
        if (d.length === 0) continue;
        try {
          if (fs.accessSync(d)) {
            const names: string[] = fs.listFileSync(d);
            for (const n of names) { fs.unlinkSync(d + '/' + n); removed++; }
          }
        } catch (e1) { /* ignore */ }
      }
      this.status = 'ASTC 缓存已清除 ' + removed + ' 个文件';
    } catch (e) { /* ignore */ }
  }

  private async loadDebugPrefs(): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      const list = await store.get('env_keys', '') as string;
      const keys: string[] = [];
      for (const line of list.split('\n')) {
        const k = line.trim();
        if (k.length > 0 && keys.indexOf(k) < 0) keys.push(k);
      }
      this.envKeys = keys;
      const pc = await store.get('perf_csv', '0') as string;
      this.perfCsvOn = pc === '1';
    } catch (e) { /* ignore */ }
    // 性能 HUD 位置/字号来自 mhr.ini（0/0/100 为默认）
    try {
      const x = Number(mhrise.getIni('hud_x'));
      const y = Number(mhrise.getIni('hud_y'));
      const o = Number(mhrise.getIni('hud_opacity'));
      this.hudOpacity = Number.isNaN(o) ? 100 : Math.max(0, Math.min(100, Math.round(o)));
      const s = Number(mhrise.getIni('hud_scale'));
      this.hudX = Number.isNaN(x) ? 0 : Math.round(x);
      this.hudY = Number.isNaN(y) ? 0 : Math.round(y);
      this.hudScale = Number.isNaN(s) || s <= 0 ? 100 : Math.round(s);
    } catch (e) { /* ignore */ }
  }

  private async saveEnvKeys(): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      await store.put('env_keys', this.envKeys.join('\n'));
      await store.flush();
    } catch (e) { /* ignore */ }
  }

  private envCurrent(name: string): string {
    try { return mhrise.getIni('env.' + name); } catch (e) { return ''; }
  }

  private hasEnvToken(name: string, token: string): boolean {
    for (const t of this.envCurrent(name).split(',')) {
      if (t.trim() === token) return true;
    }
    return false;
  }

  private addEnvVar(name: string, value: string): void {
    const n = name.trim();
    if (n.length === 0 || n.indexOf('=') >= 0) return;
    this.setIniValue('env.' + n, value.trim());
    if (this.envKeys.indexOf(n) < 0) {
      this.envKeys.push(n);
      void this.saveEnvKeys();
    } else {
      this.envKeys = this.envKeys.slice();  // 触发重渲染（值可能变了）
    }
  }

  private removeEnvVar(idx: number): void {
    if (idx < 0 || idx >= this.envKeys.length) return;
    const n = this.envKeys[idx];
    this.setIniValue('env.' + n, '');
    this.envKeys.splice(idx, 1);
    void this.saveEnvKeys();
  }

  // TU_DEBUG 等值是逗号分隔的 token 列表：存在则删、不存在则加；清空后同时移出 env_keys。
  private toggleEnvToken(name: string, token: string): void {
    const toks: string[] = [];
    for (const t of this.envCurrent(name).split(',')) {
      const s = t.trim();
      if (s.length > 0) toks.push(s);
    }
    const i = toks.indexOf(token);
    if (i >= 0) toks.splice(i, 1);
    else toks.push(token);
    const v = toks.join(',');
    this.setIniValue('env.' + name, v);
    const k = this.envKeys.indexOf(name);
    if (v.length === 0) {
      if (k >= 0) {
        this.envKeys.splice(k, 1);
        void this.saveEnvKeys();
      }
    } else if (k < 0) {
      this.envKeys.push(name);
      void this.saveEnvKeys();
    } else {
      this.envKeys = this.envKeys.slice();  // 触发重渲染（值变了）
    }
  }

  // ---- 滑动镜头（移植安卓 TouchPad.swipe/cameraSwipe 链路）----
  // 安卓 directCameraAllowed()：游戏处于 HUNT_HUD|VILLAGE 且不在 MENU|ITEM_POUCH|LOADING。
  // gameTouchState 暂返 0（runtime 未编触控状态栈）→ 走平滑右摇杆回退路径，与安卓同款降级。
  private camEligible(): boolean {
    if (!this.cameraSwipeOn) return false;
    let st: number = 0;
    try { st = mhrise.gameTouchState(); } catch (e) { /* native not loaded */ }
    return (st & 34) !== 0 && (st & 81) === 0;  // HuntHud=2|Village=32；Menu=1|ItemPouch=16|Loading=64
  }

  private areaLen(v: Length): number {
    if (typeof v === 'number') return v;
    if (typeof v === 'string') {
      const n: number = parseFloat(v);
      return Number.isNaN(n) ? 0 : n;
    }
    return 0;
  }

  // 右半屏空白处按下 → 归滑动镜头；返回 false 表示该触点仍走面板触控通道
  private camFingerDown(id: number, x: number, y: number, t: number): boolean {
    // XTH-style: outside the controls a drag anywhere turns the camera (not only the right half).
    if (this.surfW <= 0) return false;
    if (!this.cameraSwipeOn && this.cameraTapL === '0') return false;
    this.camFingers.set(id, { lastX: x, lastY: y, lastT: t, axes: 0, x0: x, y0: y, t0: t, moved: false });
    return true;
  }

  private camSwipeMove(f: CameraFinger, x: number, y: number, t: number): void {
    const h: number = this.surfH;
    if (h <= 0) return;
    if (!f.moved && Math.hypot(x - f.x0, y - f.y0) > h * 0.03) f.moved = true;
    if (!this.cameraSwipeOn) { f.lastX = x; f.lastY = y; f.lastT = t; return; }
    const mx: number = x - f.lastX;
    const my: number = y - f.lastY;
    const speed: number = this.swipeSpeed / 100;
    const eligible: boolean = this.camEligible();
    let mask: number = 0;
    try { mask = mhrise.cameraSwipe(mx / h * speed, -my / h * speed, eligible) & 3; } catch (e) { /* native not loaded */ }
    f.axes = mask;
    const dt: number = Math.max(t - f.lastT, 4) / 1000;
    const gain: number = 2.0 / h;
    const vx: number = Math.max(-1, Math.min(1, mx / dt * gain));
    const vy: number = Math.max(-1, Math.min(1, my / dt * gain));
    if ((mask & 1) === 0) this.camRx = this.camRx * 0.4 + vx * 0.6; else this.camRx = 0;
    if (vy * this.camRy < 0) this.camRy = 0;  // 俯仰反向时不平滑穿越旧方向（安卓同款）
    if ((mask & 2) === 0) this.camRy = this.camRy * 0.4 + vy * 0.6; else this.camRy = 0;
    f.lastX = x;
    f.lastY = y;
    f.lastT = t;
    this.camArmStop();
    try { mhrise.setStick(1, this.camRx, -this.camRy); } catch (e) { /* native not loaded */ }
  }

  private camFingerUp(f?: CameraFinger, x?: number, y?: number, now?: number): void {
    // 抬手后若无滑动触点：清 direct 轴掩码并丢弃队列动作（安卓 cameraSwipe(0,0,false)）
    if (this.camFingers.size === 0) {
      try { mhrise.cameraSwipe(0, 0, false); } catch (e) { /* native not loaded */ }
    }
    this.camArmStop();
    // XTH CameraTapL: a tap on the blank screen (no drag) presses L to centre the camera.
    if (f !== undefined && x !== undefined && y !== undefined && now !== undefined &&
        this.cameraTapL !== '0' && !f.moved &&
        Math.hypot(x - f.x0, y - f.y0) <= this.surfH * 0.03 && now - f.t0 < 450) {
      let fire: boolean = this.cameraTapL === '1';
      if (this.cameraTapL === '2') {
        if (now - this.lastCamTapAt < 350) { fire = true; this.lastCamTapAt = 0; }
        else { this.lastCamTapAt = now; }
      }
      if (fire) {
        this.pressQuiet(NPAD_L);
        if (this.camTapTimer >= 0) clearTimeout(this.camTapTimer);
        this.camTapTimer = setTimeout(() => { this.release(NPAD_L); this.camTapTimer = -1; }, 80);
      }
    }
  }

  // XTH 左侧滑按键 / 右侧滑按键: from an edge band (25% of the height wide, between 10% and 90%
  // of the height) swipe inward 3.5% of the height to tap L (left) or R (right).
  private edgeFingerDown(id: number, x: number, y: number): boolean {
    if (this.surfW <= 0 || this.surfH <= 0) return false;
    const h: number = this.surfH;
    if (y < h * 0.10 || y > h * 0.90) return false;
    const w: number = h * 0.25;
    if (this.leftEdgeOn && x < w) {
      this.edgeFingers.set(id, { side: 0, x0: x, y0: y, fired: false });
      return true;
    }
    if (this.rightEdgeOn && x > this.surfW - w) {
      this.edgeFingers.set(id, { side: 1, x0: x, y0: y, fired: false });
      return true;
    }
    return false;
  }

  private edgeFingerMove(id: number, x: number, y: number): void {
    const f: EdgeFinger | undefined = this.edgeFingers.get(id);
    if (f === undefined || f.fired) return;
    const h: number = this.surfH;
    const inward: number = f.side === 0 ? (x - f.x0) : (f.x0 - x);
    const vertical: number = Math.abs(y - f.y0);
    if (inward >= h * 0.035 && inward >= vertical * 0.85) {
      f.fired = true;
      const bit: number = f.side === 0 ? NPAD_L : NPAD_R;
      this.pressQuiet(bit);
      setTimeout(() => { this.release(bit); }, 80);
    }
  }

  // 70ms 无滑动 → 右摇杆回中（安卓 cameraStop）
  private camArmStop(): void {
    if (this.camStopTimer >= 0) clearTimeout(this.camStopTimer);
    this.camStopTimer = setTimeout(() => {
      this.camStopTimer = -1;
      this.camRx = 0;
      this.camRy = 0;
      try { mhrise.setStick(1, 0, 0); } catch (e) { /* native not loaded */ }
    }, 70);
  }

  private sendTouchEx(id: number, x: number, y: number, st: number): void {
    try { mhrise.setTouchEx(id, x, y, st); } catch (e) { /* native not loaded */ }
  }

  // 加载中隐藏常规虚拟键（module_loading_controls）：gameTouchState 的 LOADING 位（64）。
  @State private gameStateNow: number = 0;
  private blankTouches: Map<number, BlankTouch> = new Map<number, BlankTouch>();
  private radialTouch: RadialTouch | null = null;
  private radialTimer: number = -1;
  private itemBarTouch: ItemBarTouchState | null = null;
  private itemBarUseTimer: number = -1;          // 单击后 Y 短按的释放
  private itemBarDpadBit: number = 0;             // 十字键模式下当前按住的方向
  private itemBarBoundsCache: number[] = [];
  private itemBarBoundsAt: number = 0;
  // 长按道具栏时的摇杆圈（青色圆圈 + 线条）：画在 ArkUI Canvas 上，不参与命中。
  @State private itemJoyOn: boolean = false;
  private itemJoyCtx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private itemJoyCx: number = 0;
  private itemJoyCy: number = 0;
  private itemJoyX: number = 0;
  private itemJoyY: number = 0;
  private itemJoyR: number = 0;
  private itemJoyResetTimer: number = -1;
  private sceneActive: number = -1;   // scene_layout：0 村庄 1 任务 -1 未知
  @State private gperfLine: string = '';   // 游戏服务返回的 CPU/GPU/温度等级（无库时为空）
  private sceneSnap: string[] = ['', ''];  // 两场景的布局+组合键快照（JSON）
  private blankATimer: number = -1;
  private blankAHelding: boolean = false;
  // A plain method, not a getter: the @Builder template evaluates getters in a way that
  // returned undefined for this one, which silently hid the whole virtual pad (state=65,
  // playing/showPad both true, and still nothing drew).
  private padVisible(): boolean {
    return this.showPad || this.editLayout;  // 也不再按 LOADING 位隐藏
  }

  // ---- 道具栏触摸（item_bar_touch）：Lua 探针写 <cfgDir>/item_touch_bounds.txt，ArkTS 读边界并发送手势 ----
  // 游戏服务读数（GamePerformance）：每 4 个采样周期（约 1 秒）取一次，供 HUD 显示。
  private gperfTick: number = 0;
  private padDebugTick: number = 0;
  private gperfSample(): void {
    if (++this.gperfTick < 4) return;
    this.gperfTick = 0;
    try {
      const t: number[] = mhrise.gperfQuery(0);
      const c: number[] = mhrise.gperfQuery(1);
      const g: number[] = mhrise.gperfQuery(2);
      const bits: string[] = [];
      if (t.length >= 1) bits.push('热 ' + t[0]);
      if (c.length >= 1) bits.push('CPU ' + c[0]);
      if (g.length >= 1) bits.push('GPU ' + g[0]);
      this.gperfLine = bits.join(' · ');
    } catch (e) { this.gperfLine = ''; }
  }

  private installItemBarProbe(): void {
    const ctx = this.ctx;
    if (ctx === null || this.cfgDir.length === 0) return;
    try {
      const dst: string = this.cfgDir + '/reframework/autorun/dsh_item_bar_bounds.lua';
      try { fs.accessSync(dst); return; } catch (e0) { /* not yet */ }
      try { fs.mkdirSync(this.cfgDir + '/reframework/autorun', true); } catch (e1) { /* exists */ }
      const bytes: Uint8Array = ctx.resourceManager.getRawFileContentSync('dsh_item_bar_bounds.lua');
      const ab: ArrayBuffer = new ArrayBuffer(bytes.length);
      new Uint8Array(ab).set(bytes);
      const f: fs.File = fs.openSync(dst, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, ab); } finally { fs.closeSync(f.fd); }
    } catch (e) { /* ignore */ }
  }

  private itemBarProbe(state: string, box: number[]): void {
    try {
      if (box.length === 6) mhrise.diagItemBar(state, box[0], box[1], box[2], box[3]);
      else mhrise.diagItemBar(state, 0, 0, 0, 0);
    } catch (e) { /* no probe */ }
  }

  private itemBarBounds(): number[] {
    const now: number = Date.now();
    if (this.itemBarBoundsCache.length === 7 && now - this.itemBarBoundsAt < 1500) return this.itemBarBoundsCache;
    this.itemBarBoundsAt = now;
    try {
      const p: string = this.cfgDir + '/item_touch_bounds.txt';
      const st = fs.statSync(p);
      if (now - st.mtime * 1000 > 1800 || st.size > 1024) {
        this.itemBarBoundsCache = []; this.itemBarProbe('stale', []); return [];
      }
      const vals: string[] = fs.readTextSync(p).trim().split(/\s+/);
      if (vals.length !== 7 || vals[0] !== 'v1') {
        this.itemBarBoundsCache = []; this.itemBarProbe('none', []); return [];
      }
      const out: number[] = [];
      for (let i = 1; i < 7; i++) {
        const v: number = Number(vals[i]);
        if (Number.isNaN(v)) { this.itemBarBoundsCache = []; return []; }
        out.push(v);
      }
      this.itemBarBoundsCache = out;
      this.itemBarProbe('ok', out);
      return out;
    } catch (e) { this.itemBarBoundsCache = []; this.itemBarProbe('missing', []); return []; }
  }

  private itemBarHits(x: number, y: number): boolean {
    const box: number[] = this.itemBarWindowBox();
    if (box.length !== 4) return false;
    const pad: number = 8;
    return x >= box[0] - pad && x <= box[2] + pad && y >= box[1] - pad && y <= box[3] + pad;
  }

  private itemBarWindowBox(): number[] {
    // 道具栏的位置是运行时记录下来的（<设置文件夹>/item_bar_pos.txt，游戏画在哪就记在哪），这里只读记录。
    if (this.surfW <= 0 || this.surfH <= 0) return [];
    try {
      const r: number[] = mhrise.touchItemRect() as number[];
      if (r !== undefined && r.length === 4 && r[2] > r[0] && r[3] > r[1]) {
        return [r[0] * this.surfW, r[1] * this.surfH, r[2] * this.surfW, r[3] * this.surfH];
      }
    } catch (e) { /* older runtime */ }
    return [];   // 没有记录（菜单/加载中/游戏没在画道具栏）：不拦截触点
  }

  // ---- 道具栏触摸（纯游戏按键）：单击 = 按 Y 使用当前道具；长按 = 按住 L（游戏展开原生道具栏 + 快捷栏轮盘），
  //      手指同时变成一个摇杆（青色圆圈 + 线条），联动右摇杆（或十字键）驱动游戏内的道具轮盘。----
  private itemBarDown(id: number, x: number, y: number): boolean {
    if (this.itemBarTouch !== null) return false;
    const radius: number = Math.max(this.surfH * 0.11, 40);
    const g: ItemBarTouchState = { id: id, cx: x, cy: y, x: x, y: y, radius: radius, joy: false, timer: -1 };
    this.itemBarTouch = g;
    g.timer = setTimeout(() => { this.itemBarStartJoy(); }, 220);   // 长按 -> 按住 L + 摇杆
    return true;
  }

  private itemBarStartJoy(): void {
    const g: ItemBarTouchState | null = this.itemBarTouch;
    if (g === null || g.joy) return;
    g.joy = true;
    g.timer = -1;
    this.pressQuiet(NPAD_L);            // 按住 L：游戏展开原生道具栏与快捷栏轮盘
    if (this.camStopTimer >= 0) { clearTimeout(this.camStopTimer); this.camStopTimer = -1; }
    this.camRx = 0;
    this.camRy = 0;
    this.itemJoyCx = g.cx;
    this.itemJoyCy = g.cy;
    this.itemJoyX = g.x;
    this.itemJoyY = g.y;
    this.itemJoyR = g.radius;
    this.itemJoyOn = true;
    this.itemBarStick(g);
    this.drawItemJoy();
  }

  private itemBarMove(id: number, x: number, y: number): void {
    const g: ItemBarTouchState | null = this.itemBarTouch;
    if (g === null || g.id !== id) return;
    g.x = x;
    g.y = y;
    if (!g.joy) {
      if (Math.hypot(x - g.cx, y - g.cy) < 14) return;   // 还没到长按时间也没滑动：继续等
      if (g.timer >= 0) { clearTimeout(g.timer); g.timer = -1; }
      this.itemBarStartJoy();
      return;
    }
    this.itemBarStick(g);
    this.itemJoyX = x;
    this.itemJoyY = y;
    this.drawItemJoy();
  }

  private itemBarStick(g: ItemBarTouchState): void {
    const dx: number = (g.x - g.cx) / g.radius;
    const dy: number = (g.y - g.cy) / g.radius;
    const len: number = Math.hypot(dx, dy);
    let sx: number = 0;
    let sy: number = 0;
    if (len > 0.22) {
      const k: number = Math.min(1, len) / len;
      sx = dx * k;
      sy = dy * k;
    }
    if (this.itemBarSwipeMode === '1') {
      this.itemBarDpad(sx, sy);
    } else {
      try { mhrise.setStick(1, sx, -sy); } catch (e) { /* native not loaded */ }
    }
  }

  private itemBarDpad(sx: number, sy: number): void {
    let want: number = 0;
    if (Math.abs(sx) >= Math.abs(sy)) {
      if (sx > 0.55) want = NPAD_DRIGHT;
      else if (sx < -0.55) want = NPAD_DLEFT;
    } else {
      if (sy > 0.55) want = NPAD_DDOWN;
      else if (sy < -0.55) want = NPAD_DUP;
    }
    if (want === this.itemBarDpadBit) return;
    if (this.itemBarDpadBit !== 0) this.release(this.itemBarDpadBit);
    if (want !== 0) this.pressQuiet(want);
    this.itemBarDpadBit = want;
  }

  private itemBarReleaseJoy(immediate: boolean = false): void {
    if (this.itemBarDpadBit !== 0) {
      this.release(this.itemBarDpadBit);
      this.itemBarDpadBit = 0;
    }
    // 1) release the right stick first (it stops steering the item wheel)
    try { mhrise.setStick(1, 0, 0); } catch (e) { /* native not loaded */ }
    if (immediate) {
      // cancelled: let go of L at once
      if (this.itemJoyResetTimer >= 0) { clearTimeout(this.itemJoyResetTimer); this.itemJoyResetTimer = -1; }
      this.release(NPAD_L);
    } else {
      // 2) keep L held for 200 ms, then release it: the game uses the wheel item chosen by the stick
      if (this.itemJoyResetTimer >= 0) clearTimeout(this.itemJoyResetTimer);
      this.itemJoyResetTimer = setTimeout(() => {
        this.itemJoyResetTimer = -1;
        this.release(NPAD_L);
      }, 200);
    }
    this.itemJoyOn = false;
  }

  private itemBarUp(id: number, x: number, y: number): void {
    const g: ItemBarTouchState | null = this.itemBarTouch;
    if (g === null || g.id !== id) return;
    if (g.timer >= 0) { clearTimeout(g.timer); g.timer = -1; }
    this.itemBarTouch = null;
    if (g.joy) {
      this.itemBarReleaseJoy();          // 松手：右摇杆回中并松开 L（不自动使用）
      return;
    }
    if (!this.itemBarTapUse) return;
    this.pressQuiet(NPAD_Y);             // 单击 = 使用当前道具
    if (this.itemBarUseTimer >= 0) clearTimeout(this.itemBarUseTimer);
    this.itemBarUseTimer = setTimeout(() => { this.release(NPAD_Y); this.itemBarUseTimer = -1; }, 90);
  }

  private itemBarCancel(): void {
    const g: ItemBarTouchState | null = this.itemBarTouch;
    if (g !== null && g.timer >= 0) clearTimeout(g.timer);
    this.itemBarTouch = null;
    this.itemBarReleaseJoy(true);
  }

  private drawItemJoy(): void {
    if (!this.itemJoyOn) return;
    const ctx: CanvasRenderingContext2D = this.itemJoyCtx;
    ctx.clearRect(0, 0, this.surfW, this.surfH);
    ctx.strokeStyle = '#FF56E0FF';
    ctx.lineWidth = 2;
    ctx.beginPath();
    ctx.arc(this.itemJoyCx, this.itemJoyCy, this.itemJoyR, 0, Math.PI * 2);
    ctx.stroke();
    ctx.lineWidth = 3;
    ctx.beginPath();
    ctx.moveTo(this.itemJoyCx, this.itemJoyCy);
    ctx.lineTo(this.itemJoyX, this.itemJoyY);
    ctx.stroke();
    ctx.fillStyle = '#FF56E0FF';
    ctx.beginPath();
    ctx.arc(this.itemJoyX, this.itemJoyY, 5, 0, Math.PI * 2);
    ctx.fill();
  }

  // ---- 快捷轮盘触摸（radial_item_touch / RiseRadialTouch）----
  private radialDown(id: number, x: number, y: number): boolean {
    if (this.radialTouch !== null) return true;
    let g: number[] = [];
    try { g = mhrise.radialGeometry(); } catch (e) { return false; }
    if (g.length < 6) return false;
    const cx: number = g[0], cy: number = g[1], rx: number = g[2], ry: number = g[3];
    if (rx <= 0 || ry <= 0) return false;
    const dx: number = (x - cx) / rx, dy: number = (y - cy) / ry;
    if (dx * dx + dy * dy > 1) return false;
    this.radialTouch = {
      id: id, phase: 1, started: Date.now(), cx: cx, cy: cy, rx: rx, ry: ry,
      click: Math.round(g[4]) === 1, x: 0, y: 0, selected: false, released: false
    };
    return true;
  }

  private radialMove(id: number, x: number, y: number): void {
    const r: RadialTouch | null = this.radialTouch;
    if (r === null || r.id !== id) return;
    const dx: number = (x - r.cx) / r.rx, dy: number = (y - r.cy) / r.ry;
    const dist: number = dx * dx + dy * dy;
    if (!r.click && r.selected && dist < 0.35 * 0.35) return;
    r.selected = dist >= 0.35 * 0.35;
    if (!r.selected) { r.x = 0; r.y = 0; return; }
    const step: number = Math.PI / 4;
    const ang: number = Math.round(Math.atan2(dy, dx) / step) * step;
    r.x = Math.cos(ang); r.y = Math.sin(ang);
  }

  private radialUp(id: number, x: number, y: number): void {
    const r: RadialTouch | null = this.radialTouch;
    if (r === null || r.id !== id) return;
    this.radialMove(id, x, y);
    if (!r.selected) { this.radialCancel(); return; }
    r.released = true;
    r.started = Date.now();
  }

  private radialPush(): void {
    const r: RadialTouch | null = this.radialTouch;
    if (r === null || r.phase === 0) return;
    const now: number = Date.now();
    if (r.phase === 1 && r.released && now - r.started >= 100) {
      r.phase = r.click ? 2 : 3;
      r.started = now;
    } else if (r.phase === 2 && now - r.started >= 80) {
      r.phase = 3;
      r.started = now;
    } else if (r.phase === 3 && now - r.started >= 100) {
      this.radialCancel();
      return;
    }
    // 输出：L 常按；click 型第二相位加 R3；方向走左摇杆（游戏 Y 向上，取反）
    if (r.phase !== 0) {
      this.pressQuiet(NPAD_L);
      if (r.phase === 2) this.pressQuiet(NPAD_RSTICK); else this.release(NPAD_RSTICK);
      const sx: number = r.phase === 3 ? 0 : r.x;
      const sy: number = r.phase === 3 ? 0 : r.y;
      try { mhrise.setStick(0, sx, -sy); } catch (e) { /* ignore */ }
    }
  }

  private radialCancel(): void {
    const r: RadialTouch | null = this.radialTouch;
    if (r !== null) {
      this.release(NPAD_L);
      this.release(NPAD_RSTICK);
      try { mhrise.setStick(0, this.leftStickDown ? this.stickX : 0, this.leftStickDown ? -this.stickY : 0); } catch (e) { /* ignore */ }
    }
    this.radialTouch = null;
  }

  // 任务中空白区域触发 A（module_quest_touch_a / RiseDshGesture）：轻点或长按空白处发 A。
  // XTH-style pad has no blank-area A gesture: an unclaimed touch around the stick must never press A.
  // (The old ArkUI blank-A path was the source of the accidental long-press A while moving the left stick.)
  private blankAEnabled(): boolean {
    return false;
  }

  private onTouchPoint(t: TouchObject, now: number, kind: number): void {
    // kind: 0 down, 1 move, 2 up, 3 cancel
    // 每个触点先交给运行时 overlay（setTouchEx）：返回 1 = 控件认领（按键/摇杆/编辑拖动）。
    // 这是 overlay 存在的实证 —— NOLOAD 探测在真机上不可靠（libnier 用 android_dlopen_ext 加载，
    // 路径键对不上），所以层切换以"认领过一次"为准，而不是启动时的猜测。
    const st: number = kind === 0 ? 1 : (kind === 1 ? 3 : (kind === 2 ? 0 : 2));
    let claimed: boolean = false;
    let panelWritten: boolean = false;
    try {
      const r: number | undefined = mhrise.setTouchEx(t.id, t.x, t.y, st);
      claimed = r === 1;
      panelWritten = r !== undefined; // 面板触控槽已由该调用写好（无论 overlay 是否存在）
    } catch (eT) { /* older runtime without setTouchEx */ }
    if (claimed) {
      if (!this.padRuntimeOn) {
        this.padRuntimeOn = true;  // @State：重建后卸掉 ArkUI 层
        this.pushPadVisible(true);
        hilog.info(0x4D485249, 'MHRisePad', 'touch layer: runtime (finger claimed)');
      }
      return;
    }
    // 未认领：轮盘 / 道具栏 / 镜头滑动 / 面板触控照旧。panelWritten 表示面板槽已写，下面的 sendTouchEx 跳过。
    const panelDone: boolean = panelWritten;
    if (kind === 0) {
      // 快捷轮盘优先：命中显示中的轮盘图标即接管
      if (this.radialDown(t.id, t.x, t.y)) {
        try { mhrise.diagTouch(2, t.x, t.y, this.surfW, this.surfH); } catch (eD2) { /* no probe */ }
        return;
      }
      // 道具栏优先：命中可见道具栏则消费该触点（不送触控通道）
      if (this.itemBarHits(t.x, t.y) && this.itemBarDown(t.id, t.x, t.y)) {
        try { mhrise.diagTouch(1, t.x, t.y, this.surfW, this.surfH); } catch (eD1) { /* no probe */ }
        return;
      }
      try { mhrise.diagTouch(0, t.x, t.y, this.surfW, this.surfH); } catch (eD0) { /* no probe */ }
      // XTH edge-swipe buttons: a finger in the left/right edge band belongs to 左侧滑按键/右侧滑按键.
      if (this.edgeFingerDown(t.id, t.x, t.y)) return;
      if (!panelDone && !this.camFingerDown(t.id, t.x, t.y, now)) this.sendTouchEx(t.id, t.x, t.y, 1);
      if (this.blankAEnabled()) this.blankTouches.set(t.id, { x: t.x, y: t.y, t: now, moved: false });
    } else if (kind === 1) {
      if (this.radialTouch !== null && this.radialTouch.id === t.id) { this.radialMove(t.id, t.x, t.y); this.radialPush(); return; }
      if (this.itemBarTouch !== null && this.itemBarTouch.id === t.id) { this.itemBarMove(t.id, t.x, t.y); return; }
      if (this.edgeFingers.has(t.id)) { this.edgeFingerMove(t.id, t.x, t.y); return; }
      const f: CameraFinger | undefined = this.camFingers.get(t.id);
      if (f !== undefined) this.camSwipeMove(f, t.x, t.y, now);
      else if (!panelDone) this.sendTouchEx(t.id, t.x, t.y, 3);
      const bt: BlankTouch | undefined = this.blankTouches.get(t.id);
      if (bt === undefined) return;
      if (Math.hypot(t.x - bt.x, t.y - bt.y) > 14) bt.moved = true;
    } else {
      if (this.radialTouch !== null && this.radialTouch.id === t.id) {
        if (kind === 3) this.radialCancel();
        else { this.radialUp(t.id, t.x, t.y); this.radialPush(); }
        return;
      }
      if (this.itemBarTouch !== null && this.itemBarTouch.id === t.id) {
        if (kind === 3) this.itemBarCancel();
        else this.itemBarUp(t.id, t.x, t.y);
        return;
      }
      if (this.edgeFingers.has(t.id)) { this.edgeFingers.delete(t.id); return; }
      const camUpF: CameraFinger | undefined = this.camFingers.get(t.id);
      if (camUpF !== undefined) {
        this.camFingers.delete(t.id);
        this.camFingerUp(camUpF, t.x, t.y, now);
      } else if (!panelDone) this.sendTouchEx(t.id, t.x, t.y, kind === 3 ? 2 : 0);
      const bt: BlankTouch | undefined = this.blankTouches.get(t.id);
      if (bt !== undefined) {
        this.blankTouches.delete(t.id);
        if (kind === 2 && !bt.moved && this.blankAEnabled() && now - bt.t < 1000) {
          try { mhrise.diagTouch(3, t.x, t.y, this.surfW, this.surfH); } catch (eD3) { /* no probe */ }
          // 轻点：短促按 A（90ms 脉冲）
          this.pressQuiet(NPAD_A);
          if (this.blankATimer >= 0) clearTimeout(this.blankATimer);
          this.blankATimer = setTimeout(() => { this.release(NPAD_A); this.blankATimer = -1; }, 90);
        }
      }
    }
  }

  // ---- 实体手柄映射（mhr.ini map_<键>；native GpButton 启动时读取）----
  mapTargetLabel(v: string): string {
    for (const t of MAP_TARGETS) {
      if (t.v === v) return t.label;
    }
    return v.length > 0 ? v : '默认';
  }

  private padStatusText(): string {
    try {
      return mhrise.gamepadStatus() === 1 ? '外部手柄监听已就绪（已连接时自动隐藏触控按键）' : '当前未连接手柄。';
    } catch (e) { return '当前未连接手柄。'; }
  }

  loadMapping(): void {
    const out: string[] = [];
    for (const p of MAP_PHYS) {
      let v = '';
      try { v = mhrise.getIni('map_' + p.v); } catch (e) { /* ignore */ }
      out.push(v);
    }
    this.mapValues = out;
  }

  cycleMap(idx: number): void {
    const cur = this.mapValues[idx];
    let at = 0;
    for (let i = 0; i < MAP_TARGETS.length; i++) {
      if (MAP_TARGETS[i].v === cur) { at = i; break; }
    }
    const next = MAP_TARGETS[(at + 1) % MAP_TARGETS.length];
    try { mhrise.setIni('map_' + MAP_PHYS[idx].v, next.v); } catch (e) { /* ignore */ }
    const out = this.mapValues.slice();
    out[idx] = next.v;
    this.mapValues = out;
  }

  // ---- 布局编辑器：拖拽按键，位置存 'controles'/layout（JSON）----
  padX(label: string, def: number): number {
    for (const p of this.layoutPos) {
      if (p.label === label) return p.x;
    }
    return def;
  }

  padY(label: string, def: number): number {
    for (const p of this.layoutPos) {
      if (p.label === label) return p.y;
    }
    return def;
  }

  movePad(label: string, x: number, y: number): void {
    const out: LayoutPos[] = this.layoutPos.slice();
    let hit = false;
    for (let i = 0; i < out.length; i++) {
      if (out[i].label === label) {
        const cur = out[i];
        out[i] = { label: label, x: x, y: y, w: cur.w, h: cur.h, s: cur.s, shown: cur.shown,
          shape: cur.shape, icon: cur.icon, color: cur.color, outline: cur.outline, hold: cur.hold };
        hit = true; break;
      }
    }
    if (!hit) out.push({ label: label, x: x, y: y });
    this.layoutPos = out;
  }

  // 拖动/工具栏：整条覆盖位置与外观字段（w/h 沿用几何表缺省，s 缩放，shown 显隐）
  movePadFull(label: string, x: number, y: number, w: number, h: number, s: number, shown: boolean): void {
    const out: LayoutPos[] = this.layoutPos.slice();
    let hit = false;
    for (let i = 0; i < out.length; i++) {
      if (out[i].label === label) {
        const cur = out[i];
        out[i] = { label: label, x: x, y: y, w: w, h: h, s: s, shown: shown,
          shape: cur.shape, icon: cur.icon, color: cur.color, outline: cur.outline, hold: cur.hold };
        hit = true; break;
      }
    }
    if (!hit) out.push({ label: label, x: x, y: y, w: w, h: h, s: s, shown: shown });
    this.layoutPos = out;
  }

  // 单键外观：直接补丁该条记录（没有就按默认建一条）
  private setPadStyle(c: Ctl, shape: number, icon: number, color: number, outline: number, hold: boolean): void {
    const label: string = this.ctlLabel(c);
    const bx: PadGeom = this.padBoxOf(c);
    const out: LayoutPos[] = this.layoutPos.slice();
    let hit = false;
    for (let i = 0; i < out.length; i++) {
      if (out[i].label === label) {
        const cur = out[i];
        out[i] = { label: label, x: cur.x, y: cur.y, w: cur.w !== undefined ? cur.w : bx.w,
          h: cur.h !== undefined ? cur.h : bx.h, s: cur.s !== undefined ? cur.s : 1,
          shown: cur.shown !== undefined ? cur.shown : true,
          shape: shape, icon: icon, color: color, outline: outline, hold: hold };
        hit = true; break;
      }
    }
    if (!hit) out.push({ label: label, x: bx.x, y: bx.y, w: bx.w, h: bx.h, s: 1, shown: true,
      shape: shape, icon: icon, color: color, outline: outline, hold: hold });
    this.layoutPos = out;
  }

  // 当前 layoutPos → JSON（与 'controles'/layout 同格式，向后兼容旧字段）。
  private layoutJson(): string {
    let json = '[';
    for (let i = 0; i < this.layoutPos.length; i++) {
      const p = this.layoutPos[i];
      json += (i > 0 ? ',' : '') + '{"label":"' + p.label + '","x":' + p.x + ',"y":' + p.y;
      if (p.w !== undefined) json += ',"w":' + p.w;
      if (p.h !== undefined) json += ',"h":' + p.h;
      if (p.s !== undefined) json += ',"s":' + p.s;
      if (p.shown !== undefined) json += ',"shown":' + (p.shown ? '1' : '0');
      if (p.shape !== undefined) json += ',"shape":' + p.shape;
      if (p.icon !== undefined) json += ',"icon":' + p.icon;
      if (p.color !== undefined) json += ',"color":' + p.color;
      if (p.outline !== undefined) json += ',"outline":' + p.outline;
      if (p.hold !== undefined) json += ',"hold":' + (p.hold ? '1' : '0');
      json += '}';
    }
    json += ']';
    return json;
  }

  private parseLayout(raw: string): LayoutPos[] {
    if (raw.length === 0) return [];
    const out: LayoutPos[] = [];
    const items: string[] = raw.replace('[', '').replace(']', '').split('{');
    for (const it of items) {
      if (it.length === 0) continue;
      const lb = it.indexOf('"label":"');
      const xs = it.indexOf('"x":');
      const ys = it.indexOf('"y":');
      if (lb < 0 || xs < 0 || ys < 0) continue;
      const label = it.substring(lb + 9, it.indexOf('"', lb + 9));
      const x = Number(it.substring(xs + 4, it.indexOf(',', xs)));
      const y = Number(it.substring(ys + 4, it.indexOf('}', ys)));
      if (label.length > 0 && !Number.isNaN(x) && !Number.isNaN(y)) {
        const lp: LayoutPos = { label: label, x: x, y: y };
        const wm = it.indexOf('"w":');
        if (wm >= 0) lp.w = Number(it.substring(wm + 4, it.indexOf(',', wm)));
        const hm = it.indexOf('"h":');
        if (hm >= 0) lp.h = Number(it.substring(hm + 4, it.indexOf(',', hm)));
        const sm = it.indexOf('"s":');
        if (sm >= 0) lp.s = Number(it.substring(sm + 4, it.indexOf(',', sm)));
        const shm = it.indexOf('"shown":');
        if (shm >= 0) lp.shown = it.substring(shm + 8, it.indexOf('}', shm)) !== '0';
        const sfm = it.indexOf('"shape":');
        if (sfm >= 0) lp.shape = Number(it.substring(sfm + 8, it.indexOf(',', sfm)));
        const icm = it.indexOf('"icon":');
        if (icm >= 0) lp.icon = Number(it.substring(icm + 7, it.indexOf(',', icm)));
        const clm = it.indexOf('"color":');
        if (clm >= 0) lp.color = Number(it.substring(clm + 8, it.indexOf(',', clm)));
        const olm = it.indexOf('"outline":');
        if (olm >= 0) lp.outline = Number(it.substring(olm + 10, it.indexOf(',', olm)));
        const hlm = it.indexOf('"hold":');
        if (hlm >= 0) lp.hold = it.substring(hlm + 7, it.indexOf('}', hlm)) !== '0';
        out.push(lp);
      }
    }
    return out;
  }

  private async saveLayout(): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      await store.put('layout', this.layoutJson());
      await store.flush();
    } catch (e) { /* ignore */ }
  }

  private async loadLayout(): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      const raw = await store.get(this.activeActionBar === 0 ? 'layout' : ('layout_bar_' + this.activeActionBar), '') as string;
      this.layoutPos = this.parseLayout(raw);
    } catch (e) { /* ignore */ }
  }

  // 布局预设 20 槽：'controles'/layout_preset_<N>（JSON，同 layout 格式）。
  private async loadPresetFlags(): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      const flags: boolean[] = [];
      for (let i = 0; i < PRESET_SLOTS.length; i++) {
        const raw = await store.get('layout_preset_' + (i + 1), '') as string;
        flags.push(raw.length > 0);
      }
      this.presetSaved = flags;
    } catch (e) { /* ignore */ }
  }

  private async saveLayoutPreset(i: number): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      await store.put('layout_preset_' + (i + 1), this.layoutJson());
      await store.flush();
      const flags: boolean[] = this.presetSaved.slice();
      flags[i] = true;
      this.presetSaved = flags;
      this.layoutMsg = '已保存到预设 ' + (i + 1);
    } catch (e) { /* ignore */ }
  }

  private async applyLayoutPreset(i: number): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      const raw = await store.get('layout_preset_' + (i + 1), '') as string;
      if (raw.length === 0) { this.layoutMsg = '预设 ' + (i + 1) + ' 为空'; return; }
      this.layoutPos = this.parseLayout(raw);
      await this.saveLayout();
      this.layoutMsg = '已应用预设 ' + (i + 1);
    } catch (e) { /* ignore */ }
  }

  private async deleteLayoutPreset(i: number): Promise<void> {
    if (this.ctx === null) return;
    try {
      const store = await preferences.getPreferences(this.ctx, 'controles');
      await store.delete('layout_preset_' + (i + 1));
      await store.flush();
      const flags: boolean[] = this.presetSaved.slice();
      flags[i] = false;
      this.presetSaved = flags;
      this.layoutMsg = '已删除预设 ' + (i + 1);
    } catch (e) { /* ignore */ }
  }

  // 导出/导入布局：v1 固定使用 <cfgDir>/layout_export.json（无文件选择器）。
  private exportLayout(): void {
    if (this.cfgDir.length === 0) { this.layoutMsg = '配置目录未就绪'; return; }
    const path: string = this.cfgDir + '/layout_export.json';
    this.writeLines(path, [this.layoutJson()]);
    try {
      fs.accessSync(path);
      this.layoutMsg = '已导出：' + path;
    } catch (e) {
      this.layoutMsg = '导出失败：' + path;
    }
  }

  private importLayout(): void {
    if (this.cfgDir.length === 0) { this.layoutMsg = '配置目录未就绪'; return; }
    const path: string = this.cfgDir + '/layout_export.json';
    try {
      const raw: string = fs.readTextSync(path).trim();
      if (raw.length === 0) { this.layoutMsg = '导入失败：文件为空'; return; }
      this.layoutPos = this.parseLayout(raw);
      void this.saveLayout();
      this.layoutMsg = '已导入：' + path;
    } catch (e) {
      this.layoutMsg = '未找到：' + path;
    }
  }

  resetLayout(keepEditing: boolean = false): void {
    this.layoutPos = [];
    if (!keepEditing) this.editLayout = false;
    this.padSel = -1;
    void this.saveLayout();
  }

  // ---- 文件行读写（与安卓 SettingsMenu 的 lines()/writeLines() 同构）----
  private fileLines(path: string): string[] {
    try {
      const raw: string = fs.readTextSync(path);
      const out: string[] = [];
      for (const ln of raw.split('\n')) {
        const t = ln.trim();
        if (t.length > 0) out.push(t);
      }
      return out;
    } catch (e) { return []; }
  }

  private writeLines(path: string, lines: string[]): void {
    let data = '';
    for (const ln of lines) data += ln + '\n';
    try {
      const f: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, data);
      fs.closeSync(f.fd);
    } catch (e) { /* ignore */ }
  }

  // 调试一次性请求文件（runtime 轮询后自行删除）：<cfg>/trazar、<cfg>/profile_gpu。
  private requestCfg(name: string, content: string): void {
    if (this.cfgDir.length === 0) return;
    this.writeLines(this.cfgDir + '/' + name, content.length > 0 ? [content] : []);
  }

  private hubPath(name: string): string {
    return this.cfgDir + '/' + name;
  }

  loadHub(): void {
    this.hubKey = this.fileLines(this.hubPath('hub_key')).join('\n');
    this.hubPort = this.fileLines(this.hubPath('hub_port')).join('\n');
    this.hubServers = this.fileLines(this.hubPath('hub_servers'));
    this.hubHosts = this.fileLines(this.hubPath('hub_hosts'));
  }

  saveHubKey(): void {
    const v = this.hubKey.trim();
    if (v.length === 0) { try { fs.unlinkSync(this.hubPath('hub_key')); } catch (e) { /* gone */ } }
    else this.writeLines(this.hubPath('hub_key'), [v]);
  }

  saveHubPort(): void {
    const v = this.hubPort.trim();
    if (v.length === 0) { try { fs.unlinkSync(this.hubPath('hub_port')); } catch (e) { /* gone */ } }
    else this.writeLines(this.hubPath('hub_port'), [v]);
  }

  addHubServer(): void {
    const v = this.newServer.trim();
    if (v.length === 0) return;
    this.hubServers.push(v.indexOf('#') === 0 ? v : v);
    this.writeLines(this.hubPath('hub_servers'), this.hubServers);
    this.newServer = '';
  }

  toggleHubServer(idx: number): void {
    const ln = this.hubServers[idx];
    this.hubServers[idx] = ln.indexOf('#') === 0 ? ln.substring(1) : '#' + ln;
    this.writeLines(this.hubPath('hub_servers'), this.hubServers);
  }

  removeHubServer(idx: number): void {
    this.hubServers.splice(idx, 1);
    this.writeLines(this.hubPath('hub_servers'), this.hubServers);
  }

  resetHubServers(): void {
    this.hubServers = [];
    try { fs.unlinkSync(this.hubPath('hub_servers')); } catch (e) { /* gone */ }
  }

  addHubHost(): void {
    const v = this.newHost.trim();
    if (v.length === 0) return;
    this.hubHosts.push(v);
    this.writeLines(this.hubPath('hub_hosts'), this.hubHosts);
    this.newHost = '';
  }

  removeHubHost(idx: number): void {
    this.hubHosts.splice(idx, 1);
    this.writeLines(this.hubPath('hub_hosts'), this.hubHosts);
  }

  // ---- MOD：游戏目录 mods/<名>/，开=原名，关=名称前加 #（与 ModFiles.java 同语义）----
  modsDir(): string {
    return this.gameDir + '/mods';
  }

  loadMods(): void {
    const names: string[] = [];
    try {
      for (const n of fs.listFileSync(this.modsDir())) names.push(n);
    } catch (e) { /* no mods dir */ }
    names.sort();
    this.modNames = names;
    this.scanCheats();
    try {
      const mv = Number(mhrise.getIni('mod_ui_opacity'));
      this.modUiOpacity = Number.isNaN(mv) || mv <= 0 ? 94 : Math.max(30, Math.min(100, Math.round(mv)));
      mhrise.setModUiOpacity(this.modUiOpacity);
      try { this.modUiHotkey = mhrise.getIni('mod_ui_hotkey'); } catch (eH) { this.modUiHotkey = ''; }
    } catch (e0) { /* ignore */ }
  }

  modEnabled(name: string): boolean {
    return name.indexOf('#') !== 0;
  }

  // ---- MOD 界面 / Lua·TDB 报告：读 native luaScripts/luaErrors/luaReport ----
  private autorunDir(): string {
    return (this.cfgDir.length > 0 ? this.cfgDir : '<数据目录>') + '/reframework/autorun';
  }

  // NAPI 返回 JSON 数组字符串（如 ["a.lua","sub/b.lua"]）；解析失败按空列表处理。
  private parseLuaList(json: string): string[] {
    const out: string[] = [];
    try {
      const parsed: string[] = JSON.parse(json) as string[];
      for (const item of parsed) out.push('' + item);
    } catch (e) { /* bad/absent JSON */ }
    return out;
  }

  openModUi(mode: string): void {
    this.modUiMode = mode;
    this.modUiOpen = true;
    this.refreshLuaState();
  }

  refreshLuaState(): void {
    try {
      this.luaScriptList = this.parseLuaList(mhrise.luaScripts());
      this.luaErrorList = this.parseLuaList(mhrise.luaErrors());
      this.luaReportText = '' + mhrise.luaReport();
      this.luaUnavailable = this.luaReportText.indexOf('此版本未启用 Lua') === 0;
    } catch (e) {
      this.luaScriptList = [];
      this.luaErrorList = [];
      this.luaReportText = '此版本未启用 Lua';
      this.luaUnavailable = true;
    }
  }

  reloadLuaScripts(): void {
    try { mhrise.reloadScripts(); } catch (e) { /* native not loaded */ }
    // 脚本在下一次运行时帧内重载，3 秒后再刷新列表（与安卓 ModUi 同节奏）。
    setTimeout(() => { this.refreshLuaState(); }, 3000);
  }

  toggleMod(name: string): void {
    const to = this.modEnabled(name) ? '#' + name : (name.indexOf('#') === 0 ? name.substring(1) : name);
    try {
      fs.renameSync(this.modsDir() + '/' + name, this.modsDir() + '/' + to);
      this.loadMods();
    } catch (e) { /* ignore */ }
  }

  // 一键重启：两段确认。停运行时后延时走正常进入游戏路径（playing=false 回启动器，
  // 1.5s 后 enterGame 重新建 XComponent/surface 启动，与首次进入同一代码路径）。
  restartRuntime(): void {
    if (this.restoreArmed !== 'restart') { this.restoreArmed = 'restart'; return; }
    this.restoreArmed = '';
    try { mhrise.stopRuntime(); } catch (e) { /* ignore */ }
    this.stopPadLoop();
    this.playing = false;
    this.status = '重启中...';
    setTimeout(() => { this.enterGame(); }, 1500);
  }

  deleteMod(name: string): void {
    if (this.restoreArmed !== 'mod:' + name) { this.restoreArmed = 'mod:' + name; return; }
    this.restoreArmed = '';
    try {
      fs.rmdirSync(this.modsDir() + '/' + name);
      this.loadMods();
    } catch (e) { /* ignore */ }
  }

  // ---- 存档：<cfg>/save 的备份与恢复 ----
  saveDir(): string {
    return this.cfgDir + '/save';
  }

  backupRoot(): string {
    return this.cfgDir + '/backups';
  }

  loadSaves(): void {
    const names: string[] = [];
    const sizes: string[] = [];
    try {
      for (const n of fs.listFileSync(this.saveDir())) {
        try {
          const st = fs.statSync(this.saveDir() + '/' + n);
          names.push(n);
          sizes.push((st.size / 1024).toFixed(0) + ' KB');
        } catch (e1) { /* gone */ }
      }
    } catch (e) { /* no save dir yet */ }
    this.saveFiles = names;
    this.saveSizes = sizes;
    try { this.steamIdText = mhrise.getIni('steam_id'); } catch (eS) { this.steamIdText = ''; }
    const bs: string[] = [];
    try {
      for (const n of fs.listFileSync(this.backupRoot())) bs.push(n);
    } catch (e0) { /* none */ }
    bs.sort();
    bs.reverse();
    this.backups = bs;
  }

  private stampNow(): string {
    const d = new Date();
    const pad = (n: number): string => (n < 10 ? '0' : '') + n;
    return '' + d.getFullYear() + pad(d.getMonth() + 1) + pad(d.getDate()) + '_' + pad(d.getHours()) + pad(d.getMinutes()) + pad(d.getSeconds());
  }

  private workDir(sub: string): string {
    const ctx = this.ctx;
    if (ctx === null) return '';
    const d = ctx.filesDir + '/' + sub;
    try { fs.mkdirSync(d, true); } catch (e) { /* exists */ }
    return d;
  }

  // picker 返回的 URI 读入沙箱文件（picker 授权范围内按 URI 打开）。
  private copyUriToFile(uri: string, dstPath: string): void {
    const src: fs.File = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    const dst: fs.File = fs.openSync(dstPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      const buf: ArrayBuffer = new ArrayBuffer(ZIP_CHUNK);
      while (true) {
        const n: number = fs.readSync(src.fd, buf);
        if (n <= 0) break;
        const out: ArrayBuffer = new ArrayBuffer(n);
        new Uint8Array(out).set(new Uint8Array(buf).subarray(0, n));
        fs.writeSync(dst.fd, out);
      }
    } finally {
      fs.closeSync(src.fd);
      fs.closeSync(dst.fd);
    }
  }

  private copyFileToUri(srcPath: string, uri: string): void {
    const src: fs.File = fs.openSync(srcPath, fs.OpenMode.READ_ONLY);
    const dst: fs.File = fs.openSync(uri, fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      const buf: ArrayBuffer = new ArrayBuffer(ZIP_CHUNK);
      while (true) {
        const n: number = fs.readSync(src.fd, buf);
        if (n <= 0) break;
        const out: ArrayBuffer = new ArrayBuffer(n);
        new Uint8Array(out).set(new Uint8Array(buf).subarray(0, n));
        fs.writeSync(dst.fd, out);
      }
    } finally {
      fs.closeSync(src.fd);
      fs.closeSync(dst.fd);
    }
  }

  private clearDir(dir: string): void {
    let names: string[] = [];
    try { names = fs.listFileSync(dir); } catch (e) { return; }
    for (const n of names) {
      const p: string = dir + '/' + n;
      try {
        if (fs.statSync(p).isDirectory()) this.clearDir(p);
        else fs.unlinkSync(p);
      } catch (e0) { /* skip */ }
    }
  }

  // 把 srcDir 下所有文件（递归）按 basename 拷到 dstDir（存档目录是平铺结构）。
  private copyTreeFlatten(srcDir: string, dstDir: string): number {
    let count: number = 0;
    let names: string[] = [];
    try { names = fs.listFileSync(srcDir); } catch (e) { return 0; }
    for (const n of names) {
      const p: string = srcDir + '/' + n;
      let isDir: boolean = false;
      try { isDir = fs.statSync(p).isDirectory(); } catch (e0) { continue; }
      if (isDir) {
        count += this.copyTreeFlatten(p, dstDir);
      } else {
        fs.copyFileSync(p, dstDir + '/' + n);
        count++;
      }
    }
    return count;
  }

  private backupSaves(): string {
    const stamp: string = this.stampNow();
    const dst: string = this.backupRoot() + '/' + stamp;
    try { fs.mkdirSync(dst, true); } catch (e) { /* exists */ }
    let count: number = 0;
    let names: string[] = [];
    try { names = fs.listFileSync(this.saveDir()); } catch (e0) { return ''; }
    for (const n of names) {
      const p: string = this.saveDir() + '/' + n;
      try {
        if (fs.statSync(p).isFile()) {
          fs.copyFileSync(p, dst + '/' + n);
          count++;
        }
      } catch (e1) { /* skip */ }
    }
    return count > 0 ? stamp : '';
  }

  backupNow(): void {
    try {
      this.backupSaves();
      this.loadSaves();
    } catch (e) { /* ignore */ }
  }

  // A1：导出 <cfg>/save 全部文件为 ZIP。优先 zlib.compressFile；失败时自写 store ZIP。
  async exportSaveZip(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null || this.busy) return;
    if (this.cfgDir.length === 0) { this.saveMsg = '请先选择数据文件夹'; return; }
    this.busy = true;
    this.saveMsg = '正在导出...';
    try {
      const dir: string = this.workDir('export');
      const zipName: string = 'save-' + this.stampNow() + '.zip';
      const tmp: string = dir + '/' + zipName;
      try { fs.unlinkSync(tmp); } catch (eD) { /* no stale */ }
      // zlib.compressFile 的 inFile 要求应用沙箱路径；先把存档平铺到沙箱暂存目录。
      const stage: string = dir + '/stage';
      this.clearDir(stage);
      try { fs.mkdirSync(stage, true); } catch (eS) { /* exists */ }
      let staged: number = 0;
      let names: string[] = [];
      try { names = fs.listFileSync(this.saveDir()); } catch (eL) { names = []; }
      for (const n of names) {
        const p: string = this.saveDir() + '/' + n;
        try {
          if (fs.statSync(p).isFile()) {
            fs.copyFileSync(p, stage + '/' + n);
            staged++;
          }
        } catch (eC) { /* skip */ }
      }
      if (staged === 0) throw new Error('存档目录没有文件: ' + this.saveDir());
      let via: string = 'zlib';
      try {
        await zlib.compressFile(stage, tmp, { level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION });
      } catch (e) {
        via = 'store';
        try { fs.unlinkSync(tmp); } catch (e0) { /* no partial */ }
        zipWriteStore(stage, tmp);
      }
      this.clearDir(stage);
      let where: string = tmp;
      try {
        const opt = new picker.DocumentSaveOptions();
        opt.newFileNames = [zipName];
        opt.fileSuffixChoices = ['存档压缩包|.zip'];
        const uris: string[] = await new picker.DocumentViewPicker(ctx).save(opt);
        if (uris.length > 0) {
          this.copyFileToUri(tmp, uris[0]);
          where = uris[0];
          try { fs.unlinkSync(tmp); } catch (e1) { /* keep */ }
        }
      } catch (e2) { /* 保持沙箱内导出文件 */ }
      this.saveMsg = '已导出（' + via + '）: ' + where;
    } catch (e) {
      this.saveMsg = '导出失败: ' + this.err(e);
    } finally {
      this.busy = false;
    }
  }

  // A2：选择 .zip -> 先备份当前存档 -> 解压覆盖 <cfg>/save（zlib 优先，store 兜底）。
  async importSaveZip(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null || this.busy) return;
    if (this.cfgDir.length === 0) { this.saveMsg = '请先选择数据文件夹'; return; }
    this.busy = true;
    this.saveMsg = '正在导入...';
    try {
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FILE;
      opt.fileSuffixFilters = ['存档压缩包|.zip'];
      const uris: string[] = await new picker.DocumentViewPicker(ctx).select(opt);
      if (uris.length === 0) { this.saveMsg = '已取消导入'; return; }
      const tmpDir: string = this.workDir('import');
      const tmpZip: string = tmpDir + '/save-import.zip';
      this.copyUriToFile(uris[0], tmpZip);
      const entries: ZipEntryMeta[] = zipParseEntries(zipReadFile(tmpZip));
      if (entries.length === 0) throw new Error('ZIP 内没有文件');
      const bak: string = this.backupSaves();
      this.clearDir(this.saveDir());
      try { fs.mkdirSync(this.saveDir(), true); } catch (e0) { /* exists */ }
      const outDir: string = tmpDir + '/save-out';
      this.clearDir(outDir);
      try { fs.mkdirSync(outDir, true); } catch (e1) { /* exists */ }
      let count: number = 0;
      let via: string = 'zlib';
      try {
        await zlib.decompressFile(tmpZip, outDir, { level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION });
        count = this.copyTreeFlatten(outDir, this.saveDir());
        if (count === 0) throw new Error('ZIP 内没有文件');
      } catch (e2) {
        via = 'store';
        this.clearDir(this.saveDir());
        count = zipExtractStore(tmpZip, this.saveDir(), true);
      }
      this.loadSaves();
      this.saveMsg = '已导入 ' + count + ' 个存档文件（' + via + '）' + (bak.length > 0 ? '，原存档备份: backups/' + bak : '');
    } catch (e) {
      this.saveMsg = '导入失败: ' + this.err(e);
    } finally {
      this.busy = false;
    }
  }

  // C：扫描 mods/*/cheats/*.txt（.txt.off = 关闭），每次进入 MOD 页刷新。
  scanCheats(): void {
    const out: CheatFile[] = [];
    let mods: string[] = [];
    try { mods = fs.listFileSync(this.modsDir()); } catch (e) { /* no mods */ }
    for (const m of mods) {
      const cdir: string = this.modsDir() + '/' + m + '/cheats';
      let files: string[] = [];
      try { files = fs.listFileSync(cdir); } catch (e0) { continue; }
      for (const f of files) {
        const off: boolean = f.endsWith('.txt.off');
        if (!f.endsWith('.txt') && !off) continue;
        out.push({
          mod: this.modEnabled(m) ? m : m.substring(1),
          dir: m,
          file: off ? f.substring(0, f.length - 4) : f,
          off: off
        });
      }
    }
    out.sort((a: CheatFile, b: CheatFile): number => {
      const ka: string = a.dir + '/' + a.file;
      const kb: string = b.dir + '/' + b.file;
      if (ka < kb) return -1;
      if (ka > kb) return 1;
      return 0;
    });
    this.cheatFiles = out;
  }

  toggleCheat(c: CheatFile): void {
    const base: string = this.modsDir() + '/' + c.dir + '/cheats/' + c.file;
    try {
      if (c.off) fs.renameSync(base + '.off', base);
      else fs.renameSync(base, base + '.off');
      this.scanCheats();
      this.modMsg = '金手指 ' + c.file + (c.off ? ' 已启用' : ' 已关闭');
    } catch (e) {
      this.modMsg = '金手指切换失败: ' + this.err(e);
    }
  }

  // B：选择 .zip -> 解压到 <gameDir>/mods/<zip 文件名去扩展名>/。
  async importModZip(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null || this.busy) return;
    if (this.gameDir.length === 0) { this.modMsg = '请先选择游戏目录'; return; }
    this.busy = true;
    this.modMsg = '正在导入 MOD...';
    try {
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FILE;
      opt.fileSuffixFilters = ['MOD 压缩包|.zip'];
      const uris: string[] = await new picker.DocumentViewPicker(ctx).select(opt);
      if (uris.length === 0) { this.modMsg = '已取消'; return; }
      const tmpDir: string = this.workDir('import');
      const tmpZip: string = tmpDir + '/mod-import.zip';
      this.copyUriToFile(uris[0], tmpZip);
      let base: string = 'mod';
      try {
        const p: string = new fileUri.FileUri(uris[0]).path;
        base = p.split('\\').join('/');
        base = base.substring(base.lastIndexOf('/') + 1);
      } catch (e0) { base = 'mod-' + this.stampNow(); }
      if (base.toLowerCase().endsWith('.zip')) base = base.substring(0, base.length - 4);
      if (base.length === 0) base = 'mod-' + this.stampNow();
      const dest: string = this.modsDir() + '/' + base;
      let exists: boolean = false;
      try { exists = fs.accessSync(dest); } catch (e0) { exists = false; }
      if (exists) throw new Error('同名 MOD 已存在: ' + base);
      try { fs.mkdirSync(dest, true); } catch (e1) { /* exists */ }
      let via: string = 'zlib';
      try {
        await zlib.decompressFile(tmpZip, dest, { level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION });
      } catch (e2) {
        via = 'store';
        this.clearDir(dest);
        zipExtractStore(tmpZip, dest, false);
      }
      // PC 资源转换：natives/stm 下的可转换文件打成 Switch PAK。
      let pcNote: string = '';
      try {
        const romfs: string = this.gameDir + '/romfs';
        let hasRomfs: boolean = false;
        try { hasRomfs = fs.statSync(romfs).isDirectory(); } catch (eR) { hasRomfs = false; }
        if (hasRomfs) {
          const rep: PcConvertReport = PcModConvert.convert(dest, romfs, this.modsDir(), this.workDir('pcmod'));
          if (rep.converted > 0 || rep.leftOut > 0) pcNote = '；PC 转换：' + rep.note;
        }
      } catch (ePC) {
        pcNote = '；PC 转换失败: ' + this.err(ePC as Error);
      }
      this.loadMods();
      this.modMsg = '已添加 MOD: ' + base + '（' + via + '；资源类 MOD 下次启动生效）' + pcNote;
    } catch (e) {
      this.modMsg = '添加失败: ' + this.err(e);
    } finally {
      this.busy = false;
    }
  }

  // ---- 存档转换 SaveConvert 接线（对齐 Android SaveFiles.java；算法见 utils/SaveConvert.ets）----
  private saveConvertReady(): void {
    try {
      if (this.ctx === null) return;
      const bytes: Uint8Array = this.ctx.resourceManager.getRawFileContentSync('citrus_curves.bin');
      SaveConvert.initCitrus(bytes);
      let curve: number = -1;
      try { curve = Number(mhrise.getIni('steam_curve')); } catch (eC) { curve = -1; }
      SaveConvert.setSteamCurve(Number.isNaN(curve) ? -1 : Math.round(curve));
    } catch (e) { /* citrus 缺失时 Steam 导出为明文 */ }
  }

  private saveDirMap(): Map<string, Uint8Array> {
    const out: Map<string, Uint8Array> = new Map<string, Uint8Array>();
    try {
      for (const n of fs.listFileSync(this.saveDir())) {
        const p: string = this.saveDir() + '/' + n;
        try {
          if (!fs.statSync(p).isDirectory()) out.set(n, zipReadFile(p));
        } catch (e0) { /* skip */ }
      }
    } catch (e) { /* no dir */ }
    return out;
  }

  private listTree(dir: string, rel: string, out: string[]): void {
    let names: string[] = [];
    try { names = fs.listFileSync(dir); } catch (e) { return; }
    for (const n of names) {
      const p: string = dir + '/' + n;
      const r: string = rel.length === 0 ? n : rel + '/' + n;
      try {
        if (fs.statSync(p).isDirectory()) this.listTree(p, r, out);
        else out.push(r);
      } catch (e0) { /* skip */ }
    }
  }

  private dirMap(dir: string): Map<string, Uint8Array> {
    const out: Map<string, Uint8Array> = new Map<string, Uint8Array>();
    const files: string[] = [];
    this.listTree(dir, '', files);
    for (const r of files) {
      try { out.set(r, zipReadFile(dir + '/' + r)); } catch (e) { /* skip */ }
    }
    return out;
  }

  private async pickZipMap(): Promise<Map<string, Uint8Array> | null> {
    const ctx = this.ctx;
    if (ctx === null) return null;
    const opt = new picker.DocumentSelectOptions();
    opt.maxSelectNumber = 1;
    opt.selectMode = picker.DocumentSelectMode.FILE;
    opt.fileSuffixFilters = ['存档 ZIP|.zip'];
    const uris: string[] = await new picker.DocumentViewPicker(ctx).select(opt);
    if (uris.length === 0) return null;
    const tmp: string = this.workDir('saveconv');
    const zip: string = tmp + '/in.zip';
    const dest: string = tmp + '/x';
    this.copyUriToFile(uris[0], zip);
    this.clearDir(dest);
    try { fs.mkdirSync(dest, true); } catch (e0) { /* exists */ }
    try {
      await zlib.decompressFile(zip, dest);
    } catch (e1) {
      this.clearDir(dest);
      try { fs.mkdirSync(dest, true); } catch (e2) { /* exists */ }
      zipExtractStore(zip, dest, false);
    }
    return this.dirMap(dest);
  }

  // 支持前缀（win64_save/）的 store ZIP 写出（zlib 失败的兜底）。
  private zipWriteStoreTree(srcDir: string, outPath: string, prefix: string): number {
    const files: string[] = [];
    this.listTree(srcDir, '', files);
    if (files.length === 0) throw new Error('源目录没有可打包文件: ' + srcDir);
    files.sort();
    const fd: fs.File = fs.openSync(outPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      const central: number[] = [];
      let offset: number = 0;
      let count: number = 0;
      for (const rel of files) {
        const p: string = srcDir + '/' + rel;
        const size: number = fs.statSync(p).size;
        const crc: number = zipFileCrc(p);
        const nameBytes: Uint8Array = zipUtf8(prefix + rel);
        const head: number[] = [];
        zipPush(head, zipU32(0x04034B50));
        zipPush(head, zipU16(20)); zipPush(head, zipU16(0x0800)); zipPush(head, zipU16(0)); zipPush(head, zipU16(0));
        zipPush(head, zipU16(0)); zipPush(head, zipU32(crc)); zipPush(head, zipU32(size)); zipPush(head, zipU32(size));
        zipPush(head, zipU16(nameBytes.length)); zipPush(head, zipU16(0));
        for (let i = 0; i < nameBytes.length; i++) head.push(nameBytes[i]);
        zipWriteBytes(fd.fd, head);
        zipWriteFileData(fd.fd, p);
        const rec: number[] = [];
        zipPush(rec, zipU32(0x02014B50)); zipPush(rec, zipU16(20)); zipPush(rec, zipU16(20)); zipPush(rec, zipU16(0x0800));
        zipPush(rec, zipU16(0)); zipPush(rec, zipU16(0)); zipPush(rec, zipU16(0)); zipPush(rec, zipU32(crc));
        zipPush(rec, zipU32(size)); zipPush(rec, zipU32(size)); zipPush(rec, zipU16(nameBytes.length));
        zipPush(rec, zipU16(0)); zipPush(rec, zipU16(0)); zipPush(rec, zipU16(0)); zipPush(rec, zipU16(0));
        zipPush(rec, zipU32(0)); zipPush(rec, zipU32(offset));
        for (let i = 0; i < nameBytes.length; i++) rec.push(nameBytes[i]);
        zipPush(central, rec);
        offset += 30 + nameBytes.length + size;
        count++;
      }
      const cdOffset: number = offset;
      zipWriteBytes(fd.fd, central);
      const end: number[] = [];
      zipPush(end, zipU32(0x06054B50)); zipPush(end, zipU16(0)); zipPush(end, zipU16(0));
      zipPush(end, zipU16(count)); zipPush(end, zipU16(count)); zipPush(end, zipU32(central.length));
      zipPush(end, zipU32(cdOffset)); zipPush(end, zipU16(0));
      zipWriteBytes(fd.fd, end);
      return count;
    } finally {
      fs.closeSync(fd.fd);
    }
  }

  private async writeMapZip(prefix: string, baseName: string, files: Map<string, Uint8Array>): Promise<string> {
    const ctx = this.ctx;
    if (ctx === null) return '';
    const tmp: string = this.workDir('saveconv');
    const stage: string = tmp + '/out';
    this.clearDir(stage);
    try { fs.mkdirSync(stage, true); } catch (e) { /* exists */ }
    let n: number = 0;
    const names: string[] = Array.from(files.keys());
    for (const k of names) {
      const v: Uint8Array | undefined = files.get(k);
      if (v === undefined) continue;
      const name: string = k.substring(k.lastIndexOf('/') + 1);
      const dst: string = stage + '/' + name;
      const ab: ArrayBuffer = new ArrayBuffer(v.length);
      new Uint8Array(ab).set(v);
      const f: fs.File = fs.openSync(dst, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try { fs.writeSync(f.fd, ab); } finally { fs.closeSync(f.fd); }
      n++;
    }
    if (n === 0) throw new Error('转换结果为空');
    const zipPath: string = tmp + '/' + baseName;
    let via: string = 'zlib';
    try {
      await zlib.compressFile(stage, zipPath, { level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION });
    } catch (e2) {
      via = 'store';
      try { fs.unlinkSync(zipPath); } catch (e3) { /* none */ }
      this.zipWriteStoreTree(stage, zipPath, prefix);
    }
    // zlib 打包时目录内容以 stage 为根，这里再按 prefix 包一层：重新写 stage2 更适合。
    try {
      const opt = new picker.DocumentSaveOptions();
      opt.newFileNames = [baseName];
      opt.fileSuffixChoices = ['存档压缩包|.zip'];
      const uris: string[] = await new picker.DocumentViewPicker(ctx).save(opt);
      if (uris.length > 0) {
        this.copyFileToUri(zipPath, uris[0]);
        try { fs.unlinkSync(zipPath); } catch (e4) { /* keep */ }
        return uris[0];
      }
    } catch (e5) { /* 保留沙箱文件 */ }
    return zipPath;
  }

  async identifySteamAccount(): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    this.saveMsg = '正在读取 Steam 存档...';
    try {
      this.saveConvertReady();
      const files = await this.pickZipMap();
      if (files === null) { this.saveMsg = '已取消'; return; }
      const id: string = SaveConvert.steamIdFromSave(files);
      if (id.length === 0) { this.saveMsg = '未能从该存档识别 Steam 账户'; return; }
      mhrise.setIni('steam_id', id);
      this.steamIdText = id;
      this.saveMsg = '已识别 Steam 账户: ' + id;
    } catch (e) {
      this.saveMsg = '识别失败: ' + this.err(e as Error);
    } finally {
      this.busy = false;
    }
  }

  async exportSteamSave(): Promise<void> {
    if (this.busy) return;
    if (this.cfgDir.length === 0) { this.saveMsg = '请先选择数据文件夹'; return; }
    this.busy = true;
    this.saveMsg = '正在转换为 Steam 存档...';
    try {
      this.saveConvertReady();
      const files = this.saveDirMap();
      if (files.size === 0) throw new Error('存档目录没有文件');
      let sid: string = '';
      try { sid = mhrise.getIni('steam_id'); } catch (e0) { sid = ''; }
      const out: Map<string, Uint8Array> = SaveConvert.switchToSteam(files, sid);
      // zlib 打包不支持 prefix：用自带的 store 写出（win64_save/ 前缀）
      const tmp: string = this.workDir('saveconv');
      const stage: string = tmp + '/out';
      this.clearDir(stage);
      try { fs.mkdirSync(stage, true); } catch (e1) { /* exists */ }
      const keys: string[] = Array.from(out.keys());
      for (const k of keys) {
        const v: Uint8Array | undefined = out.get(k);
        if (v === undefined) continue;
        const ab: ArrayBuffer = new ArrayBuffer(v.length);
        new Uint8Array(ab).set(v);
        const f: fs.File = fs.openSync(stage + '/' + k, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        try { fs.writeSync(f.fd, ab); } finally { fs.closeSync(f.fd); }
      }
      const zipName: string = 'MHRise-Steam-' + this.stampNow() + '.zip';
      const zipPath: string = tmp + '/' + zipName;
      this.zipWriteStoreTree(stage, zipPath, 'win64_save/');
      let where: string = zipPath;
      try {
        const opt = new picker.DocumentSaveOptions();
        opt.newFileNames = [zipName];
        opt.fileSuffixChoices = ['存档压缩包|.zip'];
        const ctxP = this.ctx;
        if (ctxP !== null) {
          const uris: string[] = await new picker.DocumentViewPicker(ctxP).save(opt);
          if (uris.length > 0) {
            this.copyFileToUri(zipPath, uris[0]);
            where = uris[0];
          }
        }
      } catch (e2) { /* 保留沙箱文件 */ }
      this.saveMsg = '已导出 Steam 存档' + (sid.length === 0 ? '（未识别账户，明文）' : '') + ': ' + where;
    } catch (e) {
      this.saveMsg = '导出失败: ' + this.err(e as Error);
    } finally {
      this.busy = false;
    }
  }

  async convertSaveZip(): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    this.saveMsg = '正在转换存档...';
    try {
      this.saveConvertReady();
      const files = await this.pickZipMap();
      if (files === null) { this.saveMsg = '已取消'; return; }
      const sid: string = SaveConvert.steamIdFromSave(files);
      let out: Map<string, Uint8Array>;
      let msg: string;
      if (sid.length > 0) {
        out = SaveConvert.steamToSwitch(files);
        msg = '已转换为 Switch 存档';
      } else {
        let sidCur: string = '';
        try { sidCur = mhrise.getIni('steam_id'); } catch (e0) { sidCur = ''; }
        out = SaveConvert.switchToSteam(files, sidCur);
        msg = '已转换为 Steam 存档' + (sidCur.length === 0 ? '（未识别账户，明文）' : '');
      }
      const tmp: string = this.workDir('saveconv');
      const stage: string = tmp + '/out';
      this.clearDir(stage);
      try { fs.mkdirSync(stage, true); } catch (e1) { /* exists */ }
      const keys: string[] = Array.from(out.keys());
      for (const k of keys) {
        const v: Uint8Array | undefined = out.get(k);
        if (v === undefined) continue;
        const ab: ArrayBuffer = new ArrayBuffer(v.length);
        new Uint8Array(ab).set(v);
        const f: fs.File = fs.openSync(stage + '/' + k, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        try { fs.writeSync(f.fd, ab); } finally { fs.closeSync(f.fd); }
      }
      const zipName: string = 'MHRise-converted-' + this.stampNow() + '.zip';
      const zipPath: string = tmp + '/' + zipName;
      this.zipWriteStoreTree(stage, zipPath, sid.length > 0 ? '' : 'win64_save/');
      let where: string = zipPath;
      try {
        const opt = new picker.DocumentSaveOptions();
        opt.newFileNames = [zipName];
        opt.fileSuffixChoices = ['存档压缩包|.zip'];
        const ctxP = this.ctx;
        if (ctxP !== null) {
          const uris: string[] = await new picker.DocumentViewPicker(ctxP).save(opt);
          if (uris.length > 0) {
            this.copyFileToUri(zipPath, uris[0]);
            where = uris[0];
          }
        }
      } catch (e2) { /* 保留沙箱文件 */ }
      this.saveMsg = msg + ': ' + where;
    } catch (e) {
      this.saveMsg = '转换失败: ' + this.err(e as Error);
    } finally {
      this.busy = false;
    }
  }

  // ---- 着色器包（对齐 Android SettingsMenu.shaderPack：runtime 程序读 <data>/rise_shaders.pack）----
  private shaderPackPath(): string {
    return this.cfgDir + '/rise_shaders.pack';
  }

  refreshShaderPack(): void {
    try {
      const p: string = this.shaderPackPath();
      let ok: boolean = false;
      try { ok = fs.statSync(p).isFile(); } catch (e0) { ok = false; }
      if (!ok) { this.shaderPackMsg = '尚无着色器包。可扫描当前游戏与 DLC 生成，或在下方导入。'; return; }
      const sz: number = fs.statSync(p).size;
      this.shaderPackMsg = '着色器包：' + (sz / 1048576).toFixed(1) + ' MB';
    } catch (e) { this.shaderPackMsg = '尚无着色器包。'; }
  }

  private isRspkFile(path: string): boolean {
    try {
      const head: Uint8Array = zipReadFile(path);
      if (head.length < 4) return false;
      return head[0] === 0x52 && head[1] === 0x53 && head[2] === 0x50 && head[3] === 0x4B;   // "RSPK"
    } catch (e) { return false; }
  }

  async importShaderPack(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null || this.busy) return;
    if (this.cfgDir.length === 0) { this.shaderPackMsg = '请先选择游戏数据目录'; return; }
    this.busy = true;
    this.shaderPackMsg = '正在导入着色器包...';
    try {
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FILE;
      opt.fileSuffixFilters = ['着色器包|.pack,.zip'];
      const uris: string[] = await new picker.DocumentViewPicker(ctx).select(opt);
      if (uris.length === 0) { this.shaderPackMsg = '已取消'; return; }
      const tmp: string = this.workDir('shaderpack');
      const picked: string = tmp + '/picked';
      this.copyUriToFile(uris[0], picked);
      let src: string = '';
      if (this.isRspkFile(picked)) {
        src = picked;
      } else {
        // .zip：解压后找 rise_shaders.pack / *.pack
        const dest: string = tmp + '/x';
        this.clearDir(dest);
        try { fs.mkdirSync(dest, true); } catch (e0) { /* exists */ }
        try { await zlib.decompressFile(picked, dest); }
        catch (e1) { this.clearDir(dest); try { fs.mkdirSync(dest, true); } catch (e2) { /* exists */ } zipExtractStore(picked, dest, false); }
        const names: string[] = [];
        this.listTree(dest, '', names);
        for (const n of names) {
          const base: string = n.substring(n.lastIndexOf('/') + 1);
          if (base === 'rise_shaders.pack' || base.toLowerCase().endsWith('.pack')) {
            const cand: string = dest + '/' + n;
            if (this.isRspkFile(cand)) { src = cand; break; }
          }
        }
      }
      if (src.length === 0) throw new Error('ZIP 里没有有效的 rise_shaders.pack');
      fs.copyFileSync(src, this.shaderPackPath());
      this.shaderPackMsg = '已导入着色器包，重启游戏后生效。';
    } catch (e) {
      this.shaderPackMsg = '导入失败: ' + this.err(e as Error);
    } finally {
      this.busy = false;
    }
  }

  async exportShaderPack(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null || this.busy) return;
    if (this.cfgDir.length === 0) { this.shaderPackMsg = '请先选择游戏数据目录'; return; }
    this.busy = true;
    try {
      if (!fs.statSync(this.shaderPackPath()).isFile()) { this.shaderPackMsg = '没有可导出的着色器包'; return; }
      const tmp: string = this.workDir('shaderpack');
      const stage: string = tmp + '/out';
      this.clearDir(stage);
      try { fs.mkdirSync(stage, true); } catch (e0) { /* exists */ }
      fs.copyFileSync(this.shaderPackPath(), stage + '/rise_shaders.pack');
      const zipName: string = 'MHRise-shaders-' + this.stampNow() + '.zip';
      const zipPath: string = tmp + '/' + zipName;
      let via: string = 'zlib';
      try { await zlib.compressFile(stage, zipPath, { level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION }); }
      catch (e1) { via = 'store'; try { fs.unlinkSync(zipPath); } catch (e2) { /* none */ } zipWriteStore(stage, zipPath); }
      let where: string = zipPath;
      try {
        const opt = new picker.DocumentSaveOptions();
        opt.newFileNames = [zipName];
        opt.fileSuffixChoices = ['着色器包|.zip'];
        const uris: string[] = await new picker.DocumentViewPicker(ctx).save(opt);
        if (uris.length > 0) { this.copyFileToUri(zipPath, uris[0]); where = uris[0]; }
      } catch (e3) { /* 保留沙箱文件 */ }
      this.shaderPackMsg = '已导出着色器包（' + via + '）: ' + where;
    } catch (e) {
      this.shaderPackMsg = '导出失败: ' + this.err(e as Error);
    } finally {
      this.busy = false;
    }
  }

  clearShaderCache(): void {
    let removed: number = 0;
    const dirs: string[] = [this.cfgDir + '/shader_cache', this.cfgDir];
    const names: string[] = ['spirv.bin', 'pipelines_estado.bin', 'pipelines_recent.bin'];
    for (const d of dirs) {
      for (const n of names) {
        const p: string = d + '/' + n;
        try { if (fs.statSync(p).isFile()) { fs.unlinkSync(p); removed++; } } catch (e) { /* none */ }
      }
    }
    this.shaderPackMsg = removed > 0 ? ('已清除 SPIR-V 缓存 ' + removed + ' 个文件，重启后生效。') : '没有可清除的缓存。';
  }

  removeShaderPack(): void {
    let removed: number = 0;
    const targets: string[] = [this.shaderPackPath(), this.cfgDir + '/spirv_warm.done'];
    for (const t of targets) {
      try { if (fs.statSync(t).isFile()) { fs.unlinkSync(t); removed++; } } catch (e) { /* none */ }
    }
    this.shaderPackMsg = removed > 0 ? '已移除着色器包与预热标记。' : '没有可移除的着色器包。';
  }

  // ---- 自定义任务 QuestPacks（对齐 Android QuestPacks.java：<data>/quests/<包>/...）----
  private questsDir(): string {
    return this.cfgDir + '/quests';
  }

  private qCleanName(raw: string): string {
    let out: string = '';
    let inTag: boolean = false;
    for (let i = 0; i < raw.length; i++) {
      const ch: string = raw.charAt(i);
      if (ch === '<') { inTag = true; continue; }
      if (ch === '>') { inTag = false; continue; }
      if (!inTag) out += ch;
    }
    return out.trim();
  }

  private qJsonKind(j: Record<string, Object>): number {
    const hasId: boolean = j['QuestID'] !== undefined;
    const hasBody: boolean = j['QuestData'] !== undefined || j['QuestText'] !== undefined;
    if (hasId && hasBody) return 1;
    const st = j['Setters'];
    if (j['Map'] !== undefined && st !== undefined && Array.isArray(st)) return 2;
    return 0;
  }

  private qQuestName(j: Record<string, Object>, id: number): string {
    try {
      const text = j['QuestText'];
      if (text !== undefined && text !== null) {
        const t = text as Record<string, Object>;
        const info = t['QuestInfo'];
        if (info !== undefined && info !== null && Array.isArray(info)) {
          const arr = info as Object[];
          let any: string = '';
          for (let i = 0; i < arr.length; i++) {
            const o = arr[i] as Record<string, Object>;
            const nm = o['Name'];
            const lang = o['Language'];
            if (nm === undefined || nm === null) continue;
            const n: string = this.qCleanName(String(nm));
            if (n.length === 0) continue;
            if (lang !== undefined && String(lang).toLowerCase() === 'eng') return n;
            if (any.length === 0) any = n;
          }
          if (any.length > 0) return any;
        }
      }
    } catch (e) { /* ignore */ }
    return 'Quest ' + id;
  }

  refreshQuests(): void {
    try {
      const list: QuestPackInfo[] = [];
      const root: string = this.questsDir();
      let dirs: string[] = [];
      try { dirs = fs.listFileSync(root); } catch (e) { dirs = []; }
      for (const d of dirs) {
        const p: string = root + '/' + d;
        let isDir: boolean = false;
        try { isDir = fs.statSync(p).isDirectory(); } catch (e0) { isDir = false; }
        if (!isDir || d.startsWith('.')) continue;
        const on: boolean = !d.startsWith('#');
        const name: string = on ? d : d.substring(1);
        const quests: QuestInfo[] = [];
        let spawns: number = 0;
        try {
          const sp: string = p + '/spawn/stage';
          for (const sf of fs.listFileSync(sp)) {
            if (sf.toLowerCase().endsWith('.json')) spawns++;
          }
        } catch (e1) { /* none */ }
        let files: string[] = [];
        try { files = fs.listFileSync(p); } catch (e2) { files = []; }
        for (const f of files) {
          const fp: string = p + '/' + f;
          let isFile: boolean = false;
          try { isFile = fs.statSync(fp).isFile(); } catch (e3) { isFile = false; }
          if (!isFile) continue;
          const low: string = f.toLowerCase();
          let qon: boolean = false;
          if (low.endsWith('.json')) qon = true;
          else if (low.endsWith('.json.off')) qon = false;
          else continue;
          try {
            const j = JSON.parse(fs.readTextSync(fp)) as Record<string, Object>;
            if (this.qJsonKind(j) !== 1) continue;
            const idv = j['QuestID'];
            const id: number = idv === undefined || idv === null ? 0 : Number(idv);
            quests.push({ file: f, id: id, name: this.qQuestName(j, id), on: qon });
          } catch (e4) { /* skip bad json */ }
        }
        quests.sort((a: QuestInfo, b: QuestInfo) => a.id - b.id);
        list.push({ dir: d, name: name, on: on, quests: quests, spawns: spawns });
      }
      list.sort((a: QuestPackInfo, b: QuestPackInfo) => a.name.toLowerCase() < b.name.toLowerCase() ? -1 : 1);
      this.questPacks = list;
    } catch (e) { this.questPacks = []; }
  }

  questTogglePack(dirName: string): void {
    const root: string = this.questsDir();
    const onNow: boolean = !dirName.startsWith('#');
    const base: string = onNow ? dirName : dirName.substring(1);
    const dstName: string = onNow ? ('#' + base) : base;
    try {
      fs.renameSync(root + '/' + dirName, root + '/' + dstName);
    } catch (e) { this.questMsg = '无法重命名 ' + base; }
    this.refreshQuests();
  }

  questToggleQuest(packDir: string, file: string): void {
    const root: string = this.questsDir() + '/' + packDir;
    const isOff: boolean = file.toLowerCase().endsWith('.off');
    const dstName: string = isOff ? file.substring(0, file.length - 4) : (file + '.off');
    try {
      fs.renameSync(root + '/' + file, root + '/' + dstName);
    } catch (e) { this.questMsg = '无法重命名 ' + file; }
    this.refreshQuests();
  }

  private removeTree(path: string): void {
    let isDir: boolean = false;
    try { isDir = fs.statSync(path).isDirectory(); } catch (e) { return; }
    if (isDir) {
      let kids: string[] = [];
      try { kids = fs.listFileSync(path); } catch (e0) { kids = []; }
      for (const k of kids) this.removeTree(path + '/' + k);
      try { fs.rmdirSync(path); } catch (e1) { /* ignore */ }
    } else {
      try { fs.unlinkSync(path); } catch (e2) { /* ignore */ }
    }
  }

  questDeletePack(name: string): void {
    try {
      const root: string = this.questsDir();
      for (const d of fs.listFileSync(root)) {
        const base: string = d.startsWith('#') ? d.substring(1) : d;
        if (base === name) this.removeTree(root + '/' + d);
      }
      this.questMsg = '已移除任务包 ' + name;
    } catch (e) { this.questMsg = '移除失败'; }
    this.refreshQuests();
  }

  async importQuestZip(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null || this.busy) return;
    if (this.cfgDir.length === 0) { this.questMsg = '请先选择游戏数据目录'; return; }
    this.busy = true;
    this.questMsg = '正在导入任务包...';
    try {
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FILE;
      opt.fileSuffixFilters = ['任务包 ZIP|.zip'];
      const uris: string[] = await new picker.DocumentViewPicker(ctx).select(opt);
      if (uris.length === 0) { this.questMsg = '已取消'; return; }
      const tmp: string = this.workDir('quests');
      const zip: string = tmp + '/in.zip';
      const dest: string = tmp + '/x';
      this.copyUriToFile(uris[0], zip);
      this.clearDir(dest);
      try { fs.mkdirSync(dest, true); } catch (e0) { /* exists */ }
      try { await zlib.decompressFile(zip, dest); }
      catch (e1) { this.clearDir(dest); try { fs.mkdirSync(dest, true); } catch (e2) { /* exists */ } zipExtractStore(zip, dest, false); }
      let pack: string = 'quests-' + this.stampNow();
      try {
        const p: string = new fileUri.FileUri(uris[0]).path;
        let b: string = p.split('\\').join('/');
        b = b.substring(b.lastIndexOf('/') + 1);
        if (b.toLowerCase().endsWith('.zip')) b = b.substring(0, b.length - 4);
        if (b.length > 0) pack = b;
      } catch (e3) { /* keep default */ }
      const target: string = this.questsDir() + '/' + pack;
      let created: number = 0;
      const files: string[] = [];
      this.listTree(dest, '', files);
      for (const rel of files) {
        const low: string = rel.toLowerCase();
        if (!low.endsWith('.json')) continue;
        try {
          const fp: string = dest + '/' + rel;
          const j = JSON.parse(fs.readTextSync(fp)) as Record<string, Object>;
          const kind: number = this.qJsonKind(j);
          const baseName: string = rel.substring(rel.lastIndexOf('/') + 1);
          let outPath: string = '';
          if (kind === 1) outPath = target + '/' + baseName;
          else if (kind === 2) outPath = target + '/spawn/stage/' + baseName;
          else if (baseName === 'quest_icon_mappings.json') outPath = target + '/data/' + baseName;
          else continue;
          const nd: string = outPath.substring(0, outPath.lastIndexOf('/'));
          try { fs.mkdirSync(nd, true); } catch (e4) { /* exists */ }
          fs.copyFileSync(fp, outPath);
          created++;
        } catch (e5) { /* skip bad */ }
      }
      if (created === 0) throw new Error('ZIP 中没有可识别的任务 JSON');
      this.questMsg = '已导入任务包 ' + pack + '（' + created + ' 个文件）';
      this.refreshQuests();
    } catch (e) {
      this.questMsg = '导入失败: ' + this.err(e as Error);
    } finally {
      this.busy = false;
    }
  }

  private flagOn(key: string): boolean {
    for (const f of this.flagItems) {
      if (f.key === key) return f.on;
    }
    return false;
  }

  // 问题报告（对齐 Android BugReport.save：把数据目录的 log/ini/抓帧 打包成 zip）。
  async saveBugReport(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null || this.busy) return;
    this.busy = true;
    this.debugMsg = '正在打包报告...';
    try {
      const tmp: string = this.workDir('bugreport');
      const stage: string = tmp + '/r';
      this.clearDir(stage);
      try { fs.mkdirSync(stage, true); } catch (e0) { /* exists */ }
      let n: number = 0;
      const names: string[] = ['log.txt', 'mhr.ini', 'game_settings.txt', 'rutas.txt', 'integer_textures.txt', 'log_prev.txt'];
      for (const nm of names) {
        const src: string = this.cfgDir + '/' + nm;
        try {
          if (fs.statSync(src).isFile()) { fs.copyFileSync(src, stage + '/' + nm); n++; }
        } catch (e1) { /* none */ }
      }
      // 捕获帧：常见位置（数据目录 / 抓帧目录）若有则一并带上
      const dumpDirs: string[] = [this.cfgDir + '/volcados', this.cfgDir];
      for (const dd of dumpDirs) {
        try {
          for (const f of fs.listFileSync(dd)) {
            if (f.indexOf('volcado') >= 0 || f.indexOf('frame') >= 0) {
              const fp: string = dd + '/' + f;
              try { if (fs.statSync(fp).isFile()) { fs.copyFileSync(fp, stage + '/' + f); n++; } } catch (e2) { /* skip */ }
            }
          }
        } catch (e3) { /* none */ }
      }
      if (n === 0) throw new Error('没有可打包的日志或设置');
      const zipName: string = 'mhrise-report-' + this.stampNow() + '.zip';
      const zipPath: string = tmp + '/' + zipName;
      let via: string = 'zlib';
      try { await zlib.compressFile(stage, zipPath, { level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION }); }
      catch (e4) { via = 'store'; try { fs.unlinkSync(zipPath); } catch (e5) { /* none */ } zipWriteStore(stage, zipPath); }
      let where: string = zipPath;
      try {
        const opt = new picker.DocumentSaveOptions();
        opt.newFileNames = ['mhrise-report.zip'];
        opt.fileSuffixChoices = ['报告压缩包|.zip'];
        const uris: string[] = await new picker.DocumentViewPicker(ctx).save(opt);
        if (uris.length > 0) { this.copyFileToUri(zipPath, uris[0]); where = uris[0]; }
      } catch (e6) { /* keep */ }
      this.debugMsg = '报告已保存（' + via + '）: ' + where;
    } catch (e) {
      this.debugMsg = '保存报告失败: ' + this.err(e as Error);
    } finally {
      this.busy = false;
    }
  }

  // ---- HUD 调整（hud_adjustment / RiseHudEditor）：hudPosition NAPI 只推 dx/dy 相对默认 ------------
  private loadHudAdjust(): void {
    const arr: number[] = new Array<number>(14).fill(0);
    let raw: string = '';
    // Read <cfgDir>/mhr.ini directly: mhrise.getIni() resolves the runtime's data dir, which is not set yet on a
    // fresh app launch when doEnterGame() runs, so it used to return "" and the saved position was replaced by
    // the default every time the game was reopened.
    try {
      if (this.cfgDir.length > 0) {
        const text: string = fs.readTextSync(this.cfgDir + '/mhr.ini');
        const lines: string[] = text.split('\n');
        for (const line of lines) {
          const t: string = line.trim();
          if (t.indexOf('hud_adjust') === 0) {
            const eq: number = t.indexOf('=');
            if (eq > 0) { raw = t.substring(eq + 1).trim(); break; }
          }
        }
      }
    } catch (e0) { /* no file yet */ }
    if (raw.length === 0) {
      try { raw = mhrise.getIni('hud_adjust'); } catch (e1) { raw = ''; }
    }
    if (raw.length > 0) {
      const parts: string[] = raw.split(',');
      for (let i = 0; i < 14 && i < parts.length; i++) {
        const n: number = Number(parts[i]);
        arr[i] = Number.isNaN(n) ? 0 : n;
      }
    } else {
      // 默认把游戏原生道具栏（HUD part 1）移到屏幕靠中间的位置：左移 0.25、上移 0.14（屏幕归一化偏移）。
      arr[2] = -0.25;
      arr[3] = -0.14;
    }
    this.hudPartPos = arr;
    this.publishHudAdjust();
  }

  private loadQuickQuest(): void {
    this.quickQuestOn = false;
    this.quickQuestDone = false;
    this.quickQuestNext = 0;
    try {
      if (this.cfgDir.length === 0) return;
      const text: string = fs.readTextSync(this.cfgDir + '/mhr.ini');
      for (const line of text.split('\n')) {
        const t: string = line.trim();
        if (t.indexOf('quick_quest') === 0) {
          const eq: number = t.indexOf('=');
          if (eq > 0) {
            const v: string = t.substring(eq + 1).trim();
            this.quickQuestOn = v.length > 0 && v !== '0' && v !== 'off' && v !== 'false';
          }
          break;
        }
      }
    } catch (e) { /* no ini yet */ }
  }

  private publishHudAdjust(): void {
    for (let i = 0; i < HUD_PARTS.length; i++) {
      const dx: number = this.hudPartPos[i * 2] || 0;
      const dy: number = this.hudPartPos[i * 2 + 1] || 0;
      try { mhrise.hudPosition(i, dx, dy); } catch (e) { /* ignore */ }
    }
  }

  private saveHudAdjust(): void {
    try { this.setIniValue('hud_adjust', this.hudPartPos.join(',')); } catch (e) { /* ignore */ }
    this.publishHudAdjust();
  }

  private moveHudPart(hp: HudPartDef, sx: number, sy: number): void {
    const step: number = 0.01;
    const i: number = hp.idx * 2;
    this.hudPartPos[i] = Math.max(-1, Math.min(1, (this.hudPartPos[i] || 0) + sx * step));
    this.hudPartPos[i + 1] = Math.max(-1, Math.min(1, (this.hudPartPos[i + 1] || 0) + sy * step));
    this.hudPartPos = this.hudPartPos.slice();
    this.publishHudAdjust();
    this.saveHudAdjust();
  }

  private resetHudPart(hp: HudPartDef): void {
    const i: number = hp.idx * 2;
    this.hudPartPos[i] = 0; this.hudPartPos[i + 1] = 0;
    this.hudPartPos = this.hudPartPos.slice();
    this.publishHudAdjust();
    this.saveHudAdjust();
  }

  // 复制 port 文件（对齐 Android SetupActivity.copyPortFiles）：把旧数据目录的存档/配置搬到新数据目录。
  private async askPortSource(): Promise<void> {
    const ctx = this.ctx;
    if (ctx === null || this.busy) return;
    this.busy = true;
    this.portMsg = '正在选择旧数据目录...';
    try {
      const opt = new picker.DocumentSelectOptions();
      opt.maxSelectNumber = 1;
      opt.selectMode = picker.DocumentSelectMode.FOLDER;
      const uris: string[] = await new picker.DocumentViewPicker(ctx).select(opt);
      if (uris.length === 0) { this.portMsg = '已取消'; return; }
      let src: string = '';
      try { src = new fileUri.FileUri(uris[0]).path; } catch (e0) { src = ''; }
      if (src.length === 0) { this.portMsg = '无法解析选中目录'; return; }
      const n: number = this.copyPortFiles(src, this.cfgDir);
      if (n === -1) this.portMsg = '复制失败：无法读取源目录';
      else if (n === -2) this.portMsg = '已使用这里的现有存档：' + this.cfgDir;
      else if (n === 0) this.portMsg = '源目录没有可复制的文件';
      else this.portMsg = '存档和设置已复制（' + n + ' 项）。原文件仍位于 ' + src;
      this.loadSaves();
    } catch (e) {
      this.portMsg = '复制失败: ' + this.err(e as Error);
    } finally {
      this.busy = false;
    }
  }

  private copyPortFiles(from: string, to: string): number {
    if (from.length === 0 || to.length === 0 || from === to) return -1;
    try { if (fs.statSync(to + '/save').isDirectory()) return -2; } catch (e0) { /* no save yet */ }
    let copied: number = 0;
    const skip: string[] = ['rutas.txt', 'rutas.txt.tmp', 'elegir_carpeta'];
    let names: string[] = [];
    try { names = fs.listFileSync(from); } catch (e) { return -1; }
    for (const n of names) {
      if (skip.indexOf(n) >= 0) continue;
      const src: string = from + '/' + n;
      // 跳过游戏目录本身（避免把 romfs 之类搬进来）
      if (src === this.gameDir || this.gameDir.startsWith(src + '/')) continue;
      try {
        this.copyTreeInto(src, to + '/' + n);
        copied++;
      } catch (e1) { /* skip */ }
    }
    return copied;
  }

  private copyTreeInto(src: string, dst: string): void {
    let isDir: boolean = false;
    try { isDir = fs.statSync(src).isDirectory(); } catch (e) { return; }
    if (isDir) {
      try { fs.mkdirSync(dst, true); } catch (e0) { /* exists */ }
      let kids: string[] = [];
      try { kids = fs.listFileSync(src); } catch (e1) { kids = []; }
      for (const k of kids) this.copyTreeInto(src + '/' + k, dst + '/' + k);
    } else {
      const parent: string = dst.substring(0, dst.lastIndexOf('/'));
      if (parent.length > 0) { try { fs.mkdirSync(parent, true); } catch (e2) { /* exists */ } }
      fs.copyFileSync(src, dst);
    }
  }

  // PC 资源移植部件的自检（PAK 哈希/索引、RSZ CRC 改写），返回空串表示通过。
  pakRszSelfTest(): string {
    const fail = (m: string): string => '[pak/rsz selfTest] ' + m;
    // 1) hash: 大小写不敏感，且 high/low 两半都非零
    const h1: number = pakHash('natives/stm/character/player/pl001.pfb');
    const h2: number = pakHash('NATIVES/STM/CHARACTER/PLAYER/PL001.PFB');
    if (h1 !== h2) return fail('hash is case sensitive');
    if (Math.floor(h1 / 0x100000000) === 0) return fail('hash high word empty');
    // 2) build a one-entry PAK in memory and read it back
    const payload: Uint8Array = new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8]);
    const key: number = pakHash('natives/stm/test.dat');
    const pak: Uint8Array = new Uint8Array(16 + 48 + payload.length);
    const put32 = (at: number, v: number): void => {
      pak[at] = v & 0xff; pak[at + 1] = (v >>> 8) & 0xff;
      pak[at + 2] = (v >>> 16) & 0xff; pak[at + 3] = (v >>> 24) & 0xff;
    };
    const putKey = (at: number, v: number): void => {
      put32(at, v % 0x100000000);
      put32(at + 4, Math.floor(v / 0x100000000));
    };
    put32(0, 0x414b504b); put32(4, 4); put32(8, 1); put32(12, 0);
    putKey(16, key);
    putKey(24, 16 + 48);            // offset
    putKey(32, payload.length);     // packed
    putKey(40, payload.length);     // size
    putKey(48, 0);                  // flags: stored
    pak.set(payload, 16 + 48);
    let index: Map<number, PakEntry>;
    try { index = RisePak.entries('selftest.pak', pak, 4096); }
    catch (e) { return fail('entries threw: ' + (e as Error).message); }
    if (index.size !== 1) return fail('expected 1 entry, got ' + index.size);
    const entry: PakEntry | undefined = index.get(key);
    if (entry === undefined) return fail('hash round trip failed');
    let data: Uint8Array;
    try { data = RisePak.decompress(entry, pak); }
    catch (e2) { return fail('decompress threw: ' + (e2 as Error).message); }
    if (data.length !== payload.length || data[0] !== 1 || data[7] !== 8) return fail('payload mismatch');
    // 3) RSZ: rewrite a type's CRC and count the change
    const rsz: Uint8Array = new Uint8Array(48 + 8 * 2);
    const rs = (at: number, v: number): void => {
      rsz[at] = v & 0xff; rsz[at + 1] = (v >>> 8) & 0xff;
      rsz[at + 2] = (v >>> 16) & 0xff; rsz[at + 3] = (v >>> 24) & 0xff;
    };
    rs(0, 0x005a5352); rs(4, 1); rs(12, 2);      // magic, version 1, count 2
    rs(24, 48); rs(32, 48 + 16);                 // instances, payload
    rs(48, 0x1111); rs(52, 0xAAAA);              // type 0x1111 with CRC 0xAAAA
    rs(56, 0x2222); rs(60, 0xBBBB);              // type 0x2222 with CRC 0xBBBB
    const known: Map<number, number> = new Map<number, number>();
    RiseRsz.collect(rsz, known);
    if (known.size !== 2) return fail('collect found ' + known.size + ' types');
    known.set(0x1111, 0xCCCC);
    const changed: number = RiseRsz.update(rsz, known);
    if (changed !== 1) return fail('update changed ' + changed + ', expected 1');
    if (rsz[52] !== 0xCC || rsz[53] !== 0xCC) return fail('CRC not written');
    if (rsz[60] !== 0xBB) return fail('unrelated CRC was touched');
    // 4) patch slot numbering: name() zero-pads, reserve() collects, nextSlot() skips taken
    if (ModPakSlots.slotName(1) !== 're_chunk_000.pak.patch_001.pak') return fail('name(1) padded wrong');
    if (ModPakSlots.slotName(999) !== 're_chunk_000.pak.patch_999.pak') return fail('name(999) wrong');
    let threw: boolean = false;
    try { ModPakSlots.slotName(1000); } catch (e) { threw = true; }
    if (!threw) return fail('name(1000) should refuse');
    const taken: Set<number> = new Set<number>();
    taken.add(1); taken.add(2); taken.add(4);
    let next: number = 1;
    taken.forEach((n: number) => { if (n >= next) next = n + 1; });
    while (taken.has(next)) next++;
    if (next !== 5) return fail('next free slot ' + next + ', expected 5');
    return '';
  }

  restoreBackup(name: string): void {
    if (this.restoreArmed !== 'bak:' + name) { this.restoreArmed = 'bak:' + name; return; }
    this.restoreArmed = '';
    try {
      for (const n of fs.listFileSync(this.backupRoot() + '/' + name)) {
        fs.copyFileSync(this.backupRoot() + '/' + name + '/' + n, this.saveDir() + '/' + n);
      }
    } catch (e) { /* ignore */ }
  }

  deleteBackup(name: string): void {
    if (this.restoreArmed !== 'del:' + name) { this.restoreArmed = 'del:' + name; return; }
    this.restoreArmed = '';
    try { fs.rmdirSync(this.backupRoot() + '/' + name); this.loadSaves(); } catch (e) { /* ignore */ }
  }

  private groupItems(group: string): FlagItem[] {
    const out: FlagItem[] = [];
    for (const f of this.flagItems) {
      if (f.group === group) out.push(f);
    }
    return out;
  }


  private launcherReadyText(): string {
    if (this.gameDir.length === 0) return '选择包含 exefs/ 与 romfs/ 的游戏文件夹，然后指定数据文件夹。';
    if (this.cfgDir.length === 0) return '游戏文件已选择，请指定存放存档与配置的数据文件夹。';
    if (this.gameDirStatus.indexOf('\u2714') === 0) return '已就绪，可进入游戏。';
    return '请检查下方标记的项目。';
  }

  private gameDirStatusColor(): string {
    if (this.gameDirStatus.length === 0) return '#B8A888';
    return this.gameDirStatus.indexOf('\u2714') === 0 ? '#9CD38A' : '#FF9678';
  }

  private padRightText(s: string, width: number): string {
    let out: string = s;
    while (out.length < width) out += ' ';
    return out;
  }

  // 安卓 EXAMPLE FOLDER 段的鸿蒙版：树形摘要来自 scanGameDir 的 exefs/romfs/aoc 统计。
  private folderTreeText(): string {
    const exefs: string = this.hasNpdm ? '(main, main.npdm)' : '(main)';
    return '游戏文件夹/\n' +
      '├─ ' + this.padRightText('exefs/', 16) + (this.gameDir.length > 0 ? exefs : '(未选择)') + '\n' +
      '├─ ' + this.padRightText('romfs/', 16) + '(' + this.romfsItemCount + ' 项)\n' +
      '└─ ' + this.padRightText('aoc/', 16) + '(' + this.aocItemCount + ' 个 DLC)';
  }

  @Builder
  Launcher() {
    // 对齐安卓 SetupActivity.showResult：标题 20sp GOLD、状态 14sp GOLD、按钮高 46dp/15sp、
    // 左右 padding 28dp（14*2）、面板 ROW #2C1614 / PANEL #1A0C09、青铜边 #C49646。
    Column() {
      // 标题区
      Column() {
        Text('怪物猎人崛起 鸿蒙移植').fontSize(20).fontWeight(FontWeight.Bold).fontColor(C_GOLD)
        Text(this.launcherReadyText())
          .fontSize(12).fontColor('#F0E4C8').opacity(0.85).margin({ top: 3 })
      }
      .width('100%')
      .padding({ left: 28, right: 28, top: 12, bottom: 6 })
      .alignItems(HorizontalAlign.Start)

      Scroll() {
        Column() {
          // 安卓 columns()：左 GAME FILES / 右 DATA FOLDER
          Row({ space: 10 }) {
            Column() {
              Text('GAME FILES').fontSize(11).fontWeight(FontWeight.Bold).fontColor(C_GOLD).letterSpacing(1)
              Text('游戏文件 · 选择包含 exefs/ 与 romfs/ 的提取目录')
                .fontSize(10).fontColor('#B8A888').margin({ top: 1, bottom: 6 })
              Text('Game folder: ' + (this.gameDir.length > 0 ? this.gameDir : '尚未选择'))
                .fontSize(12).fontColor(C_GOLD).maxLines(2).width('100%')
              Text('游戏版本: ' + (this.gameVersionText.length > 0 ? this.gameVersionText : '未识别'))
                .fontSize(11).fontColor(C_GOLD).margin({ top: 4 })
              Text(this.exefsMainMb.length > 0 ? 'ExeFS main: ' + this.exefsMainMb : 'ExeFS main: 未找到')
                .fontSize(10).fontColor('#B8A888').margin({ top: 2 })
              Text(this.gameDirStatus.length > 0 ? this.gameDirStatus : '尚未扫描游戏目录')
                .fontSize(11).fontColor(this.gameDirStatusColor()).margin({ top: 4 })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            .padding(10)
            .backgroundColor('#FF2C1614')
            .borderRadius(2)
            .borderWidth(1)
            .borderColor('#C49646')

            Column() {
              Text('DATA FOLDER').fontSize(11).fontWeight(FontWeight.Bold).fontColor(C_GOLD).letterSpacing(1)
              Text('数据文件夹 · 存放存档、配置与着色器缓存')
                .fontSize(10).fontColor('#B8A888').margin({ top: 1, bottom: 6 })
              Text('Data folder: ' + (this.cfgDir.length > 0 ? this.cfgDir : '尚未选择'))
                .fontSize(12).fontColor(C_GOLD).maxLines(2).width('100%')
              Text(this.cfgDir.length > 0 ? '\u2714 已选择数据文件夹' : '\u2718 请选择数据文件夹')
                .fontSize(11).fontColor(this.cfgDir.length > 0 ? '#9CD38A' : '#FF9678').margin({ top: 4 })
              Text('存档 / 配置 / 着色器缓存')
                .fontSize(10).fontColor('#B8A888').margin({ top: 2 })
              Text('着色器: ' + (this.shaderCacheInfo.length > 0 ? this.shaderCacheInfo : '暂无记录'))
                .fontSize(10).fontColor('#B8A888').margin({ top: 2 })
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
            .padding(10)
            .backgroundColor('#FF2C1614')
            .borderRadius(2)
            .borderWidth(1)
            .borderColor('#C49646')
          }
          .width('100%')

          // 安卓 EXAMPLE FOLDER：等宽小字树形摘要
          Column() {
            Text('EXAMPLE FOLDER · 游戏文件夹').fontSize(11).fontWeight(FontWeight.Bold).fontColor(C_GOLD)
            Text(this.folderTreeText())
              .fontSize(11)
              .fontFamily('monospace')
              .fontColor('#C49646')
              .lineHeight(17)
              .width('100%')
              .margin({ top: 5 })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding(10)
          .margin({ top: 10 })
          .backgroundColor('#FF1A0C09')
          .borderRadius(2)
          .borderWidth(1)
          .borderColor('#C49646')
        }
        .width('100%')
        .padding({ left: 28, right: 28 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .align(Alignment.Top)

      // 安卓 say()：状态行 14sp GOLD
      Text(this.status.length > 0 ? this.status : '准备就绪')
        .fontSize(14).fontColor(C_GOLD).maxLines(2).width('100%')
        .textAlign(TextAlign.Center)
        .padding({ left: 28, right: 28, top: 4, bottom: 2 })

      // 安卓 action()：高 46dp、15sp、主按钮粗体金框、次按钮 CREAM
      Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Center }) {
        Button('选择游戏文件夹').fontSize(15).fontWeight(FontWeight.Bold).height(46).fontColor(C_GOLD)
          .backgroundColor('#FF1A0C09').borderWidth(2).borderColor(C_GOLD).borderRadius(2)
          .margin({ left: 5, right: 5, top: 5 })
          .onClick(() => { this.pick(true); })
        Button('选择数据文件夹').fontSize(15).height(46).fontColor('#F0E4C8')
          .backgroundColor('#FF1A0C09').borderWidth(1).borderColor('#C49646').borderRadius(2)
          .margin({ left: 5, right: 5, top: 5 })
          .onClick(() => { this.pick(false); })
        if (this.cfgDir.length > 0) {
          Button('从旧数据目录复制存档与设置').fontSize(13).height(38).fontColor('#F0E4C8')
            .width('100%').height(38).backgroundColor('#FF2C1614')
            .borderRadius(2).borderWidth(1).borderColor('#C49646').margin({ top: 6 })
            .onClick(() => { this.askPortSource(); })
          if (this.portMsg.length > 0) {
            Text(this.portMsg).fontSize(11).fontColor('#E2B65C').width('100%')
          }
        }
        Button('准备游戏着色器').fontSize(15).height(46).fontColor('#F0E4C8')
          .backgroundColor('#FF1A0C09').borderWidth(1).borderColor('#C49646').borderRadius(2)
          .margin({ left: 5, right: 5, top: 5 })
          .onClick(() => { this.openShaderDlg(); })
        Button('进入游戏').fontSize(15).fontWeight(FontWeight.Bold).height(46).fontColor(C_GOLD)
          .backgroundColor('#FF1A0C09').borderWidth(2).borderColor(C_GOLD).borderRadius(2)
          .margin({ left: 5, right: 5, top: 5 })
          .onClick(() => { this.enterGame(); })
        Button('退出').fontSize(15).height(46).fontColor('#F0E4C8')
          .backgroundColor('#FF1A0C09').borderWidth(1).borderColor('#C49646').borderRadius(2)
          .margin({ left: 5, right: 5, top: 5 })
          .onClick(() => {
            try { mhrise.stopRuntime(); } catch (e) { /* ignore */ }
            const c: common.UIAbilityContext | null = this.ctx;
            if (c !== null) {
              c.terminateSelf().then(() => { /* closing */ }).catch((e: Error) => { /* ignore */ });
            }
          })
      }
      .width('100%')
      .padding({ left: 28, right: 28, top: 2, bottom: 10 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#FF26120E')
  }

  private shaderBusy(): boolean {
    return this.shaderPhase === 'index' || this.shaderPhase === 'scan' || this.shaderPhase === 'commit';
  }

  private shaderStatusText(): string {
    if (this.shaderPhase === 'index') return '正在读取游戏索引…';
    if (this.shaderPhase === 'scan') {
      return this.shaderTotalRows > 0
        ? ('正在扫描：' + this.shaderPct + '%（' + this.shaderRows + ' / ' + this.shaderTotalRows + '）')
        : '正在扫描…';
    }
    if (this.shaderPhase === 'commit') return '正在保存着色器包…';
    if (this.shaderPhase === 'done') {
      let s: string = '着色器包已生成：' + this.shaderCount + ' 个变体（含 ' + this.shaderComputes + ' 个计算着色器）';
      if (this.shaderSkipped > 0) s += '；已跳过不可读条目或 DLC：' + this.shaderSkipped;
      return s + '。下次启动时预热。';
    }
    if (this.shaderPhase === 'failed') {
      return '生成失败：' + (this.shaderErr.length > 0 ? this.shaderErr : '未知错误');
    }
    if (this.shaderPhase === 'cancelled') return '已取消生成。';
    if (this.shaderPhase === 'ready') return this.shaderPackSummary;
    return '扫描当前游戏 RomFS 与 DLC 生成着色器包；中断后可续做，成功后替换着色器包，已编译缓存保留。';
  }

  // 着色器准备对话框（对齐安卓 ShaderPackBuildDialog：真的扫描游戏 PAK 生成着色器包）
  @Builder
  ShaderDialog() {
    Column({ space: 10 }) {
      Text('准备游戏着色器').fontSize(16).fontWeight(FontWeight.Bold).fontColor('#E2B65C')
      Text(this.shaderStatusText())
        .fontSize(11).fontColor('#C49646').width('100%')
      if (this.shaderBusy()) {
        Progress({ value: this.shaderPct, total: 100, type: ProgressType.Linear })
          .width('100%')
          .color('#C49646')
        Text('着色器缓存: ' + (this.shaderCacheInfo.length > 0 ? this.shaderCacheInfo : '暂无，游玩时自动记录'))
          .fontSize(10).opacity(0.8).fontColor('#F0E4C8').width('100%')
        Row({ space: 10 }) {
          Button(this.shaderAuto ? '跳过并启动' : '取消').fontSize(12).height(36).backgroundColor('#FF2C1614').fontColor('#F0E4C8').borderWidth(1).borderColor('#C49646')
            .onClick(() => { this.cancelShaderDlg(); })
        }
      } else if (this.shaderPhase === 'done' || this.shaderPhase === 'ready') {
        Row({ space: 10 }) {
          if (!this.shaderStandalone) {
            Button('进入游戏').fontSize(12).height(36).backgroundColor('#C49646').fontColor('#FF1A0C09')
              .onClick(() => { this.finishShaderDlg(); })
          } else {
            Button('关闭').fontSize(12).height(36).backgroundColor('#FF2C1614').fontColor('#F0E4C8').borderWidth(1).borderColor('#C49646').backgroundColor('#C49646')
              .onClick(() => { this.closeShaderDlg(); })
          }
          Button('重新生成').fontSize(12).height(36).backgroundColor('#FF2C1614').fontColor('#F0E4C8').borderWidth(1).borderColor('#C49646')
            .onClick(() => { this.retryShaderScan(); })
        }
      } else if (this.shaderPhase === 'failed') {
        Row({ space: 10 }) {
          Button('重试').fontSize(12).height(36).backgroundColor('#C49646').fontColor('#FF1A0C09')
            .onClick(() => { this.retryShaderScan(); })
          Button(this.shaderAuto ? '跳过并启动' : '关闭').fontSize(12).height(36).backgroundColor('#FF2C1614').fontColor('#F0E4C8').borderWidth(1).borderColor('#C49646')
            .onClick(() => { this.cancelShaderDlg(); })
        }
      } else if (this.shaderPhase === 'cancelled') {
        Row({ space: 10 }) {
          Button('重新生成').fontSize(12).height(36).backgroundColor('#FF2C1614').fontColor('#F0E4C8').borderWidth(1).borderColor('#C49646').backgroundColor('#C49646')
            .onClick(() => { this.retryShaderScan(); })
          Button('关闭').fontSize(12).height(36).backgroundColor('#FF2C1614').fontColor('#F0E4C8').borderWidth(1).borderColor('#C49646')
            .onClick(() => { this.closeShaderDlg(); })
        }
      } else {
        Row({ space: 10 }) {
          Button('开始').fontSize(12).height(36).backgroundColor('#C49646').fontColor('#FF1A0C09')
            .onClick(() => { this.startShaderScan(); })
          Button(this.shaderAuto ? '跳过并启动' : '关闭').fontSize(12).height(36).backgroundColor('#FF2C1614').fontColor('#F0E4C8').borderWidth(1).borderColor('#C49646')
            .onClick(() => { this.cancelShaderDlg(); })
        }
      }
    }
    .width('86%')
    .padding(14)
    .backgroundColor('#F0201010')
    .borderRadius(12)
    .borderWidth(1.5)
    .borderColor('#C49646')
    .alignItems(HorizontalAlign.Start)
  }

  // 游戏内着色器预热进度（对齐安卓 RiseShaderWarmupModule 的对话框）
  @Builder
  WarmupDialog() {
    Column({ space: 10 }) {
      Text('正在预热着色器').fontSize(16).fontWeight(FontWeight.Bold).fontColor('#E2B65C')
      Progress({
        value: this.warmupTotal > 0 ? Math.min(this.warmupDone + this.warmupFailed, this.warmupTotal) : 0,
        total: this.warmupTotal > 0 ? this.warmupTotal : 1,
        type: ProgressType.Linear
      })
        .width('100%')
        .color('#C49646')
      Text(this.warmupMessage()).fontSize(11).fontColor('#F0E4C8').width('100%')
      Button('进入游戏，后台继续').fontSize(12).height(36).backgroundColor('#C49646').fontColor('#FF1A0C09')
        .onClick(() => { this.warmupBackground(); })
    }
    .width('86%')
    .padding(14)
    .backgroundColor('#F0201010')
    .borderRadius(12)
    .borderWidth(1.5)
    .borderColor('#C49646')
    .alignItems(HorizontalAlign.Start)
  }

  onBackPress(): boolean {
    if (this.textEntry) {
      try { mhrise.textInput('', 3); } catch (e) { /* ignore */ }
      this.textEntry = false;
      this.typedName = '';
      return true;
    }
    if (this.playing) {
      // leave the game view back to the launcher (native side stays as it was)
      this.playing = false;
      this.startedSid = '';
      this.rumbleSync();   // 停震动轮询 + 停马达；陀螺仪 off + motionReset
      void this.gyroSync();
      return true;
    }
    return false;
  }
}
