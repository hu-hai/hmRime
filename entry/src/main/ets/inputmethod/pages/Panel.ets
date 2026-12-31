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
import { getContext as rimeContextJson } from 'libhmrime.so';
import { display } from '@kit.ArkUI';
import measure, { MeasureOptions } from '@ohos.measure';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { skinById, nextSkinId, colorsOf, loadSkinId, saveSkinId, loadCustomSkins, SkinColors, recalledColors, adoptSharedColors, colorsSignature, refreshSkinsIfChanged, DEFAULT_BORDER_WIDTH } from '../../common/Skin';
import {
  RimeEngine, panelStorage, KEY_LIMIT, KEY_FONT, KEY_DARK, KEY_SKIN, KEY_OPEN_SETTINGS, KEY_PREEDIT, KEY_CANDIDATES, KEY_HIGHLIGHTED, KEY_CURSOR, KEY_ASCII, KEY_COMMENTS, KEY_SHOW_COMMENT,
  KEY_SIMPLIFIED, KEY_PUNCT, KEY_PAGE, KEY_LAST_PAGE, KEY_ERROR, KEY_LAYOUT,
  KEY_SEL_START, KEY_SEL_END, KEY_COMPOSE_LEN
} from '../../common/RimeEngine';
import {
  currentSettings, settingsVersion, saveSettings, loadSettings, RimeSettings, DARK_AUTO, DARK_LIGHT, DARK_DARK
} from '../../common/Settings';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Panel';
const TICK_MS = 80;
/** 选择键轮询间隔（标签只影响显示，不需要每 tick 都读 context） */
const ALT_KEYS_MS = 3000;
const CHIP_W = 26;
const CHIP_H = 20;
const GAP = 8;
const PAD = 20;
const ARROW_W = 18;
const ROW1_H = 22;
const ROW2_H = 26;
/** 竖排每一行候选的高度系数（字号 × 系数） */
const ITEM_RATIO = 1.55;
// 文字盒高：显式 lineHeight = height = 1.3em。默认行高由字体度量（ascent/descent）决定，
// 汉字在行盒里会偏上（用户实测「首选块上部留白比下部多」）；固定行盒后上下行距各半。
const TEXT_BOX_RATIO = 1.3;
// 候选行高最小值：字号大时行高必须跟着长，否则首选块被压扁（真机「上部留白比下部多」的根因之一）
const ROW2_MIN = 26;
// 探针日志开关：true 时打印候选行高/文字盒尺寸（排查用，日常 false 避免刷屏 hilog）
const PANEL_PROBE: boolean = false;
// 系统深浅色是否已绑到 AppStorage（Environment.envProp 全局只需一次）
let colorModeEnvBound: boolean = false;

/**
 * 从 librime 的 context JSON 里取「本页可用的选择键」。
 *
 * 引擎在 RimeContext.menu.select_keys 里回的是**已经生效**的候选选择键
 * （用户配了 menu/alternative_select_keys 就是那份，没配则是 "12345..." 这类数字），
 * 面板只做显示：取到几个显示几个，第 idx 个候选显示 keys[idx]，超出就用 1-9。
 */
export interface PanelSelectKeys {
  selectKeys?: string;
}

/** 段内一个字符（保留逐字符点击定位） */
interface PreeditChar {
  text: string;
  /** 该字符在 UTF-8 组合串里的字节起点（librime set_caret_pos 口径） */
  byteStart: number;
}

/** 编码行的一个连续段：普通字符段 / 光标占位（不再做高亮底色） */
interface PreeditRun {
  /** 光标占位（渲染「|」） */
  caret: boolean;
  /** 段首字节偏移（光标段=光标位置） */
  byteStart: number;
  /** 段内字符；光标段为空 */
  chars: PreeditChar[];
}

export function selectKeysFromContextJson(json: string): string {
  if (json.length === 0) {
    return '';
  }
  try {
    const parsed: PanelSelectKeys = JSON.parse(json) as PanelSelectKeys;
    return parsed.selectKeys === undefined ? '' : parsed.selectKeys;
  } catch (e) {
    return '';
  }
}

/** 把接口返回的字符串（RimeContext.selectKeys）拆成单个标签的数组 */
export function splitSelectKeys(keys: string): string[] {
  if (keys.length === 0) {
    return [];
  }
  return keys.split('');
}

@Entry
@Component
struct CandidatePanel {
  @State preedit: string = '';
  /** 当前段/光标（字节偏移，librime 口径）：分段高亮与点字符移动光标 */
  @State selStart: number = 0;
  @State selEnd: number = 0;
  @State composeLen: number = 0;
  @State status: string = '';
  @State candRaw: string = '[]';
  @State commentRaw: string = '[]';
  @State showComment: boolean = false;
  @State highlighted: number = 0;
  /** 鼠标悬停的候选下标（-1 = 无）；只影响视觉，不写引擎 */
  @State hoverIdx: number = -1;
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
  /** 滚轮累计位移与上次触发时刻（50ms 节流） */
  private wheelAccum: number = 0;
  private wheelAt: number = 0;

  @State view: string = 'input';
  /** 候选选择键（Rime 的 menu/alternative_select_keys）；空数组 = 沿用 1-9 */
  @State altKeys: string[] = [];
  private altKeysAt: number = 0;
  /** 颜色指纹：skin id 没变但内容变了（导入新版/改 yaml/同族深浅切换）时，靠它判断要不要重绘 */
  private colorsSig: string = '';
  private lastBack: string = '';
  @State colorsEpoch: number = 0;
  /**
   * 系统深浅色（Environment.envProp 绑到 AppStorage）：变化即触发 @Watch 重绘，
   * 不用像以前那样「切走再切回输入法」才读到新的 Configuration。
   */
  @StorageProp('colorMode') @Watch('onColorModeEnvChanged') colorMode: ColorMode = ColorMode.LIGHT;
  /** chip 取色指纹：只跟系统深浅走，模式变了才打一行日志 */
  private chipSig: string = '';
  /** 候选行/文字盒实测高度（vp），用于核对上下留白是否对称，只在变时打 */
  private itemHSig: string = '';
  private textHSig: string = '';

