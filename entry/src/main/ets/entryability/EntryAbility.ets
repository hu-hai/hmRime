import UIAbility from '@ohos.app.ability.UIAbility';
import window from '@ohos.window';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { loadSettings, publishSettings, subscribeSettingsRequest } from '../common/Settings';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Entry';

export default class EntryAbility extends UIAbility {
  onCreate(): void {
    hilog.info(DOMAIN, TAG, 'onCreate');
    // 输入法扩展首次启动时自己的沙箱里没有设置文件，会发请求；这里把我这份回给它。
    subscribeSettingsRequest(() => {
      // 先按盘上的文件刷新一次，避免回给扩展的是内存里的默认值
      publishSettings(loadSettings(this.context));
    });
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
