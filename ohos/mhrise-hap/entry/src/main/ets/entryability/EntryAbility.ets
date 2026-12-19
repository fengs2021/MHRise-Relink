import { UIAbility, AbilityConstant, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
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
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(0x4D485249, 'MHRiseShell', 'loadContent failed: %{public}d', err.code);
      }
      try {
        const win: window.Window = windowStage.getMainWindowSync();
        win.setWindowLayoutFullScreen(true);
        win.setWindowSystemBarEnable([]);
        win.setWindowKeepScreenOn(true);
      } catch (e) {
        hilog.warn(0x4D485249, 'MHRiseShell', 'fullscreen setup failed: %{public}s', JSON.stringify(e));
      }
    });
  }

  onWindowStageDestroy(): void {
    try { mhrise.stopRuntime(); } catch (e) { /* ignore */ }
  }
}
