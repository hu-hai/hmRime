import UIAbility from '@ohos.app.ability.UIAbility';
import window from '@ohos.window';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Entry';

export default class EntryAbility extends UIAbility {
  onCreate(): void {
    // 隐私合规：onCreate 不碰引擎、不读写文件、不订阅公共事件。
    // 原来这里跑 lua 自检（probeLua + files/lua-probe.txt）并 subscribeSettingsRequest，
    // 那会在用户同意隐私政策之前就动引擎/落文件；现已移到 pages/Settings 的 startup()，
    // 由「同意并继续」触发。这里只留一条日志，首帧照常 loadContent → PrivacyGate。
    hilog.info(DOMAIN, TAG, 'onCreate (privacy-safe)');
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
