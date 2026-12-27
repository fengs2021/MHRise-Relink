import { UIAbility, AbilityConstant, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import mhrise from 'libmhrise.so';

export default class EntryAbility extends UIAbility {
  onBackground(): void {
    try { mhrise.appEvent(1); } catch (e) { /* runtime not started */ }
  }

  onForeground(): void {
    try { mhrise.appEvent(0); } catch (e) { /* runtime not started */ }
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x4D485249, 'MHRiseShell', 'EntryAbility onCreate (scaffold)');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', async (err) => {
      if (err.code) {
        hilog.error(0x4D485249, 'MHRiseShell', 'loadContent failed: %{public}d', err.code);
      }
      try {
        const win: window.Window = windowStage.getMainWindowSync();
        win.setWindowKeepScreenOn(true);
        // 窗口偏好（设置面板写 'window' store）：cutout=1(默认) 全屏铺到挖孔区；
        // system_bars=1 显示系统栏。与安卓 cutout / system_bars 两开关同义。
        let cutout = '1';
        let bars = '0';
        try {
          const store = await preferences.getPreferences(this.context, 'window');
          cutout = await store.get('win_cutout', '1') as string;
          bars = await store.get('win_system_bars', '0') as string;
        } catch (e0) { /* defaults */ }
        win.setWindowLayoutFullScreen(cutout !== '0');
        win.setWindowSystemBarEnable(bars === '1' ? ['status', 'navigation'] : []);
      } catch (e) {
        hilog.warn(0x4D485249, 'MHRiseShell', 'fullscreen setup failed: %{public}s', JSON.stringify(e));
      }
    });
  }

  onWindowStageDestroy(): void {
    try { mhrise.stopRuntime(); } catch (e) { /* ignore */ }
  }
}
