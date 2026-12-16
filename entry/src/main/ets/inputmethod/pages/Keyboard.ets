import { hilog } from '@kit.PerformanceAnalysisKit';
import { buildLetterRows, buildSymbolRows, KeyDef, KEY_HEIGHT_VP } from '../../common/KeyboardLayout';
import { emitSoftKey, registerKeyboardLayerHandler, requestHideKeyboard } from '../../common/KeyboardBus';
import {
  RimeEngine, panelStorage, KEY_PREEDIT, KEY_CANDIDATES, KEY_HIGHLIGHTED, KEY_LAST_PAGE, KEY_PAGE,
  CandidatePage
} from '../../common/RimeEngine';

const DOMAIN: number = 0x0A21;
const TAG: string = 'HmRime/Keyboard';
/** 组字/候选条的刷新周期：键盘页与扩展同进程，直接轮询面板存储最省事 */
const TICK_MS = 120;

@Entry
@Component
struct KeyboardPage {
  @State rows: KeyDef[][] = buildLetterRows();
  @State letterLayer: boolean = true;
  @State shift: boolean = false;
  @State caps: boolean = false;
  @State dark: boolean = true;
  /** 组字串（键盘模式没有独立候选窗，必须画在键盘自己身上） */
  @State preedit: string = '';
  @State candidates: string[] = [];
  @State highlighted: number = 0;
  @State hasMore: boolean = false;
  /** 条上 ‹：本页不是第一页才显示。与候选同源（同一次 publish 写出的页号），
   *  不用本地计数/引擎别名去猜——9 候选时曾经被一次 tick 冲成 0，‹ 消失、热区错位。 */
  @State hasPrev: boolean = false;
  /** 上一帧的页码：页码变了（`=`/`-`、硬件翻页）也要重绘，候选文本可能刚好相同 */
  private wasPage: number = 0;
  /** 键高由扩展按屏幕高度算好塞进来（平板/折叠/手机同一套布局） */
  @StorageLink('keyHeightVp') keyHeight: number = KEY_HEIGHT_VP;
  /** 长按已消费本次点击，避免 onClick 再补一个基准字符 */
  private longPressed: boolean = false;
  private tick: number = -1;
  /** 上次候选 JSON：只用来判断「真的变了」，避免每帧重建列表 */
  private candRaw: string = '';
  /** 上一帧的「已在末页」：它单独变化时也要重绘条，否则 › 出不来 */
  private wasLastPage: boolean = true;

  aboutToAppear(): void {
    this.pull();
    this.tick = setInterval(() => this.pull(), TICK_MS);
    // 扩展按输入框类型推层：数字/电话字段进符号层（第一行是数字），普通文本框回字母层
    registerKeyboardLayerHandler((letterLayer: boolean) => {
      if (letterLayer === this.letterLayer) {
        return;
      }
      this.letterLayer = letterLayer;
      this.rows = letterLayer ? buildLetterRows() : buildSymbolRows();
      hilog.info(DOMAIN, TAG, 'layer switched to %{public}s', letterLayer ? 'letters' : 'symbols');
    });
  }

  aboutToDisappear(): void {
    if (this.tick >= 0) {
      clearInterval(this.tick);
      this.tick = -1;
    }
  }

  private pull(): void {
    const p: string = panelStorage.get<string>(KEY_PREEDIT) ?? '';
    const raw: string = panelStorage.get<string>(KEY_CANDIDATES) ?? '[]';
    const h: number = panelStorage.get<number>(KEY_HIGHLIGHTED) ?? 0;
    const last: boolean = panelStorage.get<boolean>(KEY_LAST_PAGE) ?? true;
    // 页码必须和候选列表一起读：两者由同一次 publish() 写出，单独再问引擎
    // （RimeEngine.view().page）会和正在显示的列表错位。
    const page: number = panelStorage.get<number>(KEY_PAGE) ?? 0;
    const preeditChanged: boolean = p !== this.preedit;
    // last 单独变化（同一串候选跨页文本相同时）也要重绘，否则 › 永远不出现
    if (!preeditChanged && h === this.highlighted && raw === this.candRaw
      && last === this.wasLastPage && page === this.wasPage) {
      return;
    }
    let list: string[] = [];
    try {
      list = JSON.parse(raw) as string[];
    } catch (e) {
      list = [];
    }
    this.preedit = p;
    this.candidates = list;
    this.candRaw = raw;
    this.highlighted = h;
    this.wasLastPage = last;
    this.wasPage = page;
    // › 由「引擎说还有下一页」决定
    this.hasMore = list.length > 0 && !last;
    // ‹ 由「本页不是第一页」决定，页号取自和候选同一次 publish；
    // 不用本地 pageNo 计数（会被任何一次 tick 冲回 0，9 候选时真机上就丢了 ‹）。
    this.hasPrev = list.length > 0 && page > 0;
  }

