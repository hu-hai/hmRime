/**
 * 应用主 UIAbility：只负责承载设置页窗口。
 *
 * 注：应用/输入法 subtype 的图标由资源侧提供（input_method_config.json 的 subtype
 * icon 指向透明底线稿 ic_ime_symbol），不再向 PC 任务栏状态区额外注册图标
 * ——输入法自身的状态区图标已足够，用户明确不要第二个。
 *
 * 隐私：onCreate 不碰引擎、不读写用户文件、不订阅公共事件（历史问题已修）。
 */
import UIAbility from '@ohos.app.ability.UIAbility';
import window from '@ohos.window';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { uidKitProbe } from '../common/UidKitProbe';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Entry';

export default class EntryAbility extends UIAbility {
  onCreate(): void {
    // 隐私合规：onCreate 不碰引擎、不读写文件、不订阅公共事件。
    // 原来这里跑 lua 自检（probeLua + files/lua-probe.txt）并 subscribeSettingsRequest，
    // 那会在用户同意隐私政策之前就动引擎/落文件；现已移到 pages/Settings 的 startup()，
    // 由「同意并继续」触发。这里只留一条日志，首帧照常 loadContent → PrivacyGate。
    hilog.info(DOMAIN, TAG, 'onCreate (privacy-safe)');
    hilog.info(DOMAIN, TAG, 'uidkit probe: %{public}s', uidKitProbe());
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Settings', (err: BusinessError) => {
      if (err && err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}d', err.code);
      }
    });
    // 部署词典表要几十秒到几分钟，锁屏/息屏会冻结进程把部署打断，这里保持亮屏
    try {
      windowStage.getMainWindowSync().setWindowKeepScreenOn(true);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'keep screen on failed');
    }
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, TAG, 'window stage destroyed');
  }
}