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
import { prepareRimeData, prepareUserData } from './EngineData';
import {
  initEngine, deployEngine, processKey, getContext, getCommit,
  selectCandidate, clearComposition, lastError, getOption, setOption
} from 'libhmrime.so';
import type { RimeContext, EngineOptions } from 'libhmrime.so';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Engine';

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

export const KEY_PREEDIT = 'rimePreedit';
export const KEY_CANDIDATES = 'rimeCandidates';
export const KEY_HIGHLIGHTED = 'rimeHighlighted';
export const KEY_CURSOR = 'rimeCursor';
export const KEY_ASCII = 'rimeAscii';
export const KEY_SIMPLIFIED = 'rimeSimplified';
export const KEY_PUNCT = 'rimePunct';
export const KEY_PAGE = 'rimePage';
export const KEY_LAST_PAGE = 'rimeLastPage';

/**
 * 面板窗口独立的 LocalStorage。
 * 用 LocalStorage 而不是 AppStorage：面板是独立 UIContent，
 * setUiContent 时显式把这份 storage 传进去，绑定关系确定，不依赖全局时序。
 */
interface PanelState {
  rimePreedit: string;
  rimeCandidates: string;
  rimeHighlighted: number;
  rimeCursor: number;
  rimeAscii: boolean;
  rimeSimplified: boolean;
  rimePunct: boolean;
  rimePage: number;
  rimeLastPage: boolean;
}

const INITIAL_PANEL_STATE: PanelState = {
  rimePreedit: '',
  rimeCandidates: '[]',
  rimeHighlighted: 0,
  rimeCursor: 0,
  rimeAscii: false,
  rimeSimplified: true,
  rimePunct: true,
  rimePage: 0,
  rimeLastPage: true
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
}

class RimeEngineImpl {
  private ready: boolean = false;
  private initializing: Promise<boolean> | undefined = undefined;
  private commitSink: ((text: string) => void) | undefined = undefined;
  private resizeSink: ((vpWidth: number) => void) | undefined = undefined;
  private lastRequestedWidth: number = 0;

  /** 扩展在 inputStart 时注册，用于候选窗点击把字打出去 */
  setCommitSink(sink: (text: string) => void): void {
    this.commitSink = sink;
  }

  isReady(): boolean {
    return this.ready;
  }

