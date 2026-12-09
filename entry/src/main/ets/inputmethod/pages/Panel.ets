/**
 * 候选窗面板。
 *
 * 布局： [中/英] [简/繁] [，/.]  拼音|  ｜ 1 候选  2 候选 …   ‹ 2 ›
 *
 * 三个状态块都能点，直接切引擎选项；最右侧翻页。
 * 面板宽度由本页估算后经 RimeEngine.requestPanelWidth 报给扩展，由扩展 resize 窗口
 * （窗口尺寸单位是 px，页面是 vp，换算在扩展侧做）。
 *
 * 不使用 @LocalStorageLink：真机实测 setUiContent(path, storage) 传进去的 LocalStorage
 * 并没有绑定到这一页（页里读到的一直是初始值），但同一进程里模块级的 panelStorage
 * 与扩展写的是同一个实例，所以这里改为定时读 panelStorage 并写进 @State。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { display } from '@kit.ArkUI';
import measure, { MeasureOptions } from '@ohos.measure';
import { common } from '@kit.AbilityKit';
import { skinById, nextSkinId, colorsOf, loadSkinId, saveSkinId, loadCustomSkins, SkinColors } from '../../common/Skin';
import {
  RimeEngine, panelStorage, commitTextDirect, KEY_LIMIT, KEY_FONT, KEY_DARK, KEY_SKIN, KEY_OPEN_SETTINGS, KEY_PREEDIT, KEY_CANDIDATES, KEY_HIGHLIGHTED, KEY_CURSOR, KEY_ASCII, KEY_COMMENTS, KEY_SHOW_COMMENT,
  KEY_SIMPLIFIED, KEY_PUNCT, KEY_PAGE, KEY_LAST_PAGE, KEY_ERROR, KEY_LAYOUT
} from '../../common/RimeEngine';
import {
  currentSettings, settingsVersion, saveSettings, loadSettings, RimeSettings, DARK_AUTO, DARK_LIGHT, DARK_DARK
} from '../../common/Settings';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Panel';
const TICK_MS = 80;
const CHIP_W = 26;
const CHIP_H = 20;
const GAP = 8;
const PAD = 20;
const ARROW_W = 18;
/** 符号按钮宽度（vp） */
const SYM_W = 20;
const ROW1_H = 22;
const ROW2_H = 26;
/** 竖排每一行候选的高度系数（字号 × 系数） */
const ITEM_RATIO = 1.55;
/** 符号面板每页个数（6 列 × 5 行左右，配合 220vp 高度） */
const SYM_PAGE = 30;
/** 符号面板窗口高度（vp）：标题栏 + 网格 + 翻页 */
const SYM_H = 220;

/** rawfile/symbols.json 的分类结构 */
interface SymCategory {
  label: string;
  items: string[];
}

interface SymFile {
  categories: SymCategory[];
}

@Entry
@Component
struct CandidatePanel {
  @State preedit: string = '';
  @State status: string = '';
  @State candRaw: string = '[]';
  @State commentRaw: string = '[]';
  @State showComment: boolean = false;
  @State highlighted: number = 0;
  @State cursor: number = 0;
  @State ascii: boolean = false;
  @State simplified: boolean = true;
  @State punct: boolean = true;
  @State page: number = 0;
  @State lastPage: boolean = true;
  @State errorText: string = '';
  @State dark: boolean = false;
  @State candLimit: number = 9;
  @State fontSize: number = 17;
  /** 皮肤（BL-2）：内置预设，记忆在 skin.txt */
  @State skinId: string = 'light';
  @State schemaLabel: string = RimeEngine.currentSchemaLabel();
  /** 排布：horizontal 横排 / vertical 竖排（rime 默认观感） */
  @State layout: string = 'horizontal';
  @State darkMode: string = 'auto';
  private seenSettings: number = -1;
  private timer: number = -1;
  private tick: number = 0;
  private reportedWidth: number = 0;
  private reportedHeight: number = 0;

  @State view: string = 'input';
  /** 符号面板：分类（来自 rawfile/symbols.json）、当前分类、当前页 */
  @State symCats: SymCategory[] = [];
  @State symTab: number = 0;
  @State symPage: number = 0;
  /** 上一次看到的组合串：符号面板打开时若开始新输入就自动收回候选视图 */
  private lastPreedit: string = '';

