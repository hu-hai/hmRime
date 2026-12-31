/**
 * librime 会话封装（进程内单例）。
 *
 * 设计要点：
 * - 输入法扩展进程只跑一个会话（同一时刻只有一个编辑框在输入）。
 * - 初始化/部署是长任务，放异步；按键处理同步，保证手感。
 * - 面板页与扩展同进程，通过 AppStorage 同步 preedit/候选，通过 commitSink 回写上屏。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  prepareRimeData, prepareUserData, prepareCustomData, packagedDataVersion, seedPrebuild,
  beginDeployGuard, commitDeployGuard, rollbackDeployGuard, healInterruptedDeploy, fileSha256
} from './EngineData';
import { syncFuzzyPatches, BUILTIN_SCHEMAS, BUILTIN_SCHEMA_IDS, SchemaEntry, ensureSchemaListed } from './SchemeImport';
import { currentSettings, healOutdatedMirror, loadSettings, pendingLazySchema, persistWantedSchema, publishSnapshot, saveSettings, schemaIdsInUserPatch, RimeSettings } from './Settings';
import { reconcileSchemas, setActiveSchema } from './SchemaRegistry';
import {
  PatchBlock, patchKeysAt, privateRimeUserDir, rimeFilesRoot, rimeRootDiagnostics, rimeUserDir, userSchemaProbe, MAX_PAGE_SIZE
} from './RimeConfigWriter';
import { rimeRootDir, RimeRoot } from './SharedDir';
import { sharedHome } from './SharedRoot';
import {
  initEngine, deployEngine, deployLastError, processKey, getContext, getCommit,
  selectCandidateOnCurrentPage, clearComposition, lastError, getOption, setOption, rimeVersion, selectSchema, schemaId,
  userDictExport,
  userDictImport,
  userDictBackup, hasComponent } from 'libhmrime.so';
import type { Candidate, RimeContext, EngineOptions } from 'libhmrime.so';
import * as rimeNative from 'libhmrime.so';


/** NAPI 扩展函数（与 cpp/types/libhmrime/index.d.ts 一致；用命名空间对象访问，避开类型声明缓存） */
interface RimeNativeExtras {
  getInput: () => string;
  getCaretPos: () => number;
  setCaretPos: (pos: number) => boolean;
  setInput: (text: string) => boolean;
}

function nativeExtras(): RimeNativeExtras {
  return rimeNative as Object as RimeNativeExtras;
}

/** 上下文视图：在 RimeContext 基础上补组合串元信息（旧引擎缺字段时按 0） */
interface RimeContextView {
  preedit: string;
  cursor: number;
  selectKeys: string;
  highlighted: number;
  page: number;
  isLastPage: boolean;
  candidates: Candidate[];
  length?: number;
  selStart?: number;
  selEnd?: number;
}

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Engine';
/** 改动 rawfile/rime 下的方案数据时 +1，已装设备才会重新部署 */
const DATA_VERSION = 3;

/**
 * `syncDeployTimeSettings` 的三种结果。
 *
 * 早先它返回 boolean，调用方只能区分「要不要部署」，写补丁失败会被当成「本来就一致」
 * 而打出 `(in sync)`：候选数 9→5 时补丁没写进去，引擎仍一页 9 条，面板只显示 5 条、
 * 翻页被 `pageSynced` 挡掉，用户既翻不到 6–9 也看不到任何错误。失败必须单独成一态。
 */
enum PageSizeSync {
  /** 编译产物与设置一致，什么都不用做 */
  IN_SYNC = 0,
  /** 已重写补丁并作废部署戳，调用方紧随的 deployIfChanged 会编进去 */
  CHANGED = 1,
  /** 补丁写入/模糊音同步失败：别部署、别报成功，下次会话再试 */
  FAILED = 2
}

/** librime 用的 X11 keysym（mask 恒为 0） */
export const XK_BACKSPACE = 0xFF08;
export const XK_RETURN = 0xFF0D;
export const XK_ESCAPE = 0xFF1B;
export const XK_LEFT = 0xFF51;
export const XK_UP = 0xFF52;
export const XK_RIGHT = 0xFF53;
export const XK_DOWN = 0xFF54;
export const XK_PRIOR = 0xFF55;
export const XK_NEXT = 0xFF56;
export const XK_SPACE = 0x0020;
/** 官方 Rime key_binder 里参与「组合态翻页」的 ASCII 键（`;`/`'` 官方无绑定，补两个常量备用） */
export const XK_COMMA = 0x002C;
export const XK_PERIOD = 0x002E;

/** 可用方案（与 rawfile/rime 下随包附带的 *.schema.yaml 对应） */
export interface SchemaInfo {
  id: string;
  label: string;
}

/**
 * 真正会参与部署的方案（对应 rawfile 里 default.custom.yaml 的 schema_list）。
 * 设置页只允许选这些：选了随包但未启用的方案，librime 不会为它建索引，
 * 表现就是「切过去没候选」。
 *
 * 数据源是 `SchemeImport` 的 `BUILTIN_SCHEMAS`（唯一真源）：设置页的方案列表
 * （`scanSchemas`）也用同一张表兜底，所以状态栏、设置页、部署清单不会再各写一份常量。
 */
export const ENABLED_SCHEMAS: string[] = BUILTIN_SCHEMAS.map((s: SchemaEntry) => s.id);
/**
 * 菜单里能给用户选的方案 = ENABLED_SCHEMAS = rawfile/rime 下真正带了 .schema.yaml 的方案。
 *
 * 这里**只列实际货架上有货的**，别再凭印象加：曾列过 double_pinyin_flypy / mspy / abc /
 * pyjj / st，而 rawfile 里既没有它们的 *.schema.yaml 也没有词典 —— 选中就 selectSchema 失败
 * （回落到原方案），「换下一方案」热键（nextSchema）也会在这些 id 上原地打转。
 *
 * 要新增一个双拼方案，四件事缺一不可：
 *   1) rawfile/rime/<id>.schema.yaml；
 *   2) 词典：自然码/abc/pyjj/st 等共享 double_pinyin.dict.yaml（同一份词库），
 *      辅码那套是独立的 double_pinyin_fuzhu.dict.yaml；新词库还要进 MANIFEST 与预编译校验；
 *   3) rawfile/rime/default.custom.yaml 的 patch.schema_list 里登记（librime 只部署启用的）；
 *   4) `SchemeImport.BUILTIN_SCHEMAS` 加一行（SCHEMAS/ENABLED_SCHEMAS 自动跟随），
 *      再 --bump DATA_VERSION（新 schema 不重建词库，但要重新部署）。
 */
export const SCHEMAS: SchemaInfo[] = BUILTIN_SCHEMAS.map((s: SchemaEntry) => toSchemaInfo(s));

function toSchemaInfo(s: SchemaEntry): SchemaInfo {
  const info: SchemaInfo = { id: s.id, label: s.label };
  return info;
}

export const KEY_PREEDIT = 'rimePreedit';
export const KEY_CANDIDATES = 'rimeCandidates';
/** 候选注释（与候选序号对齐的 JSON 数组），如辅助码方案里的编码提示 */
export const KEY_COMMENTS = 'rimeComments';
/** 设置里的「显示注释」开关 */
export const KEY_SHOW_COMMENT = 'rimeShowComment';
export const KEY_HIGHLIGHTED = 'rimeHighlighted';
export const KEY_CURSOR = 'rimeCursor';
export const KEY_ASCII = 'rimeAscii';
export const KEY_SIMPLIFIED = 'rimeSimplified';
export const KEY_PUNCT = 'rimePunct';
export const KEY_PAGE = 'rimePage';
export const KEY_LAST_PAGE = 'rimeLastPage';
export const KEY_ERROR = 'rimeError';
export const KEY_LIMIT = 'rimeLimit';
export const KEY_FONT = 'rimeFont';
export const KEY_DARK = 'rimeDark';
export const KEY_SKIN = 'rimeSkin';
/** 候选排布（horizontal / vertical），面板据此切换横排/竖排 */
export const KEY_LAYOUT = 'rimeLayout';
/** 状态栏上的 ⚙ 被点击后置 true，候选面板看到就切到设置视图 */
export const KEY_OPEN_SETTINGS = 'rimeOpenSettings';
export const KEY_STATUS = 'rimeStatus';
/** 状态条折叠标记：true 时状态窗被缩成 1×1，页面不得再 requestStatusSize 撑回原尺寸 */
export const KEY_STATUS_HIDDEN = 'statusBarHidden';
/** 全角/半角（librime full_shape）：状态条据此显示「全/半」 */
export const KEY_FULL_SHAPE = 'rimeFullShape';
/** 组合串当前段起止（高亮）与总长度：面板分段渲染用 */
export const KEY_SEL_START = 'rimeSelStart';
export const KEY_SEL_END = 'rimeSelEnd';
export const KEY_COMPOSE_LEN = 'rimeComposeLen';
export const KEY_LAT = 'rimeLatency';

/**
 * 面板窗口独立的 LocalStorage。
 * 用 LocalStorage 而不是 AppStorage：面板是独立 UIContent，
 * setUiContent 时显式把这份 storage 传进去，绑定关系确定，不依赖全局时序。
 */
interface PanelState {
  rimePreedit: string;
  rimeCandidates: string;
  rimeComments: string;
  rimeShowComment: boolean;
  rimeHighlighted: number;
  rimeCursor: number;
  rimeAscii: boolean;
  rimeSimplified: boolean;
  rimePunct: boolean;
  rimePage: number;
  rimeLastPage: boolean;
  rimeError: string;
  rimeLatency: string;
  rimeLayout: string;
}

const INITIAL_PANEL_STATE: PanelState = {
  rimePreedit: '',
  rimeCandidates: '[]',
  rimeComments: '[]',
  rimeShowComment: false,
  rimeHighlighted: 0,
  rimeCursor: 0,
  rimeAscii: false,
  rimeSimplified: true,
  rimePunct: true,
  rimePage: 0,
  rimeLastPage: true,
  rimeError: '',
  rimeLatency: '',
  rimeLayout: 'horizontal'
};

export const panelStorage: LocalStorage = new LocalStorage(INITIAL_PANEL_STATE);

/** 兼容旧调用点（AppStorage 版本不再使用） */
export function initPanelState(): void {
  panelStorage.setOrCreate<string>(KEY_PREEDIT, '');
  panelStorage.setOrCreate<string>(KEY_CANDIDATES, '[]');
  panelStorage.setOrCreate<number>(KEY_HIGHLIGHTED, 0);
  panelStorage.setOrCreate<number>(KEY_CURSOR, 0);
  panelStorage.setOrCreate<boolean>(KEY_ASCII, false);
  panelStorage.setOrCreate<boolean>(KEY_SIMPLIFIED, true);
  panelStorage.setOrCreate<boolean>(KEY_PUNCT, true);
  panelStorage.setOrCreate<number>(KEY_PAGE, 0);
  panelStorage.setOrCreate<boolean>(KEY_LAST_PAGE, true);
  panelStorage.setOrCreate<string>(KEY_ERROR, '');
  panelStorage.setOrCreate<string>(KEY_LAT, '');
}

/**
 * 候选窗口：就是引擎当前页，一条不多一条不少（`menu/page_size` 跟随
 * candidateLimit 部署，见 RimeConfigWriter.MAX_PAGE_SIZE）。
 *
 * 翻页直接走引擎的 page_next/page_prev，所以不做窗口缓冲、不用全局序号换算：
 * 面板第 i 个（0 起）就是引擎本页第 i 个，数字键 n 就是第 n-1 个。
 */
export interface CandidatePage {
  /** 本页要显示的候选文本 */
  candidates: string[];
  /** 与 candidates 一一对应的注释（可能为空串） */
  comments: string[];
  /** 引擎页码（0 起，与 RIME 的 menu.page_no 一致） */
  page: number;
  /** 是否还有下一页 */
  hasMore: boolean;
  /** 是否还有上一页 */
  hasPrev: boolean;
}

/**
 * 「有源文件却没进 schema_list」的方案必须在部署前补登记（纯函数，便于单测）。
 *
 * 分工与口径（2026-12-17 真机 P0）：librime 只编译 schema_list 里登记过的方案，
 * 而部署守卫 / deployArtifactGaps 又按「有源文件就该有 build/<id>.schema.yaml」
 * 判活。用户导入的 double_pinyin_fuzhu 正好卡在中间：源在、没登记 → 产物永不生成 →
 * 每次部署都判「未部署成功」，点重试还是同一条路。
 * 所以：有源且不在登记表里 = 必须登记；登记完它就走真编译，判据与产物一致。
 * 登记失败由调用方转成可见的部署失败，不能静默跳过（跳过等于保留死循环）。
 *
 * tests/rime-logic.test.mjs 里有同口径镜像，改动需同步（见「P0 源码口径未漂移」）。
 */
export function shouldAutoRegister(id: string, listed: string[], hasSource: boolean): boolean {
  if (id.length === 0 || !hasSource) {
    return false;
  }
  return listed.indexOf(id) < 0;
}

class RimeEngineImpl {
  private ready: boolean = false;
  /** 用户的「每页候选数」（1–9）：同时决定部署时的 menu/page_size 与本页显示条数 */
  private candidateLimit: number = 5;
  private initializing: Promise<boolean> | undefined = undefined;
  /** 部署单例：会话重启 / 双击编辑框会并发触发部署，只有第一个真部署，后来者复用同一个任务 */
  private deployTask: Promise<boolean> | null = null;
  /** 懒编译方案（笔画）正在现场部署：期间重复的设置事件不再叠加部署 */
  private lazySchemaDeploying: boolean = false;
  /** 上次已写入注册表的 active schema（避免每次按键都读/写注册表文件） */
  private lastSyncedActive: string = '';
  /**
   * 本次懒部署的**目标方案**：它必须参与这次部署，不能被「懒待编译跳过」的判据挡掉。
   *
   * 真机 2026-12-15 14:42 现场：选中 fuzhu → ensureSchemaListed 成功 → 部署时
   * `isLazyPending(fuzhu)=true` → 守卫与 buildReady 都跳过它 → 这次部署一个字节都没编
   * （ms=356），永远 ready 不了。目标方案只在本次懒部署期间生效，成功/失败/超时都清空，
   * 不能让后续常规部署误把「没编的 fuzhu」当成必须存在的产物（那会让老用户无限重部署）。
   */
  private lazyDeployTarget: string = '';
  /** 并入当前部署的调用数（只用于日志与面板归属判断，不影响结果） */
  private deployJoins: number = 0;
  private commitSink: ((text: string) => void) | undefined = undefined;
  private resizeSink: ((vpWidth: number) => void) | undefined = undefined;
  private heightSink: ((vpHeight: number) => void) | undefined = undefined;
  private lastRequestedHeight: number = 0;
  private lastRequestedWidth: number = 0;
  /** 状态窗口（中/英 面板）的展开/收起尺寸通道：符号面板从状态窗展开 */
  private statusResizeSink: ((vpWidth: number, vpHeight: number) => void) | undefined = undefined;
  /** 状态窗口「召唤/收起屏幕键盘」通道：页面只发请求，面板句柄在扩展侧 */
  private keyboardToggleSink: (() => void) | undefined = undefined;
  /** 状态窗「全/半」通道：页面只发请求，持久化与引擎选项由扩展侧处理 */
  private fullShapeRequestSink: ((on: boolean) => void) | undefined = undefined;
  private lastStatusWidth: number = 0;
  private lastStatusHeight: number = 0;
  /** 最近一次失败原因，面板据此显示兜底文案 */
  private errorText: string = '';
  /** 部署卡死/未开始的具体原因（比日志推断的 errorText 更准，优先显示） */
  /** 最近一次 ensureReady 的 context：用来定位 librime 自己的日志目录（cacheDir） */
  private ctx: common.Context | undefined = undefined;
  private retrySink: (() => void) | undefined = undefined;
  private appContext: common.Context | undefined = undefined;
  /** 定制文件的指纹，参与部署指纹判断 */
  private customStamp: string = '';
  private dumpedOnce: boolean = false;
  private sharedDir: string = '';
  /**
   * librime 的 user_data_dir 根：doInit 开头解析一次（共享沙箱 data-group-id 可用就用
   * group 里的 rime-user，否则就是本进程私有 `<filesDir>/rime-user`，即改造前行为），
   * 之后的同步链路只读这个缓存。没有 id 时它与旧 `userRimeDir()` 算出来的字符串相同。
   */
  private rimeRoot: string = '';
  /** 打包数据版本（清单指纹），升级应用后必然变化，用来触发重新部署 */
  private dataVersion: string = '';
  /** 目录取证只在每个进程第一次初始化时打一次（真机排查用，别刷屏） */
  private dirDiagDone: boolean = false;
  /**
   * 部署前「镜像行自愈」本进程跑过没有（见 `Settings.healOutdatedMirror`）。
   * 每进程最多一次：修好后 `blockLineOutdated` 恒 false，没必要每次部署都读一遍全文。
   */
  private mirrorHealed: boolean = false;
  /** 部署取证标记：每个进程只 dump 一次部署现场（build/ 清单 + librime 日志尾），排障用 */
  private deployDiagDone: boolean = false;
  private appCtx: common.Context | undefined = undefined;
  /** 按键耗时（ms），只保留最近 200 次 */
  private latencies: number[] = [];
  /** 当前编辑框是否被判定为「英文直通」（只影响本会话，不持久化） */
  private fieldAscii: boolean = false;

  /** 本次会话起点，用于统计首字延迟 */
  private sessionStart: number = 0;
  /** 会话开始自愈正在进行（部署 1~3s，期间别再起第二次） */
  private healing: boolean = false;
  private firstCandidateAt: number = 0;
  /** 本次会话第一次按键的时刻：首字延迟要从这里开始算，而不是从会话建立开始 */
  private firstKeyAt: number = 0;

  /** 扩展在 inputStart 时注册，用于候选窗点击把字打出去 */
  setCommitSink(sink: (text: string) => void): void {
    this.commitSink = sink;
  }

