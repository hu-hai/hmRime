/**
 * 输入法状态栏面板（PanelType.STATUS_BAR）。
 *
 * 真机结论（2026-12-07）：这个面板只能在输入会话里显示——没有焦点编辑框时
 * show() 报 12800003。所以它不等同于「系统状态栏常驻」，
 * 但会话期间它能停在屏幕右上角，用来承接「⚙ 设置」这类全局入口，
 * 从而不占用候选窗的横向空间。
 *
 * 与候选面板同属扩展进程，点击时直接写模块级的 panelStorage，
 * 候选面板轮询到 KEY_OPEN_SETTINGS 就切到设置视图。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { RimeEngine, panelStorage, KEY_ASCII, KEY_OPEN_SETTINGS } from '../../common/RimeEngine';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/StatusBar';

@Entry
@Component
struct StatusBarPanel {
  @State ascii: boolean = false;
  private timer: number = -1;

  aboutToAppear(): void {
    this.pull();
    this.timer = setInterval(() => this.pull(), 120);
    hilog.info(DOMAIN, TAG, 'status bar page aboutToAppear');
  }

  aboutToDisappear(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  private pull(): void {
    const a: boolean = panelStorage.get<boolean>(KEY_ASCII) ?? false;
    if (a !== this.ascii) {
      this.ascii = a;
    }
  }

  build() {
    Row({ space: 6 }) {
      // 中/英 状态：候选窗里不再显示，只在这里显示；点击也可切换（轻按 Shift 同样有效）
      Text(this.ascii ? '英' : '中')
        .fontSize(11)
        .fontColor(Color.White)
        .backgroundColor(this.ascii ? '#9AA0A6' : '#1A73E8')
        .borderRadius(4)
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        .onClick(() => {
          hilog.info(DOMAIN, TAG, 'status bar toggle ascii');
          RimeEngine.toggleAscii();
          this.pull();
        })

      // 设置入口：拉起独立的设置窗口（普通 UIAbility 窗口，不依附输入框）
      Text('⚙')
        .fontSize(13)
        .fontColor('#1A73E8')
        .backgroundColor('#FFFFFF')
        .borderRadius(4)
        .width(24)
        .height(20)
        .textAlign(TextAlign.Center)
        .onClick(() => {
          hilog.info(DOMAIN, TAG, 'status bar settings clicked');
          try {
            (getContext(this) as common.UIExtensionContext).startAbility({
              bundleName: 'org.hmrime.ime',
              abilityName: 'EntryAbility',
            }, (err) => {
              hilog.info(DOMAIN, TAG, 'open settings cb: %{public}s', String(err));
            });
          } catch (e) {
            hilog.error(DOMAIN, TAG, 'open settings failed: %{public}s', JSON.stringify(e));
          }
        })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .backgroundColor('#F2FFFFFF')
    .borderRadius(6)
  }
}