/**
 * 应用主 UIAbility：承载设置页窗口，并在 PC 上把图标挂到任务栏状态区（托盘）。
 *
 * 隐私：onCreate 不碰引擎、不读写用户文件、不订阅公共事件（历史问题已修）。
 * 托盘图标只在 onWindowStageCreate 里加，失败只记日志，绝不影响启动。
 */
import UIAbility from '@ohos.app.ability.UIAbility';
import window from '@ohos.window';
import { image } from '@kit.ImageKit';
import { commonEventManager } from '@kit.BasicServicesKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { statusBarManager } from '@kit.DeskTopExtensionKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Entry';

/** 托盘快捷菜单通过公共事件下发动作；payload 只有 {cmd}，不含任何输入内容 */
const COMMAND_EVENT = 'hmrime.command';
/** 左键快捷菜单窗口高度：3 行 × 56 + 分隔线/圆角余量 */
const QUICK_OP_HEIGHT = 200;

export default class EntryAbility extends UIAbility {
  private trayAdded: boolean = false;
  private cmdSubscriber: commonEventManager.CommonEventSubscriber | undefined = undefined;

  onCreate(): void {
    // 隐私合规：onCreate 不碰引擎、不读写文件、不订阅公共事件。
    // 原来这里跑 lua 自检（probeLua + files/lua-probe.txt）并 subscribeSettingsRequest，
    // 那会在用户同意隐私政策之前就动引擎/落文件；现已移到 pages/Settings 的 startup()，
    // 由「同意并继续」触发。这里只留一条日志，首帧照常 loadContent → PrivacyGate。
    hilog.info(DOMAIN, TAG, 'onCreate (privacy-safe)');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Settings', (err: BusinessError) => {
      if (err && err.code) {
        hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}d', err.code);
        return;
      }
      // 等首帧内容就绪再加托盘图标：addToStatusBar 要求有前台窗口上下文
      this.addTrayIcon();
      this.subscribeTrayCommands();
    });
    // 部署词典表要几十秒到几分钟，锁屏/息屏会冻结进程把部署打断，这里保持亮屏
    try {
      windowStage.getMainWindowSync().setWindowKeepScreenOn(true);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'keep screen on failed');
    }
  }

  onWindowStageDestroy(): void {
    this.removeTrayIcon();
    this.unsubscribeTrayCommands();
    hilog.info(DOMAIN, TAG, 'window stage destroyed');
  }

  onDestroy(): void {
    this.removeTrayIcon();
    this.unsubscribeTrayCommands();
  }

  /** rawfile 里的单色 PNG → PixelMap（系统按壁纸明暗二选一，所以必须一白一黑） */
  private async loadTrayIcon(fileName: string): Promise<image.PixelMap> {
    const data: Uint8Array = await this.context.resourceManager.getRawFileContent(fileName);
    const src: image.ImageSource = image.createImageSource(data.slice().buffer as ArrayBuffer);
    const pm: image.PixelMap = await src.createPixelMap();
    return pm;
  }

  private async addTrayIcon(): Promise<void> {
    if (this.trayAdded) {
      return;
    }
    try {
      const white: image.PixelMap = await this.loadTrayIcon('ic_tray_white.png');
      const black: image.PixelMap = await this.loadTrayIcon('ic_tray_black.png');
      const item: statusBarManager.StatusBarItem = {
        icons: { white: white, black: black },
        quickOperation: {
          title: '橙子Rime输入法',
          height: QUICK_OP_HEIGHT,
          moduleName: 'entry',
          abilityName: 'StatusBarExtAbility'
        },
        hoverTips: '橙子Rime输入法'
      };
      statusBarManager.addToStatusBar(this.context, item);
      this.trayAdded = true;
      hilog.info(DOMAIN, TAG, 'tray icon added');
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'addToStatusBar failed: %{public}d %{public}s', err.code, err.message);
    }
  }

  private removeTrayIcon(): void {
    if (!this.trayAdded) {
      return;
    }
    try {
      statusBarManager.removeFromStatusBar(this.context);
      hilog.info(DOMAIN, TAG, 'tray icon removed');
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'removeFromStatusBar failed: %{public}d %{public}s', err.code, err.message);
    }
    this.trayAdded = false;
  }

  private subscribeTrayCommands(): void {
    if (this.cmdSubscriber !== undefined) {
      return;
    }
    try {
      this.cmdSubscriber = commonEventManager.createSubscriberSync({ events: [COMMAND_EVENT] });
      commonEventManager.subscribe(this.cmdSubscriber,
        (err: BusinessError, data: commonEventManager.CommonEventData) => {
          if (err) {
            hilog.warn(DOMAIN, TAG, 'command event error: %{public}d', err.code);
            return;
          }
          this.onTrayCommand(data.data ?? '');
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'subscribe commands failed: %{public}s', (e as Error).message);
    }
  }

  private unsubscribeTrayCommands(): void {
    if (this.cmdSubscriber === undefined) {
      return;
    }
    try {
      commonEventManager.unsubscribe(this.cmdSubscriber);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'unsubscribe commands failed');
    }
    this.cmdSubscriber = undefined;
  }

  /**
   * 托盘动作（主进程侧）：openSettings 把窗口拉到前台；hide 移除图标。
   * ascii 由输入法扩展处理，这里只记日志。
   */
  private onTrayCommand(payload: string): void {
    let cmd: string = '';
    try {
      const obj: Record<string, string> = JSON.parse(payload) as Record<string, string>;
      cmd = obj['cmd'] ?? '';
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'bad command payload');
      return;
    }
    if (cmd === 'hide') {
      this.removeTrayIcon();
      return;
    }
    if (cmd === 'openSettings') {
      try {
        this.context.startAbility({
          bundleName: 'org.hmrime.ime',
          moduleName: 'entry',
          abilityName: 'EntryAbility'
        });
        hilog.info(DOMAIN, TAG, 'settings window brought to front');
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'bring to front failed: %{public}s', (e as Error).message);
      }
      return;
    }
    hilog.info(DOMAIN, TAG, 'tray command ignored here: %{public}s', cmd);
  }
}