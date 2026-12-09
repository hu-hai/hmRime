/**
 * PC 任务栏状态区（托盘）图标对应的视图扩展。
 *
 * 系统行为：EntryAbility 里调用 statusBarManager.addToStatusBar() 注册图标后，
 * 用户左键点击图标 → 系统按 StatusBarItem.quickOperation（title / height /
 * moduleName / abilityName）拉起本扩展，并把 pages/StatusBarView 加载进那个
 * 弹出窗口；窗口高度由 quickOperation.height 决定。
 *
 * 本扩展只负责承载页面，具体动作（中英切换 / 打开设置 / 隐藏图标）都在
 * pages/StatusBarView.ets 里，通过公共事件 hmrime.command 广播出去。
 */
import { StatusBarViewExtensionAbility } from '@kit.DeskTopExtensionKit';
import { Want, UIExtensionContentSession } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/StatusBarExt';

export default class StatusBarExtAbility extends StatusBarViewExtensionAbility {
  onCreate(): void {
    hilog.info(DOMAIN, TAG, 'onCreate');
  }

  onSessionCreate(want: Want, session: UIExtensionContentSession): void {
    hilog.info(DOMAIN, TAG, 'onSessionCreate');
    try {
      session.loadContent('pages/StatusBarView');
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}s', (e as Error).message);
    }
  }

  onSessionDestroy(session: UIExtensionContentSession): void {
    hilog.info(DOMAIN, TAG, 'onSessionDestroy');
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'onDestroy');
  }
}