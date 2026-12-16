/**
 * 输入法状态窗口（PanelType.STATUS_BAR）——中/英状态 + ⚙ 设置 + Ω 符号面板。
 *
 * 真机结论（2026-12-07）：这个面板只能在输入会话里显示（没有焦点编辑框时 show() 报
 * 12800003），所以它不是系统状态栏常驻，而是会话期间停在屏幕右上角的小窗。
 *
 * 2026-12-10：符号入口从候选第一行挪到这里（候选行横向空间紧张，且符号属于低频功能）。
 * 点 Ω 后状态窗自己变宽变高、就地展开为符号面板；尺寸经 RimeEngine.requestStatusSize
 * 报给扩展进程 resize（窗口单位是 px，页面是 vp，换算在扩展侧做）。
 *
 * 2026-12-10（二）：收起态改成「槽位」结构：内置 toggle/symbol/settings 三个槽位，
 * 扩展侧可用模块级 setExtraItems([{id,kind:'custom',text,onClick}]) 追加任意入口；
 * 窗口宽度 = Σ槽位宽 + 间距 + 2×SIDE_PAD，并与 onAreaChange 实测内容宽取大者，
 * 屏幕放不下时夹到「屏宽-48vp」。加新入口不需要改布局代码。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { SOFT_KEYBOARD_ENABLED } from '../../common/KeyboardLayout';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { display } from '@kit.ArkUI';
import {
  RimeEngine, panelStorage, commitTextDirect, KEY_ASCII, KEY_STATUS
} from '../../common/RimeEngine';
import { loadSettings, RimeSettings } from '../../common/Settings';
import { colorsOf, loadCustomSkins, loadSkinId, SkinColors } from '../../common/Skin';
import { emitStatusDrag, PointVp } from '../../common/StatusBarBus';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/StatusBar';

/** 收起/展开后的窗口尺寸（vp）；收起态宽度由槽位内容动态计算（见 computeStatusWidth） */
const MIN_COLLAPSED_W = 92;
const COLLAPSED_H = 30;
const EXPANDED_W = 360;
const EXPANDED_H = 300;

/** 槽位布局常量（vp） */
const SLOT_GAP = 6;
/** 内容左右各留的空白：窗口宽 = 内容宽 + 2×SIDE_PAD */
const SIDE_PAD = 16;
/** 单个槽位的默认宽（vp）：中/英、Ω、⚙ 这类固定小按钮 */
const W_TOGGLE = 30;
const W_ICON = 26;
/** 自定义槽位：标签按字号估算，再留 16vp 内边距 */
const CUSTOM_CHAR_W = 13;
const CUSTOM_PAD = 16;

/**
 * 状态栏 chip 配色：只跟系统深浅，与皮肤解耦（取值与候选面板 Panel.ets 的 chip 一致，
 * 避免两处观感打架）。2026-12-15 用户反馈「chip 仍是白底皮肤蓝」，根因是这里用了
 * colors().accent（皮肤色）；现改为固定两套。
 */
const CHIP_BACK_LIGHT = '#FFFFFF';
const CHIP_BACK_DARK = '#2E2E2E';
const CHIP_GLYPH_LIGHT = '#007DFF';
const CHIP_GLYPH_DARK = '#5EA0FF';
/** 按下：底色再加深 8%（白 #FFFFFF→#EBEBEB，深 #2E2E2E→#2A2A2A） */
const CHIP_BACK_PRESSED_LIGHT = '#EBEBEB';
const CHIP_BACK_PRESSED_DARK = '#2A2A2A';
/** 激活：chip 蓝 12% 叠加（8 位 alpha：0x1F ≈ 12%） */
const CHIP_ACTIVE_LIGHT = '#1F007DFF';
const CHIP_ACTIVE_DARK = '#1F5EA0FF';

/**
 * 状态窗槽位：以后要往状态窗加「快捷设置 / 功能入口」，只需要
 *   push 一个 StatusItem（kind='custom'）到 setExtraItems 的数组里，
 * 宽度会自动重算，不需要改布局代码。
 */
export interface StatusItem {
  /** 唯一 id（ForEach 的 key） */
  id: string;
  /** toggle=中/英符号按钮 keyboard=屏幕键盘入口 symbol=符号面板 settings=设置 custom=自定义入口 */
  kind: string;
  /** 显示文字（toggle 为「中」/「英」，custom 为入口名） */
  text: string;
  /** custom 槽位点击回调（toggle/symbol/settings 由内置逻辑处理，可省略） */
  onClick?: () => void;
}

