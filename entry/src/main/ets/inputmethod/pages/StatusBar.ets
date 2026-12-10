/**
 * 输入法状态窗口（PanelType.STATUS_BAR）——中/英状态 + ⚙ 设置 + Ω 符号面板。
 *
 * 真机结论（2026-12-07）：这个面板只能在输入会话里显示（没有焦点编辑框时 show() 报
 * 12800003），所以它不是系统状态栏常驻，而是会话期间停在屏幕右上角的小窗。
 *
 * 2026-12-10：符号入口从候选第一行挪到这里（候选行横向空间紧张，且符号属于低频功能）。
 * 点 Ω 后状态窗自己变宽变高、就地展开为符号面板；尺寸经 RimeEngine.requestStatusSize
 * 报给扩展进程 resize（窗口单位是 px，页面是 vp，换算在扩展侧做）。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import {
  RimeEngine, panelStorage, commitTextDirect, KEY_ASCII
} from '../../common/RimeEngine';
import { loadSettings, RimeSettings } from '../../common/Settings';
import { colorsOf, loadCustomSkins, loadSkinId, SkinColors } from '../../common/Skin';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/StatusBar';

/** 收起/展开后的窗口尺寸（vp） */
const COLLAPSED_W = 84;
const COLLAPSED_H = 30;
const EXPANDED_W = 360;
const EXPANDED_H = 300;

/** 符号面板：每页 40 个（8 列 × 5 行），比候选窗里的 30 个更能一屏看全 */
const SYM_PAGE = 40;
/** 分类数量超过这个数才显示「可左右滑动」提示 */
const TAB_HINT_FROM = 4;

interface SymCategory {
  label: string;
  items: string[];
}

interface SymFile {
  categories: SymCategory[];
}

@Entry
@Component
struct StatusBarPanel {
  @State ascii: boolean = false;
  @State expanded: boolean = false;
  /** 符号分类与当前页 */
  @State cats: SymCategory[] = [];
  @State tab: number = 0;
  @State page: number = 0;
  /** 皮肤 / 字号 / 明暗：让符号面板跟候选窗一致 */
  @State skinId: string = 'light';
  @State fontSize: number = 17;
  @State dark: boolean = false;
  @State tabHint: boolean = false;
  private timer: number = -1;

  aboutToAppear(): void {
    this.loadStyle();
    this.loadSymbols(false);
    this.pull();
    this.timer = setInterval(() => this.pull(), 120);
    hilog.info(DOMAIN, TAG, 'status bar page aboutToAppear');
  }

  aboutToDisappear(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    if (this.expanded) {
      this.expanded = false;
      RimeEngine.requestStatusSize(COLLAPSED_W, COLLAPSED_H);
    }
  }

  private loadStyle(): void {
    try {
      const ctx: common.Context = getContext(this) as common.Context;
      loadCustomSkins(ctx);
      this.skinId = loadSkinId(ctx);
      const s: RimeSettings = loadSettings(ctx);
      if (s.skin.length > 0) {
        this.skinId = s.skin;
      }
      this.fontSize = s.fontSize;
      this.dark = s.darkMode === 'dark';
      if (s.darkMode === 'auto') {
        const cfg = ctx.resourceManager.getConfigurationSync();
        this.dark = cfg.colorMode === 0;
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'status bar style load failed');
    }
  }

  private colors(): SkinColors {
    return colorsOf(this.skinId, this.dark);
  }

  private pull(): void {
    const a: boolean = panelStorage.get<boolean>(KEY_ASCII) ?? false;
    if (a !== this.ascii) {
      this.ascii = a;
    }
  }

  /** 读 rawfile/symbols.json（随包分发，不联网） */
  private loadSymbols(force: boolean): void {
    if (!force && this.cats.length > 0) {
      return;
    }
    try {
      const ctx: common.Context = getContext(this) as common.Context;
      const data: Uint8Array = ctx.resourceManager.getRawFileContentSync('symbols.json');
      const text: string = util.TextDecoder.create('utf-8').decodeToString(data);
      const parsed = JSON.parse(text) as SymFile;
      this.cats = Array.isArray(parsed.categories) ? parsed.categories : [];
      hilog.info(DOMAIN, TAG, 'symbols loaded cats=%{public}d', this.cats.length);
    } catch (e) {
      this.cats = [];
      hilog.warn(DOMAIN, TAG, 'symbols.json load failed: %{public}s', (e as Error).message);
    }
  }

  private openSymbols(): void {
    this.loadStyle();
    this.loadSymbols(true);
    this.expanded = true;
    this.tab = 0;
    this.page = 0;
    this.tabHint = this.cats.length > TAB_HINT_FROM;
    RimeEngine.requestStatusSize(EXPANDED_W, EXPANDED_H);
    hilog.info(DOMAIN, TAG, 'symbols open cats=%{public}d', this.cats.length);
  }

  private closeSymbols(): void {
    this.expanded = false;
    RimeEngine.requestStatusSize(COLLAPSED_W, COLLAPSED_H);
    hilog.info(DOMAIN, TAG, 'symbols close');
  }

  private curItems(): string[] {
    if (this.tab < 0 || this.tab >= this.cats.length) {
      return [];
    }
    const cat: SymCategory = this.cats[this.tab];
    return Array.isArray(cat.items) ? cat.items : [];
  }