  /** 符号面板：绕过引擎，直接把一段文本交给宿主 */
  commitExternal(text: string): boolean {
    if (text.length === 0) {
      return false;
    }
    if (this.commitSink === undefined) {
      hilog.warn(DOMAIN, TAG, 'commitExternal: no commit sink yet');
      return false;
    }
    try {
      this.commitSink(text);
      hilog.info(DOMAIN, TAG, 'commitExternal len=%{public}d', text.length);
      return true;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'commitExternal failed: %{public}s', (e as Error).message);
      return false;
    }
  }

  isReady(): boolean {
    return this.ready;
  }

  /** 当前生效的「每页候选数」（1–9）：既是部署期 menu/page_size，也是本页显示条数 */
  limit(): number {
    return this.candidateLimit;
  }

  /**
   * 设置每页候选数。引擎页大小跟随它一起部署（不一致时 applyPageSize 重部署），
   * 这里只更新显示用的条数并立刻刷新面板。
   */
  setCandidateLimit(n: number): void {
    const v: number = Math.max(1, Math.min(MAX_PAGE_SIZE, Math.round(n)));
    if (v === this.candidateLimit) {
      return;
    }
    this.candidateLimit = v;
    this.publish();
  }

  /** 只读当前窗口（面板重绘/首帧可用） */
  view(): CandidatePage {
    return this.viewOf(this.context());
  }

  /** publish() 已经拿过 context，复用同一份，省一次 NAPI 往返 */
  private viewOf(ctx: RimeContext): CandidatePage {
    return this.buildView(ctx);
  }

  /**
   * 下一页：直接让引擎翻页（processKey XK_Page_Down），引擎页就是显示页。
   * 返回 null 表示不在组合态、已到末页，或部署还没跟上（见 pageSynced）——
   * 调用方据此吞掉按键。
   */
  pageNext(): CandidatePage | null {
    if (!this.ready) {
      return null;
    }
    const cur: RimeContext = this.context();
    // 允许「无 preedit 但有候选」的场景翻页：Ctrl+` 的方案选单就是这种（菜单不是组合串，
    // preedit 为空、candidates 是方案列表）。非组合态且无候选才交还宿主（滚页）。
    if ((cur.preedit.length === 0 && cur.candidates.length === 0) || cur.isLastPage || !this.pageSynced(cur)) {
      return null;
    }
    const consumed: boolean = processKey(0xFF56, 0);
    if (!consumed) {
      return null;
    }
    this.flushCommit();
    const ctx: RimeContextView = this.context();
    this.publish();
    return this.viewOf(ctx);
  }

  /** 上一页：与 pageNext 对称（引擎翻页用 XK_Page_Up） */
  pagePrev(): CandidatePage | null {
    if (!this.ready) {
      return null;
    }
    const cur: RimeContext = this.context();
    if ((cur.preedit.length === 0 && cur.candidates.length === 0) || cur.page <= 0 || !this.pageSynced(cur)) {
      return null;
    }
    const consumed: boolean = processKey(0xFF55, 0);
    if (!consumed) {
      return null;
    }
    this.flushCommit();
    const ctx: RimeContextView = this.context();
    this.publish();
    return this.viewOf(ctx);
  }

  /**
   * 引擎页大小是否已经等于显示条数。
   *
   * 改候选数后要重新部署（1~3 秒），这期间引擎仍按旧 page_size 出候选：用户设 5 而引擎
   * 一页 9 条时，直接 page_next 会整页跳、把 6–9 号候选跳过，所以**翻页等部署完成**。
   */
  private pageSynced(ctx: RimeContext): boolean {
    if (ctx.candidates.length <= this.candidateLimit) {
      return true;
    }
    hilog.info(0x0A21, 'HmRime/Engine', 'paging waits: engine page=%{public}d limit=%{public}d (deploy pending)',
      ctx.candidates.length, this.candidateLimit);
    return false;
  }

  /**
   * 数字键选词：n 是**引擎本页**内 1-based 序号（面板上第 n 个就是它，没有全局序号换算）。
   * 返回 false 表示 n 超出本页条数——调用方应吞掉按键，而不是把它交给宿主。
   */
  selectFromDigit(n: number): boolean {
    const ctx: RimeContextView = this.context();
    if (ctx.preedit.length === 0) {
      return false;
    }
    // 以引擎本页条数为准，再按显示条数收紧：部署没跟上时也别选到看不见的候选
    const count: number = Math.min(ctx.candidates.length, this.candidateLimit);
    const first: string = ctx.candidates.length > 0 ? ctx.candidates[0].text : '(empty)';
    hilog.info(0x0A21, 'HmRime/Engine',
      'digit n=%{public}d page=%{public}d candLen=%{public}d limit=%{public}d cand0=%{public}s',
      n, ctx.page, ctx.candidates.length, this.candidateLimit, first);
    if (n < 1 || n > count) {
      return false;
    }
    return this.selectAt(n - 1);
  }

  /** 引擎本页内 0-based 序号选词：上屏后刷新面板 */
  private selectAt(k: number): boolean {
    // 必须是「当前页内序号」：selectCandidate(k) 是全局序号，第 2 页按 2 会选到第 1 页
    // 第 2 个（真机 2026-12-11：page=1 按 2 上屏「你」而不是第 2 页第 2 个）。
    if (!selectCandidateOnCurrentPage(k)) {
      return false;
    }
    this.flushCommit();
    this.publish();
    return true;
  }

  private buildView(ctx: RimeContext): CandidatePage {
    const texts: string[] = [];
    const comments: string[] = [];
    const n: number = Math.min(ctx.candidates.length, this.candidateLimit);
    for (let i = 0; i < n; i++) {
      texts.push(ctx.candidates[i].text);
      const cm: string | undefined = ctx.candidates[i].comment;
      comments.push(cm === undefined ? '' : cm);
    }
    return {
      candidates: texts,
      comments: comments,
      page: ctx.page,
      // 部署没跟上（引擎页比显示条数大）时不要显示「还有下一页」：翻了会跳词
      hasMore: texts.length > 0 && !ctx.isLastPage && ctx.candidates.length <= this.candidateLimit,
      // 部署没跟上时 pagePrev 同样会被 pageSynced 挡回 null，这里保持一致
      hasPrev: texts.length > 0 && ctx.page > 0 && ctx.candidates.length <= this.candidateLimit
    };
  }

  /**
   * 首次调用铺盘 + init + deploy；并发调用共享同一个 Promise。
   */
  ensureReady(context: common.Context): Promise<boolean> {
    this.ctx = context;
    if (this.ready) {
      // 会话开始前自愈：设置页只改文件，已经编好的 build 不会自己变；这里比对一次
      // 「部署期设置 vs 编译产物」，不一致就在后台补一次部署，不再要求用户去开设置页。
      this.healSessionStart(context);
      return Promise.resolve(true);
    }
    const inflight = this.initializing;
    if (inflight !== undefined) {
      return inflight;
    }
    const task: Promise<boolean> = this.doInit(context);
    this.initializing = task;
    return task;
  }

  /** 临时诊断：把 librime 最新日志与 build 目录状态打到 hilog（排除设备侧不可读文件的问题） */
  private debugDumpRime(userDir: string, tag: string): void {
    try {
      const buildDir: string = userDir + '/build';
      const names: string[] = fs.listFileSync(buildDir);
      hilog.info(DOMAIN, TAG, 'build[%{public}s] files=%{public}s', tag, names.join(','));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'build[%{public}s] unreadable', tag);
    }
    try {
      const logDir: string = userDir + '/log';
      const logs: string[] = fs.listFileSync(logDir);
      // 细节在 INFO 日志里（WARNING 只有寥寥几行），优先读最新 INFO
      const info: string[] = [];
      for (const n of logs) {
        if (n.indexOf('.INFO.') >= 0) {
          info.push(n);
        }
      }
      info.sort();
      logs.sort();
      const newest: string = info.length > 0 ? info[info.length - 1] : logs[logs.length - 1];
      const text: string = fs.readTextSync(logDir + '/' + newest);
      const lines: string[] = text.split('\n');
      const tail: string[] = lines.slice(Math.max(0, lines.length - 26));
      hilog.info(DOMAIN, TAG, 'rime log %{public}s tail:', newest);
      for (const ln of tail) {
        const s: string = ln.trim();
        if (s.length > 0) {
          hilog.info(DOMAIN, TAG, '| %{public}s', s);
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'log[%{public}s] unreadable', tag);
    }
  }


  /**
   * 记一段初始化耗时：ms=相对上一段，total=相对 doInit 开始。
   *
   * 首启慢到底慢在哪（铺数据 / 部署 / 建会话）光看 `ready xxx ms` 分不出来，
   * 这里按段打点，device 侧直接用 `stage=` 抓基线。
   */
  private stage(name: string, mark: number, started: number): number {
    const now: number = Date.now();
    hilog.info(DOMAIN, TAG, 'stage=%{public}s ms=%{public}d total=%{public}d',
      name, now - mark, now - started);
    return now;
  }

  /**
   * 目录取证（只读日志，不改任何状态）。
   *
   * 背景（真机 2026-12-10）：从 shell 看 App 目录下 `rime-user/` 有 default.custom.yaml 与
   * settings 草稿，却没有 `build/`，日志也停在两天前；而扩展仍在正常出候选。这说明扩展
   * 进程的 `context.filesDir` 和 UIAbility 的不是同一份（鸿蒙 2in1 上扩展可能挂独立沙箱），
   * 双写导致「设置写进 A、引擎部署在 B」。这里把两侧路径、进程名、真实的 build 状态打全，
   * 用一行日志证明扩展到底读哪个目录，再谈怎么统一。
   */
  private logDirDiagnostics(context: common.Context, userDir: string): void {
    if (this.dirDiagDone) {
      return;
    }
    this.dirDiagDone = true;
    let filesDir: string = 'unknown';
    let appFilesDir: string = 'unavailable';
    let processName: string = 'unknown';
    try {
      filesDir = context.filesDir;
    } catch (e) {
      filesDir = 'unknown';
    }
    try {
      processName = context.processName;
    } catch (e) {
      processName = 'unknown';
    }
    try {
      // 应用级沙箱：与 ability 级 filesDir 不同才说明扩展跑在自己的 storage 域
      appFilesDir = context.getApplicationContext().filesDir;
    } catch (e) {
      appFilesDir = 'unavailable';
    }
    let userList: string = 'unreadable';
    let hasBuild: boolean = false;
    try {
      const names: string[] = fs.listFileSync(userDir);
      userList = names.sort().join(',');
      hasBuild = names.includes('build');
    } catch (e) {
      userList = 'unreadable';
    }
    let buildYaml: string = 'missing';
    try {
      const st: fs.Stat = fs.statSync(`${userDir}/build/default.yaml`);
      buildYaml = `${st.size}B/mtime=${st.mtime}`;
    } catch (e) {
      buildYaml = 'missing';
    }
    let settings: RimeSettings = currentSettings();
    try {
      settings = loadSettings(context);
    } catch (e) {
      settings = currentSettings();
    }
    hilog.info(DOMAIN, TAG,
      'dirs filesDir=%{public}s appFiles=%{public}s proc=%{public}s user=%{public}s',
      filesDir, appFilesDir, processName, userDir);
    hilog.info(DOMAIN, TAG,
      'dirs userList=%{public}s hasBuild=%{public}s buildYaml=%{public}s',
      userList, String(hasBuild), buildYaml);
    hilog.info(DOMAIN, TAG,
      'dirs menu/page_size=%{public}s settings.limit=%{public}d layout=%{public}s schema=%{public}s',
      this.compiledPageSize(userDir), settings.candidateLimit, settings.layout, settings.schema);
    this.diag(`dirs fs=${filesDir} app=${appFilesDir} build=${hasBuild} ps=${this.compiledPageSize(userDir)} set=${settings.candidateLimit}`);
  }

  private async doInit(context: common.Context): Promise<boolean> {
    const started = Date.now();
    let mark: number = started;
    this.appContext = context;
    this.sessionStart = started;
    this.firstCandidateAt = 0;
    this.firstKeyAt = 0;
    // 共享沙箱（data-group-id）：可写→`<group>/rime-user`（两个进程同一份物理目录），
    // 不可写（基础模式下扩展只读）→本进程私有根，并有一行 `[shared] readonly-fallback` 说明。
    // 迁移不在这里做：扩展搬不动文件，统一由可写的 EntryAbility 调一次（幂等）。
    const rootInfo: RimeRoot = await this.resolveRimeRoot(context);
    // 先定位根：导入失败（2026-12-15）时全靠这一行区分「选错根」还是「根对了但不可见」
    hilog.warn(DOMAIN, TAG, '%{public}s', rimeRootDiagnostics(context));
    // 真机 2026-12-15：物理目录有 fuzhu yaml，扩展进程里却 accessSync=false、source=none。
    // 这一行给出「引擎实际看的 userDir 全路径 + 该文件 stat.size + 目录前 10 项」，一次定死原因。
    try {
      const probeDir: string = `${rimeFilesRoot(context)}/rime-user`;
      hilog.info(DOMAIN, TAG, '%{public}s', userSchemaProbe(probeDir, 'double_pinyin_fuzhu'));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'userSchemaProbe failed: %{public}s', String(e));
    }
    try {
      const sharedDir = prepareRimeData(context);
      this.sharedDir = sharedDir;
      const userDirForLog: string = prepareUserData(context);
      // 上次部署被打断（进程在写 build 时被杀）：有 bak 就回滚到上次可用版本，
      // 没有就清空半成品。放在 seedPrebuild 之前，回滚出来的 build 还能被补齐索引。
      const healed: string = healInterruptedDeploy(userDirForLog);
      if (healed !== 'none') {
        hilog.warn(DOMAIN, TAG, 'interrupted deploy healed: %{public}s', healed);
        this.diag(`deploy healed ${healed}`);
      }
      // 诊断：数据版本 / 戳 / lua 目录 / build 内容，四个值能区分"没铺数据"和"没部署"
      try {
        const ver: string = packagedDataVersion(context);
        let stamp: string = 'missing';
        try {
          stamp = fs.readTextSync(`${sharedDir}/.data-version`);
        } catch (e) {
          stamp = 'missing';
        }
        let lua: string = 'no';
        try {
          lua = String(fs.accessSync(`${sharedDir}/lua`));
        } catch (e) {
          lua = 'no';
        }
        let buildCount: number = -1;
        try {
          buildCount = fs.listFileSync(`${userDirForLog}/build`).length;
        } catch (e) {
          buildCount = -1;
        }
        this.diag(`init ver=${ver} stamp=${stamp} lua=${lua} build=${buildCount} shared=${sharedDir}`);
      } catch (e) {
        this.diag('init diag failed');
      }
    // 先铺随包的预编译索引：绝大多数情况下这一步就够了，不需要现场编译
    seedPrebuild(context, userDirForLog, packagedDataVersion(context));
      // librime 不会自己建 log 目录，目录不存在时日志静默丢弃
      try {
        const logDir: string = userDirForLog + '/log';
        if (!fs.accessSync(logDir)) {
          fs.mkdirSync(logDir);
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'mkdir log failed');
      }
      const userDir = prepareUserData(context);
      // 定制入口：<filesDir>/custom/*.yaml 覆盖到 rime-shared，指纹变化会触发重新部署
      this.customStamp = prepareCustomData(context);
      // 模糊音 patch：<方案>.custom.yaml 里的 speller/algebra 补丁必须在部署前就位，
      // 否则本次部署编译出的 prism 里没有模糊变体（切换开关后靠 runRedeploy 再补一次）
      try {
        syncFuzzyPatches(context);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'sync fuzzy patches failed: %{public}s', (e as Error).message);
      }
      this.appCtx = context;
      // 部署前自愈镜像行，必须在**所有「读 default.custom.yaml / 判 schema_list / 调 librime
      // 编译」之前**：老版本裸拼的 `hmrime/skin_light: %7B…` 会让 yaml-cpp 整份解析失败
      // （unknown token），里面的 schema_list 一并不生效，于是目标方案永不被编译、重试也失败。
      // 2026-12-17 真机第二轮：只在 runDeployOnce 里修不够——`deployIfChanged` 判「不需要部署」
      // 时整段被跳过，坏行就永远躺着；所以放到 doInit 这条必然执行的路径上（幂等，每进程一次）。
      this.healMirrorOnce();
      mark = this.stage('prepare-data', mark, started);
      // 上次会话没正常结束（崩溃/被杀）：librime 的 build 缓存可能半成品，先清掉重来
      if (this.detectCrash(userDir)) {
        // 不删 build：删掉后 librime 的增量部署可能只补 yaml、不重建词典，
        // 反而让引擎“能组字、无候选”。这里只记一笔，部署是否真的缺件交给指纹判断。
        hilog.warn(DOMAIN, TAG, 'previous session did not exit cleanly');
      }
      this.writeMarker(userDir);
      const options: EngineOptions = {
        sharedDataDir: sharedDir,
        userDataDir: userDir,
        logDir: `${userDir}/log`
      };
      const ok: boolean = initEngine(options);
      hilog.info(DOMAIN, TAG, 'initEngine=%{public}s %{public}dms err=%{public}s',
        String(ok), Date.now() - started, lastError());
      mark = this.stage('init-engine', mark, started);
      if (!ok) {
        this.errorText = '引擎初始化失败：' + lastError();
        this.initializing = undefined;
        // 面板按 KEY_ERROR 非空显示「重试」；没有按键事件时 publish 不会跑，必须主动推一次
        panelStorage.setOrCreate(KEY_STATUS, this.errorText);
        panelStorage.setOrCreate<string>(KEY_ERROR, this.errorText);
        return false;
      }
      // lua 插件是否编进引擎（registry 只在 RimeSetup 之后才有组件）
      try {
        hilog.info(DOMAIN, TAG, 'lua plugin: translator=%{public}s filter=%{public}s',
          String(hasComponent('lua_translator')), String(hasComponent('lua_filter')));
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'probe lua failed');
      }
      // 目录取证：真机 2026-12-10 发现「App 进程与扩展进程看到的 rime-user 不是同一份」
      // （App 目录里有 default.custom.yaml/settings 草稿却没有 build，扩展日志却照写）。
      // 这段只打日志、不改行为，一行里给出三件可互相印证的事实：
      //   filesDir / appFilesDir / processName —— 前两个不同或带 hab/extension 字样，
      //     就证明扩展跑在独立沙箱，必须统一到一个双方都能写的路径；
      //   rime-user 的目录清单 + build/default.yaml 的 size/mtime + 编译进去的 page_size
      //     —— 目录清单里没有 build 说明「这份目录根本没部署过」，而真有 build 且
      //     page_size 是旧值时，问题才在部署链路上，两者能直接分开；
      //   设置侧 candidateLimit —— 和上面两项对照，才分得清「读错目录」和「设置没写进去」。
      this.logDirDiagnostics(context, userDir);
      // 部署期设置在**部署前**对齐（page_size / 模糊音）：
      // 设置页写的是用户目录 default.custom.yaml，而候选数/模糊变体只有部署时才会编进
      // build/；不一致时必须以设置文件为准——先写补丁并作废编译产物，让下面这次
      // deployIfChanged 顺带编进去。放在部署之后对账会多部署一次（首次启用多等 1~3s），
      // 而且旧逻辑此刻的 this.candidateLimit 还是字段默认值 9，比到的永远是 9。
      // 这就是「候选 9 个、设置页 5、开一次设置页才变 5」的根因（真机 2026-12-10）。
      let bootSettings: RimeSettings = currentSettings();
      try {
        bootSettings = loadSettings(context);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'boot settings read failed: %{public}s', (e as Error).message);
      }
      this.candidateLimit = bootSettings.candidateLimit;
      this.syncDeployTimeSettings(context, userDir);
      const deployed: boolean = await this.deployIfChanged(userDir);
      hilog.info(DOMAIN, TAG, 'deployEngine=%{public}s %{public}dms err=%{public}s',
        String(deployed), Date.now() - started, lastError());
      mark = this.stage('deploy', mark, started);
      // 每个进程启动时再把 page_size 对一次：上面是部署前对账，这里是部署后的兜底
      // （比如本次部署失败回滚到旧 build，编译产物会重新变回旧值）。部署已经失败时
      // 不再追加重部署：失败原因与「重试」入口优先，别用第二次部署把它盖掉。
      if (this.errorText.length === 0) {
        await this.reconcilePageSize(context, userDir);
      }
      this.ready = true;
      if (this.errorText.length > 0) {
        // 部署失败但已回滚到上次可用的 build：会话仍能打字，错误文案要留着——
        // 面板靠 KEY_ERROR 显示「重试」，清掉就等于把唯一的恢复入口藏起来。
        panelStorage.setOrCreate<string>(KEY_ERROR, this.errorText);
        panelStorage.setOrCreate(KEY_STATUS, this.errorText);
      } else {
        this.errorText = '';
      }
      // 恢复上次的输入状态（相当于 Rime 里「配置改完重新部署后按配置生效」）
      await this.applySavedModes();
      // 部署后重建方案注册表（built/listed/source 已就位），供设置页/管理界面读同一份真值
      try {
        reconcileSchemas(context);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'schema registry reconcile failed: %{public}s', String(e));
      }
      this.pushPanelKeys(loadSettings(context));
      hilog.info(DOMAIN, TAG, 'ready %{public}dms, zh_hans=%{public}s',
        Date.now() - started, String(getOption('zh_hans')));
      mark = this.stage('ready', mark, started);
      // 自检：立刻送一个 'n'，看引擎是否真的接了会话
      const probeConsumed: boolean = processKey(0x6E, 0);
      hilog.info(DOMAIN, TAG, 'selftest n consumed=%{public}s ctx=%{public}s',
        String(probeConsumed), getContext());
      clearComposition();
      return true;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'init failed: %{public}s', (e as Error).message);
      this.errorText = '引擎初始化异常：' + (e as Error).message;
      this.initializing = undefined;
      panelStorage.setOrCreate(KEY_STATUS, this.errorText);
      panelStorage.setOrCreate<string>(KEY_ERROR, this.errorText);
      return false;
    }
  }

  /** 把 keysym 送进引擎，返回是否被消费（顺带记一次端到端耗时） */
  key(keycode: number, mask: number = 0): boolean {
    if (!this.ready) {
      return false;
    }
    const t0: number = Date.now();
    if (this.firstKeyAt === 0) {
      this.firstKeyAt = t0;
    }
    const consumed: boolean = processKey(keycode, mask);
    if (!consumed) {
      hilog.info(DOMAIN, TAG, 'not consumed sym=%{public}s ctx=%{public}s',
        String(keycode), getContext());
      if (!this.dumpedOnce && this.appCtx !== undefined) {
        this.dumpedOnce = true;
        this.dumpLogGrep(prepareUserData(this.appCtx as common.Context), 'key');
      }
    }
    // 必须先把 librime 的 commit 取出来交给宿主，再刷新候选窗：
    // 空格/回车/标点在 processKey 内部就完成了上屏，只留在 commit 缓冲里。
    this.flushCommit();
    this.publish();
    this.recordLatency(Date.now() - t0);
    return consumed;
  }

  /**
   * 只在「数据指纹变了」才重新部署。
   * 指纹 = librime 版本 + 方案文件大小；HAP 升级会带来新方案文件，
   * 指纹随之变化，自动触发一次重建索引。
   */
  /**
   * 数据指纹：只描述「输入数据是什么」，不描述产物。
   *
   * 产物是否齐全由 `.deployed` 里的 `:ok` 后缀表达——部署成功（librime 报 0 failure）
   * 才写这个后缀，所以「有表但方案没编译完」的半成品不会被误判成已部署。
   */
  /**
   * 诊断用的落盘日志：hilog 的环形缓冲经常被刷屏冲掉，关键一次的初始化信息抓不到。
   * 只保留最近 64KB，滚动覆盖，不影响功能。
   */
  private diag(msg: string): void {
    try {
      const ctx = this.appContext;
      if (ctx === undefined) {
        return;
      }
      // 诊断文件放共享根：设置页/扩展两个进程都能读到同一份（filesDir 已不是同一目录）
      const p: string = `${rimeFilesRoot(ctx)}/diag.log`;
      let prev: string = '';
      try {
        if (fs.statSync(p).size < 65536) {
          prev = fs.readTextSync(p);
        }
      } catch (e) {
        prev = '';
      }
      // 同时打到 hilog：沙箱目录可能因进程不同而不可见，日志是唯一跨进程可见的通道
      hilog.info(DOMAIN, TAG, 'diag %{public}s', msg);
      const f = fs.openSync(p, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, prev + new Date().toISOString() + ' ' + msg + '\n');
      fs.closeSync(f);
    } catch (e) {
      // 诊断失败不影响主流程
    }
  }

  private fingerprint(userDir: string): string {
    const head: string = `${rimeVersion()}:d${this.dataVersion}:u${this.userPatchStamp(userDir)}`;
    let names: string[] = [];
    try {
      names = fs.listFileSync(this.sharedDir);
    } catch (e) {
      return '';
    }
    const parts: string[] = [];
    for (const n of names) {
      if (!n.endsWith('.schema.yaml') && !n.endsWith('.dict.yaml')) {
        continue;
      }
      const path: string = `${this.sharedDir}/${n}`;
      let size: number = 0;
      try {
        size = fs.statSync(path).size;
      } catch (e) {
        size = 0;
      }
      // 只看尺寸挡不住「同尺寸换内容」（重导同名词库、手改 schema 后大小不变），补内容哈希。
      // sha256 不可用时退回纯尺寸（空哈希），保持旧行为而不是每次启动都判「变了」。
      const hash: string = fileSha256(path);
      parts.push(`s:${n}=${size}:${hash.length > 0 ? hash.substring(0, 16) : ''}`);
    }
    // rime-user 也是部署输入：包装词库（hmrime_merged_*）、用户导入的 *.dict.yaml、
    // 方案补丁 *.custom.yaml、导入的 *.schema.yaml。DictApply 只改 userDir 并 requestRedeploy，
    // 若扩展没在会话里处理 deploy_seq，下次 inputStart 只能靠指纹发现变化，否则永远跳过部署。
    let userNames: string[] = [];
    try {
      userNames = fs.listFileSync(userDir);
    } catch (e) {
      userNames = [];
    }
    for (const n of userNames) {
      const isSchema: boolean = n.endsWith('.schema.yaml');
      const isDict: boolean = n.endsWith('.dict.yaml');
      const isCustom: boolean = n.endsWith('.custom.yaml');
      if (!isSchema && !isDict && !isCustom) {
        continue;
      }
      // 全局设置补丁不算本项：default.custom.yaml 的相关键已由 userPatchStamp 覆盖，
      // hmrime.custom.yaml 是应用设置（字号/皮肤等），两者每次存设置都会变，纳入会白部署。
      if (n === 'default.custom.yaml' || n === 'hmrime.custom.yaml') {
        continue;
      }
      // 不递归、不碰 userdb 等子目录：这里只 stat 根下文件，避免把大目录/大词库读进内存。
      const path: string = `${userDir}/${n}`;
      try {
        const st = fs.statSync(path);
        let item: string = `u:${n}=${st.size}:${st.mtime}`;
        if (isSchema || isCustom) {
          // 小文件拼内容哈希：同尺寸改内容（比如把 dictionary 指回原词库）也能被发现。
          // *.dict.yaml 只 size+mtime：50MB 大词库每次会话全文哈希会卡顿。
          const hash: string = fileSha256(path);
          if (hash.length > 0) {
            item += `:${hash.substring(0, 16)}`;
          }
        }
        parts.push(item);
      } catch (e) {
        // 单项异常跳过，不影响其它指纹项
      }
    }
    parts.sort();
    // 指纹 = librime 版本 + 打包数据版本（清单算出，随数据自动变）+ 定制文件戳 + 方案文件（shared + user）
    const fp: string = head + ':c' + this.customStamp + ':' + parts.join(',');
    hilog.info(DOMAIN, TAG, 'fingerprint %{public}s', fp.length > 48 ? fp.substring(0, 48) : fp);
    return fp;
  }

  /**
   * 解析 rime-user 根并缓存（doInit 开头 await 一次，之后走同步的 `userRimeDir()`）。
   *
   * 取舍：共享沙箱查询是 Promise，而部署/读配置/写补丁整条链路都是同步的。所以只在
   * 初始化时等一次、缓存字符串，避免把签名改成 async 影响几十个调用点。
   * 解析失败（含没有 data-group-id 的 Phase 1）一律退回私有根，绝不拦启动。
   */
  private async resolveRimeRoot(context: common.Context): Promise<RimeRoot> {
    // 迁移源必须是**私有**根：`rimeUserDir()` 在有共享沙箱时已经是 group 路径
    const priv: string = privateRimeUserDir(context);
    let resolved: RimeRoot = { root: priv, source: 'private' };
    try {
      resolved = await rimeRootDir(context, priv);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'resolve rime root failed: %{public}s', String(e));
    }
    this.rimeRoot = resolved.root;
    // 一行定死「这一进程到底用哪个根」：真机复验 / 共享沙箱上线后第一眼看它
    hilog.info(DOMAIN, TAG, 'rime root=%{public}s source=%{public}s', resolved.root, resolved.source);
    return resolved;
  }

  /**
   * librime 的 user_data_dir（`rime-user`）。
   *
   * 正常路径读 doInit 解析好的 `this.rimeRoot`（共享沙箱可写时是 `<group>/rime-user`，
   * 否则是本进程私有 `<filesDir>/rime-user`）。doInit 之前的同步兜底：共享可写就跟着
   * 共享根，否则一律私有根——绝不从 `this.sharedDir` 反推（那是 rime-shared，反推出来的
   * base 在 doInit 之前是空串，拼出 `/rime-user` 这种绝对路径）。
   */
  private userRimeDir(): string {
    if (this.rimeRoot.length > 0) {
      return this.rimeRoot;
    }
    const group: string = sharedHome();
    if (group.length > 0) {
      return `${group}/rime-user`;
    }
    return privateRimeUserDir(this.ctx);
  }

  /** 用户目录里的官方补丁文件（librime 部署期读、用户目录优先） */
  private userDefaultCustom(): string {
    return `${this.userRimeDir()}/default.custom.yaml`;
  }

  /**
   * 生效的 schema_list 文本。
   *
   * 优先级与 librime 一致：`rime-user/default.custom.yaml`（写了 schema_list 才算）>
   * `rime-shared/default.custom.yaml` > `rime-shared/default.yaml`（没被补丁覆盖的原始列表）。
   * 注意不能只看「用户文件存在」：设置页在用户文件里只写 hmrime/* 键时，
   * schema_list 仍来自 shared，直接用用户文件会把列表读空。
   */
  /**
   * 部署前把 schema_list 补回用户目录的 default.custom.yaml（若缺失）。
   *
   * librime 复刻了 Rime 的 patch 语义：同一个配置名只吃**一份** `.custom.yaml`，
   * 用户目录那份存在时 shared 版被整体遮蔽。用户从别的平台导入一份只带
   * `menu/page_size` 的配置后，schema_list 就回到上游 `default.yaml` 的
   * bopomofo/cangjie5/…，部署以 `missing input schema: bopomofo` 失败。
   */
  private ensureUserSchemaList(): void {
    const path: string = this.userDefaultCustom();
    let text: string = '';
    let absent: boolean = false;
    try {
      text = fs.readTextSync(path);
    } catch (e) {
      // 首装时这份文件**根本不存在**（以前这里直接 return，什么都不补，只能靠
      // effectiveSchemaListText 回落到 shared/default.yaml 才不至于缺方案）。
      // 现在直接建出来，让「用户补丁里一定有 schema_list」成为不变量，
      // 不再依赖「先由设置链路写 page_size、再由本函数据补」这种时序。
      absent = true;
    }
    if (!absent && (text.length === 0 || text.indexOf('schema_list:') >= 0)) {
      return;
    }
    const listText: string = this.schemaListBlock();
    try {
      if (absent) {
        const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
        fs.writeSync(file.fd, 'patch:\n' + listText + '\n');
        fs.closeSync(file);
        hilog.warn(DOMAIN, TAG, 'user patch created with schema_list');
      } else {
        const sep: string = text.endsWith('\n') ? '' : '\n';
        const file = fs.openSync(path, fs.OpenMode.WRITE_ONLY | fs.OpenMode.APPEND);
        fs.writeSync(file.fd, sep + listText + '\n');
        fs.closeSync(file);
        hilog.warn(DOMAIN, TAG, 'schema_list restored into user patch');
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'restore schema_list failed');
    }
  }

  /** 从 shared/default.custom.yaml 摘出 schema_list 块；摘不到用随包三方案兜底 */
  private schemaListBlock(): string {
    let listText: string = '';
    try {
      const shared: string = fs.readTextSync(`${this.sharedDir}/default.custom.yaml`);
      const lines: string[] = shared.split('\n');
      let start: number = -1;
      for (let i = 0; i < lines.length; i++) {
        if (lines[i].replace(/\s+$/, '') === '  schema_list:') {
          start = i;
          break;
        }
      }
      if (start >= 0) {
        const block: string[] = [];
        for (let j = start; j < lines.length; j++) {
          if (j > start && lines[j].trim().length > 0 && !lines[j].startsWith('    ')) {
            break;
          }
          block.push(lines[j].replace(/\s+$/, ''));
        }
        listText = block.join('\n');
      }
    } catch (e) {
      listText = '';
    }
    if (listText.length === 0) {
      // 兜底清单与随包 default.yaml 一致：fuzhu 走懒登记，不在默认清单里
      listText = '  schema_list:\n    - schema: luna_pinyin\n    - schema: double_pinyin';
    }
    return listText;
  }

  private effectiveSchemaListText(): string {
    const shared: string = `${this.sharedDir}/default.custom.yaml`;
    const candidates: string[] = [this.userDefaultCustom(), shared, `${this.sharedDir}/default.yaml`];
    for (let i = 0; i < candidates.length; i++) {
      let text: string = '';
      try {
        text = fs.readTextSync(candidates[i]);
      } catch (e) {
        continue;
      }
      if (text.length === 0) {
        continue;
      }
      // 前两份是 .custom.yaml：里面没写 schema_list 就等于没覆盖，继续看下一份
      if (i < candidates.length - 1 && text.indexOf('schema_list:') < 0) {
        continue;
      }
      return text;
    }
    return '';
  }

  /**
   * 部署前自检：schema_list 里引用的方案必须真的存在。
   * librime 遇到缺失方案只会打一行 "missing input schema: xxx" 然后中断整次部署，
   * 表现却是「部署完成、只有拼音没候选」，所以这里提前把它喊出来。
   */
  private checkSchemaList(): string[] {
    const missing: string[] = [];
    const patch: string = this.effectiveSchemaListText();
    const dirs: string[] = [this.userRimeDir(), this.sharedDir];
    const re: RegExp = new RegExp('-\\s*(?:\\{\\s*)?schema:\\s*([A-Za-z0-9_]+)', 'g');
    let m: RegExpExecArray | null = re.exec(patch);
    while (m !== null) {
      const id: string = m[1];
      let found: boolean = false;
      for (const dir of dirs) {
        try {
          fs.accessSync(`${dir}/${id}.schema.yaml`);
          found = true;
          break;
        } catch (e) {
          // 继续看下一个目录
        }
      }
      if (!found && missing.indexOf(id) < 0) {
        missing.push(id);
      }
      m = re.exec(patch);
    }
    hilog.info(DOMAIN, TAG, 'schema check missing=%{public}s', missing.length === 0 ? 'none' : missing.join(','));
    return missing;
  }
  /**
   * 部署单例入口：并发调用（会话重启 / 双击编辑框）只有第一个真正执行，其余复用同一个任务。
   * 真机 2026-12-11 的现象是两次部署重叠 172ms，面板 `released` 后 10ms 又被 `shown`，
   * 首开闪两次面板 —— 所以除了任务去重，面板状态也只由 owner 那一次写。
   */
  private runDeploy(userDir: string): Promise<boolean> {
    const running: Promise<boolean> | null = this.deployTask;
    if (running !== null) {
      this.deployJoins = this.deployJoins + 1;
      hilog.info(DOMAIN, TAG, 'deploy joined in-flight task (joins=%{public}d)', this.deployJoins);
      return running;
    }
    const task: Promise<boolean> = this.runDeployOnce(userDir);
    this.deployTask = task;
    this.deployJoins = 0;
    task.then((done: boolean): void => {
      this.deployTask = null;
      hilog.info(DOMAIN, TAG, 'deploy in-flight cleared ok=%{public}s', String(done));
    }, (err: Error): void => {
      this.deployTask = null;
      hilog.error(DOMAIN, TAG, 'deploy in-flight cleared by error: %{public}s', err.message);
    });
    return task;
  }

  /**
   * 部署前自愈一次：把 `default.custom.yaml` 里老版本裸拼的镜像行
   * （`hmrime/skin_light: %7B…` 这类以指示符开头、没加引号的值）重写成规范写法。
   *
   * 为什么要从部署链路里补这一刀（2026-12-17 真机 P0 第二轮）：`writeSettings()` 只在设置页
   * 保存时跑，扩展进程部署前从不保存设置 —— 坏文件于是一直躺在盘上，librime 每次部署都在
   * 同一行报 `yaml-cpp: unknown token`，**整份**补丁解析失败（连里面的 `schema_list` 一起失效），
   * 于是目标方案永不被编译，候选窗显示「重试」、点重试也一样失败。
   *
   * 每进程最多一次（`mirrorHealed`）：修好后盘上写法即规范，`blockLineOutdated` 恒 false，
   * 不必每次部署都读一遍全文。失败不阻断部署（写不进去就别再动文件，交给后续自愈）。
   *
   * 两个调用点（幂等，第二次返回 `[]`）：
   *   1. `doInit()` —— rime root 解析完、`syncDeployTimeSettings`/`deployIfChanged` 之前，进程启动必然执行；
   *   2. `runDeployOnce()` 开头 —— 覆盖「重试」等手动部署路径，且保证早于任何 default.custom.yaml 读取。
   */
  private healMirrorOnce(): void {
    if (this.mirrorHealed) {
      return;
    }
    this.mirrorHealed = true;
    const ctx: common.Context | undefined = this.ctx !== undefined ? this.ctx : this.appContext;
    if (ctx === undefined) {
      hilog.warn(DOMAIN, TAG, 'deploy heal mirror skipped: no context');
      return;
    }
    try {
      const healed: string[] = healOutdatedMirror(ctx);
      hilog.info(DOMAIN, TAG, 'deploy heal mirror keys=[%{public}s]',
        healed.length === 0 ? 'none' : healed.join(','));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'deploy heal mirror failed: %{public}s', (e as Error).message);
    }
  }

  private async runDeployOnce(userDir: string): Promise<boolean> {
    // 第一件事：自愈老版本裸拼的镜像行。`hmrime/skin_light: %7B…` 会让 yaml-cpp 整份解析
    // 失败（unknown token），后面「读 default.custom.yaml / 判 schema_list / 让 librime 编译」
    // 全都建立在同一份坏文件上，重试多少次都一样。必须在它们之前修掉。
    this.healMirrorOnce();
    // 部署/等待/失败原因这三步以前散落在三处，改一处漏一处，现在只留这一份。
    // 用户目录的 default.custom.yaml 会**整体遮蔽** shared 版：它一旦不含 schema_list，
    // librime 就回落到上游 default.yaml 的 bopomofo/cangjie5/…，整次部署报
    // `missing input schema`（真机 2026-12-10 导入只带 menu/page_size 的配置后复现）。
    // 部署前先把它补回用户文件，是这条链路唯一可靠的自愈点。
    this.ensureUserSchemaList();
    // 有源文件却没进 schema_list 的方案，librime 永远不会编译它（产物永不生成），
    // 而守卫/产物缺口又都按「有源就该有产物」判活 —— 这正是「每次部署都判未部署成功、
    // 点重试还是缺」的死循环（真机 2026-12-17 16:28，用户导入的 double_pinyin_fuzhu）。
    // 部署前先补登记，之后它走真编译；登记失败就直接算部署失败，绝不静默跳过。
    const unregistered: string[] = this.autoRegisterUnlistedSchemas(userDir);
    if (unregistered.length > 0) {
      // 还没开始编，build 一个字节都没动：不用备份/回滚，直接给可重试的失败
      return this.deployFailed(userDir, '部署失败：无法登记方案 ' + unregistered.join('/'), false);
    }
    // 与 ensureSchemaListed 同一份解析的落点，真机复验看这一行：导入/懒登记后必须是 3 项。
    hilog.info(DOMAIN, TAG, 'schema_list now=[%{public}s]', this.listedSchemas().join(','));
    const missing: string[] = this.checkSchemaList();
    if (missing.length > 0) {
      // 部署还没开始，build 一个字节都没动：不用备份/回滚，直接给可重试的失败
      return this.deployFailed(userDir, '部署失败：缺少方案 ' + missing.join('/'), false);
    }
    // 部署前取证：这四项一起决定「这次部署有没有可能成功」，出问题时不用再翻两分钟的日志。
    // userPatch 是用户目录 default.custom.yaml 的字节数（0 = 还没补过 schema_list，
    // 此时靠 shared 版兜底），buildDefault=0 说明是首装或刚被作废，
    // compiled=false 说明上一轮的产物不完整，stamp=ok 却缺产物就是「假成功」的现场。
    hilog.info(DOMAIN, TAG, 'deploy pre state: schemaList=%{public}s userPatch=%{public}d buildDefault=%{public}d compiled=%{public}s stamp=%{public}s',
      this.listedSchemas().join(','), this.fileSize(this.userDefaultCustom()),
      this.fileSize(`${userDir}/build/default.yaml`), String(this.compiledSchemasPresent(userDir)),
      this.readStampState(userDir));
    // 逐项来源 + 懒待编译清单：下一轮查「[参数] 与 librime 实际读到的是不是同一份」时，
    // 这一行（单行 ≤200 字符）加上 deploy artifacts 就是判据，不用再翻大段日志。
    hilog.info(DOMAIN, TAG, 'deploy schema list: %{public}s lazyPending=[%{public}s] userSchemaFiles=%{public}d',
      this.schemaListSourceSummary(), this.lazyPendingIds(userDir).join(','), this.countUserSchemaFiles(userDir));
    // 补丁里有、build/default.yaml 里没有的方案：不是产物缺失，而是本次部署没编译它。
    // 先删掉 build/default.yaml 逼 librime 重新合并配置（ConfigFileUpdate 只在
    // 「读不到/版本或时间戳变化」时重写，补丁新增项本身不会触发重写）。
    const stale: string[] = this.staleListedIds(userDir);
    if (stale.length > 0) {
      hilog.warn(DOMAIN, TAG,
        'deploy config stale: listed=[%{public}s] build=[%{public}s] missing=[%{public}s], drop build/default.yaml to force rebuild',
        this.listedSchemas().join(','), this.buildIdsText(userDir), stale.join(','));
      this.removeFile(`${userDir}/build/default.yaml`);
    }
    // 保护带：先备份上次可用的 build 并打 marker。失败或被打断都能回到可用状态，
    // 不再出现「部署失败 → 停在半成品 build → 打字没候选 → 只能重启碰运气」。
    beginDeployGuard(userDir);
    panelStorage.setOrCreate(KEY_STATUS, '部署中…（首次约需 2 分钟）');
    // 进度提示：deployEngine 是同步阻塞的（真机实测一次部署 40~60s 才 resolve），
    // 中间 JS 线程可以跑定时器 —— 用它显示已耗时，用户能看到"还在动"。
    const t0: number = Date.now();
    const tick: number = setInterval(() => {
      panelStorage.setOrCreate(KEY_STATUS, `部署中 · ${Math.round((Date.now() - t0) / 1000)}s`);
    }, 1000);
    let started: boolean = await this.callDeploy();
    clearInterval(tick);
    // 部署「报了成功」也要验产物：真机 2026-12-11 卸载重装后出现过
    // deployEngine=true 只花 145ms、而 build/default.yaml 根本没编出来的假成功
    // （librime 的 workspace_update 报 "schema list not defined"，任务失败被吞）。
    // 判据不看返回值、只看盘上有没有东西：缺一次就清掉戳与半成品重编一次。
    if (started) {
      let gaps: string[] = this.deployArtifactGaps(userDir);
      if (gaps.length > 0) {
        hilog.error(DOMAIN, TAG, 'deploy build missing after deploy, retry once [%{public}s]', gaps.join('|'));
        this.dropDeployStamp(userDir);
        this.removeFile(`${userDir}/build/default.yaml`);
        panelStorage.setOrCreate(KEY_STATUS, '正在重新编译词库…');
        started = await this.callDeploy();
        hilog.warn(DOMAIN, TAG, 'deploy retry=%{public}s %{public}dms err=%{public}s',
          String(started), Date.now() - t0, deployLastError());
        gaps = started ? this.deployArtifactGaps(userDir) : ['deployEngine 仍然失败'];
        // 部署失败取证：判「编译失败 vs 判据路径错」，见 logDeployDiag
        this.logDeployDiag(userDir);
        if (gaps.length > 0) {
          hilog.error(DOMAIN, TAG, 'deploy retry still incomplete [%{public}s]', gaps.join('|'));
          return this.deployFailed(userDir, '部署未完成：' + gaps.join('/'), true);
        }
      }
      hilog.info(DOMAIN, TAG, 'deploy post state: buildDefault=%{public}d compiled=%{public}s prebuiltReady=%{public}s',
        this.fileSize(`${userDir}/build/default.yaml`), String(this.compiledSchemasPresent(userDir)),
        String(this.buildReady(userDir)));
      this.logArtifactSummary(userDir);
      // 重建后配置仍没合并进来的方案：只记日志，不再算失败（否则每次启动都重部署）。
      const staleAfter: string[] = this.staleListedIds(userDir);
      if (staleAfter.length > 0) {
        hilog.warn(DOMAIN, TAG,
          'deploy stale schema still absent after rebuild: %{public}s [log only, not a failure]',
          staleAfter.join(','));
      }
      // 正常结束也打一份现场，方便和失败路径对照
      this.logDeployDiag(userDir);
      // 部署结束后的最终生效列表（只 ids，单行）：迁移/懒登记是否按预期改写 schema_list，
      // 以及 fuzhu 这类懒待编译方案是否已从列表里消失，都用这一行确认，不用再读用户 yaml。
      hilog.info(DOMAIN, TAG, 'deploy schema list effective=[%{public}s]', this.listedSchemas().join(','));
      // 设置里选中的方案编完仍没产物：这是真失败，不能当「部署完成」。
      // 不拦的话就是本轮 P0 那种自相矛盾日志：`ok=true` 却带 `err=方案未部署成功`，
      // 因为成功路径会把 errorText 清空、写 ok 戳，面板的「重试」跟着消失，
      // 用户只能等下一次启动再撞同一个坑（「放一晚上还是失败」）。
      // 口径与守卫一致（≥32B，不放宽），只豁免懒待编译：随包方案本来就还没到该编的时候。
      const want: string = currentSettings().schema;
      if (want.length > 0 && this.schemaSourcePresent(want, userDir) &&
        !this.isLazyPending(want, userDir) && this.fileSize(`${userDir}/build/${want}.schema.yaml`) < 32) {
        hilog.error(DOMAIN, TAG, 'deploy wanted schema %{public}s has no artifact after deploy', want);
        // 失败现场留一份：build/ 清单、三处 schema_list、librime 日志尾
        this.logDeployDiag(userDir);
        return this.deployFailed(userDir, `方案「${this.schemaLabelOf(want)}」未部署成功，请点重试`, true);
      }
    }
    if (!started) {
      // 首次部署就失败时也 dump 一份现场
      this.logDeployDiag(userDir);
      // 失败原因从 librime 自己的日志里取最后一条 ERROR —— 比"部署失败"四个字有用得多
      let why: string = deployLastError();
      if (why.length === 0) {
        why = this.rimeErrorTail(userDir);
      }
      hilog.error(DOMAIN, TAG, 'deploy failed native=%{public}s', why);
      return this.deployFailed(userDir, '部署失败：' + (why.length > 0 ? why : '引擎部署未完成'), true);
    }
    // 成功：删 marker 与 bak，当前 build 成为下次的「上次可用版本」
    commitDeployGuard(userDir);
    // 上次失败留下的取证日志是历史证据，不立刻删；只把「失败标记」清掉并保留最近 5 份。
    try {
      this.clearDeployDiag(userDir);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'deploy diag clear failed: %{public}s', (e as Error).message);
    }
    // 部署结果同样取证：编进去的 page_size 与设置值是否一致，是「候选数被截」问题的
    // 第一现场证据（不一致说明补丁没进 build，一致说明问题在候选过滤/面板）。
    hilog.info(DOMAIN, TAG, 'deploy page_size compiled=%{public}s want=%{public}d',
      this.compiledPageSize(userDir), currentSettings().candidateLimit);
    // 记下本次部署真正编进去的模糊音状态：会话开始前的自愈检查要便宜，不能每次都读
    // 几百 KB 的 build/<方案>.schema.yaml。这个标记是「已部署的事实」，不是「期望值」。
    try {
      const f = fs.openSync(userDir + '/.deployed-fuzzy',
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, String(currentSettings().fuzzy === true));
      fs.closeSync(f);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'write fuzzy state failed');
    }
    this.errorText = '';
    panelStorage.setOrCreate<string>(KEY_ERROR, '');
    panelStorage.setOrCreate(KEY_STATUS, '部署完成');
    // 状态文字只做一次性提示，8 秒后自动消失，避免残留在空候选框里。
    // 但只清「自己写的这条」：期间若已有新部署置成「部署中…」或失败写了错误文案，
    // 这条过期定时器不能把更新的状态抹掉（部署并发时这就是闪屏/丢提示的来源）。
    setTimeout(() => {
      if (panelStorage.get<string>(KEY_STATUS) === '部署完成') {
        panelStorage.setOrCreate(KEY_STATUS, '');
      }
    }, 8000);
    try {
      const file = fs.openSync(userDir + '/.deployed',
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, this.fingerprint(userDir) + ':ok');
      fs.closeSync(file);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'write deploy stamp failed');
    }
    return true;
  }

  /**
   * 部署失败统一出口。
   *
   * 三个动作必须一起做，缺一个用户就卡死：
   *   1. 写 KEY_STATUS 与 KEY_ERROR —— 面板的「重试」按钮是按 KEY_ERROR 非空显示的，
   *      只写 status 的话按钮永远不出现；重试本身走 RimeEngine.requestRetry() → retry()。
   *   2. 有备份就回滚（删半成品、bak 改名回来），保证失败之后引擎仍能加载上次的方案。
   *   3. 把原因写进 hilog，方便从日志还原。
   */
  private deployFailed(userDir: string, message: string, guarded: boolean): boolean {
    let text: string = message;
    if (guarded) {
      const restored: boolean = rollbackDeployGuard(userDir);
      if (restored) {
        text = message + '（已回滚到上次可用版本）';
      }
      hilog.warn(DOMAIN, TAG, 'deploy rollback restored=%{public}s', String(restored));
    }
    this.errorText = text;
    panelStorage.setOrCreate(KEY_STATUS, text);
    panelStorage.setOrCreate<string>(KEY_ERROR, text);
    hilog.error(DOMAIN, TAG, 'deploy failed: %{public}s', text);
    // 失败取证：把 librime 自己的日志落盘。部署失败时我们只能从 hilog 里看到
    // 自己写的推断（deploy failed native=...），librime 为什么失败全在它的 INFO 日志里，
    // 而那份日志随会话切换会被覆盖/轮转，事后再翻就没了。
    try {
      this.saveDeployDiag(userDir, text);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'deploy diag crashed: %{public}s', (e as Error).message);
    }
    return false;
  }

  /** 部署调用统一包一层：napi 的 promise 在失败时是 reject，不 catch 会直接把启动流程打断 */
  private async callDeploy(): Promise<boolean> {
    try {
      return await deployEngine();
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'deployEngine threw: %{public}s', (e as Error).message);
      return false;
    }
  }

  /** 文件大小，取不到就是 0（只用于取证日志与判据，不抛异常） */
  private fileSize(path: string): number {
    try {
      return fs.statSync(path).size;
    } catch (e) {
      return 0;
    }
  }

  /** 部署戳的当前内容（取证用：'ok' 的戳 + 缺产物 = 就是假成功） */
  private readStampState(userDir: string): string {
    try {
      const text: string = fs.readTextSync(`${userDir}/.deployed`);
      return text.indexOf(':ok') >= 0 ? 'ok' : (text.length > 0 ? 'stale' : 'empty');
    } catch (e) {
      return 'none';
    }
  }

  private removeFile(path: string): void {
    try {
      fs.unlinkSync(path);
    } catch (e) {
      // 不存在就算了
    }
  }

  private dropDeployStamp(userDir: string): void {
    this.removeFile(`${userDir}/.deployed`);
  }

  /**
   * 部署产物的**硬判据**：不看 deployEngine 的返回值，只看盘上有没有编出东西。
   *
   * 为什么不信返回值：librime 的维护任务把每个任务的 false 吞进
   * "N tasks ran: x success, y failure" 一行日志里，napi 侧以前只看
   * create_session() 成不成，于是「schema list not defined」也报成功。
   * 为什么只查配置产物、不查 table.bin：词典索引随包预编译（prebuilt），
   * 部分方案共用词库、部分方案根本没有 table，按「每方案三件套」判会永远缺。
   */
  private deployArtifactGaps(userDir: string): string[] {
    const gaps: string[] = [];
    const buildDefault: string = `${userDir}/build/default.yaml`;
    let text: string = '';
    if (this.fileSize(buildDefault) < 64) {
      gaps.push('build/default.yaml 缺失或过小');
    } else {
      try {
        text = fs.readTextSync(buildDefault);
      } catch (e) {
        text = '';
      }
    }
    if (text.length > 0 && text.indexOf('schema_list:') < 0) {
      gaps.push('build/default.yaml 无 schema_list');
    }
    // 判据的真源是 **librime 这次真的登记进 build/default.yaml 的方案**，不是用户补丁里的清单。
    // 真机 2026-12-16：补丁 3 项（含 double_pinyin_fuzhu），build/default.yaml 只有 2 项，
    // 拿补丁清单当分母 → 每次启动都判「未编译方案(缺失)」+ 白跑一次 7 秒部署。
    // 补丁里的第 3 项只记日志（deploy skip unused schema=），不参与失败判定。
    // 反过来，build/default.yaml 解析不出任何 id（首装、格式变化）时退回按 listedSchemas
    // 全量查——判据失效时宁可多报，也不能静默跳过全部检查。
    const buildIds: string[] = this.schemaIdsInText(text);
    const judgeIds: string[] = buildIds.length > 0 ? buildIds : this.listedSchemas();
    if (buildIds.length === 0) {
      hilog.info(DOMAIN, TAG, 'deploy judge: build/default.yaml 无可用 schema_list，按 listed=[%{public}s] 全量查',
        judgeIds.join(','));
    } else {
      for (const id of this.listedSchemas()) {
        if (buildIds.indexOf(id) < 0) {
          hilog.info(DOMAIN, TAG, 'deploy skip unused schema=%{public}s (not in build/default.yaml) [log only]', id);
        }
      }
    }
    // 只查「源方案确实存在」的那些 id：清单里可能留着没有源文件的方案
    // （librime 自己会打 missing input schema 跳过它），那种缺口不该让部署判失败。
    const missingBuilt: string[] = [];
    const pending: string[] = [];
    for (const id of judgeIds) {
      const hasSource: boolean = this.fileSize(`${this.sharedDir}/${id}.schema.yaml`) >= 32 ||
        this.fileSize(`${userDir}/${id}.schema.yaml`) >= 32;
      if (!hasSource) {
        continue;
      }
      if (this.fileSize(`${userDir}/build/${id}.schema.yaml`) >= 32) {
        continue;
      }
      // 懒待编译（随包、但默认不登记的方案，如 double_pinyin_fuzhu）：按设计这次部署
      // **不会**产出它，用户首次选中时才有自己的编译流程。判它缺失会让部署永远失败。
      if (this.isLazyPending(id, userDir)) {
        pending.push(id);
      } else {
        missingBuilt.push(id);
      }
    }
    if (pending.length > 0) {
      hilog.info(DOMAIN, TAG, '未编译方案(待懒编译) lazyPending=[%{public}s] [log only, not a failure]', pending.join(','));
    }
    if (missingBuilt.length > 0) {
      gaps.push('未编译方案(缺失) ' + missingBuilt.join(','));
    }
    return gaps;
  }

  /**
   * 从一段 YAML 文本里摘 schema_list 的 id（`- schema: x` 与 `- {schema: x}` 两种都认）。
   * 用于 build/default.yaml（部署判据真源）、shared default.yaml、用户补丁三处对照。
   */
  private schemaIdsInText(text: string): string[] {
    const ids: string[] = [];
    if (text.length === 0) {
      return ids;
    }
    const idx: number = text.indexOf('schema_list:');
    if (idx < 0) {
      return ids;
    }
    // 只扫 schema_list 之后 2KB：列表项就在附近，避免把文件后半段的 patch 内容算进来
    const seg: string = text.substring(idx, Math.min(text.length, idx + 2000));
    const re: RegExp = new RegExp('-\\s*(?:\\{\\s*)?schema:\\s*([A-Za-z0-9_]+)', 'g');
    let m: RegExpExecArray | null = re.exec(seg);
    while (m !== null) {
      if (ids.indexOf(m[1]) < 0) {
        ids.push(m[1]);
      }
      m = re.exec(seg);
    }
    return ids;
  }

  /** build/default.yaml 的可用 id（单行取证用；读不到返回 <none>） */
  private buildIdsText(userDir: string): string {
    let text: string = '';
    try {
      text = fs.readTextSync(`${userDir}/build/default.yaml`);
    } catch (e) {
      text = '';
    }
    const ids: string[] = this.schemaIdsInText(text);
    return ids.length > 0 ? ids.join(',') : '<none>';
  }

  /**
   * 补丁里有、但 librime 合并后 build/default.yaml 里**没有**的方案 id。
   *
   * 这类方案不是「产物缺失」（本次部署压根没编译它），而是「配置没被合并」的信号：
   * 真机 2026-12-16 补丁 3 项、build 2 项，每次启动都判失败并白跑一次 7 秒部署。
   * 修法不是放宽判据，而是先清掉 build/default.yaml 逼 librime 重新合并配置；
   * 重建后仍然缺席就只记日志，避免死循环重部署。
   */
  private staleListedIds(userDir: string): string[] {
    let text: string = '';
    try {
      text = fs.readTextSync(`${userDir}/build/default.yaml`);
    } catch (e) {
      return [];
    }
    const buildIds: string[] = this.schemaIdsInText(text);
    if (buildIds.length === 0) {
      return [];
    }
    const out: string[] = [];
    for (const id of this.listedSchemas()) {
      if (buildIds.indexOf(id) >= 0 || out.indexOf(id) >= 0) {
        continue;
      }
      if (!this.schemaSourcePresent(id, userDir) || this.isLazyPending(id, userDir)) {
        continue;
      }
      out.push(id);
    }
    return out;
  }

  /**
   * 本次会话启动时会不会真部署（首装 / 升级 / 产物缺失）。
   *
   * 首装提示面板要在**引擎就绪之前**决定显示与否：首装时词库索引是随包的，
   * `initEngine` 几十毫秒就 ready，但部署还要跑十几秒 —— 旧判据 `!isReady()` 会把
   * 面板整段跳过（真机 2026-12-11 17:14：`deployEngine=true 13019ms` 却没有 shown）。
   */
  deployPending(): boolean {
    const userDir: string = this.userRimeDir();
    let last: string = '';
    try {
      last = fs.readTextSync(`${userDir}/.deployed`);
    } catch (e) {
      last = '';
    }
    const fp: string = this.fingerprint(userDir);
    if (fp.length > 0 && (fp + ':ok') === last) {
      return !(this.compiledSchemasPresent(userDir) && this.deployArtifactGaps(userDir).length === 0);
    }
    return true;
  }

  /**
   * 用户 rime 目录下有没有 `.deployed` 部署戳：存在过 = 以前至少部署成功过一次，**不是首装**。
   *
   * 只做一次存在性探测，不读内容、不比对指纹（判据仍归 `deployPending()` 管）。用途是把
   * 「真首装」和「换皮肤/热重载/补丁待部署」分开：后者引擎几十~几百毫秒就 ready
   * （真机 09:21:05 `ready=true` 只花 215ms，部署判据却仍为 true），这时提前亮首装面板
   * 只会白闪一帧「正在准备词库…（首次约需 1 分钟）」。
   *
   * 判活刻意用 `statSync` 再兜 `accessSync`：真机上 `accessSync` 缺文件是**返回 false 不抛**
   * （见本文件 `deployArtifactGaps` / `schemaSourcePresent` 的注释），若把返回值丢掉会误判成
   * 「有戳」；`statSync` 缺文件抛异常，catch 到就是 false。两者都在 try 里，绝不向上抛。
   */
  hasDeployStamp(): boolean {
    try {
      const path: string = `${this.userRimeDir()}/.deployed`;
      fs.statSync(path);
      return fs.accessSync(path);
    } catch (e) {
      return false;
    }
  }

  private async deployIfChanged(userDir: string): Promise<boolean> {
    // 已有部署在跑：只并入，不重复读戳/不重复清面板（否则第二个调用会把面板状态放掉）
    const running: Promise<boolean> | null = this.deployTask;
    if (running !== null) {
      this.deployJoins = this.deployJoins + 1;
      hilog.info(DOMAIN, TAG, 'deploy joined in-flight task (joins=%{public}d)', this.deployJoins);
      return running;
    }
    const stampPath: string = userDir + '/.deployed';
    const fp: string = this.fingerprint(userDir);
    this.diag(`deploy check fp=${fp.slice(0, 48)} userDir=${userDir}`);
    let last: string = '';
    try {
      last = fs.readTextSync(stampPath);
    } catch (e) {
      last = '';
    }
    if (fp.length > 0 && (fp + ':ok') === last) {
      // 光看戳不够：数据版本变化时 seedPrebuild 会重建 build 目录，
      // 目录里可能只剩词典索引、没有编译好的 <schema>.schema.yaml，
      // 此时戳却是新的 —— 典型症状是 schemaId() 退化成 ".default"、按键全透传。
      // 戳是 ok 也要再确认「补丁里的方案确实被 librime 合并进 build/default.yaml」：
      // 否则补丁新增一项后，指纹不变、产物又都在，就会被永远跳过（真机 2026-12-16 现场）。
      const stale: string[] = this.staleListedIds(userDir);
      if (this.compiledSchemasPresent(userDir) && this.deployArtifactGaps(userDir).length === 0 &&
        stale.length === 0) {
        hilog.info(DOMAIN, TAG, 'deploy skipped (fingerprint unchanged)');
        this.diag('deploy skipped (fingerprint unchanged)');
        panelStorage.setOrCreate(KEY_STATUS, '');
        return true;
      }
      if (stale.length > 0) {
        hilog.info(DOMAIN, TAG, 'deploy stamp ok but config stale [%{public}s], redeploy', stale.join('|'));
      }
      // 戳是 ok 但产物不齐 —— 典型就是「部署假成功」留下的现场：
      // build/default.yaml 没编出来（或没有 schema_list），必须重新部署而不是跳过。
      hilog.info(DOMAIN, TAG, 'deploy stamp ok but build incomplete [%{public}s], redeploy',
        this.deployArtifactGaps(userDir).join('|'));
    }
    // 预编译索引只是「词典表」，部署还必须跑一次：只有部署才会
    // 编译出 build/default.yaml 等配置，并让会话拿到真正的方案；
    // 少了这一步的典型症状是 schemaId() 退化成 ".default"、所有按键都被透传。
    // 表已经在盘上时，这次部署只做配置编译，通常 1–3 秒。
    const ready: boolean = this.buildReady(userDir);
    hilog.info(DOMAIN, TAG, 'prebuilt ready=%{public}s, running deployment anyway', String(ready));
    return await this.runDeploy(userDir);
  }

  /**
   * 判断随包的预编译索引是否已经够用（只用于日志/诊断，部署仍会跑）。
   *
   * 判据按「谁生成、谁共享」分成两类，不硬编码文件名：
   *   1. prism 按方案：每个启用方案要有 `<schema_id>.prism.bin`。
   *      依据 double_pinyin.schema.yaml 的 `prism: double_pinyin`、luna 方案的
   *      `prism: luna_pinyin`——prism 是「音节树 + 拼写映射」，每个方案一份。
   *   2. table/reverse 按词典：方案文件里 `dictionary:` 指向的每个词库（含
   *      `reverse_lookup.dictionary:` 的反查词库，如 stroke）要有
   *      `<dict>.table.bin`、`<dict>.prism.bin`、`<dict>.reverse.bin`。
   *      依据：双拼与全拼共用 luna_pinyin 词库时 librime 只建一份
   *      luna_pinyin.table.bin，双拼自己没有 table——按方案名找表会永远等不到
   *      `double_pinyin.table.bin`（曾卡死在 4/6）。
   *
   * reverse.bin 必须一起查：dict_compiler.cc 里 reverse db 缺失/checksum 不符会置
   * rebuild_table=true，等于整张表重建（40~60s），所以它不能当可删产物。
   */
  /**
   * build 目录里是否已经编译出每个启用方案的 `<id>.schema.yaml`。
   *
   * librime 部署时会把 `rime-shared/<id>.schema.yaml` 与 patch 合并后写一份到
   * build 下，会话就是靠这份加载方案的；只拷了 rawfile、没跑过部署时这份文件不存在。
   */
  private compiledSchemasPresent(userDir: string): boolean {
    const schemas: string[] = this.deployGuardSchemas(userDir);
    if (schemas.length === 0) {
      return false;
    }
    for (const id of schemas) {
      const path: string = `${userDir}/build/${id}.schema.yaml`;
      // accessSync 缺文件是返回 false（不抛），返回值才是判据；丢返回值会让
      // 「没编出来」被当成「编出来了」（与 applyLiveSettings 的口径保持一致）。
      let exists: boolean = false;
      try {
        exists = fs.accessSync(path);
      } catch (e) {
        exists = false;
      }
      if (!exists) {
        hilog.info(DOMAIN, TAG, 'compiled schema missing: %{public}s', id);
        return false;
      }
      if (this.fileSize(path) < 32) {
        hilog.info(DOMAIN, TAG, 'compiled schema too small: %{public}s', id);
        return false;
      }
    }
    return true;
  }

  /**
   * 部署守卫要校验的方案全集 = schema_list 里登记的 ∪ 设置里期望的那个。
   *
   * 只看 schema_list 会漏掉真正的失败现场：设置页把 schema_list 写成只留
   * luna_pinyin、而 hmrime/schema 指向 double_pinyin 时，旧判据下守卫恒真，
   * 部署被判「已完成」直接跳过，期望的方案永远没人编。
   *
   * 并进来之前必须确认源方案存在（shared 内置或用户导入）：设置里留着一个
   * 没有源文件的 id 时，算进守卫会让每次启动都判「产物缺失」→ 无限重部署。
   */
  private deployGuardSchemas(userDir: string): string[] {
    const ids: string[] = [];
    for (const id of this.listedSchemas()) {
      if (ids.indexOf(id) < 0) {
        ids.push(id);
      }
    }
    const want: string = currentSettings().schema;
    if (want.length > 0 && ids.indexOf(want) < 0) {
      if (this.schemaSourcePresent(want, userDir)) {
        ids.push(want);
        hilog.info(DOMAIN, TAG, 'deploy guard includes wanted schema %{public}s (not in schema_list)', want);
      } else {
        hilog.info(DOMAIN, TAG, 'deploy guard skips wanted schema %{public}s (no source file)', want);
      }
    }
    // 懒待编译方案不进守卫：它本来就「不该有产物」，算进来会让每次启动都判产物缺失。
    const out: string[] = [];
    for (const id of ids) {
      if (this.isLazyPending(id, userDir)) {
        hilog.info(DOMAIN, TAG, 'deploy guard skips lazy-pending %{public}s', id);
      } else {
        out.push(id);
      }
    }
    return out;
  }

  /**
   * 部署前把「有源文件但不在 schema_list」的方案补登记进去（本轮 P0 的核心修复）。
   *
   * 为什么必须在部署前做：librime 的 workspace_update 按 schema_list 编译，没登记的方案
   * 不会生成 build/<id>.schema.yaml；而守卫又按「有源就该有产物」判活，于是
   * 「判缺产物 → 部署失败 → 点重试还是缺」自锁（真机 2026-12-17 16:28 现场：
   * `deploy guard includes wanted schema double_pinyin_fuzhu (not in schema_list)`
   * + `compiled schema missing: double_pinyin_fuzhu` + `effective=[luna_pinyin,double_pinyin]`）。
   *
   * 遍历 deployGuardSchemas：它已经是「这次部署必须产出产物的方案集合」（含设置里选中的
   * 方案、已排除随包懒待编译的方案），口径与守卫完全一致，不会多登记或漏登记。
   * 返回登记失败的方案 id；调用方必须把它转成可见的部署失败，不许静默跳过。
   */
  private autoRegisterUnlistedSchemas(userDir: string): string[] {
    const listed: string[] = this.listedSchemas();
    const failed: string[] = [];
    for (const id of this.deployGuardSchemas(userDir)) {
      if (!shouldAutoRegister(id, listed, this.schemaSourcePresent(id, userDir))) {
        continue;
      }
      if (!this.registerSchemaIntoList(id, userDir)) {
        failed.push(id);
      }
    }
    return failed;
  }

  /**
   * 把一个方案登记进用户目录 default.custom.yaml 的 schema_list（幂等）。
   * 失败返回 false：调用方按「可见的失败」处理，不静默 —— 静默就等于把
   * 「判缺产物、却没人负责登记」的死循环留在原地。
   * 同时打一行源文件探针：真机数据坏掉（半拷贝的 yaml、缺词表）时，靠这一行区分
   * 「没登记」还是「源本来就不完整」，不用整份 yaml 拖回日志。
   */
  private registerSchemaIntoList(id: string, userDir: string): boolean {
    const ctx: common.Context | undefined = this.appCtx !== undefined ? this.appCtx : this.ctx;
    const userSrc: string = `${userDir}/${id}.schema.yaml`;
    const fromUser: boolean = this.fileSize(userSrc) >= 32;
    const path: string = fromUser ? userSrc : `${this.sharedDir}/${id}.schema.yaml`;
    hilog.info(DOMAIN, TAG,
      'deploy auto-register probe %{public}s: path=%{public}s size=%{public}d keys=[%{public}s]',
      id, path, this.fileSize(path), this.schemaSourceKeyProbe(path));
    if (ctx === undefined || !ensureSchemaListed(ctx, id)) {
      hilog.error(DOMAIN, TAG, 'deploy auto-register %{public}s FAILED ctx=%{public}s',
        id, String(ctx !== undefined));
      return false;
    }
    hilog.info(DOMAIN, TAG, 'deploy auto-register %{public}s (source=%{public}s)', id,
      fromUser ? 'user' : 'shared');
    return true;
  }

  /**
   * 源 yaml 的键探针（只报有没有，不做拦截）：schema/speller/translator/dictionary/
   * dependencies 齐不齐。真机判据：probe 里没有 speller 或 dictionary 指向的文件
   * 在 shared/user 都不存在 → 是导入包数据不完整，需要重新导入，代码不兜。
   */
  private schemaSourceKeyProbe(path: string): string {
    let text: string = '';
    try {
      if (fs.statSync(path).size > 512 * 1024) {
        return 'too-large';
      }
      text = fs.readTextSync(path);
    } catch (e) {
      return 'unreadable';
    }
    const keys: string[] = ['schema', 'speller', 'translator', 'dictionary', 'dependencies'];
    const out: string[] = [];
    for (const k of keys) {
      if (new RegExp('^' + k + ':', 'm').test(text)) {
        out.push(k);
      }
    }
    return out.join(',');
  }

  /** 方案源文件是否在（内置 shared 或用户目录导入），与部署守卫同一口径（≥32B） */
  private schemaSourcePresent(id: string, userDir: string): boolean {
    return this.fileSize(`${this.sharedDir}/${id}.schema.yaml`) >= 32 ||
      this.fileSize(`${userDir}/${id}.schema.yaml`) >= 32;
  }

  /**
   * 「懒待编译」方案：随包源在、用户目录没有导入源、也没有部署产物，且不在登记集合里。
   *
   * 一、为什么需要它：这类方案（double_pinyin_fuzhu 曾是唯一一个）默认不进 schema_list，
   * 用户第一次选中时才由 scheduleLazySchemaDeploy 现场编译。把它算成「部署缺失」会让
   * 每次启动都判「未编译方案」→ 无限重部署（2026-12-15 真机现场）。
   *
   * 二、修完后的统一口径（2026-12-17，配合 deploy auto-register）——只有一条：
   * **有源文件且「该被编译」（在 schema_list 里，或就是设置里当前选中的方案）的方案，
   * 必须有产物**；没登记的一律先登记再编译，登记失败就报可见的失败。于是：
   *   - 用户导入的源 → 第 3 条判它不是懒待编译 → 进部署守卫的必查集合 →
   *     部署前 autoRegisterUnlistedSchemas 保证它一定被登记 → librime 真的编它。
   *     判据与产物从此一致，不会再出现「永远判缺、点重试还是缺」。
   *   - 只有随包源、没登记、没产物 → 仍是懒待编译（第 5 条），既不进守卫也不判缺失：
   *     它是「还没到该编的时候」，不是「编丢了」。
   *   - 登记失败 → 部署直接失败并把原因推到面板「重试」，不静默跳过。
   *
   * 三、为什么不循环：因为不存在第三种状态。要么登记了（走真编译，判据随之成立），
   * 要么明确不进判据（懒待编译），没有「判据说必须有、却没人负责让它有」的中间态 ——
   * 那正是本轮 P0 的死锁（`not in schema_list` + `compiled schema missing` 同时成立）。
   */
  private isLazyPending(id: string, userDir: string): boolean {
    // 本次懒部署的目标方案不算「懒待编译」：它的产物正是这一单要现场编出来的。
    // 不加这条，register 成功后的部署会把目标跳过，compiled 永远 false（真机 14:42 现场）。
    if (id.length > 0 && id === this.lazyDeployTarget) {
      return false;
    }
    if (this.fileSize(`${userDir}/build/${id}.schema.yaml`) >= 32) {
      return false;
    }
    if (this.fileSize(`${userDir}/${id}.schema.yaml`) >= 32) {
      return false;
    }
    if (BUILTIN_SCHEMA_IDS.indexOf(id) >= 0) {
      return false;
    }
    return this.fileSize(`${this.sharedDir}/${id}.schema.yaml`) >= 32;
  }

  /**
   * 生效 schema_list 的逐项来源摘要（user / shared / builtin），单行、限长。
   * 下一轮排查「[参数] 与 librime 读到的是不是同一份」时，这一行就是判据。
   */
  private schemaListSourceSummary(): string {
    const parts: string[] = [];
    for (const id of this.listedSchemas()) {
      let src: string = 'builtin';
      if (this.fileSize(`${this.userRimeDir()}/${id}.schema.yaml`) >= 32) {
        src = 'user';
      } else if (this.fileSize(`${this.sharedDir}/${id}.schema.yaml`) >= 32) {
        src = 'shared';
      }
      parts.push(`${id}(${src})`);
    }
    const text: string = parts.join(' ');
    return text.length > 200 ? text.substring(0, 200) : text;
  }

  /** 部署后：每个 listed 方案的产物尺寸摘要（缺哪个一眼看到） */
  private logArtifactSummary(userDir: string): void {
    const parts: string[] = [];
    for (const id of this.listedSchemas()) {
      const schemaYaml: number = this.fileSize(`${userDir}/build/${id}.schema.yaml`);
      const prism: number = this.fileSize(`${userDir}/build/${id}.prism.bin`);
      parts.push(`${id}:schema=${schemaYaml},prism=${prism}`);
    }
    hilog.info(DOMAIN, TAG, 'deploy artifacts: %{public}s @ %{public}s/build', parts.join(' '), userDir);
  }

  /**
   * 部署取证（每进程一次）：部署结束后一次性 dump 三样东西，
   * 用来一眼判定「librime 编译真的失败」还是「判据看错了目录/方案名」：
   *   1) <userDir>/build/ 的条目（名字+大小，最多 20 项，单行）
   *   2) 同一时刻的 listedSchemas() 与 build/default.yaml 的 schema_list 片段（截断 200 字符）
   *   3) <userDir>/log/*.INFO.* / *.ERROR.* 里含 fuzhu/missing 等关键字的行（每类前 2 条，每条 160 字符）
   * 只读、只打日志，不改任何业务状态。
   */
  private logDeployDiag(userDir: string): void {
    if (this.deployDiagDone) {
      return;
    }
    this.deployDiagDone = true;
    // 1) build/ 目录：名字+大小，最多 20 项，单行
    const buildDir: string = userDir + '/build';
    const parts: string[] = [];
    try {
      const names: string[] = fs.listFileSync(buildDir);
      names.sort();
      for (const n of names.slice(0, 20)) {
        parts.push(`${n}=${this.fileSize(buildDir + '/' + n)}`);
      }
      hilog.info(DOMAIN, TAG, 'diag build dir entries=%{public}d [%{public}s]',
        names.length, parts.length > 0 ? parts.join(' ') : '<empty>');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'diag build dir unreadable: %{public}s', buildDir);
    }
    // 2) 同一时刻的 listedSchemas 与 build/default.yaml 的 schema_list 片段
    hilog.info(DOMAIN, TAG, 'diag listedSchemas=[%{public}s]', this.listedSchemas().join(','));
    // 2b) 判定「补丁没生效」是路径不对还是内容没合并：三处 schema_list 一次对照
    let userPatchText: string = '';
    try {
      userPatchText = fs.readTextSync(this.userDefaultCustom());
    } catch (e) {
      userPatchText = '';
    }
    hilog.info(DOMAIN, TAG, 'diag user patch size=%{public}d ids=[%{public}s] path=%{public}s',
      userPatchText.length, this.schemaIdsInText(userPatchText).join(','), this.userDefaultCustom());
    let sharedPatchText: string = '';
    try {
      sharedPatchText = fs.readTextSync(`${this.sharedDir}/default.custom.yaml`);
    } catch (e) {
      sharedPatchText = '';
    }
    let sharedDefaultText: string = '';
    try {
      sharedDefaultText = fs.readTextSync(`${this.sharedDir}/default.yaml`);
    } catch (e) {
      sharedDefaultText = '';
    }
    hilog.info(DOMAIN, TAG, 'diag shared patch size=%{public}d ids=[%{public}s] defaultIds=[%{public}s]',
      sharedPatchText.length, this.schemaIdsInText(sharedPatchText).join(','),
      this.schemaIdsInText(sharedDefaultText).join(','));
    hilog.info(DOMAIN, TAG, 'diag build default ids=[%{public}s]', this.buildIdsText(userDir));
    // 2c) 用户目录里的 fuzhu 源文件：存在 + schema_id 是否与补丁里的 id 字面一致
    const fzPath: string = `${this.userRimeDir()}/double_pinyin_fuzhu.schema.yaml`;
    let fzText: string = '';
    try {
      fzText = fs.readTextSync(fzPath);
    } catch (e) {
      fzText = '';
    }
    let fzId: string = '<none>';
    if (fzText.length > 0) {
      const m: RegExpMatchArray | null = fzText.match(/schema_id:\s*([A-Za-z0-9_]+)/);
      fzId = m !== null ? m[1] : '<no schema_id>';
    }
    hilog.info(DOMAIN, TAG, 'diag fuzhu user schema size=%{public}d schema_id=%{public}s',
      fzText.length, fzId);
    let defText: string = '';
    try {
      defText = fs.readTextSync(buildDir + '/default.yaml');
    } catch (e) {
      defText = '';
    }
    if (defText.length === 0) {
      hilog.info(DOMAIN, TAG, 'diag build/default.yaml unreadable or empty');
    } else {
      const slIdx: number = defText.indexOf('schema_list:');
      let slText: string = '';
      if (slIdx < 0) {
        slText = '<no schema_list>';
      } else {
        slText = defText.substring(slIdx, slIdx + 200).replace(/\n/g, ' | ');
      }
      hilog.info(DOMAIN, TAG, 'diag build/default.yaml schema_list=%{public}s', slText);
    }
    // 3) rime 日志里与 fuzhu/缺失/打开失败相关的行：每类前 2 条，每条截断 160 字符
    const logDir: string = userDir + '/log';
    // 判定配置是否合并的关键字：auto-patch（是否找到 custom 补丁）、up-to-date
    // （是否因「无需更新」而直接跳过重编译）、missing input schema（方案加载失败）
    const keys: string[] = ['auto-patch', 'up-to-date', 'missing input schema', 'error opening'];
    let logNames: string[] = [];
    try {
      logNames = fs.listFileSync(logDir).filter((n: string): boolean =>
        n.indexOf('.INFO.') >= 0 || n.indexOf('.ERROR.') >= 0);
      logNames.sort();
    } catch (e) {
      logNames = [];
    }
    const newestLogs: string[] = logNames.slice(logNames.length > 3 ? logNames.length - 3 : 0);
    const texts: string[] = [];
    for (const n of newestLogs) {
      try {
        texts.push(fs.readTextSync(logDir + '/' + n));
      } catch (e) {
        // 单个日志读不到不影响其它类别
      }
    }
    if (texts.length === 0) {
      hilog.info(DOMAIN, TAG, 'diag rime log: no INFO/ERROR file under %{public}s', logDir);
      return;
    }
    for (const key of keys) {
      let shown: number = 0;
      for (const text of texts) {
        if (shown >= 2) {
          break;
        }
        for (const ln of text.split('\n')) {
          const s: string = ln.trim();
          if (s.length === 0 || s.indexOf(key) < 0) {
            continue;
          }
          hilog.info(DOMAIN, TAG, 'diag log [%{public}s] %{public}s', key,
            s.length > 160 ? s.substring(0, 160) : s);
          shown = shown + 1;
          if (shown >= 2) {
            break;
          }
        }
      }
    }
  }

  /** 生效 schema_list 里属于懒待编译的 id（部署取证用） */
  private lazyPendingIds(userDir: string): string[] {
    const out: string[] = [];
    for (const id of this.listedSchemas()) {
      if (this.isLazyPending(id, userDir)) {
        out.push(id);
      }
    }
    return out;
  }

  /** 用户目录里 `.schema.yaml` 的数量（= 用户导入过的方案数，部署取证用） */
  private countUserSchemaFiles(userDir: string): number {
    try {
      return fs.listFileSync(userDir).filter((n: string) => n.endsWith('.schema.yaml')).length;
    } catch (e) {
      return 0;
    }
  }

  private buildReady(userDir: string): boolean {
    const buildDir: string = `${userDir}/build`;
    const sizes: ((rel: string) => number) = (rel: string) => {
      try {
        return fs.statSync(`${buildDir}/${rel}`).size;
      } catch (e) {
        return 0;
      }
    };
    const schemas: string[] = this.listedSchemas();
    if (schemas.length === 0) {
      return false;
    }
    // 方案自己的韵母索引 + 它引用到的每一个词库（含反查用的 stroke）都必须有索引。
    // 只查三件套会漏掉「方案在、词库表没建」这种半成品，正是后来"没有候选"的来源。
    const dicts: string[] = [];
    for (const id of schemas) {
      // 懒待编译方案按设计没有产物，不能让它判 buildReady=false（否则永远重部署）
      if (this.isLazyPending(id, userDir)) {
        hilog.info(DOMAIN, TAG, 'buildReady skip lazy-pending %{public}s', id);
        continue;
      }
      if (sizes(`${id}.prism.bin`) < 1024) {
        hilog.info(DOMAIN, TAG, 'buildReady=false missing %{public}s.prism.bin', id);
        return false;
      }
      let text: string = '';
      try {
        text = fs.readTextSync(`${this.sharedDir}/${id}.schema.yaml`);
      } catch (e) {
        text = '';
      }
      const re: RegExp = new RegExp('dictionary:\\s*([A-Za-z0-9_]+)', 'g');
      let m: RegExpExecArray | null = re.exec(text);
      let found: boolean = false;
      while (m !== null) {
        found = true;
        if (dicts.indexOf(m[1]) < 0) {
          dicts.push(m[1]);
        }
        m = re.exec(text);
      }
      if (!found && dicts.indexOf(id) < 0) {
        dicts.push(id);
      }
    }
    for (const d of dicts) {
      for (const ext of ['.table.bin', '.prism.bin', '.reverse.bin']) {
        if (sizes(`${d}${ext}`) < 1024) {
          hilog.info(DOMAIN, TAG, 'buildReady=false missing %{public}s%{public}s', d, ext);
          return false;
        }
      }
    }
    return true;
  }

  /**
   * 等部署真正完成。
   *
   * 不能数产物文件：不同方案共用一个词库时（如 double_pinyin 与 luna_pinyin 共用
   * luna_pinyin.dict.yaml），librime 只给共用词库建一次 table.bin/reverse.bin，
   * 另一个方案只有自己的 prism.bin——按「每方案三件套」判据会永远等不到，曾卡死在 4/6。
   *
   * 现在改为读 librime 自己的完成信号：INFO 日志里的
   * `finished updating schemas: N success, M failure`，M == 0 才算部署成功。
   * 进度条用 `finished deploying unit` 的行数（分母 = schema_list 里的方案数）。
   */
  /** 扩展进程一启动就把上一次的 librime 日志尾巴打到 hilog：不用等用户敲字就能定位 */
  debugDumpStoredLog(context: common.Context): void {
    try {
      const userDir: string = prepareUserData(context);
      this.dumpLogTail(userDir, 40);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'debugDumpStoredLog failed');
    }
  }

  /** 按关键词过滤 librime 日志：找「方案为什么没加载」时只看关键行，避免刷屏 */
  /**
   * 启动自检：把「引擎自认为的状态」和「实际按键结果」一次打全。
   * 排「字母进编辑框、没有候选」时，这三行的组合能立刻区分是没加载方案、
   * 还是被 ascii_mode 吞掉、还是 processKey 本身拒绝。
   */
  selfTest(): void {
    const schema: string = schemaId();
    const ascii: boolean = getOption('ascii_mode');
    const consumedN: boolean = processKey(0x006E, 0);
    const ctxAfterN: string = getContext();
    if (consumedN) {
      processKey(0xFF1B, 0);
    }
    hilog.info(DOMAIN, TAG, 'selftest schema=%{public}s ascii=%{public}s n=%{public}s ctx=%{public}s',
      schema, String(ascii), String(consumedN), ctxAfterN);
    this.publish();
  }

  private dumpLogGrep(userDir: string, tag: string): void {
    const text: string = this.logText(userDir);
    if (text.length === 0) {
      hilog.info(DOMAIN, TAG, 'logGrep[%{public}s] empty', tag);
      return;
    }
    const lines: string[] = text.split('\n');
    let printed: number = 0;
    for (const raw of lines) {
      const ln: string = raw.trim();
      const hit: boolean = ln.indexOf(' E20') >= 0 || ln.indexOf(' W20') >= 0
        || ln.indexOf('schema') >= 0 || ln.indexOf('deploy') >= 0
        || ln.indexOf('prism') >= 0 || ln.indexOf('table.bin') >= 0
        || ln.indexOf('dictionary') >= 0 || ln.indexOf('session') >= 0
        || ln.indexOf('loading') >= 0;
      if (!hit) {
        continue;
      }
      printed++;
      if (printed > 45) {
        hilog.info(DOMAIN, TAG, 'logGrep[%{public}s] ...truncated', tag);
        return;
      }
      hilog.info(DOMAIN, TAG, 'grep[%{public}s] %{public}s', tag, ln);
    }
    hilog.info(DOMAIN, TAG, 'logGrep[%{public}s] lines=%{public}d shown=%{public}d', tag, lines.length, printed);
  }

  private dumpLogTail(userDir: string, count: number): void {
    const text: string = this.logText(userDir);
    if (text.length === 0) {
      hilog.info(DOMAIN, TAG, 'rime log empty');
      return;
    }
    const lines: string[] = text.split('\n');
    const from: number = Math.max(0, lines.length - count);
    for (let i = from; i < lines.length; i++) {
      const ln: string = lines[i].trim();
      if (ln.length > 0) {
        hilog.info(DOMAIN, TAG, 'rime| %{public}s', ln);
      }
    }
  }

  /** 从 librime INFO 日志里提取最能说明问题的一行失败原因 */
  private deployErrorText(userDir: string): string {
    const text: string = this.logText(userDir);
    if (text.length === 0) {
      return '引擎未输出日志';
    }
    const lines: string[] = text.split('\n');
    let picked: string = '';
    for (const raw of lines) {
      const ln: string = raw.trim();
      // glog 的 E 行：E20261208 09:29:43.892145 ... msg
      const isErr: boolean = ln.indexOf(' E2026') >= 0 || ln.indexOf('missing input schema') >= 0
        || ln.indexOf('error opening') >= 0 || ln.indexOf('Error loading') >= 0;
      if (!isErr) {
        continue;
      }
      const idx: number = ln.lastIndexOf('] ');
      picked = idx >= 0 ? ln.substring(idx + 2) : ln;
      break;
    }
    if (picked.length === 0) {
      return '未见错误行（可能仍在构建，详见日志）';
    }
    return picked.length > 80 ? picked.substring(0, 80) : picked;
  }

  private logText(userDir: string): string {
    const dir: string = `${userDir}/log`;
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (e) {
      return '';
    }
    const infos: string[] = [];
    for (const n of names) {
      if (n.indexOf('.INFO.') >= 0) {
        infos.push(n);
      }
    }
    if (infos.length === 0) {
      return '';
    }
    infos.sort();
    try {
      return fs.readTextSync(`${dir}/${infos[infos.length - 1]}`);
    } catch (e) {
      return '';
    }
  }

  /**
   * 从 librime 自己的日志里取「最后一条 ERROR」。
   *
   * 真机实测（1.18.0）：日志不落在 `<userDir>/log`，而是落在应用缓存目录
   * （`rime.hmrime.<日期>.<pid>.INFO.log`）。部署失败时 `deployEngine()` 只回一个 false，
   * 原因全在这一行里，必须读出来给用户看，否则永远只知道"部署失败"。
   */
  private rimeErrorTail(userDir: string): string {
    const dirs: string[] = [];
    const cache: string = this.ctx !== undefined ? this.ctx.cacheDir : '';
    if (cache.length > 0) {
      dirs.push(cache);
    }
    dirs.push(`${userDir}/log`);
    let best: string = '';
    let bestTime: number = -1;
    for (const dir of dirs) {
      let names: string[] = [];
      try {
        names = fs.listFileSync(dir);
      } catch (e) {
        continue;
      }
      for (const n of names) {
        if (n.indexOf('.log') < 0 || n.indexOf('INFO') < 0) {
          continue;
        }
        const full: string = `${dir}/${n}`;
        try {
          const st = fs.statSync(full);
          if (st.mtime > bestTime) {
            bestTime = st.mtime;
            best = full;
          }
        } catch (e) {
          // 跳过不可读的日志
        }
      }
    }
    if (best.length === 0) {
      return '';
    }
    let text: string = '';
    try {
      text = fs.readTextSync(best);
    } catch (e) {
      return '';
    }
    const lines: string[] = text.split('\n');
    for (let i = lines.length - 1; i >= 0; i--) {
      const line: string = lines[i];
      if (line.indexOf('E ') >= 0 || line.indexOf('ERROR') >= 0 || line.indexOf('error') >= 0) {
        const cut: number = line.indexOf(': ', line.indexOf('.log') > 0 ? 0 : 0);
        const body: string = cut > 0 ? line.substring(cut + 2) : line;
        const trimmed: string = body.length > 140 ? body.substring(0, 140) : body;
        hilog.info(DOMAIN, TAG, 'rime error tail: %{public}s', trimmed);
        return trimmed;
      }
    }
    return '';
  }

  // ---- 部署失败取证 ----
  // 目标：下一次部署再失败时，能直接拿到 librime 自己的日志，而不是只能从我们打的行里猜。
  // 全部落在 <userDir>/diag/deploy-<yyyyMMdd-HHmmss>.log（ASCII 名），只留最近 5 份。

  /** 两位补零（自己写，避免为了一个时间戳引依赖） */
  private p2(n: number): string {
    return n < 10 ? '0' + n : String(n);
  }

  /** 部署取证的目录名：userDir 由 prepareUserData 解析，这里不写死沙箱路径 */
  private deployDiagDir(userDir: string): string {
    return `${userDir}/diag`;
  }

  /** librime 日志可能落的两处：扩展 cacheDir（librime 默认）与 <userDir>/log（我们传的 logDir） */
  private rimeLogDirs(userDir: string): string[] {
    const dirs: string[] = [];
    const cache: string = this.ctx !== undefined ? this.ctx.cacheDir : '';
    if (cache.length > 0) {
      dirs.push(cache);
    }
    dirs.push(`${userDir}/log`);
    return dirs;
  }

  /** 最近被写过的 librime 日志；INFO 优先（WARNING 只有寥寥几行，失败原因在 INFO 里）。找不到返回 '' */
  private newestRimeLog(userDir: string): string {
    const dirs: string[] = this.rimeLogDirs(userDir);
    let best: string = '';
    let bestMark: number = -1;
    for (const dir of dirs) {
      let names: string[] = [];
      try {
        names = fs.listFileSync(dir);
      } catch (e) {
        continue;
      }
      for (const n of names) {
        if (n.indexOf('.log') < 0) {
          continue;
        }
        const full: string = `${dir}/${n}`;
        try {
          const st = fs.statSync(full);
          // INFO 加一个固定加成：同一时刻下优先选它，而不是按名字猜
          const mark: number = st.mtime + (n.indexOf('.INFO.') >= 0 ? 1e12 : 0);
          if (mark > bestMark) {
            bestMark = mark;
            best = full;
          }
        } catch (e) {
          // 跳过不可读的日志
        }
      }
    }
    return best;
  }

  /** 只保留最近 keep 份 deploy-*.log（文件名里就是时间戳，字典序即时间序） */
  private pruneDeployDiag(userDir: string, keep: number): void {
    const dir: string = this.deployDiagDir(userDir);
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (e) {
      return;
    }
    const logs: string[] = [];
    for (const n of names) {
      if (n.indexOf('deploy-') === 0 && n.endsWith('.log')) {
        logs.push(n);
      }
    }
    logs.sort();
    const extra: number = logs.length - keep;
    for (let i = 0; i < extra; i++) {
      try {
        fs.unlinkSync(`${dir}/${logs[i]}`);
      } catch (e) {
        // 删不掉不影响取证
      }
    }
  }

  /**
   * 失败取证：把最近一次部署期间的 librime 日志拷成 <userDir>/diag/deploy-<ts>.log。
   * 返回落盘路径，'' 表示没有可用日志（此时只 hilog 说明，不影响部署失败的处理）。
   */
  private saveDeployDiag(userDir: string, reason: string): string {
    const source: string = this.newestRimeLog(userDir);
    if (source.length === 0) {
      hilog.warn(DOMAIN, TAG, 'deploy diag skipped: no rime log under %{public}s',
        this.rimeLogDirs(userDir).join(','));
      return '';
    }
    const dir: string = this.deployDiagDir(userDir);
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'deploy diag skipped: mkdir failed');
      return '';
    }
    let text: string = '';
    try {
      text = fs.readTextSync(source);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'deploy diag skipped: read %{public}s failed', source);
      return '';
    }
    // 只留尾部 2MB：INFO 日志可能好几 MB，整份搬进沙箱没必要，失败现场在末尾
    const cap: number = 2 * 1024 * 1024;
    if (text.length > cap) {
      text = text.substring(text.length - cap);
    }
    const d: Date = new Date();
    const ts: string = `${d.getFullYear()}${this.p2(d.getMonth() + 1)}${this.p2(d.getDate())}` +
      `-${this.p2(d.getHours())}${this.p2(d.getMinutes())}${this.p2(d.getSeconds())}`;
    const dest: string = `${dir}/deploy-${ts}.log`;
    const header: string = `# deploy diag ${ts}\n# reason: ${reason}\n# source: ${source}\n# size: ${text.length}\n`;
    try {
      const f = fs.openSync(dest, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      // fs.writeSync 收 string/ArrayBuffer（HarmonyOS 不接受 Uint8Array）
      fs.writeSync(f.fd, header + text);
      fs.closeSync(f.fd);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'deploy diag skipped: write failed');
      return '';
    }
    hilog.info(DOMAIN, TAG, 'deploy diag saved: %{public}s size=%{public}d', dest, this.fileSize(dest));
    // 失败标记：成功后据此打 "previous failure cleared"
    try {
      const m = fs.openSync(`${dir}/last-failure`,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      fs.writeSync(m.fd, `${ts} ${reason}`);
      fs.closeSync(m.fd);
    } catch (e) {
      // 标记写不上只影响"已恢复"提示，不影响取证
    }
    this.pruneDeployDiag(userDir, 5);
    return dest;
  }

  /** 部署成功：若有失败标记就说明已恢复并清掉；顺手裁到最近 5 份 */
  private clearDeployDiag(userDir: string): void {
    const dir: string = this.deployDiagDir(userDir);
    let marked: boolean = false;
    try {
      marked = fs.accessSync(`${dir}/last-failure`);
    } catch (e) {
      marked = false;
    }
    if (marked) {
      hilog.info(DOMAIN, TAG, 'deploy diag: previous failure cleared');
      try {
        fs.unlinkSync(`${dir}/last-failure`);
      } catch (e) {
        // 删不掉就留着，下次成功还会再报一次
      }
    }
    this.pruneDeployDiag(userDir, 5);
  }

  /** 解析 default.custom.yaml 里 patch 过的 schema_list（部署进度的分母） */
  private listedSchemas(): string[] {
    // 走与 ensureSchemaListed / RimeConfigWriter 同一份解析（Settings.schemaIdsInUserPatch）：
    // 用户补丁里写了 schema_list 就以落盘文本为准（含导入方案），没写才回落到 shared 清单。
    // 两套解析各算各的，正是 2026-12-15「登记成功、部署却按 2 项算」的隐患来源。
    let userText: string = '';
    try {
      userText = fs.readTextSync(this.userDefaultCustom());
    } catch (e) {
      userText = '';
    }
    if (/(^|\n)[ \t]*schema_list:/.test(userText)) {
      const fromUser: string[] = schemaIdsInUserPatch(userText);
      if (fromUser.length > 0) {
        return fromUser;
      }
    }
    const ids: string[] = [];
    const patch: string = this.effectiveSchemaListText();
    const re: RegExp = new RegExp('-\\s*(?:\\{\\s*)?schema:\\s*([A-Za-z0-9_]+)', 'g');
    let m: RegExpExecArray | null = re.exec(patch);
    while (m !== null) {
      ids.push(m[1]);
      m = re.exec(patch);
    }
    return ids;
  }

  // ------------------------------------------------ 诊断：耗时与失败兜底

  private recordLatency(ms: number): void {
    this.latencies.push(ms);
    if (this.latencies.length > 200) {
      this.latencies.shift();
    }
    if (this.latencies.length % 50 === 0) {
      this.logLatency();
    }
  }

  /** P50 / P95 / max，够判断手感是否退化 */
  logLatency(): void {
    const n: number = this.latencies.length;
    if (n === 0) {
      return;
    }
    const sorted: number[] = this.latencies.slice().sort((a: number, b: number) => a - b);
    const p50: number = sorted[Math.floor(n * 0.5)];
    const p95: number = sorted[Math.min(n - 1, Math.floor(n * 0.95))];
    const max: number = sorted[n - 1];
    hilog.info(DOMAIN, TAG, 'key latency n=%{public}d p50=%{public}dms p95=%{public}dms max=%{public}dms',
      n, p50, p95, max);
  }

  /** 首字延迟：inputStart → 第一次出现候选 */
  latencySummary(): string {
    if (this.latencies.length === 0) {
      return '';
    }
    const sorted: number[] = this.latencies.slice().sort((a: number, b: number) => a - b);
    return `P50 ${sorted[Math.floor(sorted.length * 0.5)]}ms / P95 `
      + `${sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * 0.95))]}ms`;
  }

  errorMessage(): string {
    return this.errorText;
  }

  setRetrySink(sink: () => void): void {
    this.retrySink = sink;
  }

  /** 面板点「重试」时调用：清掉失败状态，重新准备环境 */
  retry(context: common.Context): void {
    hilog.info(DOMAIN, TAG, 'retry requested');
    this.errorText = '';
    panelStorage.setOrCreate<string>(KEY_ERROR, '');
    this.ready = false;
    this.initializing = undefined;
    // 重试必须真的重部署一次：若上次失败后 build 已回滚，指纹和 .deployed 戳可能
    // 又对上了，deployIfChanged 会直接跳过，用户点「重试」看起来什么都没发生。
    try {
      fs.unlinkSync(prepareUserData(context) + '/.deployed');
    } catch (e) {
      // 没有戳更好：本来就会部署
    }
    initPanelState();
    this.ensureReady(context)
      .then((ok: boolean) => {
        // ok 只表示「引擎起来了」（部署失败时引擎会回滚到上次可用 build，照样能用），
        // 不能直接当部署结论。必须再并上「产物是否真的齐」，否则就出现本轮 P0 的
        // `ok=true err=方案未部署成功` 自相矛盾行 —— 用户点完重试也看不出到底生效没有。
        const userDir: string = this.userRimeDir();
        const artifacts: boolean = this.compiledSchemasPresent(userDir) &&
          this.deployArtifactGaps(userDir).length === 0;
        const settled: boolean = ok && this.errorText.length === 0 && artifacts;
        hilog.info(DOMAIN, TAG, 'retry done ok=%{public}s err=%{public}s artifacts=%{public}s',
          String(settled), this.errorText, String(artifacts));
      })
      .catch((e: Error) => {
        hilog.error(DOMAIN, TAG, 'retry failed: %{public}s', e.message);
      });
  }

  /** 触发面板上的重试（面板拿到的是 sink，不持有 Context） */
  requestRetry(): void {
    const sink = this.retrySink;
    if (sink !== undefined) {
      sink();
    }
  }

  /**
   * 清空用户学习数据（用户词典 + 部署缓存），然后重新部署。
   * librime 的 LevelDB 用户词典没有导出接口，能做到的是「重置」，
   * 想备份就直接拷 rime-user 目录。
   */
  async resetUserData(context: common.Context): Promise<boolean> {
    const userDir: string = prepareUserData(context);
    hilog.info(DOMAIN, TAG, 'reset user data at %{public}s', userDir);
    this.removeTree(userDir + '/build');
    this.removeTree(userDir + '/userdb');
    this.removeTree(userDir + '/luna_pinyin.userdb');
    try {
      const names: string[] = fs.listFileSync(userDir);
      for (let i = 0; i < names.length; i++) {
        if (names[i].endsWith('.userdb') || names[i].endsWith('.userdb.txt')) {
          const target: string = userDir + '/' + names[i];
          if (fs.statSync(target).isDirectory()) {
            this.removeTree(target);
          } else {
            fs.unlinkSync(target);
          }
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'scan userDataDir failed');
    }
    this.writeMarker(userDir);
    const ok: boolean = await this.runDeploy(userDir);
    hilog.info(DOMAIN, TAG, 'reset redeploy=%{public}s', String(ok));
    this.publish();
    return ok;
  }

  /**
   * 彻底重置：删掉用户目录与共享数据目录，回到「刚装好」的状态。
   * 部署反复失败、或方案数据换了版本时，这是唯一可靠的自救入口。
   */
  async resetAllData(context: common.Context): Promise<boolean> {
    const userDir: string = prepareUserData(context);
    const sharedDir: string = prepareRimeData(context);
    hilog.info(DOMAIN, TAG, 'reset all: user=%{public}s shared=%{public}s', userDir, sharedDir);
    this.ready = false;
    this.initializing = undefined;
    this.removeTree(userDir);
    this.removeTree(sharedDir);
    this.sharedDir = '';
    return await this.ensureReady(context);
  }

  // ------------------------------------------------ 崩溃自恢复

  private markerPath(userDir: string): string {
    return `${userDir}/.session`;
  }

  /** 上次残留的 marker 说明没走正常销毁流程 */
  private detectCrash(userDir: string): boolean {
    try {
      return fs.accessSync(this.markerPath(userDir));
    } catch (e) {
      return false;
    }
  }

  private writeMarker(userDir: string): void {
    try {
      const file = fs.openSync(this.markerPath(userDir), fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(file.fd, `${Date.now()}`);
      fs.closeSync(file);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'write marker failed');
    }
  }

  /** 正常退出时清掉 marker；下次启动就不会误判为崩溃 */
  markSessionEnd(userDir: string): void {
    try {
      fs.unlinkSync(this.markerPath(userDir));
      hilog.info(DOMAIN, TAG, 'session marker cleared');
    } catch (e) {
      // 文件不在就是已经清过了
    }
  }

  /** 递归删除（只用于清 build 索引缓存） */
  private removeTree(path: string): void {
    try {
      if (!fs.accessSync(path)) {
        return;
      }
      const names: string[] = fs.listFileSync(path);
      for (let i = 0; i < names.length; i++) {
        const child: string = `${path}/${names[i]}`;
        try {
          if (fs.statSync(child).isDirectory()) {
            this.removeTree(child);
          } else {
            fs.unlinkSync(child);
          }
        } catch (e) {
          // 单个文件删不掉不影响整体
        }
      }
      fs.rmdirSync(path);
      hilog.info(DOMAIN, TAG, 'removed %{public}s', path);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'removeTree failed: %{public}s', path);
    }
  }

  /** 面板点击回调：index 是**引擎本页内偏移**（面板不关心全局页码），直接就是候选序号 */
  selectFromPanel(index: number): void {
    if (!this.ready) {
      return;
    }
    const ctx: RimeContextView = this.context();
    const count: number = Math.min(ctx.candidates.length, this.candidateLimit);
    if (index >= 0 && index < count) {
      this.selectAt(index);
    }
  }

  clear(): void {
    if (this.ready) {
      clearComposition();
      this.publish();
    }
  }

  /** 当前组合串长度（供按键分支判断“是否在组合态”打日志用） */
  preeditLength(): number {
    return this.context().preedit.length;
  }

  context(): RimeContextView {
    const empty: RimeContextView = {
      preedit: '', cursor: 0, selectKeys: '', highlighted: 0,
      page: 0, isLastPage: true, candidates: []
    };
    if (!this.ready) {
      return empty;
    }
    try {
      const raw: string = getContext();
      return JSON.parse(raw) as RimeContextView;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'getContext parse failed: %{public}s', (e as Error).message);
      return empty;
    }
  }

  /** 当前组合串（librime get_input；未就绪为空串） */
  input(): string {
    if (!this.ready) {
      return '';
    }
    try {
      return nativeExtras().getInput();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'getInput failed: %{public}s', (e as Error).message);
      return '';
    }
  }

  /** 当前光标位置（字节偏移；未就绪为 0） */
  caretPos(): number {
    if (!this.ready) {
      return 0;
    }
    try {
      return nativeExtras().getCaretPos();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'getCaretPos failed: %{public}s', (e as Error).message);
      return 0;
    }
  }

  /** 设置光标位置（字节偏移），面板点字符时用 */
  setCaretPos(pos: number): boolean {
    if (!this.ready || pos < 0) {
      return false;
    }
    try {
      const ok: boolean = nativeExtras().setCaretPos(pos);
      if (ok) {
        this.publish();
      }
      return ok;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setCaretPos failed: %{public}s', (e as Error).message);
      return false;
    }
  }

  /** 直接设置组合串（高级接口；面板点击分段暂未使用） */
  setInput(text: string): boolean {
    if (!this.ready) {
      return false;
    }
    try {
      const ok: boolean = nativeExtras().setInput(text);
      if (ok) {
        this.publish();
      }
      return ok;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'setInput failed: %{public}s', (e as Error).message);
      return false;
    }
  }

  /** 有上屏文本就直接交给宿主编辑框 */
  flushCommit(): string {
    if (!this.ready) {
      return '';
    }
    const commit: string = getCommit();
    if (commit.length > 0) {
      hilog.info(DOMAIN, TAG, 'commit len=%{public}d', commit.length);
      const sink = this.commitSink;
      if (sink !== undefined) {
        sink(commit);
      }
    }
    return commit;
  }

  /** 编辑框要求直通英文（URI/邮箱类字段）：只在本会话内改 ascii_mode，不写进设置 */
  setFieldAscii(on: boolean): void {
    this.fieldAscii = on;
    if (!this.ready) {
      return;
    }
    setOption('ascii_mode', on);
    this.publish();
  }

  /** 把 preedit / 候选广播给面板页 */
  /** 中英切换：librime 的 ascii_mode */
  toggleAscii(): boolean {
    if (!this.ready) {
      return false;
    }
    const next: boolean = !getOption('ascii_mode');
    setOption('ascii_mode', next);
    hilog.info(DOMAIN, TAG, 'ascii_mode=%{public}s', String(next));
    this.persistModes();
    this.publish();
    return next;
  }

  isAscii(): boolean {
    return this.ready ? getOption('ascii_mode') : false;
  }

  /** 用户词学习是否开启（librime user_dict 选项） */
  isLearnEnabled(): boolean {
    return this.ready ? getOption('user_dict') : true;
  }

  /**
   * 简/繁：官方方案里两个名字都在用 ——
   *   luna_pinyin.schema.yaml 的 simplifier: option_name: zh_hans
   *   double_pinyin.schema.yaml 的 switches: - name: simplification
   * 所以两个都设；读取时任一为真即视为简体，切方案后界面标签才不会被“复位”。
   */
  private setSimplified(value: boolean): void {
    setOption('zh_hans', value);
    setOption('simplification', value);
  }

  toggleSimplified(): boolean {
    if (!this.ready) {
      return false;
    }
    const next: boolean = !this.isSimplified();
    this.setSimplified(next);
    hilog.info(DOMAIN, TAG, 'simplified=%{public}s', String(next));
    this.persistModes();
    this.publish();
    return next;
  }

  isSimplified(): boolean {
    if (!this.ready) {
      return true;
    }
    return getOption('zh_hans') || getOption('simplification');
  }

  /** 中文/英文标点：ascii_punct=false 即中文标点 */
  togglePunct(): boolean {
    if (!this.ready) {
      return false;
    }
    const next: boolean = !getOption('ascii_punct');
    setOption('ascii_punct', next);
    hilog.info(DOMAIN, TAG, 'ascii_punct=%{public}s', String(next));
    this.persistModes();
    this.publish();
    return next;
  }

  isChinesePunct(): boolean {
    return this.ready ? !getOption('ascii_punct') : true;
  }

  /**
   * 输入态持久化：中/英、简/繁、中文标点这三个是会话内选项（librime 不落盘），
   * 由我们自己存进设置文件，下次启动/重新部署后按存下来的值恢复。
   */
  private persistModes(): void {
    const ctx = this.appContext;
    if (ctx === undefined) {
      return;
    }
    const cur: RimeSettings = currentSettings();
    const next: RimeSettings = {
      candidateLimit: cur.candidateLimit,
      fontSize: cur.fontSize,
      darkMode: cur.darkMode,
      showComment: cur.showComment,
      ascii: this.isAscii(),
      simplified: this.isSimplified(),
      punct: this.isChinesePunct(),
      learn: cur.learn,
      schema: currentSettings().schema,
      skin: currentSettings().skin,
      layout: cur.layout
    };
    saveSettings(ctx, next);
  }

  /** 当前生效的方案 id */
  currentSchema(): string {
    return currentSettings().schema;
  }

  /** 当前方案的显示名 */
  currentSchemaLabel(): string {
    const id: string = this.currentSchema();
    for (const it of SCHEMAS) {
      if (it.id === id) {
        return it.label;
      }
    }
    return '全拼';
  }

  /** 切换输入方案：立即生效并写入设置（下次启动自动恢复） */
  applySchema(id: string, context?: common.Context): boolean {
    if (!this.ready) {
      return false;
    }
    const ok: boolean = selectSchema(id);
    hilog.info(DOMAIN, TAG, 'select schema %{public}s => %{public}s', id, String(ok));
    if (!ok) {
      return false;
    }
    const ctx: common.Context | undefined = context;
    if (ctx !== undefined) {
      const cur: RimeSettings = currentSettings();
      const next: RimeSettings = {
        candidateLimit: cur.candidateLimit, fontSize: cur.fontSize, darkMode: cur.darkMode,
        showComment: cur.showComment, ascii: cur.ascii, simplified: cur.simplified,
        punct: cur.punct, learn: cur.learn, schema: id, skin: cur.skin, layout: cur.layout
      };
      saveSettings(ctx, next);
      setActiveSchema(ctx, id);
    }
    this.publish();
    return true;
  }

  /** 在方案列表里循环切换（面板「方案」行用） */
  cycleSchema(context: common.Context): string {
    const cur: string = this.currentSchema();
    let idx: number = 0;
    for (let i = 0; i < SCHEMAS.length; i++) {
      if (SCHEMAS[i].id === cur) {
        idx = i;
        break;
      }
    }
    const next: SchemaInfo = SCHEMAS[(idx + 1) % SCHEMAS.length];
    const ok: boolean = this.applySchema(next.id, context);
    return ok ? next.label : this.currentSchemaLabel();
  }
  private async applySavedModes(): Promise<void> {
    const s: RimeSettings = currentSettings();
    this.candidateLimit = s.candidateLimit;
    setOption('ascii_mode', s.ascii);
    this.setSimplified(s.simplified);
    setOption('ascii_punct', !s.punct);
    // 全角/半角以应用设置为准（librime user.yaml 的 save_options 也会记，但多进程下
    // 设置页写入的值才是唯一的真相）
    setOption('full_shape', s.fullShape === true);
    // 学习开关也是引擎侧选项，必须在这个进程设
    if (getOption('user_dict') !== s.learn) {
      setOption('user_dict', s.learn);
      hilog.info(DOMAIN, TAG, 'learn => %{public}s', String(s.learn));
    }
    const ctx: common.Context | undefined = this.appCtx;
    // 引擎运行态优先级：create_session 恢复的是 librime user.yaml 的
    // previously_selected_schema（用户真正在用的方案）。但「引擎优先」只在设置文件里的
    // 方案**没编译出来**时成立——那是设置页写了个编不出来的方案（cangjie5），每次开会话
    // 都去白编；若设置文件里是已编译好的新方案（用户在设置页选魔然后 IME 冷启动），
    // 应当落到下面 restoreSchema 切过去，而不是被 user.yaml 的旧值顶回。
    const live: string = schemaId();
    const liveValid: boolean = live.length > 0 && live !== '.default';
    const settingsBuilt: boolean = s.schema.length > 0 &&
      this.schemaArtifactPresent(this.userRimeDir(), s.schema);
    if (liveValid && live !== s.schema && !settingsBuilt) {
      if (ctx !== undefined && persistWantedSchema(ctx, live)) {
        setActiveSchema(ctx, live);
      }
      hilog.info(DOMAIN, TAG, 'schema: engine %{public}s wins over settings %{public}s', live, s.schema);
    } else {
      // 引擎没有有效方案（首装/被清空）：才按设置文件恢复/懒编译
      const pending: string = ctx === undefined ? '' : pendingLazySchema(ctx);
      if (pending.length > 0) {
        // 先把「用户想要的方案」落进设置缓存/文件，再排队部署：
        // deployLazySchema() 只在 currentSettings().schema === id 时才 select，不补这一步会永远 "not switching"。
        const saved: boolean = ctx === undefined ? false : persistWantedSchema(ctx, pending);
        if (!saved) {
          hilog.warn(DOMAIN, TAG, 'restore schema %{public}s pending lazy, settings persist failed', pending);
        }
        hilog.info(DOMAIN, TAG, 'restore schema %{public}s pending lazy', pending);
        this.scheduleLazySchemaDeploy(pending, this.userRimeDir());
      } else if (s.schema.length > 0 && s.schema !== 'luna_pinyin') {
        // 恢复方案要等部署真正落地：判据、重试与失败可见化都在 restoreSchema 里
        await this.restoreSchema(s.schema);
      }
    }
    if (ctx !== undefined) {
      try {
        hilog.info(DOMAIN, TAG, 'mode root: %{public}s', rimeRootDiagnostics(ctx));
      } catch (e) {
        // 诊断失败不影响流程
      }
    }
    hilog.info(DOMAIN, TAG, 'restore modes ascii=%{public}s zh_hans=%{public}s punct=%{public}s schema=%{public}s engine=%{public}s',
      String(s.ascii), String(s.simplified), String(s.punct), s.schema, schemaId());
    // 引擎起不来的真实原因只能在 librime 自己的日志里，这里把第一条错误吐到 hilog
    try {
      this.dumpLogTail(prepareUserData(this.appCtx as common.Context), 30);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'dump rime log failed');
    }
  }

  /**
   * 引擎运行态 schemaId() 是「当前方案」的权威。当它与设置文件里的 hmrime/schema
   * 不一致（典型：用户用 Rime 自带的 Ctrl+` 切换方案，写的是 librime 的 user.yaml，
   * 我们的设置文件没动），把引擎值回写设置文件 + 注册表 + 广播快照，让设置页显示
   * 与引擎实际生效保持一致。懒编译在跑时跳过：那几十秒里引擎还停在旧方案，回写会
   * 把用户刚选的待编译方案抹掉。
   */
  private syncSchemaFromEngine(ctx: common.Context | undefined): void {
    if (!this.ready || ctx === undefined) {
      return;
    }
    const live: string = schemaId();
    if (live.length === 0 || live === '.default') {
      return;
    }
    // 注册表 active 一律对齐「引擎实际在用的方案」——这样设置页的「当前」不会再卡在
    // 一个已点选但没编译成功的方案上（那种情况引擎其实还是旧方案）。
    if (live !== this.lastSyncedActive) {
      this.lastSyncedActive = live;
      setActiveSchema(ctx, live);
    }
    // 懒编译在跑：引擎还停在旧方案，此时不要把设置文件里的「待编译目标」回写成旧方案。
    if (this.lazySchemaDeploying) {
      return;
    }
    const cur: string = currentSettings().schema;
    if (live === cur) {
      return;
    }
    if (persistWantedSchema(ctx, live)) {
      hilog.info(DOMAIN, TAG, 'schema sync: engine %{public}s written back (settings was %{public}s)',
        live, cur);
      try {
        publishSnapshot(currentSettings());
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'schema sync snapshot failed: %{public}s', String(e));
      }
    }
  }

  /**
   * 恢复上次使用的方案（设置文件里的 hmrime/schema）。
   *
   * 旧判据两处都错了，真机表现为「设置页显示自然码、实际仍是全拼」且没有任何提示：
   *   1. 判活用 `try { fs.accessSync(src) } catch`，而 accessSync 缺文件是返回 false、
   *      并不抛（同文件 applyLiveSettings 与 EngineData.pathExists 都按 boolean 用），
   *      于是 fallback 分支永远走不到，缺失的方案照样被送去 select；
   *   2. 判据看的是「源 yaml 在 rime-shared」，可真正决定能不能加载的是部署产物
   *      `build/<id>.schema.yaml`——只拷了 rawfile 没跑过部署时源文件在、产物不在。
   * 另外 select_schema 只是「登记请求」，引擎可能到下一次 update 才换方案，旧代码
   * 只看返回值、不回读 schemaId()，失败就被静默吞掉。这里三件事一起补上。
   */
  private async restoreSchema(id: string): Promise<void> {
    const userDir: string = this.userRimeDir();
    // 兜底再判一次：applySavedModes 已经按「文本里的 hmrime/schema」拦过 pending，
    // 这里按传入 id 再判，防止设置缓存与文件瞬时不一致时把待懒编译的方案送去 select。
    const ctxPending: common.Context | undefined = this.appCtx;
    const pendingId: string = ctxPending === undefined ? '' : pendingLazySchema(ctxPending);
    if (pendingId.length > 0 && pendingId === id) {
      const saved: boolean = ctxPending === undefined ? false : persistWantedSchema(ctxPending, id);
      if (!saved) {
        hilog.warn(DOMAIN, TAG, 'restore schema %{public}s pending lazy, settings persist failed', id);
      }
      hilog.info(DOMAIN, TAG, 'restore schema %{public}s pending lazy', id);
      this.scheduleLazySchemaDeploy(id, userDir);
      return;
    }
    const compiled: string = `${userDir}/build/${id}.schema.yaml`;
    let exists: boolean = false;
    try {
      exists = fs.accessSync(compiled);
    } catch (e) {
      exists = false;
    }
    const size: number = exists ? this.fileSize(compiled) : 0;
    if (!exists || size < 32) {
      hilog.warn(DOMAIN, TAG, 'schema %{public}s not deployed (%{public}s exists=%{public}s size=%{public}d)',
        id, compiled, String(exists), size);
      if (this.schemaSourcePresent(id, userDir)) {
        // 源方案在、编译产物没出来。旧代码只作废戳 + 报「请点重试」，但方案要是压根
        // 没进 schema_list，librime 永远不会编译它 —— 重试一百次还是这条路径（本轮 P0）。
        // 所以先补登记：登记成功就现场部署一次再切；登记失败仍走原来的失败上报。
        this.dropDeployStamp(userDir);
        const listed: string[] = this.listedSchemas();
        if (shouldAutoRegister(id, listed, true) && this.registerSchemaIntoList(id, userDir)) {
          hilog.info(DOMAIN, TAG, 'restore schema %{public}s auto-registered, deploy once', id);
          this.scheduleLazySchemaDeploy(id, userDir);
          return;
        }
        // 源方案在、编译产物没出来：这是「部署假成功」。不改设置（改成 luna_pinyin
        // 用户就永远回不去自然码了），只作废部署戳让下一次启动/重试真的重部署一次，
        // 并把原因推到面板的「重试」入口（KEY_ERROR）。
        this.deployFailed(userDir,
          `方案「${this.schemaLabelOf(id)}」未部署成功，请点重试`, false);
      } else {
        // 源方案根本不在包里（用户删过、或导入的方案被清掉）：照旧降级到全拼并持久化，
        // 否则 select_schema 会「成功」但引擎没有可用词典——processKey 全部 not
        // consumed、候选条空白（真机踩过）。
        hilog.warn(DOMAIN, TAG, 'schema %{public}s missing, fallback to luna_pinyin', id);
        hilog.warn(DOMAIN, TAG, 'restore schema %{public}s restored-fallback luna_pinyin (no source, no rawfile)',
          id);
        const s: RimeSettings = currentSettings();
        const fixed: RimeSettings = {
          candidateLimit: s.candidateLimit,
          fontSize: s.fontSize,
          darkMode: s.darkMode,
          showComment: s.showComment,
          schema: 'luna_pinyin',
          skin: s.skin,
          layout: s.layout,
          ascii: s.ascii,
          simplified: s.simplified,
          punct: s.punct,
          learn: s.learn
        };
        const c: common.Context | undefined = this.appCtx;
        if (c) {
          saveSettings(c, fixed);
        }
      }
      return;
    }
    await this.switchSchema(id, userDir);
  }

  /** 切换方案并回读 schemaId() 校验：最多重试 2 次、间隔 200ms，仍不一致就报错+重部署 */
  private async switchSchema(id: string, userDir: string): Promise<void> {
    let switched: boolean = selectSchema(id);
    let now: string = schemaId();
    for (let attempt = 0; attempt < 2 && now !== id; attempt++) {
      hilog.info(DOMAIN, TAG, 'restore schema %{public}s not switched yet (engine %{public}s), retry %{public}d',
        id, now, attempt + 1);
      await this.sleep(200);
      switched = selectSchema(id);
      now = schemaId();
    }
    if (now === id) {
      hilog.info(DOMAIN, TAG, 'restore schema %{public}s => %{public}s (engine now %{public}s)',
        id, String(switched), now);
      if (this.appCtx !== undefined) {
        setActiveSchema(this.appCtx, id);
      }
      return;
    }
    hilog.error(DOMAIN, TAG, 'restore schema %{public}s FAILED, engine still %{public}s',
      id, now);
    // 失败必须可见：面板按 KEY_ERROR 非空显示「重试」，清掉就等于把唯一的恢复入口藏起来。
    this.reportSchemaSwitchFailure(id, now, userDir);
  }

  /**
   * 方案没切过去：作废部署戳 + 把原因推到面板的「重试」入口，绝不静默。
   *
   * 作废戳是必须的：否则用户点「重试」时 deployIfChanged 会按指纹判成「无变化」直接
   * 跳过，界面看起来什么都没发生（真机踩过）。改设置页那条路径（applyLiveSettings）
   * 与启动恢复共用这一个出口。
   *
   * 文案要短：面板（Panel.ets candidateView）里错误是单行 maxLines(1) + 省略号，
   * 长的「引擎仍在 X」放 hilog，界面只留「哪个方案 + 请点重试」。
   */
  private reportSchemaSwitchFailure(id: string, engineNow: string, userDir: string): void {
    this.dropDeployStamp(userDir);
    this.deployFailed(userDir, `方案「${this.schemaLabelOf(id)}」未生效，请点重试`, false);
    hilog.warn(DOMAIN, TAG, 'schema switch failed: want=%{public}s engine=%{public}s',
      id, engineNow);
  }

  /** build 里有该方案的编译产物吗：librime 只给 schema_list 里的方案生成 build/<id>.schema.yaml */
  private schemaArtifactPresent(userDir: string, id: string): boolean {
    if (id.length === 0) {
      return false;
    }
    try {
      return fs.statSync(`${userDir}/build/${id}.schema.yaml`).size > 32;
    } catch (e) {
      return false;
    }
  }

  /**
   * 懒编译方案（笔画 stroke）：登记 schema_list + 作废部署戳 + 现场部署一次，成功再切。
   *
   * 背景与现状（2026-12-15 13:20 更正）：A2 曾把 stroke.table.bin/stroke.prism.bin（7.68MB）
   * 从包里摘掉，理由是「笔画不在默认 schema_list 里，librime 不会编译它」——**这个假设是错的**：
   * luna_pinyin / double_pinyin / double_pinyin_fuzhu 三个方案都写了 `dependencies: - stroke`
   * （reverse_lookup 借 stroke 词典反查笔画），librime 的 workspace_update 会连带编译依赖
   * （third_party/src/librime-1.17.0/src/rime/lever/deployment_tasks.cc:236-245），真机首装
   * 因此从 13s 变成 64.8s。结论：两张表随包（见 EngineData.PREBUILD_FILES）。
   *
   * 这条路径仍保留：它兜住「包的 build/ 里没有该方案产物」的其它情形（例如方案随包但
   * 用户 build 被清、或将来真按方案拆分 shared 目录），对已编好的 stroke 只是登记 + 一次
   * 空部署（deployIfChanged 会因指纹未变直接跳过），不会重复编表。
   */
  private scheduleLazySchemaDeploy(id: string, userDir: string): void {
    if (this.lazySchemaDeploying) {
      hilog.info(DOMAIN, TAG, 'lazy schema %{public}s: deploy already in flight, skip', id);
      return;
    }
    const ctx: common.Context | undefined = this.appCtx;
    if (ctx === undefined || !ensureSchemaListed(ctx, id)) {
      hilog.error(DOMAIN, TAG, 'lazy schema %{public}s: register into schema_list FAILED', id);
      this.reportSchemaSwitchFailure(id, schemaId(), userDir);
      return;
    }
    this.lazySchemaDeploying = true;
    this.lazyDeployTarget = id;
    hilog.info(DOMAIN, TAG,
      'lazy schema %{public}s: registered into schema_list, compiling once (build artifact missing)', id);
    this.dropDeployStamp(userDir);
    void this.deployLazySchema(id, userDir, Date.now());
  }

  /** 现场部署一次并真的切过去；失败作废戳 + 面板「重试」，不静默 */
  private async deployLazySchema(id: string, userDir: string, started: number): Promise<void> {
    try {
      const ok: boolean = await this.deployIfChanged(userDir);
      const compiled: boolean = this.schemaArtifactPresent(userDir, id);
      if (!ok || !compiled) {
        hilog.warn(DOMAIN, TAG,
          'lazy schema %{public}s deploy incomplete ok=%{public}s compiled=%{public}s ms=%{public}d',
          id, String(ok), String(compiled), Date.now() - started);
        // 用户可能已经改回别的方案：那就别把「重试」糊到他脸上
        if (currentSettings().schema === id) {
          this.reportSchemaSwitchFailure(id, schemaId(), userDir);
        }
        return;
      }
      // 部署这十几秒里用户可能又选了别的方案：只在设置仍指向它时才真正切
      const want: string = currentSettings().schema;
      if (want !== id) {
        hilog.info(DOMAIN, TAG, 'lazy schema %{public}s compiled ms=%{public}d but settings now %{public}s, not switching',
          id, Date.now() - started, want);
        return;
      }
      await this.switchSchema(id, userDir);
      const now: string = schemaId();
      if (now !== id) {
        // switchSchema 内部已经作废戳并推了「重试」，这里不重复报，也不假装成功
        hilog.warn(DOMAIN, TAG, 'lazy schema %{public}s compiled but not switched (engine %{public}s) ms=%{public}d',
          id, now, Date.now() - started);
        return;
      }
      hilog.info(DOMAIN, TAG, 'lazy schema %{public}s ready ms=%{public}d engine=%{public}s',
        id, Date.now() - started, now);
      this.publish();
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'lazy schema %{public}s deploy threw: %{public}s', id, (e as Error).message);
      this.reportSchemaSwitchFailure(id, schemaId(), userDir);
    } finally {
      this.lazySchemaDeploying = false;
      // 目标只对这一单生效：清掉之后，fuzhu 若仍没编出来，也不会被后续常规部署判成
      // 「必须存在的产物缺失」（否则每次启动都重部署 = P0 那个死循环又回来了）。
      this.lazyDeployTarget = '';
    }
  }

  private schemaLabelOf(id: string): string {
    if (id.length === 0 || id.startsWith('.')) {
      return '未知方案';
    }
    for (const it of SCHEMAS) {
      if (it.id === id) {
        return it.label;
      }
    }
    return id;
  }

  private sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => resolve(), ms);
    });
  }

  /**
   * 设置窗口（另一个进程）改了设置：这里既要改引擎选项，也要把值推给候选面板。
   * 面板读不到设置窗口的沙箱文件，只能靠面板 storage 传递。
   */
  applyLiveSettings(s: RimeSettings): boolean {
    hilog.info(DOMAIN, TAG, 'applyLive dark=%{public}s skin=%{public}s limit=%{public}d ready=%{public}s',
      s.darkMode, s.skin, s.candidateLimit, String(this.ready));
    // 2026-12-15（lead 要求）：扩展进程不一定走 initEngine，但设置广播一定到这里。
    // 显式解析一次根，保证「rime root: …」取证行在这个进程也一定打出来（已缓存时无副作用）。
    if (this.ctx !== undefined) {
      rimeFilesRoot(this.ctx);
    }
    // 候选数缓存：引擎页 = 显示页（menu/page_size 跟随这个数部署），这里存的是
// 显示条数上限。刚改完设置、重部署还没跟上时，引擎本页可能还是旧值，
// 所以显示与数字选词都要按这个上限收紧（见 buildView / selectFromDigit）。
    this.candidateLimit = s.candidateLimit;
    if (!this.ready) {
      return false;
    }
    setOption('ascii_mode', s.ascii);
    this.setSimplified(s.simplified);
    setOption('ascii_punct', !s.punct);
    setOption('full_shape', s.fullShape === true);
    // 切换方案必须在这个进程做：设置窗口是另一个进程，它那边的 librime 没初始化，
    // 直接调 selectSchema 一定失败（就是设置页提示「方案切换失败」的原因）
    // 注意：不能拿 currentSchema()（设置文件里的期望值）来比，否则文件已经写上
    // 目标方案时这里永远为 false，引擎就再也不会被切换。要比引擎自己的当前方案。
    const engineSchema: string = schemaId();
    if (s.schema.length > 0 && s.schema !== engineSchema) {
      // 导入的辅助方案（zip 里的 *.schema.yaml）落在 userDir/rime-user，不在 rime-shared；
      // 只查 shared 会让「导入后立刻选中」直接被拦（真机 2026-12-15：要重启才生效）。
      // 放行条件放宽为三选一：shared 有源 / user 有源 / build 已有产物。
      let source: string = '';
      try {
        if (fs.accessSync(this.sharedDir + '/' + s.schema + '.schema.yaml')) {
          source = 'shared';
        }
      } catch (e) {
        source = '';
      }
      if (source.length === 0) {
        try {
          if (fs.accessSync(this.userRimeDir() + '/' + s.schema + '.schema.yaml')) {
            source = 'user';
          }
        } catch (e) {
          source = '';
        }
      }
      if (source.length === 0 && this.ctx !== undefined) {
        // 真机 2026-12-15：物理目录里有文件、引擎这里 accessSync=false 时，这几行一次说清
        // 「引擎看到的根/路径 + 能不能写 + 目标文件 stat.size + 目录前 10 项」。W 级保证不被 info 过滤丢掉。
        hilog.warn(DOMAIN, TAG, '%{public}s', rimeRootDiagnostics(this.ctx));
        hilog.warn(DOMAIN, TAG, '%{public}s', userSchemaProbe(this.userRimeDir(), s.schema));
      }
      if (source.length === 0 && this.schemaArtifactPresent(this.userRimeDir(), s.schema)) {
        source = 'artifact';
      }
      hilog.info(DOMAIN, TAG, 'applyLiveSettings: schema %{public}s source=%{public}s',
        s.schema, source.length === 0 ? 'none' : source);
      if (source.length > 0) {
        // 懒编译方案（随包带源文件、但默认没登记进 schema_list 的，如笔画 stroke）：
        // build 里没有 <id>.schema.yaml，selectSchema 一定失败。先补登记 + 现场部署一次
        // （部署会把它编出来），成功后再切；失败由面板给「重试」，绝不假装切成功。
        if (!this.schemaArtifactPresent(this.userRimeDir(), s.schema)) {
          this.scheduleLazySchemaDeploy(s.schema, this.userRimeDir());
        } else {
          let switched: boolean = selectSchema(s.schema);
          let now: string = schemaId();
          // select_schema 只是登记请求，引擎可能要到下一次 update 才真正换方案。
          // 这里读引擎自己的当前方案做校验，不一致就再试一次，别让界面显示成功而实际没换。
          if (now !== s.schema) {
            hilog.info(DOMAIN, TAG, 'schema not switched yet (%{public}s), retry', now);
            switched = selectSchema(s.schema);
            now = schemaId();
          }
          hilog.info(DOMAIN, TAG, 'switch schema to %{public}s => %{public}s (engine now %{public}s)',
            s.schema, String(switched), now);
          // 重试完还不一致就是真失败：不能只留一行日志让界面显示「已切换」
          if (now !== s.schema) {
            this.reportSchemaSwitchFailure(s.schema, now, this.userRimeDir());
          }
          this.publish();
        }
      } else {
        hilog.warn(DOMAIN, TAG, 'schema %{public}s not deployed, keep %{public}s',
          s.schema, this.currentSchema());
      }
    }
    // 引擎已切到目标方案：把注册表的 active 对齐（设置页据此显示「当前」，不再读可能过时的文件值）
    if (this.ctx !== undefined && s.schema.length > 0 && schemaId() === s.schema) {
      setActiveSchema(this.ctx, s.schema);
    }
    this.pushPanelKeys(s);
    this.publish();
    // 回读引擎自己的 option，区分「没送到引擎」和「送了但引擎不认」
    hilog.info(DOMAIN, TAG, 'live settings applied want zh_hans=%{public}s ascii_punct=%{public}s limit=%{public}d | engine zh_hans=%{public}s ascii_punct=%{public}s',
      String(s.simplified), String(!s.punct), s.candidateLimit,
      String(getOption('zh_hans')), String(getOption('ascii_punct')));
    return true;
  }
  /** 把「界面相关的设置」推进面板 storage：重建后必须重推一次，
   *  否则皮肤/候选数会停在进程启动前的默认值（真机表现为重建完皮肤不对、切一次输入法才对）。 */
  private pushPanelKeys(s: RimeSettings): void {
    panelStorage.setOrCreate<number>(KEY_LIMIT, s.candidateLimit);
    panelStorage.setOrCreate<number>(KEY_FONT, s.fontSize);
    panelStorage.setOrCreate<string>(KEY_DARK, s.darkMode);
    panelStorage.setOrCreate<string>(KEY_SKIN, s.skin);
    panelStorage.setOrCreate<string>(KEY_LAYOUT, s.layout);
  }
  /** 手动重新部署：删 build 后走 librime 的完整部署流程（设置页/定制改完之后用） */
  async redeploy(context: common.Context): Promise<boolean> {
    const userDir: string = await prepareUserData(context);
    this.removeTree(`${userDir}/build`);
    this.removeTree(`${userDir}/.deployed`);
    this.ready = false;
    this.initializing = undefined;
    return this.ensureReady(context);
  }

  /** 扩展进程调用的维护动作：失败只记日志，不把异常抛给调用方 */
  async runRedeploy(context: common.Context): Promise<void> {
    // 重新部署前先把「用户配置文件里的当前值」同步成 rime 补丁，这样手改
    // rime-user/default.custom.yaml（官方补丁文件）之后点一次重新部署就能生效（配置即真相）。
    try {
      const want: RimeSettings = loadSettings(context);
      // 引擎页大小 = 用户候选数：翻页直接走引擎，两者必须一致
      this.writePageSizePatch(this.pageSizeWant(want));
      // 模糊音同样属于「部署期配置」：开关变了就要把 patch 同步进沙箱再部署
      syncFuzzyPatches(context);
      hilog.info(DOMAIN, TAG, 'redeploy sync page_size=%{public}d fuzzy=%{public}s',
        want.candidateLimit, String(want.fuzzy));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'redeploy sync settings failed: %{public}s', (e as Error).message);
    }
    const ok: boolean = await this.redeploy(context);
    hilog.info(DOMAIN, TAG, 'maintenance redeploy done=%{public}s', String(ok));
  }

  /** menu/page_size 想要的值：跟随用户候选数（1–9），引擎页 = 显示页 */
  private pageSizeWant(s: RimeSettings): string {
    const v: number = Math.max(1, Math.min(MAX_PAGE_SIZE, Math.round(s.candidateLimit)));
    return String(v);
  }

  /**
   * 编译产物里的模糊音状态：build/luna_pinyin.schema.yaml 的 speller/algebra 里有没有
   * `fuzz/` 规则。模糊音是**部署期**配置（speller/algebra 补丁），运行期没有对应 option
   * ——settings 里的 fuzzy 只能靠重新部署生效，所以拿编译产物比对。
   */
  private compiledFuzzy(userDir: string): string {
    // 首选部署时写下的标记（几字节）；老 build 没有标记时回退读方案文件。
    try {
      const mark: string = fs.readTextSync(userDir + '/.deployed-fuzzy').trim();
      if (mark === 'true' || mark === 'false') {
        return mark;
      }
    } catch (e) {
      // 没有标记：老版本部署的 build，走下面的文件判断
    }
    try {
      const text: string = fs.readTextSync(userDir + '/build/luna_pinyin.schema.yaml');
      return text.indexOf('fuzz/') >= 0 ? 'true' : 'false';
    } catch (e) {
      return 'unreadable';
    }
  }

  /**
   * 把「设置文件里的部署期配置」和编译产物对齐；不一致就写补丁 + 作废编译产物，
   * 让调用方紧随其后的 deployIfChanged 在同一次部署里编进去。
   *
   * 覆盖两类：
   *  - menu/page_size：= 用户候选数。翻页走引擎 page_next/page_prev，引擎页必须等于
   *    显示页，否则设置 5 而引擎一页 9 条时翻页会整页跳、漏掉 6–9 号候选。
   *  - 模糊音（hmrime/fuzzy）：speller/algebra 补丁，必须部署；不是 setOption 能解决的。
   *
   * 不做「每会话触发」：比对的是编译产物里的实际值，一致就什么都不做；只有真不一致
   * （刚改过设置/补丁被覆盖）才会作废 .deployed 触发一次部署，成功后自然一致，不会抖动。
   */
  private syncDeployTimeSettings(context: common.Context, userDir: string): PageSizeSync {
    let dirty: boolean = false;
    let failed: boolean = false;
    // 读「此刻」的设置，不用调用方手里的快照：改候选数后 applyPageSize 与
    // reconcilePageSize 可能先后跑，旧快照会把已经保存的新值写回去（真机日志里出现过
    // 5 → 9 → 5 的连续三次部署）。在这里统一刷新显示条数，面板不会停在旧值上。
    //
    // 必须 force 读盘：本进程的 Settings 缓存是启动时的快照，设置页在另一进程写文件，
    // 不重读就会拿旧值把用户刚存的候选数写回去（真机 2026-12-11：设 5、本函数读到 9，
    // 反写补丁再部署一次，表现为「改不下去」）。
    const s: RimeSettings = loadSettings(context, true);
    this.candidateLimit = s.candidateLimit;
    const wantLimit: string = this.pageSizeWant(s);
    const gotLimit: string = this.compiledPageSize(userDir);
    if (gotLimit !== wantLimit) {
      if (this.writePageSizePatch(wantLimit)) {
        dirty = true;
        hilog.info(DOMAIN, TAG, 'page_size sync want=%{public}s (compiled=%{public}s) before deploy',
          wantLimit, gotLimit);
      } else {
        // 写失败就是失败：部署一次也只会把旧的 page_size 再编一遍
        failed = true;
        hilog.error(DOMAIN, TAG, 'page_size sync FAILED want=%{public}s (compiled=%{public}s)',
          wantLimit, gotLimit);
      }
    }
    const wantFuzzy: string = String(s.fuzzy === true);
    const gotFuzzy: string = this.compiledFuzzy(userDir);
    if (gotFuzzy !== wantFuzzy) {
      try {
        syncFuzzyPatches(context);
        dirty = true;
        hilog.info(DOMAIN, TAG, 'fuzzy sync want=%{public}s compiled=%{public}s before deploy',
          wantFuzzy, gotFuzzy);
      } catch (e) {
        failed = true;
        hilog.error(DOMAIN, TAG, 'fuzzy sync failed: %{public}s', (e as Error).message);
      }
    }
    if (failed) {
      // 作废部署戳也不做：编出来的还是旧值，白等 1~3 秒
      return PageSizeSync.FAILED;
    }
    if (!dirty) {
      return PageSizeSync.IN_SYNC;
    }
    // 只作废「编译后的配置」与部署戳：词典索引（13MB）保持复用，部署 1~3s 即可
    try {
      fs.unlinkSync(userDir + '/build/default.yaml');
    } catch (e) {
      // 不存在就算了
    }
    try {
      fs.unlinkSync(userDir + '/.deployed');
    } catch (e) {
      // 同上
    }
    return PageSizeSync.CHANGED;
  }

  /**
   * 用户补丁文件里「影响部署产物」的键的指纹（page_size / 模糊音 / schema_list）。
   * 整文件的 mtime 每次存设置都会变（字号也会），那些键不动就没必要重部署，
   * 所以只摘相关行的内容参与部署指纹：用户手改或导入方案后能自动重新部署一次。
   */
  private userPatchStamp(userDir: string): string {
    try {
      const text: string = fs.readTextSync(userDir + '/default.custom.yaml');
      const keep: string[] = [];
      for (const raw of text.split('\n')) {
        const line: string = raw.trim();
        if (line.length === 0 || line.startsWith('#')) {
          continue;
        }
        if (line.indexOf('page_size') >= 0 || line.indexOf('hmrime/fuzzy') >= 0 ||
          line.indexOf('schema_list') >= 0) {
          keep.push(line);
        }
      }
      return keep.join('|');
    } catch (e) {
      return '';
    }
  }

  /** 读编译产物里的 menu/page_size；读不到返回 'unreadable'，没有该字段返回 'none' */
  private compiledPageSize(userDir: string): string {
    try {
      const text: string = fs.readTextSync(userDir + '/build/default.yaml');
      const m: RegExpMatchArray | null = text.match(/page_size:\s*(\d+)/);
      return m !== null ? m[1] : 'none';
    } catch (e) {
      return 'unreadable';
    }
  }

  /**
   * 把 menu/page_size 写进用户目录的 default.custom.yaml。
   *
   * 为什么写用户目录：那份就是 librime 的官方补丁入口，且用户手改/从其它平台拷来的
   * default.custom.yaml 也在这里——合并式写入只替换 `menu/page_size` 一行，
   * 用户自己的 schema_list、模糊音、注释都不会被冲掉（RimeConfigWriter.patchKeysAt）。
   */
  private writePageSizePatch(value: string): boolean {
    // 落盘路径也打进日志：真机排查「设置写了但引擎没变」时，先要确认写的是不是
    // 扩展真正在用的那份文件（App 与扩展可能是两个沙箱，见 logDirDiagnostics）。
    // value 是用户的候选数（1–9）：翻页走引擎，所以它就是 menu/page_size。
    const target: string = this.userDefaultCustom();
    const ok: boolean = patchKeysAt(target,
      [{ key: 'menu/page_size', lines: ['  menu/page_size: ' + value] } as PatchBlock]);
    hilog.info(DOMAIN, TAG, 'page_size patch -> %{public}s = %{public}s ok=%{public}s',
      target, value, String(ok));
    if (!ok) {
      hilog.error(DOMAIN, TAG, 'write page_size failed: %{public}s', value);
    }
    return ok;
  }

  /**
   * 对外暴露的部署对账：让扩展在会话开始/维护结束后都能把编译产物拉回设置值。
   *
   * 这一步必须在**每个进程**启动时做：设置页的公共事件可能只被另一份扩展进程收到，
   * 本进程的 build 就还停在旧值（真机现象：设置成 4，仍然只返回 5 个候选）。
   */
  async reconcilePageSize(context: common.Context, userDir: string): Promise<void> {
    // 引擎没初始化时不能部署（deployEngine 会被引擎拒绝，反而把「部署失败」写到面板上）。
    // 扩展在 inputStart 里会在 ensureReady 之前调一次这里，先返回；ensureReady 部署前会
    // 用 syncDeployTimeSettings 自己对齐。
    if (!this.ready) {
      return;
    }
    const s: RimeSettings = loadSettings(context, true);
    this.candidateLimit = s.candidateLimit;
    const synced: PageSizeSync = this.syncDeployTimeSettings(context, userDir);
    if (synced === PageSizeSync.IN_SYNC) {
      hilog.info(DOMAIN, TAG, 'page_size want=%{public}d compiled=%{public}s (in sync)',
        this.candidateLimit, this.compiledPageSize(userDir));
      return;
    }
    if (synced === PageSizeSync.FAILED) {
      // 补丁没写进去：重部署只会编出旧值。下次会话/下次改设置会再对账。
      hilog.error(DOMAIN, TAG, 'page_size sync failed want=%{public}d compiled=%{public}s, skip deploy',
        this.candidateLimit, this.compiledPageSize(userDir));
      return;
    }
    const ok: boolean = await this.deployIfChanged(userDir);
    hilog.info(DOMAIN, TAG, 'deploy-time settings redeploy done=%{public}s page_size=%{public}s fuzzy=%{public}s',
      String(ok), this.compiledPageSize(userDir), this.compiledFuzzy(userDir));
  }

  /**
   * 会话开始前的自愈入口（ensureReady 的快路径调用）。
   *
   * 只做两件便宜的事：读 build/default.yaml 里编好的 page_size、读 `.deployed-fuzzy` 标记，
   * 与设置文件比对；一致就立刻返回（不读方案大文件、不触部署）。不一致才在后台补一次
   * 部署——用户不必再「打开设置页再关掉」才能让候选数生效。
   */
  private healSessionStart(context: common.Context): void {
    if (this.errorText.length > 0 || this.healing) {
      // 上次部署失败：面板已经给了「重试」，别反复重部署把错误刷掉；
      // 已在自愈中也别再起一次（部署 1~3s）。
      return;
    }
    try {
      const userDir: string = prepareUserData(context);
      const s: RimeSettings = loadSettings(context, true);
      this.candidateLimit = s.candidateLimit;
      // 引擎页 = 用户候选数：编译产物不是这个值就补一次部署（1~3s）
      const wantLimit: string = this.pageSizeWant(s);
      const gotLimit: string = this.compiledPageSize(userDir);
      const wantFuzzy: string = String(s.fuzzy === true);
      const gotFuzzy: string = this.compiledFuzzy(userDir);
      // 编译产物还不存在（首次启动/刚被清空）交给正常部署流程，不在这里抢跑
      if (gotLimit === 'unreadable') {
        return;
      }
      if (gotLimit === wantLimit && gotFuzzy === wantFuzzy) {
        return;
      }
      this.healing = true;
      hilog.info(DOMAIN, TAG, 'session-start self-heal page_size=%{public}s/%{public}s fuzzy=%{public}s/%{public}s',
        gotLimit, wantLimit, gotFuzzy, wantFuzzy);
      this.reconcilePageSize(context, userDir)
        .catch((err: Error) => {
          hilog.error(DOMAIN, TAG, 'session-start self-heal failed: %{public}s', err.message);
        })
        .finally(() => {
          this.healing = false;
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'session-start self-heal skipped: %{public}s', (e as Error).message);
    }
  }

  /**
   * 设置页改了「每页候选数」后调用：更新显示条数，并让引擎页大小跟上。
   *
   * 引擎页 = 显示页（翻页直接走 page_next/page_prev），所以 menu/page_size 变了必须
   * 重部署；沿用「只作废编译后的配置」的路子，词典索引复用，1~3s 即可生效。
   *
   * 返回「引擎页真的跟上了没有」：写补丁失败/部署失败都回 false，调用方不要报成功。
   */
  async applyPageSize(context: common.Context, n: number): Promise<boolean> {
    this.setCandidateLimit(n);
    if (!this.ready) {
      // 引擎还没初始化：会话开始时 reconcilePageSize/ensureReady 会统一对齐
      return true;
    }
    try {
      const userDir: string = prepareUserData(context);
      const synced: PageSizeSync = this.syncDeployTimeSettings(context, userDir);
      if (synced === PageSizeSync.IN_SYNC) {
        hilog.info(DOMAIN, TAG, 'page_size want=%{public}d compiled=%{public}s (in sync)',
          this.candidateLimit, this.compiledPageSize(userDir));
        return true;
      }
      if (synced === PageSizeSync.FAILED) {
        hilog.error(DOMAIN, TAG, 'page_size sync failed want=%{public}d compiled=%{public}s',
          this.candidateLimit, this.compiledPageSize(userDir));
        return false;
      }
      const ok: boolean = await this.deployIfChanged(userDir);
      hilog.info(DOMAIN, TAG, 'page_size redeploy=%{public}s compiled=%{public}s',
        String(ok), this.compiledPageSize(userDir));
      return ok && this.compiledPageSize(userDir) === this.pageSizeWant(currentSettings());
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'applyPageSize sync skipped: %{public}s', (e as Error).message);
      return false;
    }
  }

  async runResetAll(context: common.Context): Promise<void> {
    const ok: boolean = await this.resetAllData(context);
    hilog.info(DOMAIN, TAG, 'maintenance reset-all done=%{public}s', String(ok));
  }

  async runResetUser(context: common.Context): Promise<void> {
    const ok: boolean = await this.resetUserData(context);
    hilog.info(DOMAIN, TAG, 'maintenance reset-user done=%{public}s', String(ok));
  }

  /** 全角/半角：full_shape 选项影响字母与标点的宽度 */
  toggleFullShape(): boolean {
    if (!this.ready) {
      return false;
    }
    const next: boolean = !getOption('full_shape');
    setOption('full_shape', next);
    hilog.info(DOMAIN, TAG, 'full_shape=%{public}s', String(next));
    this.publish();
    return next;
  }

  /** 直接把 full_shape 设成指定值（比 toggle 更适合「设置持久化后回填」） */
  setFullShape(on: boolean): boolean {
    if (!this.ready) {
      hilog.warn(DOMAIN, TAG, 'set full_shape=%{public}s ignored (not ready)', String(on));
      return false;
    }
    setOption('full_shape', on === true);
    hilog.info(DOMAIN, TAG, 'full_shape=%{public}s (set)', String(on === true));
    this.publish();
    return true;
  }

  isFullShape(): boolean {
    return this.ready ? getOption('full_shape') : false;
  }

  /** 面板把自己估出的宽度（vp）报给扩展，由扩展 resize 窗口 */
  setResizeSink(sink: (vpWidth: number) => void): void {
    this.resizeSink = sink;
  }

  requestPanelWidth(vpWidth: number): void {
    if (Math.abs(vpWidth - this.lastRequestedWidth) < 6) {
      return;
    }
    this.lastRequestedWidth = vpWidth;
    const sink = this.resizeSink;
    if (sink !== undefined) {
      sink(vpWidth);
    }
  }

  /** 面板把想要的高度（vp）报给扩展：设置视图比候选条高 */
  setHeightSink(sink: (vpHeight: number) => void): void {
    this.heightSink = sink;
  }

  /** 状态栏点击 ⚙：置一次请求，候选面板消费后自动清掉 */
  requestOpenSettings(): void {
    panelStorage.setOrCreate<boolean>(KEY_OPEN_SETTINGS, true);
    hilog.info(DOMAIN, TAG, 'open settings requested from status bar');
  }

  requestPanelHeight(vpHeight: number): void {
    if (Math.abs(vpHeight - this.lastRequestedHeight) < 4) {
      return;
    }
    this.lastRequestedHeight = vpHeight;
    const sink = this.heightSink;
    if (sink !== undefined) {
      sink(vpHeight);
    }
  }

  /** 状态窗口（中/英 面板）按内容要尺寸：展开符号面板时变宽变高，收起时缩回一条 */
  setStatusResizeSink(sink: (vpWidth: number, vpHeight: number) => void): void {
    this.statusResizeSink = sink;
    // 新窗口从 84x30 起步：清掉去重，避免「上次展开过 360x300」把这次的首次展开吃掉
    this.lastStatusWidth = 0;
    this.lastStatusHeight = 0;
  }

  requestStatusSize(vpWidth: number, vpHeight: number): void {
    if (Math.abs(vpWidth - this.lastStatusWidth) < 4 && Math.abs(vpHeight - this.lastStatusHeight) < 4) {
      return;
    }
    this.lastStatusWidth = vpWidth;
    this.lastStatusHeight = vpHeight;
    const sink = this.statusResizeSink;
    if (sink !== undefined) {
      sink(vpWidth, vpHeight);
    }
  }

  /** 状态窗口「⌨」/长按 中英 → 让扩展弹收屏幕键盘（面板句柄在扩展侧） */
  setKeyboardToggleSink(sink: () => void): void {
    this.keyboardToggleSink = sink;
  }

  requestKeyboardToggle(): void {
    const sink = this.keyboardToggleSink;
    if (sink !== undefined) {
      sink();
    }
  }

  /** 状态窗「全/半」通道：扩展侧注册，负责持久化设置并调用 setFullShape */
  setFullShapeRequestSink(sink: (on: boolean) => void): void {
    this.fullShapeRequestSink = sink;
  }

  requestFullShape(on: boolean): void {
    const sink = this.fullShapeRequestSink;
    if (sink === undefined) {
      hilog.warn(DOMAIN, TAG, 'requestFullShape: no sink yet');
      return;
    }
    sink(on === true);
  }

  /**
   * 把面板 storage 清空（组合态结束/会话结束时调）。
   *
   * 平台会在切窗口、重新聚焦输入框时把已存在的候选窗再"亮"一次；
   * 如果 storage 里还留着上一次的拼音/候选，就会闪出一块旧内容。
   * 空内容 + 面板空态透明，才能保证亮起来也看不见东西。
   */
  clearPanelStorage(): void {
    panelStorage.setOrCreate<string>(KEY_PREEDIT, '');
    panelStorage.setOrCreate<string>(KEY_CANDIDATES, '[]');
    panelStorage.setOrCreate<string>(KEY_COMMENTS, '[]');
    panelStorage.setOrCreate<string>(KEY_STATUS, '');
    panelStorage.setOrCreate<string>(KEY_ERROR, '');
    panelStorage.setOrCreate<number>(KEY_HIGHLIGHTED, 0);
    panelStorage.setOrCreate<number>(KEY_CURSOR, 0);
    panelStorage.setOrCreate<number>(KEY_PAGE, 0);
    panelStorage.setOrCreate<boolean>(KEY_LAST_PAGE, true);
  }

  publish(): void {
    const ctx: RimeContextView = this.context();
    if (this.firstCandidateAt === 0 && (ctx.preedit.length > 0 || ctx.candidates.length > 0)) {
      this.firstCandidateAt = Date.now();
      // 首字延迟从「第一次按键」算起：从会话建立算会把用户看屏、找输入框的时间也算进去
      const base: number = this.firstKeyAt > 0 ? this.firstKeyAt : this.sessionStart;
      hilog.info(DOMAIN, TAG, 'first candidate after %{public}dms since first key (session->key %{public}dms)',
        this.firstCandidateAt - base, base - this.sessionStart);
    }
    // 只推「当前页」：引擎页 = 显示页，翻页由 pageNext/pagePrev 让引擎自己翻，
    // 面板看到的就是参数里的这一页，不需要任何窗口/全局序号。
    const page: CandidatePage = this.viewOf(ctx);
    const texts: string[] = page.candidates;
    const comments: string[] = page.comments;
    // 面板/候选链路的关键取证行（A5 的前置）：info 级，qa 断言按这个格式对齐，别改字段顺序
    hilog.info(DOMAIN, TAG,
      'publish preedit=%{public}s cands=%{public}d page=%{public}d c0=%{public}s c1=%{public}s c2=%{public}s',
      ctx.preedit, texts.length, page.page,
      texts.length > 0 ? texts[0] : '',
      texts.length > 1 ? texts[1] : '',
      texts.length > 2 ? texts[2] : '');
    hilog.debug(DOMAIN, TAG, 'publish preedit="%{public}s" cands=%{public}d all=%{public}s',
      ctx.preedit, texts.length, texts.join('|'));
    panelStorage.setOrCreate<string>(KEY_PREEDIT, ctx.preedit);
    panelStorage.setOrCreate<string>(KEY_CANDIDATES, JSON.stringify(texts));
    panelStorage.setOrCreate<string>(KEY_COMMENTS, JSON.stringify(comments));
    panelStorage.setOrCreate<boolean>(KEY_SHOW_COMMENT, currentSettings().showComment);
    panelStorage.setOrCreate<number>(KEY_HIGHLIGHTED, ctx.highlighted);
    panelStorage.setOrCreate<number>(KEY_CURSOR, ctx.cursor);
    // 组合串元信息：旧引擎/旧 JSON 缺字段按 0，selEnd 至少不早于 selStart，长度取 preedit 兜底
    const composeLen: number = typeof ctx.length === 'number' && ctx.length > 0 ? ctx.length : ctx.preedit.length;
    const selStart: number = typeof ctx.selStart === 'number' && ctx.selStart >= 0 ? ctx.selStart : 0;
    let selEnd: number = typeof ctx.selEnd === 'number' && ctx.selEnd >= selStart ? ctx.selEnd : selStart;
    if (selEnd > composeLen) {
      selEnd = composeLen;
    }
    panelStorage.setOrCreate<number>(KEY_COMPOSE_LEN, composeLen);
    panelStorage.setOrCreate<number>(KEY_SEL_START, selStart);
    panelStorage.setOrCreate<number>(KEY_SEL_END, selEnd);
    panelStorage.setOrCreate<boolean>(KEY_ASCII, this.isAscii());
    panelStorage.setOrCreate<boolean>(KEY_SIMPLIFIED, this.isSimplified());
    panelStorage.setOrCreate<boolean>(KEY_PUNCT, this.isChinesePunct());
    panelStorage.setOrCreate<boolean>(KEY_FULL_SHAPE, this.ready ? getOption('full_shape') : false);
    panelStorage.setOrCreate<number>(KEY_PAGE, page.page);
    panelStorage.setOrCreate<boolean>(KEY_LAST_PAGE, !page.hasMore);
    panelStorage.setOrCreate<number>(KEY_LIMIT, this.candidateLimit);
    panelStorage.setOrCreate<string>(KEY_ERROR, this.errorText);
    panelStorage.setOrCreate<string>(KEY_LAT, this.latencySummary());
  }
}

