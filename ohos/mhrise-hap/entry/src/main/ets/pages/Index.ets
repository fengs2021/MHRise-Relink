import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { picker, fileIo as fs, fileUri, fileShare } from '@kit.CoreFileKit';
import { window, display } from '@kit.ArkUI';
import { preferences } from '@kit.ArkData';
import { vibrator, sensor } from '@kit.SensorServiceKit';
import { zlib } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { i18n } from '@kit.LocalizationKit';
import mhrise from 'libmhrise.so';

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
// 滑动镜头触点采样（对齐安卓 TouchPad.Finger 的 camera 分支）
interface CameraFinger {
  lastX: number;
  lastY: number;
  lastT: number;
  axes: number;  // cameraSwipe 返回的 direct 轴掩码（bit0=x，bit1=y）
}

const SECTION_NAMES: string[] = ['显示', '图形', '帧生成', '性能', '调试', '多人游戏', 'MOD 与金手指', '存档', '触控', '实体手柄', '组合键'];
// 显示顺序对齐安卓 SettingsMenu：显示 图形 帧生成 性能 触控 组合键 实体手柄 多人 存档 MOD 调试
const SECTION_ORDER: number[] = [0, 1, 2, 3, 8, 10, 9, 5, 7, 6, 4];

// 语义对齐安卓 SettingsMenu：inverted=true 即 no_* 族（键存在=关闭）。
// group 相同的候选构成单选组（exclusive），''=默认全删行。
const ALL_FLAGS: FlagDef[] = [
  // 显示（0）
  { key: 'no_fps', help: '', label: 'FPS 计数器', section: 0, group: '', inverted: true },
  { key: 'no_hud_frametime', help: '', label: '帧时间', section: 0, group: '', inverted: true },
  { key: 'no_hud_cpu', help: '', label: 'CPU 占用', section: 0, group: '', inverted: true },
  { key: 'no_hud_gpu', help: '', label: 'GPU 占用', section: 0, group: '', inverted: true },
  { key: 'no_hud_ram', help: '', label: '内存', section: 0, group: '', inverted: true },
  { key: 'no_hud_shaders', help: '仅在后台构建管线时显示其数量：表示正在准备新区域或特效，此时可能出现短暂停顿。', label: '着色器编译提示', section: 0, group: '', inverted: true },
  { key: 'no_hud_power', help: 'EST 为电池端整机估算功耗，单位 W。插电显示 PWR PLUG，读数缺失显示 PWR N/A。', label: '功耗', section: 0, group: '', inverted: true },
  { key: 'no_hud_heat', help: 'BATT 为电池温度，可读取芯片传感器时另显示 SOC，单位为摄氏度。', label: '温度', section: 0, group: '', inverted: true },
  { key: 'dock_mode', help: '使用主机的电视模式（1080p 输出，像素约为掌机的两倍），控制器作为玩家一的 Pro 手柄。GPU 负载较高，下次启动生效。', label: '底座模式 (1080p, 启动生效)', section: 0, group: '', inverted: false },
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
  { key: 'dynres_wide', help: '', label: '宽范围', section: 0, group: 'dynres', inverted: false },
  { key: 'no_dynamic_resolution', help: '', label: '关闭', section: 0, group: 'dynres', inverted: false },
  { key: 'sgsr', help: '画面放大至屏幕的方式。FSR 1（AMD）：两次处理，最清晰。SGSR 1（高通骁龙游戏超分）：一次处理直接输出到屏幕，GPU 开销更低，适用于所有手机。线性：普通缩放，开销最低。立即生效。', label: 'SGSR 1', section: 0, group: 'upscale', inverted: false },
  { key: 'no_fsr', help: '画面放大至屏幕的方式。FSR 1（AMD）：两次处理，最清晰。SGSR 1（高通骁龙游戏超分）：一次处理直接输出到屏幕，GPU 开销更低，适用于所有手机。线性：普通缩放，开销最低。立即生效。', label: '线性', section: 0, group: 'upscale', inverted: false },
  { key: 'fps_20', help: '20 至 60 帧之间游戏保持正常速度。限制帧率可降低功耗与发热。游戏默认 30 帧，加载画面请求 60 帧。', label: '20', section: 0, group: 'fpscap', inverted: false },
  { key: 'fps_25', help: '20 至 60 帧之间游戏保持正常速度。限制帧率可降低功耗与发热。游戏默认 30 帧，加载画面请求 60 帧。', label: '25', section: 0, group: 'fpscap', inverted: false },
  { key: 'fps_40', help: '40 帧适合 120 Hz 屏，在 60 Hz 屏上可能轻微抖动。游戏默认 30 帧，加载画面请求 60 帧。', label: '40', section: 0, group: 'fpscap', inverted: false },
  { key: 'fps_45', help: '在 60 Hz 屏上 45 帧可能轻微抖动。游戏默认 30 帧，加载画面请求 60 帧。', label: '45', section: 0, group: 'fpscap', inverted: false },
  { key: '60fps', help: '最流畅的上限，功耗与发热最高。游戏默认 30 帧，加载画面请求 60 帧。', label: '60', section: 0, group: 'fpscap', inverted: false },
  // 图形（1）
  { key: 'no_shadows', help: '绘制猎人、怪物及场景的阴影。关闭可减少 GPU 负载；着色器模式随此设置在下次启动时切换。', label: '阴影', section: 1, group: '', inverted: true },
  { key: 'no_dynamic_shadows', help: '绘制猎人、怪物和摇曳植物等移动物体的阴影。关闭后仅保留场景阴影。立即生效。', label: '动态阴影', section: 1, group: '', inverted: true },
  { key: 'no_foliage_sway', help: '草木随风摆动。关闭可减少顶点处理。立即生效。', label: '植被摆动', section: 1, group: '', inverted: true },
  { key: 'no_ao', help: '在物体接触处添加柔和的暗部。关闭后画面更平，GPU 负载更低。立即生效。', label: '环境光遮蔽 (实验)', section: 1, group: '', inverted: true },
  { key: 'fast_depth', help: '在颜色绘制时提前剔除被遮挡的像素，部分 Adreno 设备可提升帧率。草木保留游戏的深度测试。立即生效。', label: '快速深度测试', section: 1, group: '', inverted: false },
  { key: 'no_readback_copies', help: '将 GPU 可见性结果提供给游戏，用于绘制环境生物、翔虫和部分光源。关闭后仍能采集不可见的对象。开销很小，立即生效。', label: '遮挡查询结果', section: 1, group: '', inverted: true },
  { key: 'no_af', help: '让远处倾斜的地面与墙面更清晰。关闭可降低 GPU 负载，游戏中切换即可生效。', label: '各向异性过滤', section: 1, group: '', inverted: true },
  { key: 'shadow_half', help: '相对于游戏默认值的阴影贴图大小。调低后阴影边缘更模糊，阴影绘制的 GPU 开销也会降低。立即生效。', label: '二分之一', section: 1, group: 'shadowq', inverted: false },
  { key: 'shadow_quarter', help: '相对于游戏默认值的阴影贴图大小。调低后阴影边缘更模糊，阴影绘制的 GPU 开销也会降低。立即生效。', label: '四分之一', section: 1, group: 'shadowq', inverted: false },
  { key: 'tess_accurate', help: '游戏为部分地面添加的额外细节。精确：保留游戏的细分等级，GPU 开销更高。关闭：不绘制，开销最低。下次启动生效。', label: '精确 (启动生效)', section: 1, group: 'tess', inverted: false },
  { key: 'no_tess', help: '游戏为部分地面添加的额外细节。精确：保留游戏的细分等级，GPU 开销更高。关闭：不绘制，开销最低。下次启动生效。', label: '关闭 (启动生效)', section: 1, group: 'tess', inverted: false },
  { key: 'effects_lower', help: '粒子、烟雾等半透明特效的绘制分辨率。继续调低会使特效变模糊，同时减轻大型战斗的 GPU 负载。立即生效。', label: '低一级', section: 1, group: 'effects', inverted: false },
  { key: 'effects_lowest', help: '粒子、烟雾等半透明特效的绘制分辨率。继续调低会使特效变模糊，同时减轻大型战斗的 GPU 负载。立即生效。', label: '低两级', section: 1, group: 'effects', inverted: false },
  { key: 'model_detail_low', help: '调整随距离切换低细节模型的时机。调低后，更近的模型也会简化，GPU 负载随之下降。立即生效。', label: '低', section: 1, group: 'model', inverted: false },
  { key: 'model_detail_lowest', help: '', label: '更低', section: 1, group: 'model', inverted: false },
  { key: 'model_detail_min', help: '', label: '最低', section: 1, group: 'model', inverted: false },
  { key: 'model_detail_high', help: '', label: '高', section: 1, group: 'model', inverted: false },
  { key: 'texture_bias_1', help: '跳过最高的若干级纹理。较小的纹理在近处更模糊，但可节省内存和带宽。加载纹理时生效。', label: '缩小一级', section: 1, group: 'texture', inverted: false },
  { key: 'texture_bias_2', help: '', label: '缩小两级', section: 1, group: 'texture', inverted: false },
  { key: 'bindless_arrays', help: '', label: '绑定贴图数组', section: 1, group: '', inverted: false },
  { key: 'short_subgroups', help: '', label: '短子组', section: 1, group: '', inverted: false },
  { key: 'precise_trig', help: '', label: '精确三角函数', section: 1, group: '', inverted: false },
  { key: 'finite_colors', help: '', label: '有限浮点颜色', section: 1, group: '', inverted: false },
  { key: 'pack_half_fix', help: '', label: '半精度打包修复', section: 1, group: '', inverted: false },
  { key: 'demote_reorder', help: '', label: '着色器降级重排', section: 1, group: '', inverted: false },
  { key: 'bc_astc', help: '把游戏的 BC 压缩纹理在加载时转成 ASTC 4x4（本机 GPU 只认 ASTC，不认 BC）。默认开启：省一半以上显存、加载更快。关闭后改为解压成未压缩 RGBA8，显存翻 4-8 倍，可能更慢。启动时生效。', label: 'BC 纹理转 ASTC', section: 1, group: '', inverted: false, defaultOn: true },
  { key: 'dynamic_state', help: '', label: '扩展动态状态 (启动生效)', section: 1, group: '', inverted: false },
  { key: 'vertex_input_state', help: '', label: '顶点输入动态状态 (启动生效)', section: 1, group: '', inverted: false },
  // 帧生成（2）
  { key: 'lsfg', help: '游戏中可随时开关，与游戏内面板的选项相同。', label: '帧生成', section: 2, group: '', inverted: false },
  { key: 'fg_target_60', help: '设定目标后按需插帧，例如从 20 帧到 60 帧需插入两帧，最高不超过屏幕刷新率。每多插一帧都会增加 GPU 负载，可能拉低实际帧率。', label: '60 FPS', section: 2, group: 'fgtarget', inverted: false },
  { key: 'fg_target_90', help: '设定目标后按需插帧，最高不超过屏幕刷新率。每多插一帧都会增加 GPU 负载，可能拉低实际帧率。', label: '90 FPS', section: 2, group: 'fgtarget', inverted: false },
  { key: 'fg_target_120', help: '设定目标后按需插帧，最高不超过屏幕刷新率。每多插一帧都会增加 GPU 负载，可能拉低实际帧率。', label: '120 FPS', section: 2, group: 'fgtarget', inverted: false },
  { key: 'lsfg_flow_50', help: '帧生成算法的运动追踪精度。越高越清晰、拖影越少，每升一级 GPU 工作量约翻倍。立即生效。', label: '均衡', section: 2, group: 'fgquality', inverted: false },
  { key: 'lsfg_flow_100', help: '帧生成算法的运动追踪精度。越高越清晰、拖影越少，每升一级 GPU 工作量约翻倍。立即生效。', label: '清晰', section: 2, group: 'fgquality', inverted: false },
  { key: 'fg_builtin', help: '', label: '内置 (启动生效)', section: 2, group: 'fgalgo', inverted: false },
  { key: 'fg_mako', help: '', label: 'MAKO 实验 (启动生效)', section: 2, group: 'fgalgo', inverted: false },
  // 性能（3）
  { key: 'tight_barriers', help: '省略中间没有任务的连续 GPU 屏障，减少等待与发热。默认关闭，若开启后画面异常可关闭。立即生效。', label: '跳过空 GPU 屏障', section: 3, group: '', inverted: false },
  { key: 'barrier_bits', help: '狩猎中游戏的许多 GPU 屏障只要求先画完像素。开启后这些屏障只等待像素部分而不是整个 GPU，等待更少、发热略低。默认关闭，若开启后画面异常可关闭。立即生效。', label: '轻量 GPU 屏障', section: 3, group: '', inverted: false },
  { key: 'fast_textures', help: '按存放位置查找纹理，减少 CPU 开销。可能出现粒子被放大等画面异常。立即生效。', label: '快速纹理', section: 3, group: '', inverted: false },
  { key: 'no_core_tiers', help: '支持分级的 CPU 会将负载最高的关键线程分配给最快的核心。', label: '自动 CPU 核心分配', section: 3, group: '', inverted: true },
  { key: 'thread_priority_map', help: '只降低游戏中最低优先级线程的调度权重。关闭后需重启游戏恢复。', label: '降低后台线程优先级', section: 3, group: '', inverted: false },
  { key: 'async_present', help: '使用独立线程呈现已完成的帧，让渲染器提前开始下一帧。部分设备可提高帧率。若出现抖动或撕裂可关闭，默认关闭。立即生效。', label: '异步呈现', section: 3, group: '', inverted: false },
  { key: 'gpu_unswizzle', help: '使用 GPU 将 Switch 的分块纹理重排为行布局，CPU 只需复制原始数据，可减轻区域或怪物加载时的卡顿。默认关闭，立即生效。', label: 'GPU 纹理重排', section: 3, group: '', inverted: false },
  { key: 'no_affinity', help: '将关键帧处理线程分配给高性能核心。支持分级的 2+6 处理器可将最繁忙的线程分配给最快的两个核心。关闭后由系统调度。', label: '游戏线程绑定大核', section: 3, group: '', inverted: true },
  { key: 'low_memory', help: '减小缓存。内存不足 5 GB 的设备默认启用。下次启动生效。', label: '低内存模式 (启动生效)', section: 3, group: '', inverted: false },
  { key: 'memory_saver', help: '适用于连续狩猎几次后游戏被系统关闭的设备。立即生效。', label: '内存回收', section: 3, group: '', inverted: false },
  { key: 'no_warmup', help: '启动时编译之前用过的管线，减少它们再次出现时的卡顿。下次启动生效。', label: '着色器预热', section: 3, group: '', inverted: true },
  { key: 'no_async_shaders', help: '后台翻译首次出现的着色器，对应物体可能稍晚显示。关闭后游戏会等待翻译完成。', label: '异步着色器', section: 3, group: '', inverted: true },
  { key: 'sync_spirv_opt', help: '计算着色器先使用普通翻译，再由后台运行 spirv-opt；完成后切换到优化模块。若驱动对优化结果有问题可关闭。', label: '异步 SPIR-V 优化', section: 3, group: '', inverted: true },
  { key: 'single_thread_pipelines', help: '关闭后台编译及预热，可能增加卡顿，适用于并行编译会崩溃的驱动。下次启动生效。', label: '单线程管线编译 (启动生效)', section: 3, group: '', inverted: false },
  { key: 'pipeline_threads_1', help: '可用于编译 GPU 管线的线程数。增加线程可加快预热；绘制仍会等待正在构建的管线。下次启动生效。', label: '1', section: 3, group: 'pthreads', inverted: false },
  { key: 'pipeline_threads_3', help: '可用于编译 GPU 管线的线程数。增加线程可加快预热；绘制仍会等待正在构建的管线。下次启动生效。', label: '3', section: 3, group: 'pthreads', inverted: false },
  { key: 'pipeline_threads_4', help: '可用于编译 GPU 管线的线程数。增加线程可加快预热；绘制仍会等待正在构建的管线。下次启动生效。', label: '4', section: 3, group: 'pthreads', inverted: false },
  { key: 'templates', help: '', label: '管线模板', section: 3, group: '', inverted: false },
  { key: 'parallel_pipelines', help: '', label: 'PowerVR 并行建管线', section: 3, group: '', inverted: false },
  { key: 'fast_pipeline_save', help: '', label: '管线缓存快速保存', section: 3, group: '', inverted: false },
  // 调试（4）
  { key: 'no_audio', help: '把游戏自身音频流音量置 0（只影响本应用，不动系统音量），用于夜间/测试。立即生效。', label: '静音游戏音频', section: 4, group: '', inverted: false },
  { key: 'verbose_log', help: '将每次绘制的状态、纹理等写入 log.txt，会降低性能。仅建议在收集报告时开启。', label: '详细日志', section: 4, group: '', inverted: false },
  { key: 'perf_stats', help: '每 10 秒将 CPU 耗时分布写入日志，开启后游玩一分钟再保存报告即可。', label: '性能统计', section: 4, group: '', inverted: false },
  { key: 'breadcrumbs', help: '', label: 'GPU 执行标记 (启动生效)', section: 4, group: '', inverted: false },
  { key: 'keep_dead_functions', help: '在交给驱动前移除未调用的着色器代码。部分高通驱动曾因这些代码拒绝角色管线，导致角色变黑。', label: '移除未用着色器函数 (启动生效)', section: 4, group: '', inverted: true },
  { key: 'no_spirv_opt_brx', help: '优化包含 switch（BRX）的着色器，解决部分驱动的编译问题。', label: 'switch 着色器 spirv-opt (启动生效)', section: 4, group: '', inverted: true },
  { key: 'no_safe_translation', help: '驱动拒绝管线时，使用更保守的选项重新翻译着色器。', label: '重试被拒绝的管线', section: 4, group: '', inverted: true },
  { key: 'no_shader_warmup', help: '仅在内存充足时于小核后台翻译。关闭即暂停后台工作，立即生效。', label: '着色器包预热', section: 4, group: '', inverted: true },
  { key: 'gpu_occlusion', help: '', label: '开', section: 4, group: 'gpuocc', inverted: false },
  { key: 'no_gpu_occlusion', help: '', label: '关', section: 4, group: 'gpuocc', inverted: false },
  { key: 'count_check', help: '', label: '间接绘制计数校验', section: 4, group: '', inverted: false },
  { key: 'no_count_check', help: '', label: '跳过计数校验', section: 4, group: '', inverted: true },
  { key: 'upload_v1', help: '', label: '旧版贴图上传路径', section: 4, group: '', inverted: false },
  { key: 'return_by_value', help: '', label: '按值返回（调试）', section: 4, group: '', inverted: false },
  { key: 'log_lines', help: '', label: '日志逐行刷新 (启动生效)', section: 4, group: '', inverted: false },
  { key: 'no_deferred_clear', help: '游戏请求清除时单独执行，不并入下一次渲染通道的开头。用于排查 Turnip 分块渲染时的闪烁，每项都会增加少许开销。立即生效。', label: '独立执行清除', section: 4, group: '', inverted: false },
  { key: 'no_store_ops', help: '将每次渲染的结果写回，即使预计不会再次读取也保存。用于排查 Turnip 分块渲染时的闪烁，每项都会增加少许开销。立即生效。', label: '保存所有图像', section: 4, group: '', inverted: false },
  { key: 'no_area', help: '每个渲染通道覆盖整张图像，而不是只覆盖实际绘制的部分。用于排查 Turnip 分块渲染时的闪烁，每项都会增加少许开销。立即生效。', label: '使用完整渲染区域', section: 4, group: '', inverted: false },
  { key: 'no_robust', help: '越界读取返回 0，避免 GPU 故障导致整帧被丢弃、画面变黑或品红。性能开销很小。', label: 'Mali：安全缓冲区读取', section: 4, group: '', inverted: true },
  { key: 'no_return_qualcomm', help: '在高通驱动上，switch 不可达的分支使用 return，避免猎人面部不显示。', label: '高通：switch 后返回', section: 4, group: '', inverted: true },
  { key: 'no_shuffle_qualcomm', help: '在高通驱动上模拟动态索引的 shuffle 操作。', label: '高通：模拟 shuffle', section: 4, group: '', inverted: true },
  { key: 'no_return_mali', help: '在 ARM 和 PanVK 驱动上使用与高通相同的 switch 返回处理。', label: 'Mali：switch 后返回', section: 4, group: '', inverted: true },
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
}
interface PadGeom {
  label: string;
  x: number;
  y: number;
  w: number;
  h: number;
}
// 声明式布局表：PadBtn 全部从这里取坐标（编辑器改这张表）。
// ---- 虚拟按键坐标：安卓 Controls.HOME 默认布局（非 layout1219 自定义预设）----
// 语义：x/y 是按键【中心点】占全屏宽高的比例（TouchPad.cx/cy = place.x*getWidth()）。
// 尺寸：radius(c)=系数*u*scale，u=getHeight()*size/100；L/R 绘制为 2r×0.9r 胶囊、ZL/ZR 为 2r×1.3r 扳机。
// 换算到 760×352 设计面（与安卓截图一致：L 左上、R 右上、ZL 左缘、ZR 右缘、−/+ 顶部、齿轮顶部中央）。
const PAD_GEOM: PadGeom[] = [
  { label: 'A', x: 689, y: 140, w: 44, h: 44 },
  { label: 'B', x: 643, y: 189, w: 44, h: 44 },
  { label: 'X', x: 643, y: 91, w: 44, h: 44 },
  { label: 'Y', x: 598, y: 140, w: 44, h: 44 },
  { label: 'L', x: 90, y: 20, w: 62, h: 30 },
  { label: 'R', x: 600, y: 16, w: 78, h: 38 },
  { label: 'ZL', x: 14, y: 57, w: 48, h: 34 },
  { label: 'ZR', x: 698, y: 57, w: 48, h: 34 },
  { label: '−', x: 304, y: 10, w: 30, h: 30 },
  { label: '+', x: 426, y: 10, w: 30, h: 30 },
  { label: 'L3', x: 19, y: 232, w: 30, h: 30 },
  { label: 'R3', x: 430, y: 302, w: 30, h: 30 },
  { label: '跑', x: 17, y: 159, w: 34, h: 34 },
  // 安卓 HOME 表补键：MOD=(0.34,0.07) 30×30；WIREBUG A/X/B=(0.8964,0.4571)/(0.8887,0.3139)/(0.8887,0.6000) 42×42；
  // PALAMUTE=(0.36,0.50) 34×34（0.8 系数按现有 34 尺寸落地）。x/y 为左上角 = 中心-半尺寸。
  { label: 'MOD', x: 243.4, y: 9.6, w: 30, h: 30 },
  { label: '翔A', x: 668.3, y: 147.9, w: 26, h: 26 },
  { label: '翔X', x: 662.4, y: 97.5, w: 26, h: 26 },
  { label: '翔B', x: 662.4, y: 198.2, w: 26, h: 26 },
  { label: '骑', x: 256.6, y: 159.0, w: 34, h: 34 },
  { label: 'DPAD', x: 152, y: 232, w: 92, h: 92 }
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
const COMBO_LANE_VALUES: ChoiceVal[] = [{ value: '0', label: '基础栏' }];
// 布局预设 20 槽（'controles'/layout_preset_<N>）。
const PRESET_SLOTS: number[] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19];