  private pageCount(): number {
    const n: number = this.curItems().length;
    return n === 0 ? 1 : Math.ceil(n / SYM_PAGE);
  }

  private pageItems(): string[] {
    const items: string[] = this.curItems();
    const start: number = this.page * SYM_PAGE;
    return items.slice(start, start + SYM_PAGE);
  }

  private goPage(delta: number): void {
    const next: number = Math.max(0, Math.min(this.page + delta, this.pageCount() - 1));
    if (next !== this.page) {
      this.page = next;
    }
  }

  private insertSymbol(s: string): void {
    const ok: boolean = commitTextDirect(s);
    hilog.info(DOMAIN, TAG, 'symbol "%{public}s" commit=%{public}s', s, String(ok));
  }

  private selectTab(i: number): void {
    this.tab = i;
    this.page = 0;
  }

  build() {
    if (this.expanded) {
      this.symbolPanel()
    } else {
      this.collapsedBar()
    }
  }

  @Builder
  collapsedBar() {
    Row({ space: 6 }) {
      // 中/英 状态：候选窗里不显示，只在这里显示；点击也可切换（轻按 Shift 同样有效）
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

      // 符号面板入口：就地展开这个状态窗（比候选行里的小 Ω 好点中）
      Text('Ω')
        .fontSize(13)
        .fontColor(this.colors().accent)
        .backgroundColor(this.dark ? '#3C4043' : '#FFFFFF')
        .borderRadius(4)
        .width(24)
        .height(20)
        .textAlign(TextAlign.Center)
        .onClick(() => this.openSymbols())

      // 设置入口：拉起独立的设置窗口（普通 UIAbility 窗口，不依附输入框）
      Text('⚙')
        .fontSize(13)
        .fontColor(this.colors().accent)
        .backgroundColor(this.dark ? '#3C4043' : '#FFFFFF')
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
    .padding({ left: 6, right: 6 })
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .backgroundColor(this.dark ? '#E61E1E1E' : '#F7FFFFFF')
    .borderRadius(6)
  }

  @Builder
  symbolPanel() {
    Column() {
      // Tab 栏：分类多时右侧留半截 + 「›」渐隐，明确告诉用户还能滑
      Row() {
        Stack({ alignContent: Alignment.End }) {
          Scroll() {
            Row({ space: 4 }) {
              ForEach(this.cats, (cat: SymCategory, i: number) => {
                Text(cat.label)
                  .fontSize(11)
                  .fontColor(this.tab === i ? Color.White : this.colors().text)
                  .backgroundColor(this.tab === i ? this.colors().accent : (this.dark ? '#3C4043' : '#F1F3F4'))
                  .borderRadius(4)
                  .height(22)
                  .padding({ left: 8, right: 8 })
                  .textAlign(TextAlign.Center)
                  .onClick(() => this.selectTab(i))
              }, (cat: SymCategory) => cat.label)
            }
            .padding({ right: this.cats.length > TAB_HINT_FROM ? 18 : 0 })
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .width('100%')

          if (this.tabHint) {
            Text('›')
              .fontSize(14)
              .fontColor(this.colors().accent)
              .width(16)
              .height(22)
              .textAlign(TextAlign.Center)
              .backgroundColor(this.dark ? '#E61E1E1E' : '#F7FFFFFF')
              .onClick(() => { this.tabHint = false; })
          }
        }
        .layoutWeight(1)
        .height(22)

        Text('✕')
          .fontSize(13)
          .fontColor(this.colors().comment)
          .width(22)
          .height(22)
          .textAlign(TextAlign.Center)
          .onClick(() => this.closeSymbols())
      }
      .width('100%')
      .height(22)

      Divider()
        .strokeWidth(1)
        .color(this.colors().divider)
        .margin({ top: 3, bottom: 3 })

      Scroll() {
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
          ForEach(this.pageItems(), (s: string) => {
            Text(s)
              .fontSize(18)
              .fontColor(this.colors().text)
              .width(38)
              .height(38)
              .textAlign(TextAlign.Center)
              .borderRadius(6)
              .backgroundColor(this.dark ? '#3C4043' : '#F1F3F4')
              .margin(2)
              .onClick(() => this.insertSymbol(s))
          }, (s: string) => `${this.tab}-${this.page}-${s}`)
        }
        .width('100%')
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)

      Row() {
        Text('‹')
          .fontSize(15)
          .fontColor(this.page > 0 ? this.colors().text : this.colors().divider)
          .width(24)
          .textAlign(TextAlign.Center)
          .onClick(() => this.goPage(-1))
        Text(`${this.page + 1} / ${this.pageCount()}`)
          .fontSize(11)
          .fontColor(this.colors().comment)
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
        Text('›')
          .fontSize(15)
          .fontColor(this.page < this.pageCount() - 1 ? this.colors().text : this.colors().divider)
          .width(24)
          .textAlign(TextAlign.Center)
          .onClick(() => this.goPage(1))
      }
      .width('100%')
      .height(22)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 10, right: 10, top: 6, bottom: 4 })
    .alignItems(HorizontalAlign.Start)
    .backgroundColor(this.dark ? '#F21E1E1E' : '#F7FFFFFF')
    .borderRadius(8)
  }
}