/** 内部槽位：StatusItem + 计算出的宽度 */
interface SlotSpec {
  item: StatusItem;
  w: number;
}

let extraItems: StatusItem[] = [];

/**
 * 扩展点：向状态窗追加自定义入口（模块级，和 panelStorage 同风格）。
 * 传入会整体替换之前的附加项；传空数组即清空。
 */
export function setExtraItems(items: StatusItem[]): void {
  extraItems = Array.isArray(items) ? items.slice(0) : [];
  hilog.info(DOMAIN, TAG, 'extra status items=%{public}d', extraItems.length);
}

export function getExtraItems(): StatusItem[] {
  return extraItems;
}

/** 单个槽位的宽度（纯函数，便于自测：不同字号/文字长度下不裁字） */
export function slotWidthOf(item: StatusItem, fontScale: number = 1): number {
  if (item.kind === 'custom') {
    const n: number = item.text.length;
    return Math.max(W_ICON, Math.round((n * CUSTOM_CHAR_W + CUSTOM_PAD) * fontScale));
  }
  if (item.kind === 'toggle') {
    return W_TOGGLE;
  }
  return W_ICON;
}

/**
 * 状态窗宽度（vp）：Σ槽位宽 + 间距 + 2×SIDE_PAD，夹在 [MIN_COLLAPSED_W, maxVp]。
 * @param items 槽位（内置 + 附加）
 * @param maxVp 屏幕可用宽度上限（留边），<=0 表示不设上限
 */
