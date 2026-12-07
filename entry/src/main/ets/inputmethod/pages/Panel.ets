/**
 * 候选窗面板。
 *
 * 不使用 @LocalStorageLink：真机实测 setUiContent(path, storage) 传进去的 LocalStorage
 * 并没有绑定到这一页（页里读到的一直是初始值），但同一进程里模块级的 panelStorage
 * 与扩展写的是同一个实例，所以这里改为定时读 panelStorage 并写进 @State。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { RimeEngine, panelStorage, KEY_PREEDIT, KEY_CANDIDATES, KEY_HIGHLIGHTED, KEY_CURSOR, KEY_ASCII }
  from '../../common/RimeEngine';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Panel';
const TICK_MS = 80;

@Entry
@Component
struct CandidatePanel {
  @State preedit: string = '';
  @State candRaw: string = '[]';
  @State highlighted: number = 0;
  @State cursor: number = 0;
  @State ascii: boolean = false;
  private timer: number = -1;

  aboutToAppear(): void {
    this.pull();
    this.timer = setInterval(() => this.pull(), TICK_MS);
    hilog.info(DOMAIN, TAG, 'panel page aboutToAppear');
  }

  aboutToDisappear(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
  }

  /** 从模块级 panelStorage 取最新状态 */
  private pull(): void {
    const p: string = panelStorage.get<string>(KEY_PREEDIT) ?? '';
    const c: string = panelStorage.get<string>(KEY_CANDIDATES) ?? '[]';
    const h: number = panelStorage.get<number>(KEY_HIGHLIGHTED) ?? 0;
    const cur: number = panelStorage.get<number>(KEY_CURSOR) ?? 0;
    const asc: boolean = panelStorage.get<boolean>(KEY_ASCII) ?? false;
    if (p === this.preedit && c === this.candRaw && h === this.highlighted && cur === this.cursor
      && asc === this.ascii) {
      return;
    }
    this.preedit = p;
    this.candRaw = c;
    this.highlighted = h;
    this.cursor = cur;
    this.ascii = asc;
    hilog.info(DOMAIN, TAG, 'state preedit="%{public}s" cands=%{public}d hl=%{public}d cur=%{public}d',
      p, c.length, h, cur);
  }

  private candidates(): string[] {
    if (this.candRaw.length === 0) {
      return [];
    }
    try {
      return JSON.parse(this.candRaw) as string[];
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'parse candidates failed');
      return [];
    }
  }

  /** 组合串 + 光标（用 | 标记，librime 的 cursor 是串内位置） */
  private preeditWithCaret(): string {
    const n: number = this.preedit.length;
    let c: number = this.cursor;
    if (c < 0 || c > n) {
      c = n;
    }
    return `${this.preedit.substring(0, c)}|${this.preedit.substring(c)}`;
  }

  private pick(idx: number): void {
    hilog.info(DOMAIN, TAG, 'pick %{public}d', idx);
    RimeEngine.selectFromPanel(idx);
    this.pull();
  }

  build() {
    Row({ space: 10 }) {
      // 中/英状态：蓝色=中文，灰色=英文（Shift 轻按切换）
      Text(this.ascii ? '英' : '中')
        .fontSize(11)
        .fontColor(Color.White)
        .backgroundColor(this.ascii ? '#9AA0A6' : '#1A73E8')
        .borderRadius(4)
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        .textAlign(TextAlign.Center)

      if (this.preedit.length > 0) {
        Text(this.preeditWithCaret())
          .fontSize(17)
          .fontColor('#1A73E8')
          .constraintSize({ maxWidth: 320 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Divider()
          .vertical(true)
          .height(18)
          .color('#DADCE0')
      }

      if (this.candidates().length === 0) {
        Text(this.preedit.length > 0 ? '' : '鸿蒙 Rime · 就绪')
          .fontSize(11)
          .fontColor('#9AA0A6')
      } else {
        Row({ space: 10 }) {
          ForEach(this.candidates(), (text: string, idx: number) => {
            Row({ space: 3 }) {
              Text(`${idx + 1}`).fontSize(9).fontColor('#9AA0A6')
              Text(text).fontSize(17).fontColor('#202124')
            }
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(4)
            .backgroundColor(idx === this.highlighted ? '#E8F0FE' : Color.Transparent)
            .onClick(() => this.pick(idx))
          }, (text: string, idx: number) => `${idx}-${text}`)
        }
        .width('100%')
        .justifyContent(FlexAlign.Start)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 10, right: 10 })
    .alignItems(VerticalAlign.Center)
    .backgroundColor('#FFFFFF')
    .borderRadius(8)
  }
}