  /**
   * 首次调用铺盘 + init + deploy；并发调用共享同一个 Promise。
   */
  ensureReady(context: common.Context): Promise<boolean> {
    if (this.ready) {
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

  private async doInit(context: common.Context): Promise<boolean> {
    const started = Date.now();
    try {
      const sharedDir = prepareRimeData(context);
      const userDir = prepareUserData(context);
      const options: EngineOptions = {
        sharedDataDir: sharedDir,
        userDataDir: userDir,
        logDir: `${userDir}/logs`
      };
      const ok: boolean = initEngine(options);
      hilog.info(DOMAIN, TAG, 'initEngine=%{public}s %{public}dms err=%{public}s',
        String(ok), Date.now() - started, lastError());
      if (!ok) {
        this.initializing = undefined;
        return false;
      }
      const deployed: boolean = await deployEngine();
      hilog.info(DOMAIN, TAG, 'deployEngine=%{public}s %{public}dms err=%{public}s',
        String(deployed), Date.now() - started, lastError());
      this.ready = true;
      hilog.info(DOMAIN, TAG, 'ready, zh_hans=%{public}s', String(getOption('zh_hans')));
      return true;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'init failed: %{public}s', (e as Error).message);
      this.initializing = undefined;
      return false;
    }
  }

  /** 把 keysym 送进引擎，返回是否被消费 */
  key(keycode: number, mask: number = 0): boolean {
    if (!this.ready) {
      return false;
    }
    const consumed: boolean = processKey(keycode, mask);
    // 必须先把 librime 的 commit 取出来交给宿主，再刷新候选窗：
    // 空格/回车/标点在 processKey 内部就完成了上屏，只留在 commit 缓冲里。
    this.flushCommit();
    this.publish();
    return consumed;
  }

  select(index: number): boolean {
    if (!this.ready) {
      return false;
    }
    const ok: boolean = selectCandidate(index);
    this.flushCommit();
    this.publish();
    return ok;
  }

  /** 面板点击回调：选词后把上屏文本交给扩展 */
  selectFromPanel(index: number): void {
    this.select(index);
  }

  clear(): void {
    if (this.ready) {
      clearComposition();
      this.publish();
    }
  }

  context(): RimeContext {
    const empty: RimeContext = {
      preedit: '', cursor: 0, selectKeys: '', highlighted: 0,
      page: 0, isLastPage: true, candidates: []
    };
    if (!this.ready) {
      return empty;
    }
    try {
      const raw: string = getContext();
      return JSON.parse(raw) as RimeContext;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'getContext parse failed: %{public}s', (e as Error).message);
      return empty;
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

  /** 把 preedit / 候选广播给面板页 */
  /** 中英切换：librime 的 ascii_mode */
  toggleAscii(): boolean {
    if (!this.ready) {
      return false;
    }
    const next: boolean = !getOption('ascii_mode');
    setOption('ascii_mode', next);
    hilog.info(DOMAIN, TAG, 'ascii_mode=%{public}s', String(next));
    this.publish();
    return next;
  }

  isAscii(): boolean {
    return this.ready ? getOption('ascii_mode') : false;
  }

  /**
   * 简/繁：这个方案的 simplifier 用的是 option_name: zh_hans
   * （见 luna_pinyin.schema.yaml 的 simplifier 段），不是 librime 默认的 simplification。
   */
  toggleSimplified(): boolean {
    if (!this.ready) {
      return false;
    }
    const next: boolean = !getOption('zh_hans');
    setOption('zh_hans', next);
    hilog.info(DOMAIN, TAG, 'zh_hans=%{public}s', String(next));
    this.publish();
    return next;
  }

  isSimplified(): boolean {
    return this.ready ? getOption('zh_hans') : true;
  }

  /** 中文/英文标点：ascii_punct=false 即中文标点 */
  togglePunct(): boolean {
    if (!this.ready) {
      return false;
    }
    const next: boolean = !getOption('ascii_punct');
    setOption('ascii_punct', next);
    hilog.info(DOMAIN, TAG, 'ascii_punct=%{public}s', String(next));
    this.publish();
    return next;
  }

  isChinesePunct(): boolean {
    return this.ready ? !getOption('ascii_punct') : true;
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

  isFullShape(): boolean {
    return this.ready ? getOption('full_shape') : false;
  }

  /** 候选翻页：librime 用 Page_Up/Page_Down 两个 keysym */
  pageNext(): void {
    this.key(XK_NEXT, 0);
  }

  pagePrev(): void {
    this.key(XK_PRIOR, 0);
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

  publish(): void {
    const ctx: RimeContext = this.context();
    const texts: string[] = [];
    for (let i = 0; i < ctx.candidates.length; i++) {
      texts.push(ctx.candidates[i].text);
    }
    hilog.info(DOMAIN, TAG, 'publish preedit="%{public}s" cands=%{public}d', ctx.preedit, texts.length);
    panelStorage.setOrCreate<string>(KEY_PREEDIT, ctx.preedit);
    panelStorage.setOrCreate<string>(KEY_CANDIDATES, JSON.stringify(texts));
    panelStorage.setOrCreate<number>(KEY_HIGHLIGHTED, ctx.highlighted);
    panelStorage.setOrCreate<number>(KEY_CURSOR, ctx.cursor);
    panelStorage.setOrCreate<boolean>(KEY_ASCII, this.isAscii());
    panelStorage.setOrCreate<boolean>(KEY_SIMPLIFIED, this.isSimplified());
    panelStorage.setOrCreate<boolean>(KEY_PUNCT, this.isChinesePunct());
    panelStorage.setOrCreate<number>(KEY_PAGE, ctx.page);
    panelStorage.setOrCreate<boolean>(KEY_LAST_PAGE, ctx.isLastPage);
  }
}

export const RimeEngine: RimeEngineImpl = new RimeEngineImpl();