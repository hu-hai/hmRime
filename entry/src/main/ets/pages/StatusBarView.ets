/**
 * 任务栏状态区图标的左键快捷菜单（由 StatusBarExtAbility 加载）。
 *
 * 这里跑在应用自己的进程（statusBarView 扩展），不是输入法扩展进程，
 * 所以可以 startAbility 拉起设置窗口；但「中/英切换」必须由持有 librime 的
 * 输入法扩展执行，因此统一走公共事件 hmrime.command 广播：
 *   {cmd:'ascii'}        输入法扩展执行 toggleAscii 并 publish 候选
 *   {cmd:'openSettings'} 输入法扩展侧只能写面板提示（基础模式禁拉 UI）
 *   {cmd:'hide'}         主 UIAbility 执行 removeFromStatusBar
 *
 * 注意：事件里只放动作名，不放任何输入内容；扩展侧收到未知/畸形 payload 直接忽略。
 */
import { common, Want } from '@kit.AbilityKit';
import { commonEventManager } from '@kit.BasicServicesKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/StatusBarView';
const COMMAND_EVENT = 'hmrime.command';

/** 公共事件 payload 的具名类型（ArkTS 不允许匿名对象字面量直接 as 断言） */
class TrayCommandPayload {
  cmd: string;

  constructor(cmd: string) {
    this.cmd = cmd;
  }
}

/** 广播一个托盘动作，失败只记日志（点击不弹错误框，面板本来就会收起） */
export function publishCommand(cmd: string): void {
  const options: commonEventManager.CommonEventPublishData = {
    data: JSON.stringify(new TrayCommandPayload(cmd))
  };
  commonEventManager.publish(COMMAND_EVENT, options, (err: BusinessError) => {
    if (err) {
      hilog.warn(DOMAIN, TAG, 'publish %{public}s failed: %{public}d', cmd, err.code);
      return;
    }
    hilog.info(DOMAIN, TAG, 'command %{public}s published', cmd);
  });
}

@Entry
@Component
struct StatusBarView {
  /** 关掉快捷菜单窗口；没有这个调用点击后窗口会一直挂在状态区外面 */
  private close(): void {
    const ctx = getContext(this) as common.UIExtensionContext;
    ctx.terminateSelf().catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'terminateSelf failed: %{public}d', err.code);
    });
  }

  /** 打开设置窗口：自己的 UIAbility 直接拉起；拉不起来再交给扩展侧提示 */
  private openSettings(): void {
    const ctx = getContext(this) as common.UIExtensionContext;
    const want: Want = {
      bundleName: 'org.hmrime.ime',
      moduleName: 'entry',
      abilityName: 'EntryAbility'
    };
    ctx.startAbility(want).then(() => {
      hilog.info(DOMAIN, TAG, 'settings window started');
    }).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'startAbility failed: %{public}d, fallback to event', err.code);
      publishCommand('openSettings');
    });
    this.close();
  }

  @Builder
  Item(title: string, hint: string, action: () => void) {
    Row() {
      Column() {
        Text(title).fontSize(14).fontColor('#1F2329')
        Text(hint).fontSize(11).fontColor('#8A9099').margin({ top: 2 })
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)

      Text('›').fontSize(16).fontColor('#B4BAC2')
    }
    .width('100%')
    .height(56)
    .padding({ left: 16, right: 16 })
    .alignItems(VerticalAlign.Center)
    .onClick(action)
  }

  build() {
    Column() {
      this.Item('中文 / 英文', '切换当前输入法的工作模式', () => {
        publishCommand('ascii');
        this.close();
      })
      Divider().color('#EDEFF2').margin({ left: 16, right: 16 })
      this.Item('打开设置', '候选数、皮肤、方案与词库', () => {
        this.openSettings();
      })
      Divider().color('#EDEFF2').margin({ left: 16, right: 16 })
      this.Item('隐藏图标', '从任务栏状态区移除（重开应用恢复）', () => {
        publishCommand('hide');
        this.close();
      })
    }
    .width('100%')
    .backgroundColor(Color.White)
    .borderRadius(12)
  }
}