export const RimeEngine: RimeEngineImpl = new RimeEngineImpl();

/** 把一行状态文字直接推到候选窗（引擎未就绪这类问题要让人看见） */
export function pushStatus(text: string): void {
  panelStorage.setOrCreate(KEY_STATUS, text);
}

/**
 * 直接把一段文本交给宿主（不经过引擎）。
 *
 * 符号面板用：点一下符号就上屏，不产生组合态、不进候选。
 * 走扩展在 inputStart 注册的 commit sink（与候选点击上屏同一条通道）。
 */
export function commitTextDirect(text: string): boolean {
  return RimeEngine.commitExternal(text);
}

// ---------------------------------------------------------------- 用户词典互导
//
// 直接复用官方 rime_dict_manager 的实现（UserDictManager），文本格式与桌面版完全一致。
// 约束：只能在扩展进程里调（librime 会话持有 LevelDB 文件锁）。

/** 导出用户词典为官方文本；返回条目数，-1 表示失败 */
export function userDictExportTo(dict: string, textPath: string): number {
  try {
    const n: number = userDictExport(dict, textPath);
    hilog.info(DOMAIN, TAG, 'userdict export %{public}s -> %{public}s, %{public}d entries',
      dict, textPath, n);
    return n;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'userdict export failed: %{public}s', (e as Error).message);
    return -1;
  }
}

/** 从官方文本合并进用户词典；返回导入条目数，-1 表示失败 */
export function userDictImportFrom(dict: string, textPath: string): number {
  try {
    const n: number = userDictImport(dict, textPath);
    hilog.info(DOMAIN, TAG, 'userdict import %{public}s <- %{public}s, %{public}d entries',
      dict, textPath, n);
    return n;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'userdict import failed: %{public}s', (e as Error).message);
    return -1;
  }
}

/** 官方 -b：快照备份用户词典 */
export function userDictBackupNow(dict: string): boolean {
  try {
    return userDictBackup(dict);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'userdict backup failed: %{public}s', (e as Error).message);
    return false;
  }
}