  aboutToAppear(): void {
    // 系统深浅色跟随（实测结论 2026-12-15，真机 pid 42837，未重启输入法）：
    // 1) IME 扩展进程里 Environment.envProp 返回 false —— 响应式绑定不可用（日志 colorMode env bound ok=false），
    //    @StorageProp/@Watch 永远不会触发；这里保留调用只是 best-effort（某系统版本若返回 true 即为额外即时路径）。
    // 2) 真正生效的是 pull() 里 `tick % 8 === 0` → refreshDark() 轮询读 resourceManager.getConfigurationSync()，
    //    80ms tick ≈ 640ms 内跟上系统深浅色（真机深/浅/深两次切换 chip 都跟上了，无需切走切回输入法）。
    // 3) 因此「深色跟随」不得依赖 envProp 成功：refreshDark 必须保留未绑定时的 Configuration 兜底分支。
    if (!colorModeEnvBound) {
      try {
        const ok: boolean = Environment.envProp('colorMode', ColorMode.LIGHT);
        colorModeEnvBound = ok;
        hilog.info(DOMAIN, TAG, 'colorMode env bound ok=%{public}s', String(ok));
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'colorMode env bind failed');
      }
    }
    try {
      const ctx: common.Context = getContext(this) as common.Context;
      // 面板进程自己也要读一次 custom 外观，否则皮肤列表里能选、面板却换不过去
      const n: number = loadCustomSkins(ctx);
      hilog.info(DOMAIN, TAG, 'panel custom skins=%{public}d', n);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'skin load failed');
    }
    // 冷启动时扩展的 pushPanelKeys 要等引擎初始化完才推过来（首次可能好几秒），
    // 面板若拿默认值（横排 / 5 条 / 17 号）先量高度，就会按「横排高度」显示，
    // 表现为竖排候选被压住、几秒后才变高。面板与扩展同进程，直接读一次设置文件先种上。
    try {
      const ctx: common.Context = getContext(this) as common.Context;
      const s: RimeSettings = loadSettings(ctx);
      // 皮肤颜色随设置事件一起送过来（扩展侧也写过本进程的 settings.json），先记下来，
      // 这样自定义皮肤即使 yaml 不在本沙箱里也能按正确颜色渲染。
      adoptSharedColors(s.skin, s.skinLight ?? '', s.skinDark ?? '');
      // 必须在 adopt 之后：loadSkinId 优先返回事件里带来的 id（本进程 skin.txt 可能是旧副本）
      this.skinId = loadSkinId(ctx);
      hilog.info(DOMAIN, TAG, 'panel skin id=%{public}s back=%{public}s', this.skinId, this.colors().back);
      // 编码区/首选注释/面板外框四处取色的最终落点（每次建面板一行，真机判定用）
      // codeBack（hilited_back_color）字段仍解析保留，但编码区一律不画底色（2026-12-16 用户要求），日志不再打它
      hilog.info(DOMAIN, TAG, 'skin colors code=%{public}s accent=%{public}s comment=%{public}s border=%{public}s',
        this.codeTextColor(), this.accentColor(), this.hilitedCommentColor(), this.panelBorderColor());
      // 冷启动就把指纹种上：首帧颜色不算「变化」，避免每次出现面板都打一行
      this.colorsSig = colorsSignature(this.colors());
      this.lastBack = this.colors().back;
      this.candLimit = s.candidateLimit;
      this.fontSize = s.fontSize;
      this.darkMode = s.darkMode;
      this.layout = s.layout;
      this.showComment = s.showComment;
      this.applyDarkMode();
      hilog.info(DOMAIN, TAG, 'panel seed limit=%{public}d font=%{public}d layout=%{public}s dark=%{public}s',
        this.candLimit, this.fontSize, this.layout, this.darkMode);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'panel seed settings failed');
    }
    this.refreshAltKeys(true);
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
    // 选择键与方案有关（切方案/改配置后要重读），3 秒一次、变了才重算宽度
    this.refreshAltKeys(false);
    const p: string = panelStorage.get<string>(KEY_PREEDIT) ?? '';
    this.status = panelStorage.get<string>('rimeStatus') ?? '';
    const c: string = panelStorage.get<string>(KEY_CANDIDATES) ?? '[]';
    const cmt: string = panelStorage.get<string>(KEY_COMMENTS) ?? '[]';
    const show: boolean = panelStorage.get<boolean>(KEY_SHOW_COMMENT) ?? false;
    const h: number = panelStorage.get<number>(KEY_HIGHLIGHTED) ?? 0;
    const selS: number = panelStorage.get<number>(KEY_SEL_START) ?? 0;
    const selE: number = panelStorage.get<number>(KEY_SEL_END) ?? 0;
    const compLen: number = panelStorage.get<number>(KEY_COMPOSE_LEN) ?? 0;
    const cur: number = panelStorage.get<number>(KEY_CURSOR) ?? 0;
    const asc: boolean = panelStorage.get<boolean>(KEY_ASCII) ?? false;
    const sim: boolean = panelStorage.get<boolean>(KEY_SIMPLIFIED) ?? true;
    const pun: boolean = panelStorage.get<boolean>(KEY_PUNCT) ?? true;
    const pg: number = panelStorage.get<number>(KEY_PAGE) ?? 0;
    const last: boolean = panelStorage.get<boolean>(KEY_LAST_PAGE) ?? true;
    const skinKey: string = panelStorage.get<string>(KEY_SKIN) ?? '';
    // 皮肤 id 以共享 preferences 为准（设置页写入）：本进程读到的 skin.txt / 设置文件
    // 可能是沙箱里的旧副本，直接信它会出现「设置页选了自定义皮肤、面板还是旧皮肤」。
    const prefSkin: string = loadSkinId(getContext(this) as common.Context);
    const wanted: string = prefSkin.length > 0 ? prefSkin : skinKey;
    const skinBefore: string = this.skinId;
    if (wanted.length > 0 && wanted !== this.skinId) {
      // 设置页刚「复制/导入」的新皮肤，本进程的注册表还是启动时的旧表，
      // skinById 查不到会兜底成素白（表现为复制后变白底浅色），先重新扫一遍再切。
      if (skinById(wanted).id !== wanted) {
        try {
          const n: number = loadCustomSkins(getContext(this) as common.Context);
          hilog.info(DOMAIN, TAG, 'skin registry stale for %{public}s, reloaded custom=%{public}d', wanted, n);
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'skin registry reload failed');
        }
      }
      this.skinId = wanted;
      hilog.info(DOMAIN, TAG, 'panel skin id=%{public}s back=%{public}s', this.skinId, this.colors().back);
      // 编码区/首选注释/面板外框四处取色的最终落点（每次建面板一行，真机判定用）
      // codeBack（hilited_back_color）字段仍解析保留，但编码区一律不画底色（2026-12-16 用户要求），日志不再打它
      hilog.info(DOMAIN, TAG, 'skin colors code=%{public}s accent=%{public}s comment=%{public}s border=%{public}s',
        this.codeTextColor(), this.accentColor(), this.hilitedCommentColor(), this.panelBorderColor());
    }
    const err: string = panelStorage.get<string>(KEY_ERROR) ?? '';
    // 皮肤文件内容变了（导入新版本、编辑后重导入）而 id 没变：定时按 mtime/size 重扫一次注册表。
    // 只扫「变了才解析」，每秒开销是几次 stat；这是「同 id 内容变了也要刷新」的兜底路径。
    if (this.tick % 10 === 0) {
      try {
        if (refreshSkinsIfChanged(getContext(this) as common.Context)) {
          hilog.info(DOMAIN, TAG, 'skin files changed, registry reloaded');
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'skin registry refresh failed');
      }
    }
    const lay: string = panelStorage.get<string>(KEY_LAYOUT) ?? this.layout;
    // 设置窗口在另一个进程，面板只能从 panelStorage 拿它推过来的值
    const limit: number = panelStorage.get<number>(KEY_LIMIT) ?? this.candLimit;
    const font: number = panelStorage.get<number>(KEY_FONT) ?? this.fontSize;
    const dark: string = panelStorage.get<string>(KEY_DARK) ?? this.darkMode;
    const settingsChanged: boolean = limit !== this.candLimit || font !== this.fontSize || dark !== this.darkMode;
    // 颜色每次都由最新源重算（colorsFor → 设置页共享快照 / 最新注册表），并做指纹比较：
    // 「同 id 但内容变了」「同族深浅切换」都会体现在指纹里。颜色变了也必须算状态变化，
    // 否则组件不重绘、chip 还是旧色（真机反馈的「改皮肤有变化但没规律」）。
    const wantDark: boolean = dark === DARK_DARK ? true : (dark === DARK_LIGHT ? false : this.dark);
    const sigNow: string = colorsSignature(this.colorsFor(this.skinId, wantDark));
    const colorsChanged: boolean = sigNow !== this.colorsSig;
    const changed: boolean = p !== this.preedit || c !== this.candRaw || cmt !== this.commentRaw || show !== this.showComment || h !== this.highlighted
      || cur !== this.cursor || asc !== this.ascii || sim !== this.simplified || pun !== this.punct
      || pg !== this.page || last !== this.lastPage || err !== this.errorText || lay !== this.layout
      || selS !== this.selStart || selE !== this.selEnd || compLen !== this.composeLen
      || settingsChanged || skinBefore !== this.skinId || colorsChanged;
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
    this.logChipIfChanged();
    // 候选/页变了：旧的悬停下标已无意义，清掉避免高亮错行
    if (c !== this.candRaw || pg !== this.page) {
      this.hoverIdx = -1;
    }
    this.preedit = p;
    if (selS !== this.selStart || selE !== this.selEnd || cur !== this.cursor) {
      hilog.info(DOMAIN, TAG, 'preedit sel=[%{public}d,%{public}d] cursor=%{public}d',
        selS, selE, cur);
    }
    this.candRaw = c;
    this.commentRaw = cmt;
    this.showComment = show;
    this.highlighted = h;
    this.selStart = selS;
    this.selEnd = selE;
    this.composeLen = compLen;
    this.cursor = cur;
    this.ascii = asc;
    this.simplified = sim;
    this.punct = pun;
    this.page = pg;
    this.lastPage = last;
    this.errorText = err;
    this.layout = lay;
    if (colorsChanged) {
      const cs: SkinColors = this.colorsFor(this.skinId, this.dark);
      const backChanged: boolean = this.lastBack.length > 0 && this.lastBack !== cs.back;
      hilog.info(DOMAIN, TAG,
        'panel colors skin=%{public}s back=%{public}s div=%{public}s acc=%{public}s hilite=%{public}s backChanged=%{public}s',
        this.skinId, cs.back, cs.divider, cs.accent, cs.hilite, String(backChanged));
      this.colorsSig = colorsSignature(cs);
      this.lastBack = cs.back;
      // 只改颜色时其它 @State 都不变：显式动一次状态，保证 build 重跑、chip 用上新颜色
      this.colorsEpoch++;
    }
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

  /**
   * 跟随系统深浅色。实测（2026-12-15 真机）：IME 扩展进程 envProp 绑定失败，实际生效的是 Configuration 轮询；
   * 这里优先读 Environment 绑定的 colorMode（若某版本 envProp 成功，值更实时），否则回退
   * resourceManager.getConfigurationSync() —— 这一分支是当前真实路径，不能删。
   */
  private refreshDark(): void {
    if (this.darkMode !== 'auto') {
      return;
    }
    let isDark: boolean = this.dark;
    if (colorModeEnvBound) {
      isDark = this.colorMode === ColorMode.DARK;
    } else {
      try {
        const ctx = this.getUIContext().getHostContext();
        if (ctx === undefined) {
          return;
        }
        const cfg = ctx.resourceManager.getConfigurationSync();
        isDark = cfg.colorMode === 0;
      } catch (e) {
        // 拿不到就保持当前值
        return;
      }
    }
    if (isDark !== this.dark) {
      this.dark = isDark;
      hilog.info(DOMAIN, TAG, 'colorMode dark=%{public}s env=%{public}s', String(isDark), String(colorModeEnvBound));
    }
  }

  /**
   * 系统深浅色变化回调（AppStorage colorMode → @Watch）。
   * 仅当 Environment.envProp 返回 true 时才可能触发；实测 IME 扩展进程返回 false，这条路径未走通，
   * 保留是为了未来系统版本能即时重绘（不影响下面 refreshDark 的轮询兜底）。
   */
  onColorModeEnvChanged(): void {
    if (this.darkMode !== 'auto') {
      return;
    }
    const isDark: boolean = this.colorMode === ColorMode.DARK;
    if (isDark !== this.dark) {
      this.dark = isDark;
      hilog.info(DOMAIN, TAG, 'colorMode env dark=%{public}s', String(isDark));
    }
    this.pull();
  }

  /**
   * 候选列表按「设置里的候选数」截断后再显示。
   *
   * 引擎页大小（menu/page_size）跟随候选数部署，正常情况下引擎就只返回这么多条；
   * 截断只是重部署那 1~3 秒内的兜底（此时引擎仍是旧页大小），也保证
   * 「显示几个就只能选几个」与扩展侧 selectFromDigit 的边界一致。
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
  /** UTF-8 字节偏移 → UTF-16 字符下标（到字符边界；越界钳到 0..len） */
  private charIndexAtByte(s: string, byte: number): number {
    if (byte <= 0 || s.length === 0) {
      return 0;
    }
    let acc: number = 0;
    for (let i = 0; i < s.length; i++) {
      acc += this.preeditByteLen(s.charAt(i));
      if (acc >= byte) {
        return i + 1;
      }
    }
    return s.length;
  }

  private preeditWithCaret(): string {
    // cursor 是 librime 的 UTF-8 字节偏移，不能直接当 UTF-16 下标（含中文时会错位）
    const c: number = this.charIndexAtByte(this.preedit, this.cursor);
    return `${this.preedit.substring(0, c)}|${this.preedit.substring(c)}`;
  }

  /** 组合串 UTF-8 字节长度（光标是字节偏移） */
  private preeditByteLen(s: string): number {
    if (s.length === 0) {
      return 0;
    }
    try {
      return util.TextEncoder.create('utf-8').encodeInto(s).length;
    } catch (e) {
      return s.length;
    }
  }

  /**
   * 把组合串切成逐字符段：普通 / 当前段（hilited 浅底）/ 光标位置。
   * 光标按 librime 的字节偏移对齐到字符边界；末尾越界时补一个空段显示「|」。
   */
  private preeditRuns(): PreeditRun[] {
    const out: PreeditRun[] = [];
    const s: string = this.preedit;
    if (s.length === 0) {
      return out;
    }
    const total: number = this.preeditByteLen(s);
    const caret: number = Math.max(0, Math.min(this.cursor, total));
    let byte: number = 0;
    let caretPlaced: boolean = false;
    let run: PreeditRun | null = null;
    const pushCaret = (): void => {
      const c: PreeditRun = { caret: true, byteStart: caret, chars: [] } as PreeditRun;
      out.push(c);
      caretPlaced = true;
      run = null;
    };
    for (let i = 0; i < s.length; i++) {
      const ch: string = s.charAt(i);
      const start: number = byte;
      const clen: number = this.preeditByteLen(ch);
      byte = start + (clen > 0 ? clen : (ch.charCodeAt(0) < 0x80 ? 1 : 2));
      if (!caretPlaced && start >= caret) {
        pushCaret();
      }
      if (run === null) {
        run = { caret: false, byteStart: start, chars: [] } as PreeditRun;
        out.push(run);
      }
      run.chars.push({ text: ch, byteStart: start } as PreeditChar);
    }
    if (!caretPlaced) {
      pushCaret();
    }
    return out;
  }

  /** 点编码行的某个字符：把光标移到该字符的字节起点 */
  private moveCaretTo(byte: number): void {
    const ok: boolean = RimeEngine.setCaretPos(byte);
    hilog.info(DOMAIN, TAG, 'preedit caret click byte=%{public}d ok=%{public}s', byte, String(ok));
    this.pull();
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
   * 重读候选选择键（menu/alternative_select_keys）。
   *
   * 来源是 librime 的 context：`RimeContext.menu.select_keys` 只在方案配置了
   * `menu/alternative_select_keys` 时回填（否则是空串）。所以显示层只跟引擎走，
   * 不自己解析配置——配置改了，下一次轮询自动跟上。
   * 只影响标签文案，按键选中仍由 librime 内部按同一份配置处理。
   */
  private refreshAltKeys(force: boolean): void {
    const now: number = Date.now();
    if (!force && now - this.altKeysAt < ALT_KEYS_MS) {
      return;
    }
    this.altKeysAt = now;
    let keys: string[] = [];
    try {
      keys = splitSelectKeys(selectKeysFromContextJson(rimeContextJson()));
    } catch (e) {
      return;
    }
    const before: string = this.altKeys.join('');
    const after: string = keys.join('');
    if (before !== after) {
      this.altKeys = keys;
      hilog.info(DOMAIN, TAG, 'alt select keys "%{public}s" -> "%{public}s"', before, after);
      // 横排宽度按标签实测，标签变宽后要重报一次窗口宽度
      this.reportWidth();
    }
  }

  /**
   * 第 idx 个候选的显示标签：
   * - 没配 alternative_select_keys → 1-9（与历史行为一致）；
   * - 配了 → 用配置里的第 idx 个键；配置键数少于候选数时，多出来的候选不给标签
   *   （它们本来就按不到，显示数字反而误导）。
   */
  private selectKeyLabel(idx: number): string {
    if (this.altKeys.length === 0) {
      return `${idx + 1}`;
    }
    return idx >= 0 && idx < this.altKeys.length ? this.altKeys[idx] : '';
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
    const labelW: number = this.measureVp(this.selectKeyLabel(idx), 9) + 4;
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
    const itemH: number = Math.round(this.fontSize * TEXT_BOX_RATIO) + 2;
    const h: number = this.layout === 'vertical' && n > 0
      ? this.row1H() + 3 + 1 + 4 + n * itemH + 7
      : this.candidateRowH() + this.row1H() + 3 + 1 + 5 + 7;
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

  // ------------------------------------------------------------ 皮肤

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

  /**
 * 指定皮肤/明暗下的颜色：**每次都从最新源重算**（不缓存），
 * 这样设置页刚推送的共享快照、刚重扫的注册表立刻可见。
 */
  private colorsFor(id: string, dark: boolean): SkinColors {
    if (skinById(id).id !== id) {
      // 设置页写到皮肤目录里的方案，本进程可能扫不到（沙箱根不同），用设置页记下的颜色兜底
      const rec: SkinColors | null = recalledColors(getContext(this) as common.Context, id, dark);
      if (rec !== null) {
        return rec;
      }
    }
    return colorsOf(id, dark);
  }

  /** 当前生效的一组颜色：皮肤定颜色，明暗开关定用哪一套 */
  private colors(): SkinColors {
    return this.colorsFor(this.skinId, this.dark);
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

  /** 首选序号色（hilited_label / hilited_candidate_label），缺省回退 label */
  private hilitedLabelColor(): string {
    const c: string = this.colors().hilitedLabel ?? '';
    return c.length > 0 ? c : this.labelColor();
  }

  /** 首选候选描边（hilited_candidate_border_color），缺省回退 hilite */
  private hilitedBorderColor(): string {
    const c: string = this.colors().hilitedBorder ?? '';
    return c.length > 0 ? c : this.highlightColor();
  }

  /** 候选底（candidate_back_color），缺省回退面板底色 */
  private candidateBackColor(): string {
    const c: string = this.colors().candidateBack ?? '';
    return c.length > 0 ? c : this.bgColor();
  }

  /** 鼠标悬停底：半透明叠加，不调用引擎、不改 highlighted（F6 只做视觉） */
  private hoverBackColor(): string {
    return this.dark ? '#1FFFFFFF' : '#0F000000';
  }

  /** 候选行底色：首选 > 悬停 > 普通候选底 */
  private rowBackColor(idx: number): string {
    if (idx === this.highlighted) {
      return this.highlightColor();
    }
    if (idx === this.hoverIdx) {
      return this.hoverBackColor();
    }
    return this.candidateBackColor();
  }

  /** 悬停索引（独立 @State：只有离开/进入的那一行变化，避免整列表按 tick 重绘） */
  private setHover(idx: number, on: boolean): void {
    if (on) {
      if (this.hoverIdx !== idx) {
        this.hoverIdx = idx;
      }
    } else if (this.hoverIdx === idx) {
      this.hoverIdx = -1;
    }
  }

  /**
   * 滚轮翻页：垂直轴累计过阈值（约 1 格）翻一页，50ms 节流；
   * 首页/末页不动作。只复用现有 goPage（引擎 page_next/page_prev），不碰选中。
   */
  private onWheel(e: AxisEvent): void {
    if (e.action !== AxisAction.UPDATE) {
      return;
    }
    const v: number = e.getVerticalAxisValue();
    if (!Number.isFinite(v) || v === 0) {
      return;
    }
    this.wheelAccum += v;
    if (Math.abs(this.wheelAccum) < 1) {
      return;
    }
    const down: boolean = this.wheelAccum > 0;
    this.wheelAccum = 0;
    const now: number = Date.now();
    if (now - this.wheelAt < 50) {
      return;
    }
    if (down && this.lastPage) {
      return;
    }
    if (!down && this.page <= 0) {
      return;
    }
    this.wheelAt = now;
    this.goPage(!down);
    hilog.info(DOMAIN, TAG, 'panel wheel page=%{public}d dir=%{public}s', this.page,
      down ? 'next' : 'prev');
  }

  /** 翻页箭头色：prevpage_color / nextpage_color，缺省回退 accent */
  private prevPageColor(): string {
    const c: string = this.colors().prevpage ?? '';
    return c.length > 0 ? c : this.accentColor();
  }

  private nextPageColor(): string {
    const c: string = this.colors().nextpage ?? '';
    return c.length > 0 ? c : this.accentColor();
  }

  /** 编码区文字色（hilited_text_color），缺省回退 accent（= 上一版表现） */
  private codeTextColor(): string {
    const c: string = this.colors().codeText ?? '';
    return c.length > 0 ? c : this.accentColor();
  }

  /** 编码区底色（hilited_back_color）：字段保留解析，但编码区不画底色（用户 2026-12-16 要求），本方法不参与绘制 */
  private codeBackColor(): string {
    return this.colors().codeBack ?? '';
  }

  /** 首选候选右侧注释色（hilited_comment_text_color），缺省回退 comment */
  private hilitedCommentColor(): string {
    const c: string = this.colors().hilitedComment ?? '';
    return c.length > 0 ? c : this.hintColor();
  }

  /** 面板外框描边色（border_color 优先，缺省回退 shadow_color = 上一版表现） */
  private panelBorderColor(): string {
    const c: string = this.colors().panelBorder ?? '';
    return c.length > 0 ? c : this.innerShadowColor();
  }

  // ---- chip（设置面板里的小按钮）----
  // 用户 2026-12-15 决定：chip 不再跟随皮肤，只做「系统深浅」两套；取值是鸿蒙 PC 控件基线。
  private chipBack(): string {
    return this.dark ? '#2E2E2E' : '#FFFFFF';
  }

  private chipGlyph(): string {
    return this.dark ? '#5EA0FF' : '#007DFF';
  }

  /** 按下：底色再加深 8%（白 #FFFFFF→#EBEBEB，深 #2E2E2E→#2A2A2A） */
  private chipBackPressed(): string {
    return this.dark ? '#2A2A2A' : '#EBEBEB';
  }

  /** 激活：accent 12% 叠加在 chip 底色上（8 位 alpha：0x1F ≈ 12%） */
  private chipActive(): string {
    return this.dark ? '#1F5EA0FF' : '#1F007DFF';
  }

  /** chip 只跟随深浅：模式变了才打一行，用来确认跟的是系统模式而不是皮肤 */
  private logChipIfChanged(): void {
    const sig: string = `${this.dark}|${this.chipBack()}|${this.chipGlyph()}`;
    if (sig === this.chipSig) {
      return;
    }
    this.chipSig = sig;
    hilog.info(DOMAIN, TAG, 'chip colors dark=%{public}s back=%{public}s glyph=%{public}s',
      String(this.dark), this.chipBack(), this.chipGlyph());
  }

  /** 拼音行高：至少 ROW1_H，字号变大时随文字盒一起长，避免下缘被 22vp 固定行高裁掉 */
  private row1H(): number {
    return Math.max(ROW1_H, Math.ceil(this.fontSize * TEXT_BOX_RATIO) + 4);
  }

  /** 横排候选行高：条高 = 文字盒 + 上下 item padding 2 + 底边 3，且不小于 ROW2_MIN */
  private candidateRowH(): number {
    return Math.max(ROW2_MIN, Math.ceil(this.fontSize * TEXT_BOX_RATIO) + 2 + 3);
  }

  /** 圆角：皮肤 corner_radius 夹 0~24；皮肤没配时用小圆角 */
  private cornerRadiusVp(fallback: number): number {
    const r: number = this.colors().radius;
    return r > 0 ? Math.max(0, Math.min(r, 24)) : fallback;
  }

  /** 候选窗外框宽度（vp）：皮肤写了 border_width 就用它（0 = 不画），没写沿用旧的 1.5vp */
  private windowBorderWidth(): number {
    const w: number | undefined = this.colors().borderWidth;
    return w === undefined ? DEFAULT_BORDER_WIDTH : w;
  }

  /** 内阴影近似色：shadow_color（8 位带 alpha 时用其 RGB），无则把底色压暗 */
  private innerShadowColor(): string {
    const s: string = this.colors().shadow ?? '';
    if (s.length > 0) {
      return s;
    }
    return this.dark ? '#101214' : '#9AA0A6';
  }

  /**
   * 没有任何内容（无组合串、无候选、无状态）时，面板整体透明。
   *
   * 平台在有输入框聚焦时可能把已存在的候选窗重新"亮"起来（切窗口、点输入框），
   * 这时我们的内容早已清空。之前靠定时器去 hide，会有几十毫秒的空白框闪一下；
   * 直接把背景做成透明，窗口就算被亮起来也只是一块看不见的区域。
   */
  private isEmptyPanel(): boolean {
    if (this.view === 'settings') {
      return false;
    }
    return this.preedit.length === 0 && this.candidates().length === 0
      && this.status.length === 0 && this.errorText.length === 0;
  }

  build() {
    Column() {
      if (this.view === 'settings') {
        this.settingsView()
      } else {
        this.candidateView()
      }
    }
    .width('100%')
    .height('100%')
    .clip(true)
    // 滚轮翻页（F6）：整窗接收 AxisEvent，累计过阈值后走现有 goPage
    .onAxisEvent((event: AxisEvent) => this.onWheel(event))
    .backgroundColor(this.isEmptyPanel() ? Color.Transparent : this.bgColor())
    .borderRadius(this.isEmptyPanel() ? 0 : this.cornerRadiusVp(8))
    // 外框：颜色取皮肤的 border_color（缺省回退 shadow_color = 上一版表现），
    // 宽度由皮肤 border_width 决定：0 = 不画（内置方案默认全为 0，所以默认看不出外框）；
    // 没写则沿用旧的 1.5vp（老自定义皮肤外观不变）。
    .border({ width: this.isEmptyPanel() ? 0 : this.windowBorderWidth(), color: this.panelBorderColor() })
    .shadow({
      radius: this.isEmptyPanel() ? 0 : 6,
      color: this.isEmptyPanel() ? Color.Transparent : this.innerShadowColor(),
      offsetX: 0,
      offsetY: 0
    })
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
          .fontColor(this.chipGlyph())
          .width(24)
          .height(CHIP_H)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.chipBack())
          .borderRadius(4)
          .stateStyles({
            pressed: {
              .backgroundColor(this.chipBackPressed())
            }
          })
          .onClick(() => this.stepLimit(-2))
        Text(`${this.candLimit}`)
          .fontSize(13)
          .fontColor(this.mainColor())
          .width(26)
          .textAlign(TextAlign.Center)
        Text('＋')
          .fontSize(15)
          .fontColor(this.chipGlyph())
          .width(24)
          .height(CHIP_H)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.chipBack())
          .borderRadius(4)
          .stateStyles({
            pressed: {
              .backgroundColor(this.chipBackPressed())
            }
          })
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
          .fontColor(this.chipGlyph())
          .width(24)
          .height(CHIP_H)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.chipBack())
          .borderRadius(4)
          .stateStyles({
            pressed: {
              .backgroundColor(this.chipBackPressed())
            }
          })
          .onClick(() => this.stepFont(-1))
        Text(`${this.fontSize}`)
          .fontSize(13)
          .fontColor(this.mainColor())
          .width(26)
          .textAlign(TextAlign.Center)
        Text('＋')
          .fontSize(15)
          .fontColor(this.chipGlyph())
          .width(24)
          .height(CHIP_H)
          .textAlign(TextAlign.Center)
          .backgroundColor(this.chipBack())
          .borderRadius(4)
          .stateStyles({
            pressed: {
              .backgroundColor(this.chipBackPressed())
            }
          })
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
  optChip(label: string, active: boolean, act: () => void) {
    Text(label)
      .fontSize(11)
      .fontColor(this.chipGlyph())
      .backgroundColor(active ? this.chipActive() : this.chipBack())
      .stateStyles({
        pressed: {
          .backgroundColor(active ? this.chipActive() : this.chipBackPressed())
        }
      })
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
      .fontColor(this.chipGlyph())
      .backgroundColor(this.darkMode === mode ? this.chipActive() : this.chipBack())
      .stateStyles({
        pressed: {
          .backgroundColor(this.darkMode === mode ? this.chipActive() : this.chipBackPressed())
        }
      })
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
            .backgroundColor(this.accentColor())
            .borderRadius(4)
            .width(CHIP_W)
            .height(CHIP_H)
            .textAlign(TextAlign.Center)
            .onClick(() => {
              RimeEngine.requestRetry();
              this.pull();
            })
        } else if (this.preedit.length > 0) {
          Row({ space: 0 }) {
            Scroll() {
              Row({ space: 0 }) {
                ForEach(this.preeditRuns(), (run: PreeditRun, ridx: number) => {
                  if (run.caret) {
                    Text('|')
                      .fontSize(this.fontSize)
                      .fontColor(this.codeTextColor())
                      .height(this.fontSize * TEXT_BOX_RATIO)
                      .lineHeight(this.fontSize * TEXT_BOX_RATIO)
                  } else {
                    Row({ space: 0 }) {
                      ForEach(run.chars, (ch: PreeditChar, cidx: number) => {
                        Text(ch.text)
                          .fontSize(this.fontSize)
                          .fontColor(this.codeTextColor())
                          .height(this.fontSize * TEXT_BOX_RATIO)
                          .lineHeight(this.fontSize * TEXT_BOX_RATIO)
                          .onClick(() => this.moveCaretTo(ch.byteStart))
                      }, (ch: PreeditChar, cidx: number) => `${ridx}-n${cidx}-${ch.text}-${ch.byteStart}`)
                    }
                    .height(this.fontSize * TEXT_BOX_RATIO)
                  }
                }, (run: PreeditRun, ridx: number) => `${ridx}-${run.caret ? 'k' : 't'}-${run.byteStart}-${run.caret ? '' : run.chars.map((c: PreeditChar) => c.text).join('')}`)
              }
              .constraintSize({ minWidth: '100%' })
              .justifyContent(FlexAlign.Start)
              .alignItems(VerticalAlign.Center)
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .height(this.fontSize * TEXT_BOX_RATIO)
            .layoutWeight(1)
            .clip(true)
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.Start)
          .alignItems(VerticalAlign.Center)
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
            Row() {
              // 只给 fontSize，不给 width/height：SymbolGlyph 的墨迹在自己 16vp 盒里左偏约 4vp（真机实测），
              // 由外层 Row(ARROW_W).justifyContent(Center) 居中，避免「数字偏右」
              SymbolGlyph($r('sys.symbol.chevron_left'))
                .fontSize(16)
                .fontColor([this.page > 0 ? this.prevPageColor() : this.dividerColor()])
            }
            .width(ARROW_W)
            .justifyContent(FlexAlign.Center)
            .accessibilityText('上一页')
            .onClick(() => this.goPage(true))
            Text(`${this.page + 1}`)
              .fontSize(11)
              .fontColor(this.hintColor())
            Row() {
              SymbolGlyph($r('sys.symbol.chevron_right'))
                .fontSize(16)
                .fontColor([!this.lastPage ? this.nextPageColor() : this.dividerColor()])
            }
            .width(ARROW_W)
            .justifyContent(FlexAlign.Center)
            .accessibilityText('下一页')
            .onClick(() => this.goPage(false))
          }
          .flexShrink(0)
        }

        }
      .width('100%')
      .height(this.row1H())
      .alignItems(VerticalAlign.Center)
      // 编码区不画底色：拼音行一律用面板底色，codeBack（hilited_back_color）只保留解析、不参与渲染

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
    .justifyContent(FlexAlign.Start)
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
            Text(this.selectKeyLabel(idx))
              .fontSize(9)
              .fontColor(idx === this.highlighted ? this.hilitedLabelColor() : this.labelColor())
              .width(this.measureVp(this.selectKeyLabel(idx), 9) + 4)
              .textAlign(TextAlign.End)
            Text(text)
              .fontSize(this.fontSize)
              // 首选候选字色（hilited_candidate_text_color）：与预览 SkinPreview 一致，未选中仍用正文色
              .fontColor(idx === this.highlighted ? this.accentColor() : this.mainColor())
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              // 固定行盒：lineHeight == height == 1.3em，上下行距各半（不再由字体度量决定）
              .lineHeight(this.fontSize * TEXT_BOX_RATIO)
              .height(this.fontSize * TEXT_BOX_RATIO)
              .onAreaChange((oldA: Area, newA: Area) => {
                const sig: string = `${newA.height}`;
                if (sig !== this.textHSig) {
                  this.textHSig = sig;
                  if (PANEL_PROBE) {
                    hilog.info(DOMAIN, TAG, 'cand text box=%{public}s font=%{public}s ratio=%{public}s',
                    sig, String(this.fontSize), String(TEXT_BOX_RATIO));
                  }
                }
              })
            if (this.showComment && this.commentAt(idx).length > 0) {
              Text(this.commentAt(idx))
                .fontSize(Math.max(9, this.fontSize - 6))
                // 首选候选的注释色（hilited_comment_text_color），其它候选仍用 comment
                .fontColor(idx === this.highlighted ? this.hilitedCommentColor() : this.hintColor())
                .maxLines(1)
            }
            Blank()
          }
          .width('100%')
          .height(this.fontSize * TEXT_BOX_RATIO + 2)
          .padding({ left: 6, right: 6 })
          .borderRadius(this.cornerRadiusVp(4))
          .backgroundColor(this.rowBackColor(idx))
          .border({ width: idx === this.highlighted ? 1.5 : 0, color: this.hilitedBorderColor() })
          .onHover((on: boolean) => this.setHover(idx, on))
          .onAreaChange((oldA: Area, newA: Area) => {
            const sig: string = `${newA.height}`;
            if (sig !== this.itemHSig) {
              this.itemHSig = sig;
              if (PANEL_PROBE) {
                hilog.info(DOMAIN, TAG, 'cand item h=%{public}s idx=%{public}d hi=%{public}s', sig, idx, String(idx === this.highlighted));
              }
            }
          })
          .onClick(() => this.pick(idx))
        }, (text: string, idx: number) => `v-${idx}-${text}-${this.commentAt(idx)}`)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .margin({ top: 4 })
    // 底边空间 +3vp：真机反馈候选行贴底太紧，首选描边/字脚看着被压住（BorderRow: +3 与 reportHeight 同步）
    .padding({ bottom: 3 })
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
            Text(this.selectKeyLabel(idx)).fontSize(9).fontColor(idx === this.highlighted ? this.hilitedLabelColor() : this.labelColor())
            Text(text)
              .fontSize(this.fontSize)
              // 首选候选字色（hilited_candidate_text_color）：与预览 SkinPreview 一致，未选中仍用正文色
              .fontColor(idx === this.highlighted ? this.accentColor() : this.mainColor())
              // 固定行盒：与竖排一致（lineHeight == height == 1.3em），上下留白对称
              .lineHeight(this.fontSize * TEXT_BOX_RATIO)
              .height(this.fontSize * TEXT_BOX_RATIO)
              .onAreaChange((oldA: Area, newA: Area) => {
                const sig: string = `${newA.height}`;
                if (sig !== this.textHSig) {
                  this.textHSig = sig;
                  if (PANEL_PROBE) {
                    hilog.info(DOMAIN, TAG, 'cand text box=%{public}s font=%{public}s ratio=%{public}s',
                    sig, String(this.fontSize), String(TEXT_BOX_RATIO));
                  }
                }
              })
            if (this.showComment && this.commentAt(idx).length > 0) {
              Text(this.commentAt(idx))
                .fontSize(Math.max(9, this.fontSize - 6))
                // 首选候选的注释色（hilited_comment_text_color），其它候选仍用 comment
                .fontColor(idx === this.highlighted ? this.hilitedCommentColor() : this.hintColor())
                .maxLines(1)
            }
          }
          .padding({ left: 6, right: 6, top: 1, bottom: 1 })
          .borderRadius(this.cornerRadiusVp(4))
          .backgroundColor(this.rowBackColor(idx))
          .border({ width: idx === this.highlighted ? 1.5 : 0, color: this.hilitedBorderColor() })
          .onHover((on: boolean) => this.setHover(idx, on))
          .onAreaChange((oldA: Area, newA: Area) => {
            const sig: string = `${newA.height}`;
            if (sig !== this.itemHSig) {
              this.itemHSig = sig;
              if (PANEL_PROBE) {
                hilog.info(DOMAIN, TAG, 'cand item h=%{public}s idx=%{public}d hi=%{public}s', sig, idx, String(idx === this.highlighted));
              }
            }
          })
          .onClick(() => this.pick(idx))
        }, (text: string, idx: number) => `${idx}-${text}-${this.commentAt(idx)}`)
      }
      Blank()
    }
    .width('100%')
    .height(this.candidateRowH())
    .margin({ top: 5 })
    // 底边空间 +3vp（与竖排一致；reportHeight 已同步 +3）
    .padding({ bottom: 3 })
    .alignItems(VerticalAlign.Center)
  }

}