  /** 条上 ‹：显示页左移一页（引擎页就是显示页，翻不动就不动页码） */
  private prevPage(): void {
    const page: CandidatePage | null = RimeEngine.pagePrev();
    if (page === null) {
      return;
    }
    this.hasPrev = page.hasPrev;
    this.hasMore = page.hasMore;
    hilog.info(DOMAIN, TAG, 'strip page prev -> %{public}d hasPrev=%{public}s',
      page.page, String(page.hasPrev));
    this.pull();
  }

  /** 条上 ›：显示页右移一页 */
  private nextPage(): void {
    const page: CandidatePage | null = RimeEngine.pageNext();
    if (page === null) {
      return;
    }
    this.hasPrev = page.hasPrev;
    this.hasMore = page.hasMore;
    hilog.info(DOMAIN, TAG, 'strip page next -> %{public}d hasPrev=%{public}s',
      page.page, String(page.hasPrev));
    this.pull();
  }

  build() {
    Column() {
      if (this.preedit.length > 0 || this.candidates.length > 0) {
        this.Strip()
      }
      Column() {
        ForEach(this.rows, (row: KeyDef[]) => {
          Row() {
            ForEach(row, (k: KeyDef) => {
              this.KeyButton(k)
            }, (k: KeyDef, idx: number) => `${k.label}-${idx}`)
          }
          .width('100%')
          .height(this.keyHeight)
          .margin({ bottom: 6 })
        }, (row: KeyDef[], idx: number) => `row-${idx}`)
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.End)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 8, right: 8, top: 4, bottom: 8 })
    .backgroundColor(this.dark ? '#1F1F23' : '#E8E8EC')
  }

  /** 组字 + 候选条：键盘模式下它就是候选窗（平台同类型只允许一个面板）。
   *  软键盘场景按两行显示：上面一行是拼音（组字串），下面一行是候选。 */
  @Builder
  Strip() {
    Column() {
      Row() {
        Text(this.preedit.length > 0 ? this.preedit : ' ')
          .fontSize(15)
          .fontColor('#8AB4F8')
          .maxLines(1)
          .width('100%')
      }
      .width('100%')
      .height(22)
      .alignItems(VerticalAlign.Center)
      .padding({ left: 8, right: 8 })

      Row() {
        if (this.hasPrev) {
          Row() {
            SymbolGlyph($r('sys.symbol.chevron_left'))
              .fontSize(18)
              .fontColor([this.dark ? '#F2F2F5' : '#1A1A1A'])
              .width(18)
              .height(18)
          }
          .width(28)
          .height(28)
          // 固定宽、不参与收缩：9 候选把 Scroll 撑满时也不许把按钮挤成 0 宽
          .flexShrink(0)
          .justifyContent(FlexAlign.Center)
          .borderRadius(6)
          .accessibilityText('上一页')
          .onClick(() => this.prevPage())
        }
        Scroll() {
          Row() {
            ForEach(this.candidates, (text: string, i: number) => {
              Text(`${i + 1}.${text}`)
                .fontSize(16)
                .fontColor(i === this.highlighted ? '#FFFFFF' : (this.dark ? '#ECECF1' : '#1A1A1A'))
                .backgroundColor(i === this.highlighted ? '#0A6CFF' : Color.Transparent)
                .borderRadius(6)
                .padding({ left: 8, right: 8, top: 2, bottom: 2 })
                .margin({ right: 4 })
                .onClick(() => {
                  // 当前页内 1-based 序号：Rime 的全局序号翻页后会选错行
                  if (RimeEngine.selectFromDigit(i + 1)) {
                    hilog.info(DOMAIN, TAG, 'strip select %{public}d', i + 1);
                  }
                })
            }, (text: string, i: number) => `${i}-${text}`)
          }
        }
        .scrollable(ScrollDirection.Horizontal)
        // 边界反馈：横向滑到左右边界要有回弹（官方检查项）。Spring 会在内容不足一屏时
        // 什么都不做——候选少时也必须有反馈，所以 alwaysEnabled。回弹只平移被裁剪的
        // Scroll 视口内内容，不改变 Scroll 宽度，两侧 ‹ › 的布局与热区不受影响。
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .layoutWeight(1)
        .flexShrink(1)
        .align(Alignment.Start)
        if (this.hasMore) {
          Row() {
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(18)
              .fontColor([this.dark ? '#F2F2F5' : '#1A1A1A'])
              .width(18)
              .height(18)
          }
          .width(28)
          .height(28)
          .flexShrink(0)
          .justifyContent(FlexAlign.Center)
          .borderRadius(6)
          .accessibilityText('下一页')
          .onClick(() => this.nextPage())
        }
      }
      .width('100%')
      .height(34)
      .alignItems(VerticalAlign.Center)
      .padding({ left: 6, right: 6 })
    }
    .width('100%')
    .height(56)
    .justifyContent(FlexAlign.Center)
  }
  @Builder
  KeyButton(k: KeyDef) {
    Text(this.labelOf(k))
      .fontSize(16)
      .fontColor(this.dark ? '#F2F2F5' : '#1A1A1A')
      .textAlign(TextAlign.Center)
      .layoutWeight(k.weight)
      .height('100%')
      .borderRadius(6)
      .backgroundColor(this.bgOf(k))
      .margin({ left: 3, right: 3 })
      .gesture(
        LongPressGesture({ repeat: false, duration: 420 })
          .onAction(() => {
            if (k.alt === undefined || k.alt === '') {
              return;
            }
            this.longPressed = true;
            // 长按输出次要字符：借 base 字段传给扩展，shift=false
            const altKey: KeyDef = {
              label: k.alt, code: k.code, weight: k.weight, action: '', base: k.alt, alt: k.alt
            };
            emitSoftKey(altKey, false, false);
          })
      )
      .onClick(() => {
        if (this.longPressed) {
          this.longPressed = false;
          return;
        }
        this.onKey(k)
      })
  }

  private labelOf(k: KeyDef): string {
    if (k.base === undefined || k.base === '') {
      return k.label;
    }
    if (this.shift !== this.caps) {
      return k.base.toUpperCase();
    }
    return k.base;
  }

  private bgOf(k: KeyDef): string {
    const isFn: boolean = k.action !== '';
    if (isFn) {
      if ((k.action === 'shift' && this.shift) || (k.action === 'caps' && this.caps)) {
        return this.dark ? '#0A6CFF' : '#0A6CFF';
      }
      return this.dark ? '#2C2C33' : '#D2D2D9';
    }
    return this.dark ? '#34343C' : '#FFFFFF';
  }

  private onKey(k: KeyDef): void {
    hilog.info(DOMAIN, TAG, 'soft key %{public}s action=%{public}s shift=%{public}s caps=%{public}s',
      k.label, k.action, String(this.shift), String(this.caps));

    if (k.action === 'hide') {
      requestHideKeyboard();
      return;
    }
    if (k.action === 'shift') {
      this.shift = !this.shift;
      return;
    }
    if (k.action === 'caps') {
      this.caps = !this.caps;
      return;
    }
    if (k.action === 'layer') {
      this.letterLayer = !this.letterLayer;
      this.rows = this.letterLayer ? buildLetterRows() : buildSymbolRows();
      // 诊断：真机 19:45 点「符」无变化，先证明行到底换没换（rows 首行首键会变）
      hilog.info(DOMAIN, TAG, 'layer toggle -> %{public}s rows=%{public}d first=%{public}s',
        this.letterLayer ? 'letters' : 'symbols', this.rows.length,
        this.rows.length > 0 && this.rows[0].length > 0 ? this.rows[0][0].label : '');
      return;
    }

    emitSoftKey(k, this.shift !== this.caps, this.caps);
    if (this.shift && this.shift !== this.caps) {
      // 单击 Shift 只作用于下一个字符
      this.shift = false;
    }
  }
}