// 金手指文件（<gameDir>/mods/<MOD>/cheats/<name>.txt，关闭时文件名为 <name>.txt.off）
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
  @State private settingsSection: number = 0;
  @State private flagItems: FlagItem[] = [];   // 全部开关与单选候选（数据驱动渲染）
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
  @State private shaderDlg: boolean = false;  // 着色器准备对话框
  @State private shaderProg: number = 0;      // 伪进度（真扫描在 native 启动后）
  private shaderTimer: number = -1;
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
  @State private restoreArmed: string = '';
  @State private restoreAllArmed: boolean = false;  // 恢复默认设置的两段确认
  @State private helpKey: string = '';              // 当前展开帮助文本的开关 key
  // ---- 调试：驱动环境变量 / 性能日志（'controles' store）----
  @State private envKeys: string[] = [];            // 'controles'/env_keys：已添加的 env 变量名（换行分隔）
  @State private envName: string = '';
  @State private envValue: string = '';
  @State private perfCsvOn: boolean = false;        // 'controles'/perf_csv，默认关
  @State private perfPresetMsg: string = '';         // 性能预设应用后的提示文本
  // ---- 窗口与触控偏好 ----
  @State private winCutout: boolean = false;
  @State private winBars: boolean = false;
  @State private padOpacity: number = 70;
  @State private padScale: number = 100;
  @State private padDead: number = 8;
  @State private showPad: boolean = true;          // 'controles'/tactil（安卓 touchOn），默认开
  @State private androidBackSettings: boolean = false;  // 'controles'/android_back_settings
  @State private stickTapOn: boolean = true;       // 'controles'/toque_stick，轻点摇杆触发 L3/R3
  @State private floatingStickOn: boolean = false; // 'controles'/floating_left_stick，左下空白按下处浮动左摇杆
  @State private floatCx: number = 0;              // 浮动左摇杆中心（屏幕 vp）
  @State private floatCy: number = 0;
  @State private floatStickVisible: boolean = false;
  @State private autoZr: boolean = false;          // 'controles'/auto_zr（v1 仅存档）
  @State private wireLead: number = 70;            // 'controles'/wireLead，0-180ms
  @State private sprintDistance: number = 170;     // 'controles'/sprintDistance，110-240%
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
  @State private cameraSwipeOn: boolean = true;  // 'controles'/camera_swipe，默认开
  @State private swipeSpeed: number = 100;   // 'controles'/swipe_speed（25-500%，默认 100）
  @State private slideSwitchOn: boolean = true;  // 'controles'/slide（按键滑动切换）
  private slideDst: string = '';   // 滑动切换后的当前按键标签（''=仍为原键）
  private surfW: number = 0;                     // XComponent 宽高（vp），onAreaChange 更新
  private surfH: number = 0;
  private winW: number = 0;                      // 屏幕逻辑宽（vp，横屏口径）——手柄坐标基准
  private winH: number = 0;                      // 屏幕逻辑高（vp）
  private camFingers: Map<number, CameraFinger> = new Map<number, CameraFinger>();
  private camRx: number = 0;                     // 平滑右摇杆（屏幕系，y 向下为正；setStick 前取反）
  private camRy: number = 0;
  private camStopTimer: number = -1;             // 70ms 无滑动 → 右摇杆回中（安卓 cameraStop）
  private wireTimers: number[] = [];  // 'done/total' while the runtime warms pipelines
  // ---- 游戏震动 / 陀螺仪桥运行时字段（见 rumbleSync / gyroSync）----
  private rumbleTimer: number = -1;        // 16ms 游戏震动轮询定时器
  private lastGameVib: number = 0;         // 上次游戏震动时刻（触屏微震 50ms 去重基准）
  private gyroActive: boolean = false;     // sensor.on(GYROSCOPE) 已挂
  private pageVisible: boolean = true;     // onPageHide 置 false：后台停震动/传感器

  aboutToAppear(): void {
    this.ctx = getContext(this) as common.UIAbilityContext;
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
      } catch (e) { /* native not loaded yet */ }
    }, 100);
  }

  aboutToDisappear(): void {
    if (this.textTimer >= 0) { clearInterval(this.textTimer); this.textTimer = -1; }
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
    this.startedSid = '';
    this.status = 'loading...';
    this.playing = true;   // -> Stack swaps Launcher for fullscreen XComponent -> onSurface()
    this.rumbleSync();     // 游戏震动 / 陀螺仪桥随进入游戏启动（开启时）
    void this.gyroSync();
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
      const logPath: string = this.ctx === null ? '' : this.ctx.filesDir + '/loader_stdout.log';
      if (logPath.length === 0 || !fs.accessSync(logPath)) return '';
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

  // 着色器准备对话框（SetupActivity 的 shaderPack 步骤简化）：伪进度推进到 90% 后等待用户选择。
  private openShaderDlg(): void {
    this.shaderProg = 0;
    this.shaderDlg = true;
    this.closeShaderTimer();
    this.shaderTimer = setInterval(() => {
      if (this.shaderProg < 90) {
        this.shaderProg = this.shaderProg + 2;
      } else {
        this.closeShaderTimer();
      }
    }, 120);
  }

  private closeShaderTimer(): void {
    if (this.shaderTimer >= 0) { clearInterval(this.shaderTimer); this.shaderTimer = -1; }
  }

  private finishShaderDlg(): void {
    this.closeShaderTimer();
    this.shaderDlg = false;
    this.enterGame();
  }

  private applyPreset(fast: boolean): void {
    for (const r of RES_OPTS) {
      try { mhrise.setIni(r.flag, fast && r.tag === '480' ? '1' : ''); } catch (e0) { /* ignore */ }
    }
    try {
      mhrise.setIni('fast_textures', fast ? '1' : '');
      mhrise.setIni('effects_lower', fast ? '1' : '');
      mhrise.setIni('shadow_half', fast ? '1' : '');
    } catch (e1) { /* ignore */ }
    this.loadSettings();
  }

  // 性能预设：批量写启动期/立即生效的性能键（键名已在 runtime NVN_FLAG 核对存在）。
  // perf = 全部 7 键；balanced = 仅 shader_preload + pipeline_threads_3；reset = 全部写空。
  private applyPerfPreset(kind: string): void {
    const ALL: string[] = ['shader_preload', 'pipeline_threads_3', 'thread_priority_map',
                           'async_present', 'gpu_unswizzle', 'fast_textures', 'tight_barriers'];
    const BALANCED: string[] = ['shader_preload', 'pipeline_threads_3'];
    let on: string[] = [];
    if (kind === 'perf') on = ALL;
    else if (kind === 'balanced') on = BALANCED;
    for (const k of ALL) {
      try { mhrise.setIni(k, on.indexOf(k) >= 0 ? '1' : ''); } catch (e) { /* ignore */ }
    }
    this.loadSettings();
    if (kind === 'perf') {
      this.perfPresetMsg = '已应用「性能优先」（7 项）。启动期读取、下次启动生效：shader_preload、pipeline_threads_3、thread_priority_map；立即生效：async_present、gpu_unswizzle、fast_textures、tight_barriers。';
    } else if (kind === 'balanced') {
      this.perfPresetMsg = '已应用「均衡」（shader_preload、pipeline_threads_3）。启动期读取，下次启动生效。';
    } else {
      this.perfPresetMsg = '已还原默认：性能预设涉及的 7 个键全部清空。启动期开关下次启动生效。';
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
  // 扳机形：从内侧下角→外下圆角→外上→外上圆弧到顶→内上；lift=h*0.35（外侧抬起）。
  private triggerPath(w: number, h: number, left: boolean): string {
    const lift: number = h * 0.35;
    const outer: number = left ? 0 : w;
    const inner: number = left ? w : 0;
    const dir: number = left ? 1 : -1;
    let d: string = 'M' + this.pathNum(inner) + ' ' + this.pathNum(h + lift);
    d += ' L' + this.pathNum(outer + dir * h * 0.45) + ' ' + this.pathNum(h + lift);
    d += ' Q' + this.pathNum(outer) + ' ' + this.pathNum(h + lift) + ' ' + this.pathNum(outer) + ' ' + this.pathNum(h - h * 0.45 + lift);
    d += ' L' + this.pathNum(outer) + ' ' + this.pathNum(h * 0.1 + lift);
    d += ' Q' + this.pathNum(outer) + ' 0 ' + this.pathNum(outer + dir * w * 0.45) + ' ' + this.pathNum(lift * 0.6);
    d += ' Q' + this.pathNum(inner - dir * w * 0.1) + ' ' + this.pathNum(lift) + ' ' + this.pathNum(inner) + ' ' + this.pathNum(h * 0.15 + lift);
    return d + ' Z';
  }

  // 摇杆边缘 8 个小菱形（i*45°，位置 r*0.86，半对角 r*0.07）。
  private stickTicks(r: number): string {
    let d: string = '';
    for (let i = 0; i < 8; i++) {
      const a: number = Math.PI / 4 * i;
      const mx: number = r + Math.cos(a) * r * 0.86;
      const my: number = r + Math.sin(a) * r * 0.86;
      const k: number = r * 0.07;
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
        // Glyphs.shoulder(trigger)：外侧抬起 h*0.35 的扳机形（ZL 外侧在左、ZR 外侧在右）
        // 扳机形受外层 Stack 的 h 高裁剪：把形状高度压到 h/1.35，让抬起的外侧完整落在框内。
        Path({ width: w, height: h }).commands(this.triggerPath(w, h / 1.35, label === 'ZL'))
          .fill(this.plateFill(label))
          .stroke(this.padStroke(label))
          .strokeWidth(h * 0.08)
          .position({ x: 0, y: 0 })
        Text(label)
          .fontSize(h * 0.46)
          .fontColor(this.padInk(label))
          .textAlign(TextAlign.Center)
          .translate({ y: h * 0.12 })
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
        // Glyphs.small(L3/R3)：摇杆俯视——外圈 0.8r + 上移 0.22r 的 0.36r 圆 + 0.14r 实心 + 下方文字
        Circle({ width: w, height: w })
          .fill(this.plateFill(label))
          .stroke(this.padStroke(label))
          .strokeWidth(w / 2 * 0.09)
        Circle({ width: w * 0.8, height: w * 0.8 })
          .fill('#00000000')
          .stroke(this.padInk(label))
          .strokeWidth(w / 2 * 0.08)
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
    .height(h)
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
    // Glyphs.stick：DEEP*0.7 底盘 + 外圈 + 内圈 + 8 方向菱形刻度 + 跟随手指的旋钮（按下高亮 GOLD）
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
      Circle({ width: this.stickRadius * 0.84, height: this.stickRadius * 0.84 })
        .fill(this.leftStickDown ? C_GOLD : C_WINE_90)
        .stroke(C_BRONZE)
        .strokeWidth(this.stickRadius * 0.042)
        .translate({ x: this.knobOffX(), y: this.knobOffY() })
      Circle({ width: this.stickRadius * 0.84 * 0.62, height: this.stickRadius * 0.84 * 0.62 })
        .fill('#00000000')
        .stroke(this.leftStickDown ? C_DEEP : C_GOLD)
        .strokeWidth(this.stickRadius * 0.0252)
        .translate({ x: this.knobOffX(), y: this.knobOffY() })
      Circle({ width: this.stickRadius * 0.84 * 0.12, height: this.stickRadius * 0.84 * 0.12 })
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
            this.onSurface();
          })
          .onDestroy(() => {
            this.surfaceId = 'not-created';
            this.startedSid = '';
            mhrise.setSurface('');
          })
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
        if (this.showPad) { this.VirtualPad() }
        // 安卓 MENU 键位置：顶部正中 (0.50, 0.07) → (365,10) 30vp 圆盘齿轮
        Button('⚙')
          .fontSize(16 * (this.winH > 0 ? this.winH / 352 : 1))
          .width(30 * (this.winH > 0 ? this.winH / 352 : 1))
          .height(30 * (this.winH > 0 ? this.winH / 352 : 1))
          .backgroundColor('#7A4A1816')
          .borderRadius(15 * (this.winH > 0 ? this.winH / 352 : 1))
          .borderWidth(1)
          .borderColor('#C49646')
          .fontColor('#E2B65C')
          .position({
            x: 365 * (this.winW > 0 ? this.winW / 760 : 1),
            y: 10 * (this.winH > 0 ? this.winH / 352 : 1)
          })
          .onClick(() => { this.openSettings(); })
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
    if (key === 'touch_fps') return '摇杆移动时触控界面每秒重绘的次数，不影响输入即时发送。较低刷新率可减少触控界面的 CPU/GPU 占用。默认 15，立即生效。';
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
      console.info('[MHRisePanel] setIni ' + name + '=' + value);
    } catch (e) {
      console.error('[MHRisePanel] setIni threw: ' + JSON.stringify(e));
    }
  }

  openSettings(): void {
    this.loadSettings();
    this.showSettings = true;
    if (this.settingsSection === 6) this.loadMods();
    else if (this.settingsSection === 7) this.loadSaves();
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
    try { return mhrise.getIni(key); } catch (e) { return ''; }
  }

  setChoice(key: string, value: string): void {
    this.setIniValue(key, value);
    this.flagItems = this.flagItems.slice();  // 触发重渲染
  }

  // 安卓 row(title,value)：左标签 16sp 奶油、右值 16sp 金、行尾圆形 ? 按钮；点行切换。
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
  Chip(label: string, on: boolean, tap: () => void) {
    Text(label)
      .fontSize(this.msp(15))
      .fontColor(on ? '#E2B65C' : '#F0E4C8')
      .backgroundColor(on ? '#66C49646' : '#FF2C1614')
      .borderRadius(this.mdp(2))
      .borderWidth(this.mdp(1))
      .borderColor(on ? '#E2B65C' : '#C49646')
      .padding({ left: this.mdp(10), right: this.mdp(10), top: this.mdp(6), bottom: this.mdp(6) })
      .onClick(() => { tap(); })
  }

  // 安卓 action()：左标签 + 右侧动作按钮；desc 由按钮展开说明（v1 无文件选择器的提示行也用它）。
  @Builder
  ActionRow(title: string, btn: string, desc: string, tap: () => void) {
    Column({ space: this.mdp(2) }) {
      Row() {
        Text(title).fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
        this.Chip(btn, this.helpKey === 'act:' + title, () => { tap(); })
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
  RadioGroup(title: string, group: string, items: FlagItem[]) {
    Row() {
      Text(title).fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
      Text(this.radioLabel(group, items) + ' ▾').fontSize(this.msp(16)).fontColor('#E2B65C')
      Text('?')
        .fontSize(this.msp(13)).fontColor('#E2B65C').fontWeight(FontWeight.Bold)
        .width(this.mdp(22)).height(this.mdp(22)).textAlign(TextAlign.Center)
        .borderRadius(this.mdp(11)).borderWidth(this.mdp(1)).borderColor('#C49646')
        .margin({ left: this.mdp(10) })
        .onClick(() => { this.helpKey = this.helpKey === group ? '' : group; })
    }
    .width('100%')
    .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(10), bottom: this.mdp(10) })
    .margin({ top: this.mdp(4) })
    .backgroundColor('#FF2C1614')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(1))
    .borderColor('#C49646')
    .onClick(() => { this.cycleRadio(group, items); })
  }

  @Builder
  ChoiceRow(title: string, key: string, values: ChoiceVal[]) {
    Row() {
      Text(title).fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
      Text(this.choiceLabel(key, values) + ' ▾').fontSize(this.msp(16)).fontColor('#E2B65C')
      Text('?')
        .fontSize(this.msp(13)).fontColor('#E2B65C').fontWeight(FontWeight.Bold)
        .width(this.mdp(22)).height(this.mdp(22)).textAlign(TextAlign.Center)
        .borderRadius(this.mdp(11)).borderWidth(this.mdp(1)).borderColor('#C49646')
        .margin({ left: this.mdp(10) })
        .onClick(() => { this.helpKey = this.helpKey === key ? '' : key; })
    }
    .width('100%')
    .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(10), bottom: this.mdp(10) })
    .margin({ top: this.mdp(4) })
    .backgroundColor('#FF2C1614')
    .borderRadius(this.mdp(2))
    .borderWidth(this.mdp(1))
    .borderColor('#C49646')
    .onClick(() => { this.cycleChoice(key, values); })
  }

  private radioLabel(group: string, items: FlagItem[]): string {
    const cur = this.radioCurrent(group);
    if (cur === '') {
      if (group === 'upscale') return 'FSR 1';
      if (group === 'fgtarget') return '关闭（2 倍）';
      if (group === 'fgquality') return '轻量';
      if (group === 'fgalgo') return 'Lossless Scaling';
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
  StepperRow(title: string, value: number, min: number, max: number, step: number, unit: string, which: string) {
    Row() {
      Text(title).fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
      Text('−')
        .fontSize(this.msp(20)).fontColor('#E2B65C')
        .width(this.mdp(26)).height(this.mdp(26)).textAlign(TextAlign.Center)
        .borderRadius(this.mdp(2)).borderWidth(this.mdp(1)).borderColor('#C49646')
        .onClick(() => { this.applyStep(which, value, min, max, step, -1); })
      Text(value + ' ' + unit).fontSize(this.msp(16)).fontColor('#E2B65C')
        .width(this.mdp(64)).textAlign(TextAlign.Center)
      Text('＋')
        .fontSize(this.msp(20)).fontColor('#E2B65C')
        .width(this.mdp(26)).height(this.mdp(26)).textAlign(TextAlign.Center)
        .borderRadius(this.mdp(2)).borderWidth(this.mdp(1)).borderColor('#C49646')
        .onClick(() => { this.applyStep(which, value, min, max, step, 1); })
      Text('?')
        .fontSize(this.msp(13)).fontColor('#E2B65C').fontWeight(FontWeight.Bold)
        .width(this.mdp(22)).height(this.mdp(22)).textAlign(TextAlign.Center)
        .borderRadius(this.mdp(11)).borderWidth(this.mdp(1)).borderColor('#C49646')
        .margin({ left: this.mdp(10) })
        .onClick(() => { this.helpKey = this.helpKey === which ? '' : which; })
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
    else if (which === 'padDeadzone') { this.padDeadzone = v; this.padPref('zona_mando', '' + v); }
    else if (which === 'trigger') { this.trigger = v; this.padPref('gatillo', '' + v); }
    else if (which === 'hudX') { this.hudX = v; this.setIniValue('hud_x', '' + v); }
    else if (which === 'hudY') { this.hudY = v; this.setIniValue('hud_y', '' + v); }
    else if (which === 'hudScale') { this.hudScale = v; this.setIniValue('hud_scale', '' + v); }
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
          ForEach(SECTION_ORDER, (idx: number) => {
            Text(SECTION_NAMES[idx])
              .fontSize(this.msp(15))
              .fontColor(this.settingsSection === idx ? '#E2B65C' : '#F0E4C8')
              .backgroundColor(this.settingsSection === idx ? '#FF3E2616' : '#FF2C1614')
              .borderRadius(this.mdp(2))
              .borderWidth(this.mdp(this.settingsSection === idx ? 2 : 1))
              .borderColor('#C49646')
              .padding({ left: this.mdp(12), right: this.mdp(8), top: this.mdp(11), bottom: this.mdp(11) })
              .width('100%')
              .onClick(() => {
                this.settingsSection = idx;
                this.restoreArmed = '';
                this.restoreAllArmed = false;
                this.helpKey = '';
                if (idx === 4) void this.loadDebugPrefs();
                else if (idx === 5) this.loadHub();
                else if (idx === 6) this.loadMods();
                else if (idx === 7) this.loadSaves();
                else if (idx === 8) { void this.loadPadPrefs(); void this.loadLayout(); void this.loadPresetFlags(); }
                else if (idx === 9) this.loadMapping();
              })
          }, (idx: number) => '' + idx)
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
          Scroll() {
            Column({ space: this.mdp(4) }) {
            if (this.settingsSection === 0) {
              this.SecTitle('菜单')
              // 菜单语言：ChoiceRow key 'menu_language'，仅存偏好 'menu'/language（不实现 UI 翻译）。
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
              this.StepperRow('菜单大小', this.menuScale, 60, 130, 5, '%', 'menuScale')
              Row({ space: 8 }) {
                this.Chip(this.restoreAllArmed ? '再点一次恢复默认设置' : '恢复默认设置', this.restoreAllArmed,
                  () => { this.restoreAllDefaults(); })
                Text('把所有设置开关与单选恢复为默认（删除 mhr.ini 对应行）')
                  .fontSize(10).opacity(0.6).fontColor('#F0E4C8').layoutWeight(1)
              }.width('100%')
              Divider().color('#55C49646')
              this.SecTitle('分辨率')
              this.RadioGroup('基础分辨率', 'res', this.groupItems('res'))
              this.RadioGroup('宽高比', 'aspect', this.groupItems('aspect'))
              this.RadioGroup('动态分辨率', 'dynres', this.groupItems('dynres'))
              this.RadioGroup('超分辨率', 'upscale', this.groupItems('upscale'))
              Divider().color('#55C49646')
              this.SecTitle('图像')
              // 安卓 RadioGroup group 'touchfps'：值键 touch_fps，空=15（默认）/ 30 / 60。
              this.ChoiceRow('虚拟手柄刷新率', 'touch_fps', TOUCH_FPS_VALUES)
              this.RadioGroup('帧率上限', 'fpscap', this.groupItems('fpscap'))
              this.ChoiceRow('画面滤镜', 'filter', FILTER_VALUES)
              this.ChoiceRow('滤镜强度', 'filter_strength', FILTER_STRENGTH)
              Divider().color('#55C49646')
              this.SecTitle('窗口')
              Row() {
                Text('使用摄像头挖孔区域').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.winCutout })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.setWinCutout(v); })
              }.width('100%').height(34)
              Row() {
                Text('显示系统栏').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.winBars })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.setWinBars(v); })
              }.width('100%').height(34)
              Divider().color('#55C49646')
              this.SecTitle('性能监视')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.section === 0 && f.group === '') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
            } else if (this.settingsSection === 1) {
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.section === 1 && f.group === '') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.RadioGroup('阴影质量', 'shadowq', this.groupItems('shadowq'))
              this.RadioGroup('曲面细分', 'tess', this.groupItems('tess'))
              this.RadioGroup('特效分辨率', 'effects', this.groupItems('effects'))
              this.RadioGroup('模型细节', 'model', this.groupItems('model'))
              this.RadioGroup('纹理流送', 'texture', this.groupItems('texture'))
            } else if (this.settingsSection === 2) {
              Text('帧生成开关立即生效；算法与质量在下次启动时读取。')
                .fontSize(11).opacity(0.7).fontColor('#C49646').width('100%')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.section === 2 && f.group === '') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.RadioGroup('目标帧率', 'fgtarget', this.groupItems('fgtarget'))
              this.RadioGroup('质量预设', 'fgquality', this.groupItems('fgquality'))
              this.RadioGroup('生成算法', 'fgalgo', this.groupItems('fgalgo'))
              Divider().color('#55C49646')
              this.ActionRow('导入 Lossless.dll', '说明',
                '请手动把 Lossless.dll 放到数据目录的 lossless/Lossless.dll；v1 不提供文件选择器，选择 Lossless Scaling 仅记录偏好（runtime 侧未接）。',
                () => { this.helpKey = this.helpKey === 'act:导入 Lossless.dll' ? '' : 'act:导入 Lossless.dll'; })
              this.ActionRow('移除 Lossless.dll', '说明',
                '请手动删除数据目录中的 lossless/Lossless.dll；v1 不提供文件选择器。',
                () => { this.helpKey = this.helpKey === 'act:移除 Lossless.dll' ? '' : 'act:移除 Lossless.dll'; })
            } else if (this.settingsSection === 3) {
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.section === 3 && f.group === '') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.RadioGroup('管线编译线程数', 'pthreads', this.groupItems('pthreads'))
              Divider().color('#55C49646')
              this.SecTitle('预设')
              Row({ space: 6 }) {
                this.Chip('流畅 (480p+快速贴图+减阴影)', false, () => { this.applyPreset(true); })
                this.Chip('还原画质', false, () => { this.applyPreset(false); })
              }.width('100%')
              Divider().color('#55C49646')
              this.SecTitle('性能预设')
              Row({ space: 6 }) {
                this.Chip('性能优先', false, () => { this.applyPerfPreset('perf'); })
                this.Chip('均衡', false, () => { this.applyPerfPreset('balanced'); })
                this.Chip('还原默认', false, () => { this.applyPerfPreset('reset'); })
              }.width('100%')
              if (this.perfPresetMsg.length > 0) {
                Text(this.perfPresetMsg)
                  .fontSize(this.msp(11)).opacity(0.7).fontColor('#C49646').width('100%')
              }
            } else if (this.settingsSection === 4) {
              this.ActionRow('Lua / TDB 报告', '打开',
                '查看 Lua 运行时报告：REFramework 参考、GC 统计与运行时日志（等宽文本）。',
                () => { this.openModUi('report'); })
              this.SecTitle('性能日志')
              Row() {
                Text('性能日志（CSV）').fontSize(this.msp(16)).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.perfCsvOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => {
                    this.perfCsvOn = v;
                    void this.padPref('perf_csv', v ? '1' : '0');
                  })
              }
              .width('100%')
              .padding({ left: this.mdp(14), right: this.mdp(8), top: this.mdp(10), bottom: this.mdp(10) })
              .margin({ top: this.mdp(4) })
              .backgroundColor('#FF2C1614')
              .borderRadius(this.mdp(2))
              .borderWidth(this.mdp(1))
              .borderColor('#C49646')
              Text('开启后 runtime 每 10 秒写入 perfil 行到 log.txt（需重启生效）。runtime 已有「性能统计」开关，请优先使用该现有项。')
                .fontSize(this.msp(11)).opacity(0.65).fontColor('#C49646').width('100%')
              Divider().color('#55C49646')
              this.SecTitle('性能 HUD 位置 / 字号')
              this.StepperRow('位置 X', this.hudX, 0, 1000, 10, 'px', 'hudX')
              this.StepperRow('位置 Y', this.hudY, 0, 500, 10, 'px', 'hudY')
              this.StepperRow('字号', this.hudScale, 50, 200, 10, '%', 'hudScale')
              Text('左上角性能监测 HUD 的偏移与缩放。写 mhr.ini 的 hud_x / hud_y / hud_scale（默认 0 / 0 / 100），重启游戏后生效。')
                .fontSize(this.msp(11)).opacity(0.65).fontColor('#C49646').width('100%')
              Divider().color('#55C49646')
              this.ActionRow('捕获当前帧', '执行',
                '写入一次性请求文件 <配置目录>/trazar（内容 completa），runtime 在下一帧抓取完整轨迹。',
                () => { this.requestCfg('trazar', 'completa'); })
              this.ActionRow('保存报告', '说明',
                'v1 仅提供提示：报告保存功能后续版本实现。',
                () => { this.helpKey = this.helpKey === 'act:保存报告' ? '' : 'act:保存报告'; })
              this.ActionRow('分析一帧 GPU 耗时', '执行',
                '写入一次性请求文件 <配置目录>/profile_gpu，runtime 会记录一帧内各渲染通道的 GPU 时间。',
                () => { this.requestCfg('profile_gpu', '1'); })
              Divider().color('#55C49646')
              ForEach(this.flagItems, (f: FlagItem) => {
                if (f.section === 4 && f.group === '') { this.FlagRow(f) }
              }, (f: FlagItem) => f.key + (f.on ? '1' : '0'))
              this.RadioGroup('GPU 遮挡剔除', 'gpuocc', this.groupItems('gpuocc'))
              Divider().color('#55C49646')
              this.SecTitle('驱动环境变量')
              Text('按 NAME=value 设置，下次驱动启动前生效（写入 mhr.ini 的 env.NAME，runtime 加载驱动前读取）')
                .fontSize(this.msp(11)).opacity(0.65).fontColor('#C49646').width('100%')
              Row({ space: 6 }) {
                TextInput({ text: this.envName, placeholder: 'NAME' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.envName = v; })
                TextInput({ text: this.envValue, placeholder: 'value' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.envValue = v; })
                this.Chip('添加', false, () => {
                  this.addEnvVar(this.envName, this.envValue);
                  this.envName = '';
                  this.envValue = '';
                })
              }.width('100%')
              Row({ space: 6 }) {
                this.Chip('TU_DEBUG=nolrz', this.hasEnvToken('TU_DEBUG', 'nolrz'), () => { this.toggleEnvToken('TU_DEBUG', 'nolrz'); })
                this.Chip('TU_DEBUG=sysmem', this.hasEnvToken('TU_DEBUG', 'sysmem'), () => { this.toggleEnvToken('TU_DEBUG', 'sysmem'); })
                this.Chip('TU_DEBUG=noubwc', this.hasEnvToken('TU_DEBUG', 'noubwc'), () => { this.toggleEnvToken('TU_DEBUG', 'noubwc'); })
              }.width('100%')
              Row({ space: 6 }) {
                this.Chip('FD_DEV_FEATURES=enable_tp_ubwc_flag_hint=1',
                  this.hasEnvToken('FD_DEV_FEATURES', 'enable_tp_ubwc_flag_hint=1'),
                  () => { this.toggleEnvToken('FD_DEV_FEATURES', 'enable_tp_ubwc_flag_hint=1'); })
              }.width('100%')
              ForEach(this.envKeys, (n: string, idx: number) => {
                Row({ space: 6 }) {
                  Text(n + '=' + this.envCurrent(n)).fontSize(11).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  this.Chip('删', false, () => { this.removeEnvVar(idx); })
                }.width('100%')
              }, (n: string, idx: number) => idx + ':' + n + '=' + this.envCurrent(n))
            } else if (this.settingsSection === 5) {
              Text('匹配密钥（空 = 公开大厅）').fontSize(12).fontColor('#E2B65C').width('100%')
              TextInput({ text: this.hubKey })
                .fontSize(12).height(34).width('100%')
                .onChange((v: string) => { this.hubKey = v; })
                .onSubmit(() => { this.saveHubKey(); })
              Row({ space: 6 }) {
                this.Chip('保存密钥', false, () => { this.saveHubKey(); })
              }.width('100%')
              Divider().color('#55C49646')
              Text('集会区域服务器（# 开头 = 停用；即改即读，无需重启）').fontSize(12).fontColor('#E2B65C').width('100%')
              ForEach(this.hubServers, (sv: string, idx: number) => {
                Row({ space: 6 }) {
                  Text(sv).fontSize(11).fontColor(sv.indexOf('#') === 0 ? '#88F0E4C8' : '#F0E4C8')
                    .layoutWeight(1).maxLines(1)
                  this.Chip(sv.indexOf('#') === 0 ? '启用' : '停用', false, () => { this.toggleHubServer(idx); })
                  this.Chip('删', false, () => { this.removeHubServer(idx); })
                }.width('100%')
              }, (sv: string, idx: number) => idx + ':' + sv)
              Row({ space: 6 }) {
                TextInput({ text: this.newServer, placeholder: 'host:port (默认 39510)' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.newServer = v; })
                this.Chip('添加', false, () => { this.addHubServer(); })
                this.Chip('恢复默认', false, () => { this.resetHubServers(); })
              }.width('100%')
              Divider().color('#55C49646')
              Text('直接连接（点「删」移除搜索主机）').fontSize(12).fontColor('#E2B65C').width('100%')
              ForEach(this.hubHosts, (h: string, idx: number) => {
                Row({ space: 6 }) {
                  Text(h).fontSize(11).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  this.Chip('删', false, () => { this.removeHubHost(idx); })
                }.width('100%')
              }, (h: string, idx: number) => idx + ':' + h)
              Row({ space: 6 }) {
                TextInput({ text: this.newHost, placeholder: 'IP 或 IP:port' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.newHost = v; })
                this.Chip('添加', false, () => { this.addHubHost(); })
              }.width('100%')
              Text('端口').fontSize(12).fontColor('#E2B65C').width('100%')
              Row({ space: 6 }) {
                TextInput({ text: this.hubPort, placeholder: '39510（0 = 关闭）' })
                  .fontSize(12).height(34).layoutWeight(1)
                  .onChange((v: string) => { this.hubPort = v; })
                this.Chip('保存端口', false, () => { this.saveHubPort(); })
              }.width('100%')
            } else if (this.settingsSection === 6) {
              Row({ space: 8 }) {
                this.Chip('MOD 界面', false, () => { this.openModUi('scripts'); })
                Text('打开 Lua 脚本面板：已加载脚本、脚本错误、重新加载')
                  .fontSize(10).opacity(0.6).fontColor('#F0E4C8').layoutWeight(1)
              }.width('100%')
              Text('MOD 目录：游戏目录/mods/<名称>/（Eden 布局 romfs/ cheats/ …）。\n添加：用下方「添加 MOD 压缩包」选择 .zip，或把 MOD 文件夹放进该目录。\n开关=目录名前加 #（与安卓同语义），资源类改动下次启动生效。')
                .fontSize(11).opacity(0.8).fontColor('#C49646').width('100%')
              Row({ space: 8 }) {
                this.Chip('添加 MOD 压缩包', false, () => { void this.importModZip(); })
                Text('解压到 游戏目录/mods/<zip 文件名>/，资源类 MOD 下次启动生效')
                  .fontSize(10).opacity(0.6).fontColor('#F0E4C8').layoutWeight(1)
              }.width('100%')
              if (this.modMsg.length > 0) {
                Text(this.modMsg).fontSize(11).fontColor('#E2B65C').width('100%')
              }
              Row({ space: 8 }) {
                this.Chip(this.restoreArmed === 'restart' ? '再点一次确认重启' : '重启以应用更改', this.restoreArmed === 'restart',
                  () => { this.restartRuntime(); })
                Text('停止运行时，1.5 秒后自动重新进入游戏（MOD/资源改动生效）')
                  .fontSize(10).opacity(0.6).fontColor('#F0E4C8').layoutWeight(1)
              }.width('100%')
              if (this.modNames.length === 0) {
                Text('（还没有 MOD）').fontSize(12).opacity(0.6).fontColor('#F0E4C8').width('100%')
              }
              ForEach(this.modNames, (m: string) => {
                Row({ space: 6 }) {
                  Text(this.modEnabled(m) ? m : m.substring(1) + '（已停用）')
                    .fontSize(12).fontColor(this.modEnabled(m) ? '#F0E4C8' : '#88F0E4C8')
                    .layoutWeight(1).maxLines(1)
                  this.Chip(this.modEnabled(m) ? '停用' : '启用', false, () => { this.toggleMod(m); })
                  this.Chip(this.restoreArmed === 'mod:' + m ? '再点确认' : '删', false, () => { this.deleteMod(m); })
                }.width('100%')
              }, (m: string) => m)
              Divider().color('#55C49646')
              Text('金手指（mods/<MOD>/cheats/*.txt；.off = 关闭）').fontSize(12).fontColor('#E2B65C').width('100%')
              if (this.cheatFiles.length === 0) {
                Text('（未发现金手指文件）').fontSize(12).opacity(0.6).fontColor('#F0E4C8').width('100%')
              }
              ForEach(this.cheatFiles, (c: CheatFile) => {
                Row({ space: 6 }) {
                  Text(c.mod + ' / ' + c.file).fontSize(12).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  this.Chip(c.off ? '关' : '开', !c.off, () => { this.toggleCheat(c); })
                }.width('100%')
              }, (c: CheatFile) => c.dir + '/' + c.file)
            } else if (this.settingsSection === 7) {
              Text('存档：Switch 原生格式（<配置目录>/save）。备份保存在 config/backups/。')
                .fontSize(11).opacity(0.8).fontColor('#C49646').width('100%')
              Row({ space: 6 }) {
                this.Chip('立即备份', false, () => { this.backupNow(); })
                this.Chip('导出存档（ZIP）', false, () => { void this.exportSaveZip(); })
              }.width('100%')
              Row({ space: 6 }) {
                this.Chip('导入存档（ZIP）', false, () => { void this.importSaveZip(); })
                Text('导入前会自动备份当前存档')
                  .fontSize(10).opacity(0.6).fontColor('#F0E4C8').layoutWeight(1)
              }.width('100%')
              if (this.saveMsg.length > 0) {
                Text(this.saveMsg).fontSize(11).fontColor('#E2B65C').width('100%')
              }
              Text('当前存档').fontSize(12).fontColor('#E2B65C').width('100%')
              ForEach(this.saveFiles, (f: string, idx: number) => {
                Row({ space: 6 }) {
                  Text(f).fontSize(12).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  Text(this.saveSizes[idx]).fontSize(11).opacity(0.6).fontColor('#C49646')
                }.width('100%')
              }, (f: string) => f)
              Divider().color('#55C49646')
              Text('备份（恢复前会先让你再点一次确认）').fontSize(12).fontColor('#E2B65C').width('100%')
              if (this.backups.length === 0) {
                Text('（暂无备份）').fontSize(12).opacity(0.6).fontColor('#F0E4C8').width('100%')
              }
              ForEach(this.backups, (b: string) => {
                Row({ space: 6 }) {
                  Text(b).fontSize(12).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  this.Chip(this.restoreArmed === 'bak:' + b ? '再点确认恢复' : '恢复', false, () => { this.restoreBackup(b); })
                  this.Chip(this.restoreArmed === 'del:' + b ? '再点确认删' : '删', false, () => { this.deleteBackup(b); })
                }.width('100%')
              }, (b: string) => b)
            } else if (this.settingsSection === 8) {
              Text('虚拟手柄（立即生效并保存）').fontSize(12).fontColor('#E2B65C').width('100%')
              Row() {
                Text('显示虚拟手柄').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.showPad })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.showPad = v; this.padPref('tactil', v ? '1' : '0'); })
              }.width('100%').height(34)
              this.StepperRow('不透明度', this.padOpacity, 20, 100, 5, '%', 'padOpacity')
              this.StepperRow('大小', this.padScale, 60, 160, 5, '%', 'padScale')
              Row() {
                Text('摇杆死区 ' + this.padDead + '%').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Slider({ value: this.padDead, min: 0, max: 30, step: 1, style: SliderStyle.OutSet })
                  .width('52%')
                  .selectedColor('#C49646')
                  .onChange((v: number) => {
                    this.padDead = Math.round(v);
                    this.padPref('zona_tactil', '' + this.padDead);
                  })
              }.width('100%').height(36)
              this.StepperRow('滑动速度', this.swipeSpeed, 25, 500, 25, '%', 'swipeSpeed')
              Row() {
                Text('按键滑动切换（滑到相邻键抬起即切）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.slideSwitchOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.slideSwitchOn = v; this.padPref('slide', v ? '1' : '0'); })
              }.width('100%').height(34)
              Row() {
                Text('显示十字键').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.showDpad })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => {
                    if (!v) this.dpadApply(0);
                    this.showDpad = v;
                    this.padPref('show_dpad', v ? '1' : '0');
                  })
              }.width('100%').height(34)
              Row({ space: 6 }) {
                Text('震动反馈').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                ForEach(VIB_OPTS, (c: ChoiceVal) => {
                  this.Chip(c.label, this.vibLevel.toString() === c.value, () => {
                    this.vibLevel = Number(c.value);
                    this.padPref('vibracion', c.value);
                  })
                }, (c: ChoiceVal) => c.value)
              }.width('100%').height(34)
              // 游戏震动（对齐安卓 RiseGameRumbleModule：游戏设的震动值驱动内置马达）
              Row() {
                Text('游戏震动（战斗/受击马达反馈）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.gameRumbleOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => {
                    this.gameRumbleOn = v;
                    this.padPref('game_rumble', v ? '1' : '0');
                    this.rumbleSync();
                  })
              }.width('100%').height(34)
              this.StepperRow('游戏震动强度', this.gameRumbleStrength, 50, 200, 10, '%', 'gameRumbleStrength')
              // 陀螺仪镜头（对齐安卓 RiseGyroMotionModule：样本喂 motionSample）
              Row() {
                Text('陀螺仪镜头（体感转镜头）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.gyroOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => {
                    this.gyroOn = v;
                    this.padPref('gyro', v ? '1' : '0');
                    this.gyroNote = '';
                    void this.gyroSync();
                  })
              }.width('100%').height(34)
              if (this.gyroNote.length > 0) {
                Text(this.gyroNote).fontSize(12).fontColor('#E2B65C').width('100%')
                  .padding({ left: this.mdp(14), bottom: this.mdp(4) })
              }
              this.StepperRow('陀螺仪灵敏度', this.gyroSensitivity, 100, 1000, 25, '%', 'gyroSensitivity')
              this.StepperRow('陀螺仪死区', this.gyroDeadzone, 0, 100, 5, '%', 'gyroDeadzone')
              this.StepperRow('陀螺仪平滑', this.gyroSmoothing, 0, 100, 5, '%', 'gyroSmoothing')
              Row() {
                Text('安卓返回键打开设置').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.androidBackSettings })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.androidBackSettings = v; this.padPref('android_back_settings', v ? '1' : '0'); })
              }.width('100%').height(34)
              this.NoteRow('安卓返回键打开设置（v1）', '仅保存偏好；真实返回键/左边缘手势行为后续版本实现。')
              Row() {
                Text('轻点摇杆触发 L3 / R3').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.stickTapOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.stickTapOn = v; this.padPref('toque_stick', v ? '1' : '0'); })
              }.width('100%').height(34)
              Row() {
                Text('浮动左摇杆').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.floatingStickOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => {
                    this.floatingStickOn = v;
                    this.floatStickVisible = false;
                    if (!v) this.releaseStick();
                    this.padPref('floating_left_stick', v ? '1' : '0');
                  })
              }.width('100%').height(34)
              Row() {
                Text('自动 ZR').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.autoZr })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.autoZr = v; this.padPref('auto_zr', v ? '1' : '0'); })
              }.width('100%').height(34)
              Divider().color('#55C49646')
              this.SecTitle('手势（对齐安卓触屏版）')
              Row() {
                Text('单指冲刺（前推摇杆自动按住 R）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.sprintOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.sprintOn = v; this.padPref('touch_sprint', v ? '1' : '0'); })
              }.width('100%').height(34)
              Row() {
                Text('跑动锁定（抬手继续跑）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.runLockOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.runLockOn = v; this.padPref('touch_runlock', v ? '1' : '0'); })
              }.width('100%').height(34)
              Row() {
                Text('滑动道具轮盘（按住 L 滑动）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.wheelSlideOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.wheelSlideOn = v; this.padPref('touch_wheel', v ? '1' : '0'); })
              }.width('100%').height(34)
              Row() {
                Text('ZL 引线组合（A/X/B 一键组合技）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.wireOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.wireOn = v; this.padPref('touch_wire', v ? '1' : '0'); })
              }.width('100%').height(34)
              Row() {
                Text('滑动镜头（右半屏空白处拖动）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: this.cameraSwipeOn })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.cameraSwipeOn = v; this.padPref('camera_swipe', v ? '1' : '0'); })
              }.width('100%').height(34)
              this.StepperRow('翔虫组合键 ZL 提前量', this.wireLead, 0, 180, 10, 'ms', 'wireLead')
              this.StepperRow('奔跑触发距离', this.sprintDistance, 110, 240, 10, '%', 'sprintDistance')
              this.StepperRow('道具轮盘取消半径', this.cancelRadius, 15, 40, 1, '%', 'cancelRadius')
              Divider().color('#55C49646')
              this.NoteRow('调整 HUD', 'v1 暂不提供 HUD 位置调整，后续版本实现。')
              Divider().color('#55C49646')
              this.SecTitle('布局编辑')
              Row({ space: 6 }) {
                this.Chip(this.editLayout ? '拖动按键中…' : '编辑布局', this.editLayout, () => {
                  if (this.editLayout) { this.saveLayout(); }
                  this.editLayout = !this.editLayout;
                })
                this.Chip('保存', false, () => { this.saveLayout(); })
                this.Chip(this.restoreArmed === 'layout' ? '再点确认重置' : '重置布局', false, () => {
                  if (this.restoreArmed !== 'layout') { this.restoreArmed = 'layout'; return; }
                  this.resetLayout();
                })
              }.width('100%')
              Text(this.editLayout ? '编辑中：直接拖动按键到想要的位置，点「编辑布局」保存并退出。' : '编辑时按键高亮，拖动调整位置；布局保存在本机。')
                .fontSize(11).opacity(0.7).fontColor('#C49646').width('100%')
              this.SecTitle('布局预设')
              Row() {
                Text('布局预设（20 槽）').fontSize(13).fontColor('#F0E4C8').layoutWeight(1)
                this.Chip(this.presetOpen ? '收起' : '展开', this.presetOpen, () => { this.presetOpen = !this.presetOpen; })
              }.width('100%').height(34)
              if (this.presetOpen) {
                ForEach(PRESET_SLOTS, (i: number) => {
                  Row({ space: 4 }) {
                    Text('预设 ' + (i + 1) + (this.presetSaved[i] === true ? '（已保存）' : '（空）'))
                      .fontSize(12).fontColor(this.presetSaved[i] === true ? '#F0E4C8' : '#88F0E4C8').layoutWeight(1)
                    this.Chip('保存', false, () => { void this.saveLayoutPreset(i); })
                    this.Chip('应用', false, () => { void this.applyLayoutPreset(i); })
                    this.Chip('删除', false, () => { void this.deleteLayoutPreset(i); })
                  }.width('100%')
                }, (i: number) => '' + i)
              }
              Row({ space: 6 }) {
                this.Chip('导出布局', false, () => { this.exportLayout(); })
                this.Chip('导入布局', false, () => { this.importLayout(); })
              }.width('100%')
              if (this.layoutMsg.length > 0) {
                Text(this.layoutMsg).fontSize(10).opacity(0.7).fontColor('#C49646').width('100%')
              }
            } else if (this.settingsSection === 9) {
              this.StepperRow('死区', this.padDeadzone, 0, 40, 1, '%', 'padDeadzone')
              this.StepperRow('模拟扳机', this.trigger, 10, 90, 5, '%', 'trigger')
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
                Toggle({ type: ToggleType.Switch, isOn: this.hideOnPad })
                  .selectedColor('#C49646')
                  .onChange((v: boolean) => { this.hideOnPad = v; this.padPref('hide_on_pad', v ? '1' : '0'); })
              }.width('100%').height(34)
              Divider().color('#55C49646')
              Text('实体手柄映射：点目标键循环切换（默认 → A → B → … → 关闭）。写入 mhr.ini，下次游戏启动时生效。')
                .fontSize(11).opacity(0.8).fontColor('#C49646').width('100%')
              ForEach(MAP_PHYS, (p: MapTarget, idx: number) => {
                Row({ space: 6 }) {
                  Text(p.label).fontSize(12).fontColor('#F0E4C8').layoutWeight(1).maxLines(1)
                  this.Chip(this.mapTargetLabel(this.mapValues[idx] === undefined ? '' : this.mapValues[idx]),
                    (this.mapValues[idx] === undefined ? '' : this.mapValues[idx]) !== '', () => { this.cycleMap(idx); })
                }.width('100%')
              }, (p: MapTarget) => p.v)
              Row({ space: 6 }) {
                this.Chip('全部恢复默认', false, () => {
                  for (let i = 0; i < MAP_PHYS.length; i++) {
                    try { mhrise.setIni('map_' + MAP_PHYS[i].v, ''); } catch (e0) { /* ignore */ }
                  }
                  this.loadMapping();
                })
              }.width('100%')
            } else if (this.settingsSection === 10) {
              this.SecTitle('自定义栏')
              Text('每套触控布局内有 1 个基础栏和 20 个自定义栏；每栏分别保存按键位置和组合键。')
                .fontSize(11).opacity(0.7).fontColor('#C49646').width('100%')
              this.ChoiceRow('当前栏', 'combo_lane', COMBO_LANE_VALUES)
              this.ActionRow('重命名当前栏', '说明',
                'v1 仅提供基础栏；自定义栏 1-20 与重命名后续版本实现。',
                () => { this.helpKey = this.helpKey === 'act:重命名当前栏' ? '' : 'act:重命名当前栏'; })
              Divider().color('#55C49646')
              this.SecTitle('组合键（触发键按下时叠加按下输出位）')
              Text('组合优先于 ZL 引线：A/X/B 绑定组合时该键引线不触发；建议把触发键自身也选入输出位（原键位总会照常发送）。')
                .fontSize(10).opacity(0.6).fontColor('#F0E4C8').width('100%')
              ForEach(COMBO_IDX, (i: number) => {
                Column({ space: 4 }) {
                  Row({ space: 6 }) {
                    Text('组合' + (i + 1)).fontSize(13).fontColor('#F0E4C8')
                    Text(this.comboAbbr(i) + (this.combos[i].trigger === '' ? '' : ' ← ' + this.combos[i].trigger))
                      .fontSize(12).opacity(0.85).fontColor('#C49646').layoutWeight(1)
                      .maxLines(1)
                    this.Chip(this.comboOpen === i ? '收起' : '编辑', this.comboOpen === i, () => {
                      this.comboOpen = this.comboOpen === i ? -1 : i;
                    })
                  }.width('100%')
                  if (this.comboOpen === i) {
                    Flex({ wrap: FlexWrap.Wrap }) {
                      ForEach(COMBO_TARGETS, (t: ComboTarget) => {
                        this.Chip(t.label, this.combos[i].bits.indexOf(t.bit) >= 0, () => {
                          this.comboToggleBit(i, t.bit);
                        })
                      }, (t: ComboTarget) => '' + t.bit)
                    }.width('100%')
                    Row({ space: 6 }) {
                      Text('触发键').fontSize(12).fontColor('#F0E4C8')
                      ForEach(COMBO_TRIGS, (t: string) => {
                        this.Chip(t, this.combos[i].trigger === t, () => {
                          this.comboSetTrig(i, this.combos[i].trigger === t ? '' : t);
                        })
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
              this.Chip('重新加载脚本', false, () => { this.reloadLuaScripts(); })
              this.Chip('刷新', false, () => { this.refreshLuaState(); })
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
    } catch (e) { /* ignore */ }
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
      const vb = await store.get('vibracion', '2') as string;
      const cs = await store.get('camera_swipe', '1') as string;
      const tp = await store.get('tactil', '1') as string;
      const ab = await store.get('android_back_settings', '0') as string;
      const ts = await store.get('toque_stick', '1') as string;
      const fl = await store.get('floating_left_stick', '0') as string;
      const az = await store.get('auto_zr', '0') as string;
      const wl = await store.get('wireLead', '70') as string;
      const sd = await store.get('sprintDistance', '170') as string;
      const cr = await store.get('cancelRadius', '24') as string;
      const pdz = await store.get('zona_mando', '12') as string;
      const trg = await store.get('gatillo', '35') as string;
      const rax = await store.get('stick_derecho', '0') as string;
      const hop = await store.get('hide_on_pad', '1') as string;
      this.sprintOn = sp !== '0';
      this.runLockOn = rl !== '0';
      this.wheelSlideOn = ws !== '0';
      this.wireOn = wr === '1';
      this.padOpacity = Number(op);
      this.padScale = Number(sc);
      this.padDead = Number(dz);
      this.showDpad = dp !== '0';
      this.showPad = tp !== '0';
      this.androidBackSettings = ab === '1';
      this.stickTapOn = ts !== '0';
      this.floatingStickOn = fl === '1';
      this.autoZr = az === '1';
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
        const bs = await store.get('combo' + i, '') as string;
        const tg = await store.get('combo_trig' + i, '') as string;
        this.combos[i] = { bits: this.parseBits(bs), trigger: tg };
      }
    } catch (e) { /* ignore */ }
  }

  // ---- 调试：驱动环境变量（mhr.ini 的 env.NAME=value，runtime 加载驱动前读取）----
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
    if (!this.cameraSwipeOn || this.surfW <= 0 || x <= this.surfW * 0.5) return false;
    this.camFingers.set(id, { lastX: x, lastY: y, lastT: t, axes: 0 });
    return true;
  }

  private camSwipeMove(f: CameraFinger, x: number, y: number, t: number): void {
    const h: number = this.surfH;
    if (h <= 0) return;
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

  private camFingerUp(): void {
    // 抬手后若无滑动触点：清 direct 轴掩码并丢弃队列动作（安卓 cameraSwipe(0,0,false)）
    if (this.camFingers.size === 0) {
      try { mhrise.cameraSwipe(0, 0, false); } catch (e) { /* native not loaded */ }
    }
    this.camArmStop();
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

  private onTouchPoint(t: TouchObject, now: number, kind: number): void {
    // kind: 0 down, 1 move, 2 up, 3 cancel
    if (kind === 0) {
      if (!this.camFingerDown(t.id, t.x, t.y, now)) this.sendTouchEx(t.id, t.x, t.y, 1);
    } else if (kind === 1) {
      const f: CameraFinger | undefined = this.camFingers.get(t.id);
      if (f !== undefined) this.camSwipeMove(f, t.x, t.y, now);
      else this.sendTouchEx(t.id, t.x, t.y, 3);
    } else {
      if (this.camFingers.delete(t.id)) this.camFingerUp();
      else this.sendTouchEx(t.id, t.x, t.y, kind === 3 ? 2 : 0);
    }
  }

  // ---- 实体手柄映射（mhr.ini map_<键>；native GpButton 启动时读取）----
  mapTargetLabel(v: string): string {
    for (const t of MAP_TARGETS) {
      if (t.v === v) return t.label;
    }
    return v.length > 0 ? v : '默认';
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
      if (out[i].label === label) { out[i] = { label: label, x: x, y: y }; hit = true; break; }
    }
    if (!hit) out.push({ label: label, x: x, y: y });
    this.layoutPos = out;
  }

  // 当前 layoutPos → JSON（与 'controles'/layout 同格式）。
  private layoutJson(): string {
    let json = '[';
    for (let i = 0; i < this.layoutPos.length; i++) {
      const p = this.layoutPos[i];
      json += (i > 0 ? ',' : '') + '{"label":"' + p.label + '","x":' + p.x + ',"y":' + p.y + '}';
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
      if (label.length > 0 && !Number.isNaN(x) && !Number.isNaN(y)) out.push({ label: label, x: x, y: y });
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
      const raw = await store.get('layout', '') as string;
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

  resetLayout(): void {
    this.layoutPos = [];
    this.editLayout = false;
    this.saveLayout();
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
      this.loadMods();
      this.modMsg = '已添加 MOD: ' + base + '（' + via + '；资源类 MOD 下次启动生效）';
    } catch (e) {
      this.modMsg = '添加失败: ' + this.err(e);
    } finally {
      this.busy = false;
    }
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

  // 着色器准备对话框（对齐 SetupActivity 的 shaderPack 准备步骤；进度为伪进度）
  @Builder
  ShaderDialog() {
    Column({ space: 10 }) {
      Text('准备游戏着色器').fontSize(16).fontWeight(FontWeight.Bold).fontColor('#E2B65C')
      Text('首次启动时 runtime 会在后台编译游戏管线（期间可能出现短暂停顿）。提前完成预热可以减少狩猎开始时的卡顿。' +
        '着色器缓存: ' + (this.shaderCacheInfo.length > 0 ? this.shaderCacheInfo : '暂无，游玩时自动记录'))
        .fontSize(11).fontColor('#C49646').width('100%')
      Progress({ value: this.shaderProg, total: 100, type: ProgressType.Linear })
        .width('100%')
        .color('#C49646')
      Text(this.shaderProg < 90 ? '准备中 ' + this.shaderProg + '%' : '预热队列已就绪，可随时进入游戏。')
        .fontSize(10).opacity(0.8).fontColor('#F0E4C8').width('100%')
      Row({ space: 10 }) {
        Button('跳过并启动').fontSize(12).height(36)
          .onClick(() => { this.finishShaderDlg(); })
        Button('开始').fontSize(12).height(36).backgroundColor('#C49646')
          .onClick(() => { this.finishShaderDlg(); })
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
