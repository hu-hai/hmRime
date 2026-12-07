import UIAbility from '@ohos.app.ability.UIAbility';
import window from '@ohos.window';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Entry';

export default class EntryAbility extends UIAbility {
  onCreate(): void {
    hilog.info(DOMAIN, TAG, 'onCreate');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Settings');
    // 部署词典表要几十秒到几分钟，锁屏/息屏会冻结进程把部署打断，这里保持亮屏
    try {
      windowStage.getMainWindowSync().setWindowKeepScreenOn(true);
    } catch (e) {
      hilog.warn(0x0A21, 'HmRime/Entry', 'keep screen on failed');
    }
  }
}