export function computeStatusWidth(items: StatusItem[], maxVp: number = 0, fontScale: number = 1): number {
  if (items.length === 0) {
    return MIN_COLLAPSED_W;
  }
  let sum: number = 0;
  for (const it of items) {
    sum += slotWidthOf(it, fontScale);
  }
  let w: number = sum + SLOT_GAP * (items.length - 1) + SIDE_PAD * 2;
  if (w < MIN_COLLAPSED_W) {
    w = MIN_COLLAPSED_W;
  }
  if (maxVp > 0 && w > maxVp) {
    w = maxVp;
  }
  return Math.round(w);
}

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
  /** 扩展侧塞进来的入口数量（变化时触发重新计算宽度/重绘槽位） */
  @State extraCount: number = 0;
  /** 引擎重部署进度文本（来自 panelStorage[KEY_STATUS]），例如「部署中 1/3」 */
  @State deployText: string = '';
  /** 内容实测宽（vp），onAreaChange 回来后校准窗口宽 */
  @State measuredW: number = 0;

  /**
   * 拖动起点（屏幕坐标 vp）。上报量 = 当前屏幕坐标 − 起点屏幕坐标。
   * 不能用 e.offsetX/offsetY：那是窗口局部坐标，而拖动本身在移动窗口，
   * 窗口跟着指针走 → 局部坐标回落到 0 → 位移被自我抵消（不跟手/晃动）。
   */
  private dragStartSx: number = 0;
  private dragStartSy: number = 0;
  /** 最后一帧屏幕坐标，用于 onActionEnd 补发最后一次 move（避免结束位置丢帧） */
  private dragLastSx: number = 0;
  private dragLastSy: number = 0;
  private dragHasLast: boolean = false;
  /**
   * 拖动中标志：start..end 之间不发 resize 请求。
   * 拖动中 chip 按下态/内容宽变化会触发 applyWidth → 扩展 resize + moveTo(anchor)，
   * 两个 moveTo 抢同一个窗口 ⇒ 松手后位置被 resize 的 anchor 拽回原处（用户实测「回右上角」）。
   */
  private dragging: boolean = false;
  /** end 之后补发真实尺寸的定时器句柄（拖完 100ms 再报一次，避开 resize 抢 moveTo） */
  private postDragResize: number = -1;
  /** 已请求的宽度，避免同一宽度反复 resize */
  private reqW: number = 0;
  private timer: number = -1;
  /** pull() 轮询计数：每 4 拍（约 480ms）重算一次深浅，系统切主题不必重进面板 */
  private darkTick: number = 0;

  aboutToAppear(): void {
    this.loadStyle();
    this.loadSymbols(false);
    this.extraCount = getExtraItems().length;
    this.pull();
    this.timer = setInterval(() => this.pull(), 120);
    // setUiContent 期间扩展还没注册 resize 回调（createStatusBarOnce 里在它之后注册），
    // 立即发请求会被丢掉；等 250ms 再报宽度，1.6s 再做一次带 +4 的兜底（绕过 4vp 去重）。
    setTimeout(() => {
      if (!this.expanded) {
        this.applyWidth();
      }
    }, 250);
    setTimeout(() => {
      if (!this.expanded) {
        this.applyWidth(true);
      }
    }, 1600);
    hilog.info(DOMAIN, TAG, 'status bar page aboutToAppear');
  }

  aboutToDisappear(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    if (this.expanded) {
      this.expanded = false;
      this.reqW = 0;
      this.applyWidth();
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

  // ---- chip（⌨ / Ω / ⚙ 三个小按钮）----
  // 只跟系统深浅，不读皮肤 accent；取值见文件头 CHIP_* 常量（与 Panel.ets 同一套）。
  private chipBack(): string {
    return this.dark ? CHIP_BACK_DARK : CHIP_BACK_LIGHT;
  }

  private chipGlyph(): string {
    return this.dark ? CHIP_GLYPH_DARK : CHIP_GLYPH_LIGHT;
  }

  private chipBackPressed(): string {
    return this.dark ? CHIP_BACK_PRESSED_DARK : CHIP_BACK_PRESSED_LIGHT;
  }

  /** 激活态（当前用于未选中的占位说明，保留给后续「开关型」chip） */
  private chipActive(): string {
    return this.dark ? CHIP_ACTIVE_DARK : CHIP_ACTIVE_LIGHT;
  }

  /** 取手指的屏幕坐标（vp）：优先 globalDisplayX/Y（API20+），再 globalX/Y，最后窗口局部 offset */
  private dragPointOf(e: GestureEvent): PointVp {
    const list: FingerInfo[] = e.fingerList;
    if (list !== undefined && list.length > 0) {
      const f: FingerInfo = list[0];
      const gdx: number | undefined = f.globalDisplayX;
      const gdy: number | undefined = f.globalDisplayY;
      if (gdx !== undefined && gdy !== undefined && !Number.isNaN(gdx) && !Number.isNaN(gdy)) {
        return { x: gdx, y: gdy } as PointVp;
      }
      return { x: f.globalX, y: f.globalY } as PointVp;
    }
    return { x: e.offsetX, y: e.offsetY } as PointVp;
  }

  private startStatusDrag(e: GestureEvent): void {
    const p: PointVp = this.dragPointOf(e);
    this.dragStartSx = p.x;
    this.dragStartSy = p.y;
    this.dragLastSx = p.x;
    this.dragLastSy = p.y;
    this.dragHasLast = false;
    this.dragging = true;
    if (this.postDragResize !== -1) {
      clearTimeout(this.postDragResize);
      this.postDragResize = -1;
    }
    hilog.info(DOMAIN, TAG, 'status drag start at %{public}s,%{public}s', String(Math.round(p.x)),
      String(Math.round(p.y)));
    emitStatusDrag(0, 0, 'start');
  }

  private moveStatusDrag(e: GestureEvent): void {
    const p: PointVp = this.dragPointOf(e);
    this.dragLastSx = p.x;
    this.dragLastSy = p.y;
    this.dragHasLast = true;
    // 每帧都在发（不在页面侧节流）：让扩展拿到的位移尽量新鲜
    hilog.debug(DOMAIN, TAG, 'status drag move at %{public}s,%{public}s', String(Math.round(p.x)),
      String(Math.round(p.y)));
    emitStatusDrag(p.x - this.dragStartSx, p.y - this.dragStartSy, 'move');
  }

  /** 结束/取消：先补发最后一帧 move（保证落点准确），再带最终位移发 end
   * （扩展 end 阶段会用这次的 dx/dy 收尾并落盘；发 0,0 会把窗口弹回起点） */
  private finishStatusDrag(): void {
    const dx: number = this.dragLastSx - this.dragStartSx;
    const dy: number = this.dragLastSy - this.dragStartSy;
    if (this.dragHasLast) {
      emitStatusDrag(dx, dy, 'move');
      this.dragHasLast = false;
    }
    hilog.info(DOMAIN, TAG, 'status drag end dx=%{public}s dy=%{public}s', String(Math.round(dx)),
      String(Math.round(dy)));
    emitStatusDrag(dx, dy, 'end');
    this.dragging = false;
    // 拖动期间压掉的 resize 在松手 100ms 后补报一次：此时扩展已完成落盘/收尾 moveTo，
    // 不会再和拖动 moveTo 抢窗口
    if (this.postDragResize !== -1) {
      clearTimeout(this.postDragResize);
    }
    this.postDragResize = setTimeout(() => {
      this.postDragResize = -1;
      if (!this.dragging && !this.expanded) {
        this.reqW = -1;
        this.applyWidth();
      }
    }, 100);
  }

  /**
   * 深浅跟随：设置里显式 light/dark 以设置为准，只有 auto 才读系统 colorMode。
   * 由 pull() 每 4 拍调用一次（约 480ms），系统切主题后无需重进面板。
   */
  private syncDark(): void {
    let want: boolean = this.dark;
    try {
      const ctx: common.Context = getContext(this) as common.Context;
      const s: RimeSettings = loadSettings(ctx);
      if (s.darkMode === 'dark') {
        want = true;
      } else if (s.darkMode === 'light') {
        want = false;
      } else {
        want = ctx.resourceManager.getConfigurationSync().colorMode === 0;
      }
    } catch (e) {
      return;
    }
    if (want === this.dark) {
      return;
    }
    this.dark = want;
    hilog.info(DOMAIN, TAG, 'status chips dark=%{public}s back=%{public}s glyph=%{public}s',
      String(want), this.chipBack(), this.chipGlyph());
  }

  /** 内置槽位：中/英、符号、设置（扩展侧入口通过 setExtraItems 追加在后面） */
  private builtinItems(): StatusItem[] {
    const out: StatusItem[] = [];
    out.push({ id: 'toggle', kind: 'toggle', text: this.ascii ? '英' : '中' });
    // 软键盘总开关关闭时不显示 ⌨ 入口（功能保留，重新设计后再打开）
    if (SOFT_KEYBOARD_ENABLED) {
      out.push({ id: 'keyboard', kind: 'keyboard', text: '⌨' });
    }
    out.push({ id: 'symbol', kind: 'symbol', text: 'Ω' });
    out.push({ id: 'settings', kind: 'settings', text: '⚙' });
    return out;
  }

  private slotList(): SlotSpec[] {
    const items: StatusItem[] = this.builtinItems();
    for (const it of getExtraItems()) {
      if (it !== undefined && it.id !== undefined && it.id.length > 0) {
        items.push(it);
      }
    }
    const slots: SlotSpec[] = [];
    for (const it of items) {
      const s: SlotSpec = { item: it, w: slotWidthOf(it) };
      slots.push(s);
    }
    return slots;
  }

  private maxWindowVp(): number {
    try {
      const d = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      return Math.max(MIN_COLLAPSED_W, Math.round(d.width / density) - 48);
    } catch (e) {
      return 0;
    }
  }

  /**
 * 宽度 = Σ槽位 + 间距 + 2×SIDE_PAD，再与 onAreaChange 实测宽取大者。
 * @param retry true = 兜底重报，宽度 +4vp 让扩展侧的 4vp 去重放行
 */
  private applyWidth(retry: boolean = false): void {
    // 拖动中一律不发 resize：resize 回调里扩展会 moveTo(anchor)，和拖动的 moveTo 抢窗口，
    // 松手后窗口会被 resize 抢回去（用户实测「松手回右上角」）
    if (this.dragging) {
      hilog.debug(DOMAIN, TAG, 'status width deferred: dragging');
      return;
    }
    const items: StatusItem[] = [];
    for (const s of this.slotList()) {
      items.push(s.item);
    }
    const maxVp: number = this.maxWindowVp();
    let w: number = computeStatusWidth(items, maxVp);
    if (this.measuredW > 0) {
      const measured: number = Math.round(this.measuredW + SIDE_PAD * 2);
      if (measured > w) {
        w = maxVp > 0 ? Math.min(measured, maxVp) : measured;
      }
    }
    if (retry) {
      w += 4;
    }
    if (retry || Math.abs(w - this.reqW) >= 2) {
      this.reqW = w;
      RimeEngine.requestStatusSize(w, COLLAPSED_H);
      hilog.info(DOMAIN, TAG, 'status width=%{public}d vp slots=%{public}d measured=%{public}d retry=%{public}s',
        w, items.length, this.measuredW, String(retry));
    }
  }

  private pull(): void {
    // 深浅单独走一条慢通道：每 4 拍（≈480ms）核对一次，跟随系统 colorMode
    this.darkTick++;
    if (this.darkTick % 4 === 0) {
      this.syncDark();
    }
    const a: boolean = panelStorage.get<boolean>(KEY_ASCII) ?? false;
    let changed: boolean = false;
    if (a !== this.ascii) {
      this.ascii = a;
      changed = true;
    }
    // 引擎重部署进度（例如 "部署中 1/3"）：状态窗里直接显示，硬件键盘下也能看到
    const st: string = panelStorage.get<string>(KEY_STATUS) ?? '';
    if (st !== this.deployText) {
      this.deployText = st;
      changed = true;
    }
    const n: number = getExtraItems().length;
    if (n !== this.extraCount) {
      this.extraCount = n;
      changed = true;
    }
    if (changed) {
      this.applyWidth();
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
    this.reqW = EXPANDED_W;
    RimeEngine.requestStatusSize(EXPANDED_W, EXPANDED_H);
    hilog.info(DOMAIN, TAG, 'symbols open cats=%{public}d', this.cats.length);
  }

  private closeSymbols(): void {
    this.expanded = false;
    this.reqW = 0;
    this.applyWidth();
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

  /** 单个槽位的渲染：新增入口只需要 push 一个 kind='custom' 的 StatusItem */
  @Builder
  slotView(slot: SlotSpec) {
    if (slot.item.kind === 'toggle') {
      // 中/英 状态：候选窗里不显示，只在这里显示；点击也可切换（轻按 Shift 同样有效）
      Text(this.ascii ? '英' : '中')
        .fontSize(11)
        .fontColor(Color.White)
        .backgroundColor(this.ascii ? '#9AA0A6' : '#1A73E8')
        .borderRadius(4)
        .width(W_TOGGLE)
        .height(20)
        .textAlign(TextAlign.Center)
        .gesture(
          LongPressGesture({ repeat: false })
            .onAction(() => {
              // 长按中/英：召唤/收起屏幕键盘（PC 平板模式没有物理键盘时用）
              hilog.info(DOMAIN, TAG, 'long press toggle -> keyboard');
              RimeEngine.requestKeyboardToggle();
            })
        )
        .onClick(() => {
          hilog.info(DOMAIN, TAG, 'status bar toggle ascii');
          RimeEngine.toggleAscii();
          this.pull();
        })
    } else if (slot.item.kind === 'keyboard') {
      // 屏幕键盘入口：点一下弹/收（长按 中/英 是同一个动作，见上面 toggle 分支）
      // 图标用系统符号（SymbolGlyph）：字号 16 是为了塞进 20vp 高的槽位，
      // 再大就会溢出胶囊；槽位尺寸/热区沿用原来的 W_ICON×20，不能变。
      Row() {
        SymbolGlyph($r('sys.symbol.keyboard'))
          .fontSize(16)
          .fontColor([this.chipGlyph()])
          .width(16)
          .height(16)
      }
      .width(W_ICON)
      .height(20)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.chipBack())
      .borderRadius(4)
      .stateStyles({
        pressed: {
          .backgroundColor(this.chipBackPressed())
        }
      })
      .accessibilityText('唤起键盘')
      .onClick(() => {
        hilog.info(DOMAIN, TAG, 'status bar keyboard clicked');
        RimeEngine.requestKeyboardToggle();
      })
    } else if (slot.item.kind === 'symbol') {
      // 符号面板入口：就地展开这个状态窗（比候选行里的小 Ω 好点中）
      Row() {
        SymbolGlyph($r('sys.symbol.face_smiling'))
          .fontSize(16)
          .fontColor([this.chipGlyph()])
          .width(16)
          .height(16)
      }
      .width(W_ICON)
      .height(20)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.chipBack())
      .borderRadius(4)
      .stateStyles({
        pressed: {
          .backgroundColor(this.chipBackPressed())
        }
      })
      .accessibilityText('符号面板')
      .onClick(() => this.openSymbols())
    } else if (slot.item.kind === 'settings') {
      // 设置入口：拉起独立的设置窗口（普通 UIAbility 窗口，不依附输入框）
      Row() {
        SymbolGlyph($r('sys.symbol.gearshape'))
          .fontSize(16)
          .fontColor([this.chipGlyph()])
          .width(16)
          .height(16)
      }
      .width(W_ICON)
      .height(20)
      .justifyContent(FlexAlign.Center)
      .backgroundColor(this.chipBack())
      .borderRadius(4)
      .stateStyles({
        pressed: {
          .backgroundColor(this.chipBackPressed())
        }
      })
      .accessibilityText('设置')
      .onClick(() => this.openSettings())
    } else {
      // 扩展侧塞进来的自定义入口
      Text(slot.item.text)
        .fontSize(12)
        .fontColor(this.colors().text)
        .backgroundColor(this.dark ? '#3C4043' : '#FFFFFF')
        .borderRadius(4)
        .height(20)
        .padding({ left: 6, right: 6 })
        .textAlign(TextAlign.Center)
        .onClick(() => {
          const cb = slot.item.onClick;
          if (cb !== undefined) {
            cb();
          }
        })
    }
  }

  private openSettings(): void {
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
  }

  @Builder
  collapsedBar() {
    Row() {
      // 内容行不设宽度：由槽位撑开，onAreaChange 取到的就是真实内容宽
      Row({ space: SLOT_GAP }) {
        // 重部署进度：放在最左侧，只有引擎在部署时出现（硬件键盘输入也能看到）
        if (this.deployText.length > 0) {
          Text(this.deployText)
            .fontSize(11)
            .fontColor(this.dark ? '#E8EAED' : '#5F6368')
            .backgroundColor(this.dark ? '#3C4043' : '#FFFFFF')
            .borderRadius(4)
            .height(20)
            .padding({ left: 6, right: 6 })
            .textAlign(TextAlign.Center)
        }
        ForEach(this.slotList(), (slot: SlotSpec) => {
          this.slotView(slot)
        }, (slot: SlotSpec) => slot.item.id)
      }
      .onAreaChange((oldValue: Area, newValue: Area) => {
        const w: number = Number(newValue.width);
        if (!Number.isNaN(w) && w > 0 && Math.abs(w - this.measuredW) > 1) {
          this.measuredW = w;
          this.applyWidth();
        }
      })
    }
    .width('100%')
    .height('100%')
    .padding({ left: SIDE_PAD, right: SIDE_PAD })
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .backgroundColor(this.dark ? '#E61E1E1E' : '#F7FFFFFF')
    .borderRadius(6)
    .gesture(
      GestureGroup(GestureMode.Parallel,
        PanGesture({ distance: 4 })
          .onActionStart((e: GestureEvent) => this.startStatusDrag(e))
          .onActionUpdate((e: GestureEvent) => this.moveStatusDrag(e))
          .onActionEnd(() => this.finishStatusDrag())
          .onActionCancel(() => this.finishStatusDrag()),
        TapGesture({ count: 2 })
          .onAction(() => {
            emitStatusDrag(0, 0, 'reset');
          })
      )
    )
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
          // 边界反馈：分类 tab 横向滑到左右边界要回弹；分类少到不满一屏时也同样要有反馈
          .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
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
      // 边界反馈：符号网格纵向滑到顶/底要回弹；最后一页不满一屏时也同样要有反馈
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })

      Row() {
        Row() {
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(15)
            .fontColor([this.page > 0 ? this.colors().text : this.colors().divider])
            .width(15)
            .height(15)
        }
        .width(24)
        .justifyContent(FlexAlign.Center)
        .accessibilityText('上一页')
        .onClick(() => this.goPage(-1))
        Text(`${this.page + 1} / ${this.pageCount()}`)
          .fontSize(11)
          .fontColor(this.colors().comment)
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
        Row() {
          SymbolGlyph($r('sys.symbol.chevron_right'))
            .fontSize(15)
            .fontColor([this.page < this.pageCount() - 1 ? this.colors().text : this.colors().divider])
            .width(15)
            .height(15)
        }
        .width(24)
        .justifyContent(FlexAlign.Center)
        .accessibilityText('下一页')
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
    .gesture(
      GestureGroup(GestureMode.Parallel,
        PanGesture({ distance: 4 })
          .onActionStart((e: GestureEvent) => this.startStatusDrag(e))
          .onActionUpdate((e: GestureEvent) => this.moveStatusDrag(e))
          .onActionEnd(() => this.finishStatusDrag())
          .onActionCancel(() => this.finishStatusDrag()),
        TapGesture({ count: 2 })
          .onAction(() => {
            emitStatusDrag(0, 0, 'reset');
          })
      )
    )
  }
}