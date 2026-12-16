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
import { RimeEngine } from '../common/RimeEngine';
import { initSharedSandbox } from '../common/SharedDir';
import { privateRimeFilesRoot } from '../common/RimeConfigWriter';
import Want from '@ohos.app.ability.Want';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Entry';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want): void {
    // 隐私合规：onCreate 不碰引擎、不读写文件、不订阅公共事件。
    // 原来这里跑 lua 自检（probeLua + files/lua-probe.txt）并 subscribeSettingsRequest，
    // 那会在用户同意隐私政策之前就动引擎/落文件；现已移到 pages/Settings 的 startup()，
    // 由「同意并继续」触发。这里只留一条日志，首帧照常 loadContent → PrivacyGate。
    hilog.info(DOMAIN, TAG, 'onCreate (privacy-safe)');
    hilog.info(DOMAIN, TAG, 'uidkit probe: %{public}s', uidKitProbe());
    // 无界面部署入口（调试/排障用）：
    //   aa start -a EntryAbility -b org.hmrime.ime --ps hmrimeDeploy 1
    // 输入法扩展只有在有输入会话时才初始化引擎，设备面前没人时无法触发部署；
    // 这个入口让同一套部署逻辑可以在应用进程里跑一遍，日志/失败原因都能拿到。
    const flag: number | string | undefined = want?.parameters?.hmrimeDeploy as number | string | undefined;
    if (flag === 1 || flag === '1') {
      this.deployHeadless();
    }
  }

  private deployHeadless(): void {
    RimeEngine.ensureReady(this.context).then((ok: boolean) => {
      hilog.info(DOMAIN, TAG, 'headless deploy ready=%{public}s', String(ok));
    }).catch((e: Error) => {
      hilog.error(DOMAIN, TAG, 'headless deploy failed: %{public}s', e.message);
    });
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Settings', (err: BusinessError) => {
      if (err && err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}d', err.code);
        return;
      }
      // 共享沙箱（data-group-id）：主入口是可写进程，所以由这里做**唯一一次**幂等迁移
      // （私有 rime-user → 组目录，只补缺、不覆盖、不删源，第二次 migrated=false）。
      // 异步且不 catch 到调用方：拿不到组目录（profile 没授权）只记一行，不影响输入；
      // 放在首帧之后，不让 getGroupDir/迁移拖慢窗口创建。
      initSharedSandbox(this.context, privateRimeFilesRoot(this.context)).catch((e: Error) => {
        hilog.warn(DOMAIN, TAG, 'shared sandbox init failed: %{public}s', e.message);
      });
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