/**
 * 状态栏小面板（PanelType.STATUS_BAR）：只显示中/英状态。
 *
 * 这是一个 spike：先验证 2in1 上第三方输入法能否创建并常驻 STATUS_BAR 面板，
 * 以及 setUiContent 是否对它生效。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { panelStorage, KEY_ASCII } from '../../common/RimeEngine';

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
      hilog.info(DOMAIN, TAG, 'status ascii=%{public}s', String(a));
    }
  }

  build() {
    Row() {
      Text(this.ascii ? '英' : '中')
        .fontSize(12)
        .fontColor(Color.White)
        .backgroundColor(this.ascii ? '#9AA0A6' : '#1A73E8')
        .borderRadius(6)
        .padding({ left: 8, right: 8, top: 3, bottom: 3 })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .backgroundColor('#00000000')
  }
}