  aboutToAppear(): void {
    try {
      const ctx: common.Context = getContext(this) as common.Context;
      // 面板进程自己也要读一次 custom 外观，否则皮肤列表里能选、面板却换不过去
      const n: number = loadCustomSkins(ctx);
      this.skinId = loadSkinId(ctx);
      hilog.info(DOMAIN, TAG, 'panel skin=%{public}s custom=%{public}d', this.skinId, n);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'skin load failed');
    }
    // 冷启动时扩展的 pushPanelKeys 要等引擎初始化完才推过来（首次可能好几秒），
    // 面板若拿默认值（横排 / 5 条 / 17 号）先量高度，就会按「横排高度」显示，
    // 表现为竖排候选被压住、几秒后才变高。面板与扩展同进程，直接读一次设置文件先种上。
    try {
      const ctx: common.Context = getContext(this) as common.Context;
      const s: RimeSettings = loadSettings(ctx);
      this.candLimit = s.candidateLimit;
      this.fontSize = s.fontSize;
      this.darkMode = s.darkMode;
      this.layout = s.layout;
      this.showComment = s.showComment;
      if (s.skin.length > 0) {
        this.skinId = s.skin;
      }
      this.applyDarkMode();
      hilog.info(DOMAIN, TAG, 'panel seed limit=%{public}d font=%{public}d layout=%{public}s dark=%{public}s',
        this.candLimit, this.fontSize, this.layout, this.darkMode);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'panel seed settings failed');
    }
    this.loadSymbols();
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
    this.tick++;
    if (this.view === 'symbols') {
      // 符号面板自己管高度；这里只负责发现「开始新输入」时收回候选视图
      const p0: string = panelStorage.get<string>(KEY_PREEDIT) ?? '';
      if (p0.length > 0 && p0 !== this.lastPreedit) {
        this.closeSymbols();
      }
      this.lastPreedit = p0;
      return;
    }
    if (panelStorage.get<boolean>(KEY_OPEN_SETTINGS) === true) {
      panelStorage.setOrCreate<boolean>(KEY_OPEN_SETTINGS, false);
      // 设置走独立窗口：面板只在输入会话里存在，放设置会导致「不聚焦就不出现」+ 宽度随候选数变化
      try {
        (getContext(this) as common.UIExtensionContext).startAbility({
          bundleName: 'org.hmrime.ime',
          abilityName: 'EntryAbility',
        }, (err) => {
          hilog.info(DOMAIN, TAG, 'open settings cb: %{public}s', String(err));
        });
        hilog.info(DOMAIN, TAG, 'open settings window');
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'open settings failed: %{public}s', JSON.stringify(e));
      }
    }
    if (this.tick % 8 === 0) {
      this.refreshDark();
    }
    const p: string = panelStorage.get<string>(KEY_PREEDIT) ?? '';
    this.status = panelStorage.get<string>('rimeStatus') ?? '';
    const c: string = panelStorage.get<string>(KEY_CANDIDATES) ?? '[]';
    const cmt: string = panelStorage.get<string>(KEY_COMMENTS) ?? '[]';
    const show: boolean = panelStorage.get<boolean>(KEY_SHOW_COMMENT) ?? false;
    const h: number = panelStorage.get<number>(KEY_HIGHLIGHTED) ?? 0;
    const cur: number = panelStorage.get<number>(KEY_CURSOR) ?? 0;
    const asc: boolean = panelStorage.get<boolean>(KEY_ASCII) ?? false;
    const sim: boolean = panelStorage.get<boolean>(KEY_SIMPLIFIED) ?? true;
    const pun: boolean = panelStorage.get<boolean>(KEY_PUNCT) ?? true;
    const pg: number = panelStorage.get<number>(KEY_PAGE) ?? 0;
    const last: boolean = panelStorage.get<boolean>(KEY_LAST_PAGE) ?? true;
    const skinKey: string = panelStorage.get<string>(KEY_SKIN) ?? '';
    if (skinKey.length > 0 && skinKey !== this.skinId) {
      this.skinId = skinKey;
    }
    const err: string = panelStorage.get<string>(KEY_ERROR) ?? '';
    const lay: string = panelStorage.get<string>(KEY_LAYOUT) ?? this.layout;
    // 设置窗口在另一个进程，面板只能从 panelStorage 拿它推过来的值
    const limit: number = panelStorage.get<number>(KEY_LIMIT) ?? this.candLimit;
    const font: number = panelStorage.get<number>(KEY_FONT) ?? this.fontSize;
    const dark: string = panelStorage.get<string>(KEY_DARK) ?? this.darkMode;
    const settingsChanged: boolean = limit !== this.candLimit || font !== this.fontSize || dark !== this.darkMode;
    const changed: boolean = p !== this.preedit || c !== this.candRaw || cmt !== this.commentRaw || show !== this.showComment || h !== this.highlighted
      || cur !== this.cursor || asc !== this.ascii || sim !== this.simplified || pun !== this.punct
      || pg !== this.page || last !== this.lastPage || err !== this.errorText || lay !== this.layout
      || settingsChanged;
    if (!changed) {
      return;
    }
    this.candLimit = limit;
    this.fontSize = font;
    if (dark !== this.darkMode) {
      this.darkMode = dark;
      this.applyDarkMode();
      hilog.info(DOMAIN, TAG, 'panel mode=%{public}s dark=%{public}s skin=%{public}s',
        dark, String(this.dark), this.skinId);
    }
    this.preedit = p;
    this.candRaw = c;
    this.commentRaw = cmt;
    this.showComment = show;
    this.highlighted = h;
    this.cursor = cur;
    this.ascii = asc;
    this.simplified = sim;
    this.punct = pun;
    this.page = pg;
    this.lastPage = last;
    this.errorText = err;
    this.layout = lay;
    hilog.info(DOMAIN, TAG, 'state preedit="%{public}s" cands=%{public}d hl=%{public}d page=%{public}d last=%{public}s',
      p, this.candidates().length, h, pg, String(last));
    this.reportWidth();
    this.reportHeight();
  }

  /** 深色模式：设置里指定了 light/dark 就用它，auto 才跟随系统 */
  private applyDarkMode(): void {
    if (this.darkMode === DARK_DARK) {
      this.dark = true;
      return;
    }
    if (this.darkMode === DARK_LIGHT) {
      this.dark = false;
      return;
    }
    this.refreshDark();
  }

  /** 跟随系统深浅色（每 8 个 tick 读一次，避免频繁读配置） */
  private refreshDark(): void {
    if (this.darkMode !== 'auto') {
      return;
    }
    try {
      const ctx = this.getUIContext().getHostContext();
      if (ctx === undefined) {
        return;
      }
      const cfg = ctx.resourceManager.getConfigurationSync();
      const isDark: boolean = cfg.colorMode === 0;
      if (isDark !== this.dark) {
        this.dark = isDark;
        hilog.info(DOMAIN, TAG, 'colorMode dark=%{public}s', String(isDark));
      }
    } catch (e) {
      // 拿不到就保持浅色
    }
  }

  /**
   * 候选列表按「设置里的候选数」截断后再显示。
   *
   * 每页候选数由 librime 的 menu/page_size 决定，但改设置后要重新部署才生效，
   * 在那之前引擎仍会返回 9 条；不截断就会出现「设置写了 5 条、面板还是 9 条」。
   * 数字键由扩展侧同步拦截越界选择（InputMethodExtAbility.processSymbol），
   * 两边用同一个 candLimit，保证「显示几个就只能选几个」。
   */
  private visibleCandidates(): string[] {
    const all: string[] = this.candidates();
    const lim: number = Math.max(1, Math.min(this.candLimit, 9));
    return all.length > lim ? all.slice(0, lim) : all;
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

  /** 候选注释（与候选一一对应；没注释的位置是空串） */
  private comments(): string[] {
    try {
      const parsed = JSON.parse(this.commentRaw) as string[];
      return Array.isArray(parsed) ? parsed : [];
    } catch (e) {
      return [];
    }
  }

  private commentAt(idx: number): string {
    const list: string[] = this.comments();
    return idx >= 0 && idx < list.length ? list[idx] : '';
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

  /** 宽字符按 1.02×字号、其它按 0.56×字号粗估（仅在测量 API 不可用时兜底） */
  private textWidth(s: string, fontSize?: number): number {
    const fs: number = fontSize === undefined ? 17 : fontSize;
    let w: number = 0;
    for (let i = 0; i < s.length; i++) {
      const code: number = s.charCodeAt(i);
      w += code > 0x2E80 ? 1.02 * fs : 0.56 * fs;
    }
    return w;
  }

  /**
   * 量一段文字在给定字号下占多少 vp。
   *
   * `measure.measureTextSize` 返回的是 px，面板布局是 vp，所以按屏幕 density 换算。
   * 之前用「按字符数 × 固定宽度」估算，字号调大或中英混排时就会偏窄，
   * 真机表现是候选行右侧被裁掉。测量失败时退回估算，保证不会崩。
   */
  private measureVp(text: string, fontSizeVp: number): number {
    if (text.length === 0) {
      return 0;
    }
    try {
      const opt: MeasureOptions = { textContent: text, fontSize: `${fontSizeVp}vp` };
      const size: SizeOptions = measure.measureTextSize(opt);
      const w: Length = size.width as Length;
      const raw: number = typeof w === 'number' ? w : parseFloat(w as string);
      if (raw > 0) {
        const d = display.getDefaultDisplaySync();
        const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
        return raw / density;
      }
    } catch (e) {
      hilog.debug(DOMAIN, TAG, 'measure failed, fallback to estimate');
    }
    return this.textWidth(text, fontSizeVp);
  }

  /**
   * 估出这一帧需要的宽度并上报。
   *
   * 以前漏算了外层 Row 的 space：外层每个子元素之间都有 GAP，
   * 子元素个数算少了就会把翻页箭头挤到窗口外（真机反馈：右侧被裁）。
   * 这里按「子元素宽度之和 + GAP*(n-1) + 内边距 + 余量」算。
   */
  /**
   * 单个候选格子的宽度（与渲染保持一致）。
   *
   * 之前只算了「序号 + 候选字」，辅助码方案打开注释后每个候选右侧还多一段编码，
   * 横排把 n 个格子相加时漏掉这部分，窗口就比内容窄，最右边的翻页箭头被裁。
   */
  private candWidth(idx: number, text: string): number {
    const labelW: number = this.measureVp('9', 9) + 4;
    // 左右 padding 12 + 序号 + 候选 + 右侧 2
    let w: number = 12 + labelW + this.measureVp(text, this.fontSize) + 2;
    if (this.showComment) {
      const cmt: string = this.commentAt(idx);
      if (cmt.length > 0) {
        // Row({ space: 3 }) → 注释前还有 3vp 间距
        w += 3 + this.measureVp(cmt, Math.max(9, this.fontSize - 6));
      }
    }
    return w;
  }

  private reportWidth(): void {
    if (this.view !== 'input') {
      return;
    }
    const cands: string[] = this.visibleCandidates();
    const hasContent: boolean = this.preedit.length > 0 || cands.length > 0;
    if (!hasContent && this.errorText.length === 0) {
      return;
    }
    // 面板现在是「两行」：第一行编码、第二行候选，所以宽度取两行里更宽的那一行，
    // 不能再把两行相加（之前相加导致面板明显过长）。
    let row1: number = CHIP_W;
    if (this.preedit.length > 0) {
      row1 += GAP + this.measureVp(this.preeditWithCaret(), this.fontSize) + 6;
    } else {
      row1 += GAP + this.measureVp(this.status, 11) + 6;
    }
    if (this.page > 0 || !this.lastPage) {
      // 翻页块：‹(ARROW_W) + 2 + 页码 + 2 + ›(ARROW_W)
      row1 += GAP + 2 * ARROW_W + 4 + this.measureVp(`${this.page + 1}`, 11) + 4;
    }
    if (this.preedit.length > 0 || cands.length > 0 || this.status.length > 0) {
      // 符号按钮（Ω）
      row1 += GAP + SYM_W;
    }

    let row2: number = 0;
    if (cands.length > 0) {
      if (this.layout === 'vertical') {
        // 竖排：一列一行，宽度取「最宽的那一行」，不是相加
        for (let i = 0; i < cands.length; i++) {
          row2 = Math.max(row2, this.candWidth(i, cands[i]));
        }
      } else {
        for (let i = 0; i < cands.length; i++) {
          row2 += this.candWidth(i, cands[i]);
          if (i > 0) {
            row2 += GAP;
          }
        }
      }
    }

    const w: number = PAD + Math.max(row1, row2) + 8;
    if (Math.abs(w - this.reportedWidth) >= 8) {
      this.reportedWidth = w;
      hilog.info(DOMAIN, TAG, 'report width=%{public}d row1=%{public}d row2=%{public}d', w, row1, row2);
      RimeEngine.requestPanelWidth(w);
    }
  }
  /**
   * 竖排时把高度报给扩展。
   *
   * 横排是固定两行、高度恒定，不用上报；竖排高度随候选数变化，
   * 由扩展调用 panel.resize 调整窗口，否则窗口还是 72vp 高会把下面的候选裁掉。
   */
  private reportHeight(): void {
    if (this.view !== 'input') {
      return;
    }
    const n: number = Math.min(this.visibleCandidates().length, 9);
    const itemH: number = Math.round(this.fontSize * ITEM_RATIO);
    const h: number = this.layout === 'vertical' && n > 0
      ? ROW1_H + 3 + 1 + 4 + n * itemH + 4
      : ROW2_H + ROW1_H + 3 + 1 + 5 + 4;
    if (Math.abs(h - this.reportedHeight) < 4) {
      return;
    }
    this.reportedHeight = h;
    hilog.info(DOMAIN, TAG, 'report height=%{public}d n=%{public}d layout=%{public}s', h, n, this.layout);
    RimeEngine.requestPanelHeight(h);
  }

  private pick(idx: number): void {
    hilog.info(DOMAIN, TAG, 'pick %{public}d', idx);
    RimeEngine.selectFromPanel(idx);
    this.pull();
  }

  private toggleAscii(): void {
    RimeEngine.toggleAscii();
    this.pull();
  }

  private toggleSimplified(): void {
    RimeEngine.toggleSimplified();
    this.pull();
  }

  private togglePunct(): void {
    RimeEngine.togglePunct();
    this.pull();
  }

  /** 候选数循环 3 → 5 → 7 → 9：面板自己存，扩展进程读自己的沙箱文件 */
  private cycleLimit(): void {
    const cur: number = this.candLimit;
    const next: number = cur >= 9 ? 3 : (cur <= 3 ? 5 : cur + 2);
    const next_settings: RimeSettings = this.nextSettings(next, this.fontSize, this.darkMode);
    const ctx: common.Context = getContext(this) as common.Context;
    const ok: boolean = saveSettings(ctx, next_settings);
    hilog.info(DOMAIN, TAG, 'cycle limit %{public}d -> %{public}d ok=%{public}s',
      cur, next, String(ok));
    this.candLimit = next;
    this.pull();
  }

  /** 打开/关闭设置视图：面板临时长高，离开时收回候选条高度 */
  private redeploy(): void {
    const ctx: common.Context = getContext(this) as common.Context;
    hilog.info(DOMAIN, TAG, 'manual redeploy requested');
    RimeEngine.redeploy(ctx)
      .then((ok: boolean) => {
        hilog.info(DOMAIN, TAG, 'manual redeploy done=%{public}s', String(ok));
        this.pull();
      })
      .catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'redeploy failed: %{public}s', err.message);
      });
  }

  private toggleView(): void {
    if (this.view === 'settings') {
      this.view = 'input';
      RimeEngine.requestPanelHeight(64);
      this.reportWidth();
    } else {
      this.view = 'settings';
      RimeEngine.requestPanelHeight(240);
    }
    hilog.info(DOMAIN, TAG, 'view=%{public}s', this.view);
  }

  // ------------------------------------------------------------ 符号面板

  /** 读 rawfile/symbols.json（随包分发，不联网） */
  private loadSymbols(): void {
    try {
      const ctx: common.Context = getContext(this) as common.Context;
      const data: Uint8Array = ctx.resourceManager.getRawFileContentSync('symbols.json');
      const text: string = util.TextDecoder.create('utf-8').decodeToString(data);
      const parsed = JSON.parse(text) as SymFile;
      this.symCats = Array.isArray(parsed.categories) ? parsed.categories : [];
      hilog.info(DOMAIN, TAG, 'symbols loaded cats=%{public}d', this.symCats.length);
    } catch (e) {
      this.symCats = [];
      hilog.warn(DOMAIN, TAG, 'symbols.json load failed: %{public}s', (e as Error).message);
    }
  }

  private openSymbols(): void {
    if (this.symCats.length === 0) {
      this.loadSymbols();
    }
    this.view = 'symbols';
    this.symPage = 0;
    RimeEngine.requestPanelHeight(SYM_H);
    hilog.info(DOMAIN, TAG, 'symbols open cats=%{public}d', this.symCats.length);
  }

  private closeSymbols(): void {
    this.view = 'input';
    RimeEngine.requestPanelHeight(64);
    this.reportWidth();
    hilog.info(DOMAIN, TAG, 'symbols close');
  }

  private symCategory(): SymCategory | null {
    if (this.symTab < 0 || this.symTab >= this.symCats.length) {
      return null;
    }
    return this.symCats[this.symTab];
  }

  private symItems(): string[] {
    const cat: SymCategory | null = this.symCategory();
    if (cat === null || !Array.isArray(cat.items)) {
      return [];
    }
    return cat.items;
  }

  private symPageCount(): number {
    const n: number = this.symItems().length;
    return n === 0 ? 1 : Math.ceil(n / SYM_PAGE);
  }

  private symPageItems(): string[] {
    const items: string[] = this.symItems();
    const start: number = this.symPage * SYM_PAGE;
    return items.slice(start, start + SYM_PAGE);
  }

  private insertSymbol(s: string): void {
    const ok: boolean = commitTextDirect(s);
    hilog.info(DOMAIN, TAG, 'symbol "%{public}s" commit=%{public}s', s, String(ok));
  }

  private goSymPage(delta: number): void {
    const next: number = Math.max(0, Math.min(this.symPage + delta, this.symPageCount() - 1));
    if (next !== this.symPage) {
      this.symPage = next;
    }
  }

  private selectSymTab(i: number): void {
    this.symTab = i;
    this.symPage = 0;
  }

  private cycleSkin(): void {
    const next = nextSkinId(this.skinId, 1);
    this.skinId = next;
    const ctx: common.Context = getContext(this) as common.Context;
    try {
      // skin.txt 是面板自己认的当前皮肤；设置文件也必须同步写，
      // 否则扩展下一次 pushPanelKeys 会拿设置里的旧 skin 把面板弹回去。
      saveSkinId(ctx, next);
      const ok: boolean = saveSettings(ctx, this.nextSettings(this.candLimit, this.fontSize, this.darkMode));
      hilog.info(DOMAIN, TAG, 'skin switched to %{public}s saved=%{public}s', next, String(ok));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'skin save failed');
    }
  }

  private applySettings(next: RimeSettings): void {
    const ctx: common.Context = getContext(this) as common.Context;
    const ok: boolean = saveSettings(ctx, next);
    hilog.info(DOMAIN, TAG, 'save settings limit=%{public}d font=%{public}d dark=%{public}s ok=%{public}s',
      next.candidateLimit, next.fontSize, next.darkMode, String(ok));
    this.candLimit = next.candidateLimit;
    this.fontSize = next.fontSize;
    if (next.darkMode !== this.darkMode) {
      this.darkMode = next.darkMode;
      this.applyDarkMode();
    }
    this.reportWidth();
  }

  private nextSettings(limit: number, font: number, dark: string): RimeSettings {
    const cur: RimeSettings = currentSettings();
    return {
      candidateLimit: limit,
      fontSize: font,
      darkMode: dark,
      showComment: cur.showComment,
      ascii: RimeEngine.isAscii(),
      simplified: RimeEngine.isSimplified(),
      punct: RimeEngine.isChinesePunct(),
      learn: RimeEngine.isLearnEnabled(),
      schema: RimeEngine.currentSchema(),
      skin: this.skinId,
      layout: this.layout
    };
  }

  private stepLimit(delta: number): void {
    const next: number = Math.max(3, Math.min(9, this.candLimit + delta));
    this.applySettings(this.nextSettings(next, this.fontSize, this.darkMode));
  }

  private stepFont(delta: number): void {
    const next: number = Math.max(12, Math.min(24, this.fontSize + delta));
    this.applySettings(this.nextSettings(this.candLimit, next, this.darkMode));
  }

  private setDarkMode(mode: string): void {
    this.applySettings(this.nextSettings(this.candLimit, this.fontSize, mode));
  }

  private goPage(prev: boolean): void {
    if (prev) {
      RimeEngine.pagePrev();
    } else {
      RimeEngine.pageNext();
    }
    this.pull();
  }

  // ------------------------------------------------------------ 配色

  /** 当前生效的一组颜色：皮肤定颜色，明暗开关定用哪一套 */
  private colors(): SkinColors {
    return colorsOf(this.skinId, this.dark);
  }

  private bgColor(): string {
    return this.colors().back;
  }

  private mainColor(): string {
    return this.colors().text;
  }

  private hintColor(): string {
    const c: string = this.colors().comment;
    return c.length > 0 ? c : (this.dark ? '#9AA0A6' : '#5F6368');
  }

  /** 候选序号用 weasel 的 label_color；没配就沿用注释色 */
  private labelColor(): string {
    const c: string = this.colors().label;
    return c.length > 0 ? c : this.hintColor();
  }

  private accentColor(): string {
    return this.colors().accent;
  }

  private dividerColor(): string {
    return this.colors().divider;
  }

  private highlightColor(): string {
    return this.colors().hilite;
  }

  /**
   * 没有任何内容（无组合串、无候选、无状态）时，面板整体透明。
   *
   * 平台在有输入框聚焦时可能把已存在的候选窗重新"亮"起来（切窗口、点输入框），
   * 这时我们的内容早已清空。之前靠定时器去 hide，会有几十毫秒的空白框闪一下；
   * 直接把背景做成透明，窗口就算被亮起来也只是一块看不见的区域。
   */
  private isEmptyPanel(): boolean {
    if (this.view === 'settings' || this.view === 'symbols') {
      return false;
    }
    return this.preedit.length === 0 && this.candidates().length === 0
      && this.status.length === 0 && this.errorText.length === 0;
  }

  build() {
    Column() {
      if (this.view === 'settings') {
        this.settingsView()
      } else if (this.view === 'symbols') {
        this.symbolsView()
      } else {
        this.candidateView()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.isEmptyPanel() ? Color.Transparent : this.bgColor())
    .borderRadius(this.isEmptyPanel() ? 0 : 8)
  }

  @Builder
  settingsView() {
    Column({ space: 10 }) {
      Row() {
        Text('面板设置').fontSize(12).fontColor(this.mainColor()).layoutWeight(1)
        Text('✕')
          .fontSize(13)
          .fontColor(this.hintColor())
          .width(24)
          .height(CHIP_H)
          .textAlign(TextAlign.Center)
          .onClick(() => this.toggleView())
      }
      .width('100%')

      Row({ space: 6 }) {
        Text('候选数').fontSize(12).fontColor(this.hintColor()).width(64)
        Text('−')
          .fontSize(15)
          .fontColor(this.mainColor())
          .width(24)
          .height(CHIP_H)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.dark ? '#3C4043' : '#F1F3F4')
          .borderRadius(4)
          .onClick(() => this.stepLimit(-2))
        Text(`${this.candLimit}`)
          .fontSize(13)
          .fontColor(this.mainColor())
          .width(26)
          .textAlign(TextAlign.Center)
        Text('＋')
          .fontSize(15)
          .fontColor(this.mainColor())
          .width(24)
          .height(CHIP_H)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.dark ? '#3C4043' : '#F1F3F4')
          .borderRadius(4)
          .onClick(() => this.stepLimit(2))
      }
      .width('100%')

      Row({ space: 6 }) {
        Text('皮肤').fontSize(12).fontColor(this.hintColor()).width(64)
        Text(skinById(this.skinId).label).fontSize(13).fontColor(this.accentColor()).width(56)
        this.optChip('切换', true, () => this.cycleSkin())
      }
      Row({ space: 8 }) {
      Text('字号').fontSize(12).fontColor(this.hintColor()).width(64)
        Text('−')
          .fontSize(15)
          .fontColor(this.mainColor())
          .width(24)
          .height(CHIP_H)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.dark ? '#3C4043' : '#F1F3F4')
          .borderRadius(4)
          .onClick(() => this.stepFont(-1))
        Text(`${this.fontSize}`)
          .fontSize(13)
          .fontColor(this.mainColor())
          .width(26)
          .textAlign(TextAlign.Center)
        Text('＋')
          .fontSize(15)
          .fontColor(this.mainColor())
          .width(24)
          .height(CHIP_H)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.dark ? '#3C4043' : '#F1F3F4')
          .borderRadius(4)
          .onClick(() => this.stepFont(1))
      }
      .width('100%')

      Row({ space: 6 }) {
        Text('方案').fontSize(12).fontColor(this.hintColor()).width(64)
        this.optChip(this.schemaLabel, true, () => {
          const ctx: Context | undefined = this.getUIContext().getHostContext();
          if (ctx !== undefined) {
            this.schemaLabel = RimeEngine.cycleSchema(ctx as common.Context);
            hilog.info(DOMAIN, TAG, 'schema switched to %{public}s', this.schemaLabel);
          }
        })
        Text('点按切换全拼/双拼').fontSize(10).fontColor('#9AA0A6')
      }
      .width('100%')

      Row({ space: 6 }) {
        Text('字形').fontSize(12).fontColor(this.hintColor()).width(64)
        this.optChip('简体', this.simplified, () => {
          this.toggleSimplified();
        })
        this.optChip('繁体', !this.simplified, () => {
          this.toggleSimplified();
        })
      }
      .width('100%')

      Row({ space: 6 }) {
        Text('标点').fontSize(12).fontColor(this.hintColor()).width(64)
        this.optChip('中文，', this.punct, () => {
          this.togglePunct();
        })
        this.optChip('英文,', !this.punct, () => {
          this.togglePunct();
        })
      }
      .width('100%')

      Row({ space: 6 }) {
        Text('外观').fontSize(12).fontColor(this.hintColor()).width(64)
        this.modeChip('跟随系统', DARK_AUTO)
        this.modeChip('浅色', DARK_LIGHT)
        this.modeChip('深色', DARK_DARK)
      }
      .width('100%')

      Row({ space: 6 }) {
        Text('部署').fontSize(12).fontColor(this.hintColor()).width(64)
        this.optChip('重新部署', false, () => {
          this.redeploy();
        })
      }
      .width('100%')

      Text('定制：把 xxx.custom.yaml 放进 files/custom 再点「重新部署」')
        .fontSize(10)
        .fontColor(this.hintColor())

      Text('皮肤（weasel 风格）后续接入 Rime 外观配置')
        .fontSize(10)
        .fontColor(this.hintColor())
    }
    .width('100%')
    .height('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  symbolsView() {
    Column() {
      Row({ space: 4 }) {
        Scroll() {
          Row({ space: 2 }) {
            ForEach(this.symCats, (cat: SymCategory, i: number) => {
              Text(cat.label)
                .fontSize(11)
                .fontColor(this.symTab === i ? Color.White : this.mainColor())
                .backgroundColor(this.symTab === i ? this.accentColor() : (this.dark ? '#3C4043' : '#F1F3F4'))
                .borderRadius(4)
                .height(CHIP_H)
                .padding({ left: 8, right: 8 })
                .textAlign(TextAlign.Center)
                .onClick(() => this.selectSymTab(i))
            }, (cat: SymCategory) => cat.label)
          }
        }
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Off)
        .layoutWeight(1)

        Text('✕')
          .fontSize(13)
          .fontColor(this.hintColor())
          .width(24)
          .height(CHIP_H)
          .textAlign(TextAlign.Center)
          .onClick(() => this.closeSymbols())
      }
      .width('100%')
      .height(ROW1_H)

      Divider()
        .strokeWidth(1)
        .color(this.dividerColor())
        .margin({ top: 3, bottom: 3 })

      Scroll() {
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
          ForEach(this.symPageItems(), (s: string) => {
            Text(s)
              .fontSize(15)
              .fontColor(this.mainColor())
              .width(26)
              .height(26)
              .textAlign(TextAlign.Center)
              .borderRadius(4)
              .backgroundColor(this.dark ? '#3C4043' : '#F1F3F4')
              .margin(2)
              .onClick(() => this.insertSymbol(s))
          }, (s: string) => `${this.symTab}-${this.symPage}-${s}`)
        }
        .width('100%')
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)

      Row() {
        Text('‹')
          .fontSize(15)
          .fontColor(this.symPage > 0 ? this.mainColor() : this.dividerColor())
          .width(ARROW_W)
          .textAlign(TextAlign.Center)
          .onClick(() => this.goSymPage(-1))
        Text(`${this.symPage + 1} / ${this.symPageCount()}`)
          .fontSize(11)
          .fontColor(this.hintColor())
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
        Text('›')
          .fontSize(15)
          .fontColor(this.symPage < this.symPageCount() - 1 ? this.mainColor() : this.dividerColor())
          .width(ARROW_W)
          .textAlign(TextAlign.Center)
          .onClick(() => this.goSymPage(1))
      }
      .width('100%')
      .height(ROW1_H)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 12, right: 12, top: 6, bottom: 4 })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  optChip(label: string, active: boolean, act: () => void) {
    Text(label)
      .fontSize(11)
      .fontColor(active ? Color.White : this.mainColor())
      .backgroundColor(active ? this.accentColor() : (this.dark ? '#3C4043' : '#F1F3F4'))
      .borderRadius(4)
      .height(CHIP_H)
      .padding({ left: 8, right: 8 })
      .textAlign(TextAlign.Center)
      .onClick(() => {
        act();
        this.pull();
      })
  }

  @Builder
  modeChip(label: string, mode: string) {
    Text(label)
      .fontSize(11)
      .fontColor(this.darkMode === mode ? Color.White : this.mainColor())
      .backgroundColor(this.darkMode === mode ? this.accentColor() : (this.dark ? '#3C4043' : '#F1F3F4'))
      .borderRadius(4)
      .height(CHIP_H)
      .padding({ left: 8, right: 8 })
      .textAlign(TextAlign.Center)
      .onClick(() => this.setDarkMode(mode))
  }

  @Builder
  candidateView() {
    // rime 的两种呈现：横排（一行候选）与竖排（一列候选）。
    // 两种都是「上面一行编码/状态，下面候选」，中/英状态已移到状态栏面板，这里不再占位。
    Column() {
      Row({ space: GAP }) {
        if (this.errorText.length > 0) {
          Text(this.errorText)
            .fontSize(12)
            .fontColor('#D93025')
            .maxLines(1)
            .layoutWeight(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('重试')
            .fontSize(11)
            .fontColor(Color.White)
            .backgroundColor('#1A73E8')
            .borderRadius(4)
            .width(CHIP_W)
            .height(CHIP_H)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              RimeEngine.requestRetry();
              this.pull();
            })
        } else if (this.preedit.length > 0) {
          Text(this.preeditWithCaret())
            .fontSize(this.fontSize)
            .fontColor(this.accentColor())
            .maxLines(1)
            .layoutWeight(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        } else {
          Text(this.status)
            .fontSize(11)
            .fontColor(this.hintColor())
            .maxLines(1)
            .layoutWeight(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }

        if (this.page > 0 || !this.lastPage) {
          Row({ space: 2 }) {
            Text('‹')
              .fontSize(16)
              .fontColor(this.page > 0 ? this.mainColor() : this.dividerColor())
              .width(ARROW_W)
              .textAlign(TextAlign.Center)
              .onClick(() => this.goPage(true))
            Text(`${this.page + 1}`)
              .fontSize(11)
              .fontColor(this.hintColor())
            Text('›')
              .fontSize(16)
              .fontColor(!this.lastPage ? this.mainColor() : this.dividerColor())
              .width(ARROW_W)
              .textAlign(TextAlign.Center)
              .onClick(() => this.goPage(false))
          }
        }

        if (this.preedit.length > 0 || this.candidates().length > 0 || this.status.length > 0) {
          // 符号面板入口：点一下切换到符号视图，候选窗临时长高
          Text('Ω')
            .fontSize(15)
            .fontColor(this.view === 'symbols' ? this.accentColor() : this.hintColor())
            .width(SYM_W)
            .height(CHIP_H)
            .textAlign(TextAlign.Center)
            .onClick(() => this.openSymbols())
        }
      }
      .width('100%')
      .height(ROW1_H)
      .alignItems(VerticalAlign.Center)

      Divider()
        .strokeWidth(1)
        .color(this.dividerColor())
        .opacity(this.candidates().length > 0 ? 1 : 0)
        .margin({ top: 3, bottom: 0 })

      if (this.layout === 'vertical') {
        this.verticalCandidates()
      } else {
        this.horizontalCandidates()
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 10, right: 10, top: 2, bottom: 2 })
    .justifyContent(FlexAlign.Center)
    .backgroundColor(Color.Transparent)
  }

  /** 竖排：一列一行，序号在左、文字紧跟，整行可点（weasel 竖排观感） */
  @Builder
  verticalCandidates() {
    Column({ space: 0 }) {
      if (this.candidates().length === 0) {
        Text('')
          .fontSize(11)
      } else {
        ForEach(this.visibleCandidates(), (text: string, idx: number) => {
          Row({ space: 4 }) {
            Text(`${idx + 1}`)
              .fontSize(9)
              .fontColor(this.labelColor())
              .width(this.measureVp('9', 9) + 4)
              .textAlign(TextAlign.End)
            Text(text)
              .fontSize(this.fontSize)
              .fontColor(this.mainColor())
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            if (this.showComment && this.commentAt(idx).length > 0) {
              Text(this.commentAt(idx))
                .fontSize(Math.max(9, this.fontSize - 6))
                .fontColor(this.hintColor())
                .maxLines(1)
            }
            Blank()
          }
          .width('100%')
          .height(this.fontSize * ITEM_RATIO)
          .padding({ left: 6, right: 6 })
          .borderRadius(this.colors().radius > 0 ? Math.min(this.colors().radius, 8) : 4)
          .backgroundColor(idx === this.highlighted ? this.highlightColor() : Color.Transparent)
          .onClick(() => this.pick(idx))
        }, (text: string, idx: number) => `v-${idx}-${text}-${this.commentAt(idx)}`)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .margin({ top: 4 })
  }

  /** 横排：候选在一行里依次排开（原有观感） */
  @Builder
  horizontalCandidates() {
    Row({ space: GAP }) {
      if (this.candidates().length === 0) {
        Text('')
          .fontSize(11)
      } else {
        ForEach(this.visibleCandidates(), (text: string, idx: number) => {
          Row({ space: 3 }) {
            Text(`${idx + 1}`).fontSize(9).fontColor(this.labelColor())
            Text(text).fontSize(this.fontSize).fontColor(this.mainColor())
            if (this.showComment && this.commentAt(idx).length > 0) {
              Text(this.commentAt(idx))
                .fontSize(Math.max(9, this.fontSize - 6))
                .fontColor(this.hintColor())
                .maxLines(1)
            }
          }
          .padding({ left: 6, right: 6, top: 1, bottom: 1 })
          .borderRadius(this.colors().radius > 0 ? Math.min(this.colors().radius, 8) : 4)
          .backgroundColor(idx === this.highlighted ? this.highlightColor() : Color.Transparent)
          .onClick(() => this.pick(idx))
        }, (text: string, idx: number) => `${idx}-${text}-${this.commentAt(idx)}`)
      }
      Blank()
    }
    .width('100%')
    .height(ROW2_H)
    .margin({ top: 5 })
    .alignItems(VerticalAlign.Center)
  }

}