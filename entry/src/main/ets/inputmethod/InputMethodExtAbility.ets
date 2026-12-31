/**
 * 输入法扩展：把物理键盘事件转给 librime，并把结果写回宿主编辑框。
 *
 * 按键约定（真机 API 24 实测）：
 * - `on('keyEvent')` 拿到的 multimodal KeyEvent 才有 unicodeChar / ctrlKey / altKey / shiftKey；
 *   `keyDown` / `keyUp` 的 KeyEvent 只有 { keyCode, keyAction }，只做兜底日志。
 * - 返回 true 表示输入法消费，宿主不会再收到这个键。
 */
import { inputMethod, inputMethodEngine, InputMethodSubtype } from '@kit.IMEKit';
import { InputMethodExtensionAbility } from '@kit.IMEKit';
import type { KeyEvent as InputKeyEvent } from '@ohos.multimodalInput.keyEvent';
import { Action } from '@ohos.multimodalInput.keyEvent';
import { display } from '@kit.ArkUI';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog, hidebug } from '@kit.PerformanceAnalysisKit';
import { Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { prepareUserData } from '../common/EngineData';
// rime 数据目录统一走共享根（扩展与 App 的 context.filesDir 不是同一份）
import { rimeFilesRoot, rimeUserDir } from '../common/RimeConfigWriter';
import { readRequest, writeResult, exportDir, UserDictRequest, UserDictResult } from '../common/UserDict';
import { userDictExportTo, userDictImportFrom, userDictBackupNow, pushStatus } from '../common/RimeEngine';
import { onStatusDrag, PointVp, SizeVp, StatusDragPhase } from '../common/StatusBarBus';
import { adoptSharedColors } from '../common/Skin';
import { prepareSharedDir } from '../common/SharedDir';
import { registerHideKeyboard, registerSoftKeyHandler, requestKeyboardLayer } from '../common/KeyboardBus';
import { altOf, keyboardHeightVp, SOFT_KEYBOARD_ENABLED } from '../common/KeyboardLayout';
import type { KeyDef } from '../common/KeyboardLayout';
// 学习开关（user_dict）只在 RimeEngine 初始化时设过一次，运行期切不动；
// RimeEngine 归 engine-data 所有，这里直接调原生 option 接口补上 live 路径。
import { getOption, setOption } from 'libhmrime.so';
import { loadSettings, saveSettings, persistSettings, subscribeSettings, settingsVersion, RimeSettings, requestSettings, publishSnapshot, subscribeSettingsRequest } from '../common/Settings';
import { writeDeployStatus } from '../common/DeployStatus';
import {
  RimeEngine, CandidatePage, initPanelState, panelStorage, KEY_STATUS, KEY_STATUS_HIDDEN, KEY_ERROR,
  XK_BACKSPACE, XK_RETURN, XK_ESCAPE, XK_LEFT, XK_UP, XK_RIGHT, XK_DOWN, XK_PRIOR, XK_NEXT,
  XK_COMMA, XK_PERIOD
} from '../common/RimeEngine';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Ext';

const PANEL_WIDTH = 560;
const PANEL_HEIGHT = 72;
/** 键盘页顶部的组字/候选条高度（vp）：键盘模式下没有独立候选窗，候选画在这里。
 *  两行布局（2026-12-14）：上行拼音 22vp + 下行候选 34vp + 键盘页内边距，合计 60。 */
const KEYBOARD_STRIP_VP = 60;

/**
 * 给面板 API 的 Promise 加超时。
 *
 * 为什么需要：真机 2026-12-11 19:16 实测，窗口被平台作废后 `panel.show()` 会
 * **既不 resolve 也不 reject**，调用方永远停在 await 上，之后所有会话都沿用这个
 * 死句柄（statusReady=true → existing.show()），表现是「点输入框，什么都没有」。
 * 超时后返回 false，调用方丢句柄重建。
 */
function withTimeoutValue<T>(p: Promise<T>, ms: number): Promise<T | undefined> {
  return new Promise<T | undefined>((resolve) => {
    let done: boolean = false;
    const timer: number = setTimeout(() => {
      if (!done) {
        done = true;
        resolve(undefined);
      }
    }, ms);
    p.then((v: T) => {
      if (!done) {
        done = true;
        clearTimeout(timer);
        resolve(v);
      }
    }).catch(() => {
      if (!done) {
        done = true;
        clearTimeout(timer);
        resolve(undefined);
      }
    });
  });
}

/** 编辑框真值校验轮询用的小延时 */
function sleepMs(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => {
      resolve();
    }, ms);
  });
}

function withTimeout(p: Promise<void>, ms: number): Promise<boolean> {
  return new Promise<boolean>((resolve) => {
    let done: boolean = false;
    const timer: number = setTimeout(() => {
      if (!done) {
        done = true;
        resolve(false);
      }
    }, ms);
    p.then(() => {
      if (!done) {
        done = true;
        clearTimeout(timer);
        resolve(true);
      }
    }).catch(() => {
      if (!done) {
        done = true;
        clearTimeout(timer);
        resolve(false);
      }
    });
  });
}

/**
 * 状态栏常驻面板开关。真机实测（2026-12-07）：STATUS_BAR 面板的 show() 在没有
 * 焦点编辑框时直接报 12800003（input method client error），只能在输入会话里出现，
 * 做不到「脱离输入常驻」，因此先搁置。详见 docs/任务拆解.md 的遗留项。
 */
const STATUS_BAR_PANEL_ENABLED = true;

/**
 * 首装/升级后第一次输入要先部署 40~60s。部署是同步阻塞 NAPI，期间 JS 线程停住，
 * 面板页也刷新不了，所以部署前先亮一块静态文案，让用户知道在准备词库而不是坏了。
 */
const DEPLOY_WAIT_TEXT = '正在准备词库…（首次约需 1 分钟，只此一次）';

/** @ohos.multimodalInput.keyCode 常用值 */
const KEYCODE_0 = 2000;
const KEYCODE_9 = 2009;
const KEYCODE_A = 2017;
const KEYCODE_Z = 2042;
const KEYCODE_COMMA = 2043;
const KEYCODE_PERIOD = 2044;
const KEYCODE_DEL = 2055;
const KEYCODE_MINUS = 2057;
const KEYCODE_EQUALS = 2058;
const KEYCODE_FORWARD_DEL = 2071;
const KEYCODE_ENTER = 2054;
const KEYCODE_ESCAPE = 2070;
const KEYCODE_SPACE = 2050;
const KEYCODE_DPAD_UP = 2012;
const KEYCODE_DPAD_DOWN = 2013;
const KEYCODE_DPAD_LEFT = 2014;
const KEYCODE_DPAD_RIGHT = 2015;
const KEYCODE_PAGE_UP = 2068;
const KEYCODE_PAGE_DOWN = 2069;
const KEYCODE_SHIFT_LEFT = 2047;
const KEYCODE_SHIFT_RIGHT = 2048;
const KEYCODE_TAB = 2049;
const KEYCODE_GRAVE = 2056;
const KEYCODE_LEFT_BRACKET = 2059;
const KEYCODE_RIGHT_BRACKET = 2060;
const KEYCODE_BACKSLASH = 2061;
const KEYCODE_SEMICOLON = 2062;
const KEYCODE_APOSTROPHE = 2063;
const KEYCODE_SLASH = 2064;
const KEYCODE_MOVE_HOME = 2081;
const KEYCODE_MOVE_END = 2082;
const KEYCODE_INSERT = 2083;

/**
 * X11 keysym：Delete（删除光标后一个字符）。
 *
 * RimeEngine 只导出了 XK_BACKSPACE…XK_NEXT 这几个常用键，Delete 没导出，
 * 这里补一个本地常量（与 librime 的 XK_Delete 一致）。
 * 之前 KEYCODE_DEL 和 KEYCODE_FORWARD_DEL 都被映射成 XK_BACKSPACE，
 * 于是「Delete」的表现和退格一样（组合态删前一个字而不是后一个字）。
 */
const XK_DELETE = 0xFFFF;

export default class InputMethodExtAbility extends InputMethodExtensionAbility {
  private client: inputMethodEngine.InputClient | undefined = undefined;
  private controller: inputMethodEngine.KeyboardController | undefined = undefined;
  /** 隐私模式：焦点在密码类输入框时置位，不组字、不学习、不显示候选 */
  private privateMode: boolean = false;
  /** 引擎调用异常次数（M4-T4.3），超过阈值后只做透传，避免反复重试拖慢输入 */
  private degradeCount: number = 0;
  private readyTimer: number = -1;
  private panel: inputMethodEngine.Panel | undefined = undefined;
  private statusPanel: inputMethodEngine.Panel | undefined = undefined;
  /** 状态浮窗左上角（vp）；undefined = 还没拖动过，用默认右上角 */
  private statusPosVp: PointVp | undefined = undefined;
  private keyboardVisible: boolean = false;
  /**
   * 正在切到/切离键盘页：切页过程里旧页面还会上报尺寸、看门狗也可能插进来，
   * 都会把刚建好的键盘窗口重新缩成候选条大小（真机 14:31 键盘一闪就变 4x4）。
   */
  private keyboardSwitching: boolean = false;
  private statusDragAt: number = 0;
  /** 拖动起点（px）：页面报的是相对起点的累计位移，用「起点+累计」算绝对位置 */
  private statusDragBase: PointVp = { x: 0, y: 0 };
  /** 最近一帧位移（vp，相对拖动起点）：end 用它收尾，节流丢掉的中间帧不影响放手位置 */
  private statusDragLastDx: number = 0;
  private statusDragLastDy: number = 0;
  /** moveTo 串行化：上一次未完成时只记最新目标，resolve 后补发一次（避免异步积压回跳） */
  private statusMoveToPending: boolean = false;
  private statusMoveToTarget: PointVp | undefined = undefined;
  /** 最近一次真正发给 moveTo 的目标（px）：目标没变不重复发 */
  private statusAppliedX: number = -1;
  private statusAppliedY: number = -1;
  /** 当前状态窗尺寸（vp），拖动钳制边界用 */
  private statusSizeVp: SizeVp = { w: 84, h: 30 };
  /** 拖动进行中（start..end）：期间的 resize 一律推迟到 end，避免 resize+moveTo 把窗口拉回锚点 */
  private statusDragging: boolean = false;
  /** 拖动期间页面报的最新尺寸（vp），end 时补一次 resize */
  private statusSizePendingVp: SizeVp | undefined = undefined;
  /** statusAnchorPx 最近一次来源：mem（记忆位置）/ default（右上角默认位） */
  private statusAnchorSrc: string = "default";
  private statusReady: boolean = false;
  /** 用户是否想要状态条（hmrime/show_status_bar，默认 true）；变化时只在会话内 show/hide */
  private statusBarWant: boolean = true;
  /** 状态条是否处于折叠态（1×1）：只缩窗口，绝不 hide/destroy 面板（同会话重建平台不返回） */
  private statusBarHidden: boolean = false;
  /** 状态条显隐操作的串行队列（快速连续切换时不并发 create/destroy） */
  private statusBarOp: Promise<void> = Promise.resolve();
  private panelReady: boolean = false;
  /** 空面板看门狗：面板可见但引擎上下文为空时强制收起 */
  private panelWatchdog: number = -1;
  private panelVisible: boolean = false;
  /**
   * 首装/升级时主动 show 的「正在准备词库」静态面板还在屏幕上。
   * 它和普通候选面板一样没有组合串/候选，但部署期间不能被空上下文收网（看门狗、
   * applyPanelHeight 的空收、forceHidePanel 的 clearPanelStorage）误收。
   */
  private deployStatusPanel: boolean = false;
  /** 上次观察到的 subtype id：只在它“变化”时切方案，冷启动仍以设置文件里的方案为准 */
  private lastSubtypeId: string = '';
  /** 光标位置（px，来自 cursorContextChange） */
  private caretX: number = 0;
  private caretY: number = 0;
  private caretH: number = 0;
  /** Shift 单独按一下 = 中英切换 */
  private shiftDownAt: number = 0;
  private otherKeyDuringShift: boolean = false;
  /**
   * 最近一次真正写进宿主编辑框的文本尾字符（只留最后 2 个，不存整段）。
   * 用途：「数字/英文后标点自动用英文」——引擎的 commit_history 里没有数字
   * （数字键由 ArkTS 直接 insertAndClear，不进引擎），只能在这里记。
   * inputStart / endSession 清空，避免跨会话误判。
   */
  private lastCommittedTail: string = '';
  /** 上屏序号：只用于「这次按键到底有没有真的上屏」的判定（尾字符可能恰好相同） */
  private commitSeq: number = 0;
  /** 组合态回车被消费的时刻：用于连 keyUp 一起吃掉，避免浏览器地址栏拿 keyUp 去导航 */
  private enterConsumedAt: number = 0;
  /** 上一次「组合态提交」按键的真实 keyCode（回车与空格同码 2050 时靠它配对 keyUp） */
  private enterCode: number = 0;
  /** 组合态 Tab 被消费的时刻/键码：连 keyUp 一起吃掉（同 Enter 的 300ms 配对） */
  private tabConsumedAt: number = 0;
  private tabCode: number = 0;
  /** 当前编辑框是否“按英文直通”处理（URI/邮箱类字段） */
  private asciiField: boolean = false;
  /** 上一次见过的 inputPattern：只在该字段类型变化时才推键盘层，避免把用户手点的「符」顶回去 */
  private lastPattern: number = -1;
  private recentKeys: Map<number, number> = new Map();
  private recentResult: Map<number, boolean> = new Map();
  /** 已写进宿主编辑框的预上屏字符数（0 表示没有预上屏） */
  private preeditLen: number = 0;
  /**
   * 预上屏原文（与 preeditLen 并存）。
   * 微信这类 Web 宿主的 getTextIndexAtCursor 恒回 0（不可信），删除/上屏只能靠
   * getBackward(n) 取光标前的真实文本来比对；没有原文就判不出「到底删掉了几个字符」。
   */
  private preeditText: string = '';
  /** 编辑框是否支持预上屏（真实删除）；不支持就只在面板显示组合态 */
  private inlinePreedit: boolean = false;
  /**
   * 宿主是否接受官方「预上屏」（setPreviewTextSync）。
   *
   * 默认**关闭**（面板内显示组合串）。原因（真机 2026-12-25）：
   * 不少 PC/Web 类编辑框对 setPreviewTextSync 不报错、但并没把它当独立的“组合串”，
   * 而是把拼音**当成正文写进去**；提交候选后预上屏清不掉，正文就残留 `ccece sce` 这类
   * 夹带拼音；同时预上屏区会反复重设，导致鼠标点选光标失败、左方向键只能走一格。
   * 关掉后拼音只在候选窗显示（与桌面 Rime/Weasel 一致），宿主正文零改动，insertText
   * 提交即干净。需要内联预上屏的机型可把它改回 true。
   */
  private previewOk: boolean = false;
  /**
   * 当前编辑框的 enterKeyType：只有明确 NEWLINE（多行）时才自己插 '\n'。
   * Search 的回车可能是「触发搜索」，不能按多行处理。
   */
  private enterKeyType: number = -1;
  /** 打开键盘的过程中又收到「收起」请求：等 show 完成后再收，避免和 show 抢同一个面板 */
  private keyboardHidePending: boolean = false;
  /** 编辑框操作的串行链 */
  private editorChain: Promise<void> = Promise.resolve();
  /** 面板当前宽度（vp），由面板按内容上报（A 阶段：宽度自适应） */
  private panelVpWidth: number = 320;
  private panelVpHeight: number = PANEL_HEIGHT;
  /** 宽高 resize 合并调度：已排定则不再重复入队，微任务里只发一次 resize */
  private resizePending: boolean = false;
  /** 收缩 resize 的 debounce 计时器：变小延迟到内容稳定后再收，避免「收紧跳一下」 */
  private shrinkTimer: number = -1;
  /** Ctrl/Alt 组合键：keyEvent 通道能拿到修饰键，keyDown 拿不到，用它桥接 */
  private ctrlSuppressSym: number = -1;
  private ctrlSuppressUntil: number = 0;
  /**
   * 同一个物理键会从两条通道各来一次（keyEvent 带 unicodeChar/修饰键，keyDown 只有
   * 裸 keyCode），真机实测两次间隔可达 ~110ms，远超按键去重窗口。
   *
   * 真机 2026-12-11 两个 bug 都出在这里：
   *  · Shift+2 上屏 "@2"——keyEvent 写 '@'，100ms 后 keyDown 又按裸数字键写 '2'；
   *  · 退格删掉两个位置——keyEvent 处理完，keyDown 再把同一个退格送一遍。
   * 所以按「物理键按下未抬起」去重（见 openKeys/openHandled/openAt），keyEvent 先到就以
   * 它为准，keyDown 直接沿用结论（该吞的吞、该放行的放行）；不用纯时间窗，快速连打
   * 同一个字母（"aa"）才不会被误去重。
   */
  private openKeys: Set<number> = new Set<number>();
  /** 每个 open 键在 keyEvent 通道的处理结论 */
  private openHandled: Map<number, boolean> = new Map<number, boolean>();
  /** open 键的按下时刻：超过 1.5s 视为 keyUp 丢失，清残影 */
  private openAt: Map<number, number> = new Map<number, number>();
  /** 内存采样定时器（60s 一次，只打日志） */
  private memTimer: number = -1;
  /** 设置轮询：设置页在另一个进程写 preferences，扩展这边定时重读 */
  private settingsTimer: number = -1;
  /** 用户词典互导请求的轮询定时器 + 已执行到的 seq */
  private userDictTimer: number = -1;
  private userDictSeq: number = 0;
  private appliedSettingsVersion: number = -1;
  // 维护请求序号：设置窗口只递增，真正的动作在扩展进程里做
  private lastDeploySeq: number = -1;
  /** 上次看到的部署戳（.deployed 的 mtime+size），用于发现"别处重建过 build" */
  private lastDeployedStamp: string = '';
  private lastResetSeq: number = -1;
  private lastClearSeq: number = -1;
  private maintenanceBusy: boolean = false;

  onCreate(want: Want): void {
    hilog.info(DOMAIN, TAG, 'onCreate');
    initPanelState();
    // 共享沙箱（data-group-id）提前解析：解析完后 `rimeFilesRoot()` 才会切到组目录，
    // 皮肤/配置的读取路径也才看得见设置页写的那份。异步不阻塞 onCreate，
    // 失败（profile 未授权 → 16000011）只留一行 `[shared] group=… code=…`，回落私有根。
    prepareSharedDir(this.context).catch((e: Error) => {
      hilog.warn(DOMAIN, TAG, 'shared dir prepare failed: %{public}s', e.message);
    });
    // 设置页在另一个进程，跨进程只能靠公共事件传过来；收到后立刻刷新候选与尺寸
    // 应用进程来问「你现在用的是什么设置」，把扩展侧这份回给它（设置页据此显示真实值）
    subscribeSettingsRequest(() => {
      publishSnapshot(loadSettings(this.context));
    });
    subscribeSettings((next) => {
      hilog.info(DOMAIN, TAG, 'settings event applied limit=%{public}d size=%{public}d dark=%{public}s zh_hans=%{public}s punct=%{public}s',
        next.candidateLimit, next.fontSize, next.darkMode, String(next.simplified), String(next.punct));
      // 皮肤颜色随事件到达：面板与扩展同进程，存进内存后候选窗立即按新皮肤渲染
      // （自定义皮肤的 yaml 在设置页沙箱里，扩展扫不到，只能这样传过来）。
      adoptSharedColors(next.skin, next.skinLight ?? '', next.skinDark ?? '');
      // 设置窗口在另一个进程里写文件，扩展读不到那份文件；
      // 这里把选项真正打到引擎上，并把面板需要的值通过 panelStorage 推过去。
      const prevLimit: number = RimeEngine.limit();
      const applied: boolean = RimeEngine.applyLiveSettings(next);
      // 扩展与设置窗口的 filesDir 其实是两个沙箱，这里把收到的值存进扩展自己那份，
      // 冷启动时才能恢复用户的设置
      if (!persistSettings(this.context, next)) {
        hilog.error(DOMAIN, TAG, 'settings persist failed (restore may fall back to old values)');
      }
      // 学习开关：applyLiveSettings 里没有 user_dict，这里补上，改完当次就生效。
      if (applied) {
        this.applyLearnOption(next.learn);
      }
      this.appliedSettingsVersion = settingsVersion();
      hilog.info(DOMAIN, TAG, 'engine live apply=%{public}s', String(applied));
      // 每页候选数同时决定引擎页大小（menu/page_size）：翻页直接走引擎，两者必须一致，
      // 所以改了候选数就落配置并重新部署一次（只作废编译产物，1~3s）。
      if (next.candidateLimit !== prevLimit) {
        RimeEngine.applyPageSize(this.context, next.candidateLimit)
          .then((done: boolean) => {
            if (done) {
              hilog.info(DOMAIN, TAG, 'page_size %{public}d deployed', next.candidateLimit);
            } else {
              // 写补丁或部署失败：引擎页还是旧值，面板会截断显示、翻页等重部署
              hilog.error(DOMAIN, TAG, 'page_size %{public}d NOT applied (retry on next session)',
                next.candidateLimit);
            }
          })
          .catch((err: Error) => {
            hilog.error(DOMAIN, TAG, 'page_size deploy failed: %{public}s', err.message);
          });
      }
      this.runMaintenance(next);
      // 状态条显隐：只动状态窗，不触发部署（也不影响候选窗/键事件/会话流程）
      const wantStatus: boolean = next.showStatusBar !== false;
      if (wantStatus !== this.statusBarWant) {
        this.statusBarWant = wantStatus;
        this.applyStatusBarVisibility(wantStatus);
      }
      RimeEngine.publish();
    });
    RimeEngine.setResizeSink((w: number) => {
      this.applyPanelWidth(w);
    });
    RimeEngine.setHeightSink((h: number) => {
      this.applyPanelHeight(h);
    });
    RimeEngine.setRetrySink(() => {
      RimeEngine.retry(this.context);
    });
    this.startMemorySampling();
    this.startPanelWatchdog();

    const ime = inputMethodEngine.getInputMethodAbility();
    const kb = inputMethodEngine.getKeyboardDelegate();

    ime.on('inputStart',
      (kbController: inputMethodEngine.KeyboardController, textClient: inputMethodEngine.InputClient) => {
        this.controller = kbController;
        this.client = textClient;
        this.preeditLen = 0;
        this.preeditText = '';
        this.shiftDownAt = 0;
        this.otherKeyDuringShift = false;
        this.lastCommittedTail = '';
        // 诊断：扩展进程的 filesDir 到底是什么（app 与扩展可能不是同一个沙箱）
        hilog.info(DOMAIN, TAG, 'ext filesDir=%{public}s', this.context.filesDir);
        // 切窗口/换输入框时上一个会话可能没有 inputStop（实测切窗不触发），
        // 引擎里会残留上一段 preedit，面板就会"自己又冒出来"。
        // 这里主动清会话，保证新焦点是干净状态。
        RimeEngine.clear();
        this.reloadIfRebuilt();
        // 每个编辑框的删除/回车能力不同：换框先复位，等 getEditorAttribute 回来再填
        this.enterKeyType = -1;
        this.lastPattern = -1;
        this.refreshEditorPrivacy(textClient);
        this.refreshEditorAscii(textClient);
        hilog.info(DOMAIN, TAG, 'inputStart private=%{public}s asciiField=%{public}s',
          String(this.privateMode), String(this.asciiField));
        // 首装/升级时引擎未就绪：先在部署前把「正在准备词库」面板亮出来，再起引擎。
        // 顺序不能反——ensureReady 里的部署是同步阻塞 NAPI（真机 40~60s），一旦开始，
        // 这一帧之后的 await/setTimeout 全跑不到，面板再想 show 也没机会。
        this.startSession();
      });

    // 切应用时系统不发 inputStop（真机 2026-12-15：缓冲区 0 条），只发 keyboardHide，
    // 会话清理必须挂这里兜底。平台在「我们自己收键盘/切面板」时也会发同一个事件，
    // 用现有 keyboardVisible/keyboardSwitching 区分，别把正在用的会话清掉。
    ime.on('keyboardHide', () => {
      if (this.keyboardVisible || this.keyboardSwitching) {
        return;
      }
      this.endSession('keyboardHide');
    });

    ime.on('inputStop', () => {
      this.endSession('inputStop');
    });

    kb.on('keyDown', (event: inputMethodEngine.KeyEvent) => {
      const code: number = event.keyCode;
      if (code === KEYCODE_SHIFT_LEFT || code === KEYCODE_SHIFT_RIGHT) {
        this.shiftDownAt = Date.now();
        this.otherKeyDuringShift = false;
        return false;
      }
      return this.processThinKey(code);
    });

    kb.on('keyUp', (event: inputMethodEngine.KeyEvent) => {
      const code: number = event.keyCode;
      if (code === KEYCODE_SHIFT_LEFT || code === KEYCODE_SHIFT_RIGHT) {
        // 只按了 Shift、期间没按别的键 → 切换中英
        if (this.shiftDownAt > 0 && !this.otherKeyDuringShift) {
          const ascii: boolean = RimeEngine.toggleAscii();
          hilog.debug(DOMAIN, TAG, 'shift tapped, ascii_mode=%{public}s', String(ascii));
        }
        this.shiftDownAt = 0;
        return false;
      }
      if (code === this.enterCode && this.enterConsumedAt > 0 && Date.now() - this.enterConsumedAt < 300) {
        // 与上面 keyDown 配对：回车已在组合态被消费，keyUp 不能再放给宿主
        this.enterConsumedAt = 0;
        this.enterCode = 0;
        return true;
      }
      if (code === this.tabCode && this.tabConsumedAt > 0 && Date.now() - this.tabConsumedAt < 300) {
        // 与 keyDown 配对：Tab 已在组合态被消费（走候选/按词移动），keyUp 不能再放给宿主
        this.tabConsumedAt = 0;
        this.tabCode = 0;
        return true;
      }
      return false;
    });

    // 屏幕键盘（SOFT_KEYBOARD 面板）→ 扩展：字符走引擎 key(sym,mask)，功能键走裸键通路
    registerSoftKeyHandler((key: KeyDef, shift: boolean) => {
      this.handleSoftKey(key, shift);
    });
    registerHideKeyboard(() => {
      this.hideKeyboardPanel();
    });

    kb.on('keyEvent', (event: InputKeyEvent) => {
      return this.handleKeyEvent(event);
    });

    kb.on('cursorContextChange', (x: number, y: number, height: number) => {
      this.caretX = x;
      this.caretY = y;
      this.caretH = height;
      if (this.panelVisible) {
        this.placePanel();
      }
    });
  }

  /**
   * 裸键码处理通路（keyDown 通道 + 屏幕键盘共用）。
   * 真机实测：空格/回车/退格/ESC 不走 keyEvent 通道，只能从这里进引擎。
   */
  private processThinKey(code: number): boolean {
    // 该物理键正由 keyEvent 通道持有（按下未抬起）：沿用它的结论，不能重复处理
    const at: number = this.openAt.get(code) ?? 0;
    if (this.openKeys.has(code) && Date.now() - at < 1500) {
      const handled: boolean = this.openHandled.get(code) ?? false;
      hilog.debug(DOMAIN, TAG, 'thin key follows keyEvent code=%{public}d handled=%{public}s',
        code, String(handled));
      return handled;
    }
    // 超过 1.5s 还在「按下未抬起」，说明 keyUp 丢了（切窗口、宿主吞事件）：
    // 清掉残影按新键处理，否则这个键之后会被永久吞掉。
    this.openKeys.delete(code);
    this.openHandled.delete(code);
    this.openAt.delete(code);
    return this.processThinKeyInner(code);
  }

  /** 会话结束/键盘收起：丢掉所有「按下未抬起」的残影，避免下一个会话首个按键被吞 */
  private resetKeyState(): void {
    this.openKeys.clear();
    this.openHandled.clear();
    this.openAt.clear();
    this.tabConsumedAt = 0;
    this.tabCode = 0;
  }

  private processThinKeyInner(code: number): boolean {
    // 空格/回车/退格/ESC 不走 keyEvent 通道（真机实测），这里补一条通路。
    const sym: number = this.keyCodeToSym(code);
    if (sym < 0) {
      return false;
    }
    // Shift+Enter 交给宿主（思源笔记的软换行）；同时避免被当成 Shift 单击切中英。
    if (sym === XK_RETURN && this.shiftDownAt > 0) {
      this.otherKeyDuringShift = true;
      hilog.info(DOMAIN, TAG, 'shift+enter thin key pass through');
      return false;
    }
    // 该键刚被识别为 Ctrl/Alt 组合（keyEvent 通道先到），这里放行给宿主
    if (sym === this.ctrlSuppressSym && Date.now() < this.ctrlSuppressUntil) {
      return false;
    }
    const consumed: boolean = this.processSymbol(sym);
    if (sym === XK_RETURN || code === KEYCODE_SPACE) {
      // 浏览器地址栏：真机日志里「回车」上报的 keyCode 是 2050（与空格同码），
      // 而 keyUp 时浏览器自己会拿它去导航。所以组合态下按下的
      // 「回车/空格」都要记下**实际的 keyCode**，keyUp 才能配对吃掉。
      this.enterConsumedAt = consumed ? Date.now() : 0;
      this.enterCode = consumed ? code : 0;
      hilog.info(DOMAIN, TAG, 'enter keyDown code=%{public}d consumed=%{public}s preedit=%{public}d',
        code, String(consumed), RimeEngine.preeditLength());
    }
    if (sym === 0xFF09) {
      // Tab：组合态由 selector 走 next_candidate（被消费），keyUp 也要配对吃掉；
      // 非组合态返回 false 透传给宿主（Tab 焦点切换）。
      this.tabConsumedAt = consumed ? Date.now() : 0;
      this.tabCode = consumed ? code : 0;
      hilog.info(DOMAIN, TAG, 'tab code=%{public}d composing=%{public}s consumed=%{public}s',
        code, String(RimeEngine.preeditLength() > 0), String(consumed));
    }
    return consumed;
  }

  // ---------------------------------------------------------------- 按键

  // ---------------------------------------------------------------- 屏幕键盘

  /** 屏幕键盘按键：字符走引擎 key(sym, mask)，功能键复用 processThinKey 的裸键通路 */
  private handleSoftKey(key: KeyDef, shift: boolean): void {
    const code: number = key.code;
    const action: string = key.action;
    hilog.debug(DOMAIN, TAG, 'soft key label=%{public}s action=%{public}s code=%{public}d shift=%{public}s',
      key.label, action, code, String(shift));

    if (action === 'ime') {
      hilog.info(DOMAIN, TAG, 'soft key ime -> ascii_mode=%{public}s', String(RimeEngine.toggleAscii()));
      RimeEngine.publish();
      return;
    }
    if (code <= 0) {
      return;
    }
    if (action === 'space') {
      // 空格键的 label 是中文「空格」，不能当字符上屏（真机 16:05：sym 变成「空」，
      // 引擎不认，观感就是「空格没反应」）。组合态交给引擎（提交首选/上屏原始串），
      // 非组合态直接写一个空格。
      const spCtx = RimeEngine.context();
      if (spCtx.preedit.length > 0 || spCtx.candidates.length > 0) {
        this.safeKey(0x20, 0);
        this.syncEditor(true);
        this.updatePanelVisibility();
      } else {
        this.insertAndClear(' ');
      }
      return;
    }
    if (action !== '') {
      // 退格/回车/Tab/方向键/ESC：与硬件裸键同一套处理
      this.processThinKey(code);
      return;
    }
    if (!RimeEngine.isReady()) {
      return;
    }
    const base: string = key.base === undefined || key.base === '' ? key.label : key.base;
    const sym: number = base.toLowerCase().charCodeAt(0);
    // 数字键的坑：librime 把 1~9 当「选词键」，没有组合态时它照样回「已消费」，
    // 于是既不选词也不上屏，用户看到的就是「点数字完全没输入」。
    // 没有组合态就直接把字符写进编辑框；有组合态仍交给引擎选词。
    const ctx = RimeEngine.context();
    const composing: boolean = ctx.preedit.length > 0 || ctx.candidates.length > 0;
    // 软键盘的 = / - 没有 action 标示（label 就是字符本身），不能当普通符号送进引擎：
    // rime-ice 方案里没有 key_binder 绑定，引擎会把它当字符插进组字串（真机 16:05：
    // 「你好你好=」）。组合态下显式走引擎翻页，与 PageUp/PageDown 同一条路。
    if (!shift && (sym === 0x3D || sym === 0x2D) && ctx.candidates.length > 0) {
      const eqPage: CandidatePage | null = sym === 0x3D ? RimeEngine.pageNext() : RimeEngine.pagePrev();
      hilog.info(DOMAIN, TAG, 'page %{public}s moved=%{public}s (soft key %{public}s)',
        sym === 0x3D ? 'next' : 'prev', String(eqPage !== null), sym === 0x3D ? '=' : '-');
      this.syncEditor(true);
      this.updatePanelVisibility();
      return;
    }
    if (!shift && sym >= 0x30 && sym <= 0x39 && !composing) {
      this.insertAndClear(base);
      return;
    }
    // Shift 的符号键按 PC 键位语义**直上屏**上档字符（⇧+/ → ?）：送进引擎会被
    // rime-ice 的 punctuator 当成「/ 的标点候选」处理，出不来 ?（真机 16:15 复现：
    // preedit 变成「、」）。只在非组合态做，组合态仍交给引擎当普通符号。
    if (shift && !composing) {
      const alt: string = altOf(base);
      if (alt.length > 0) {
        this.insertAndClear(alt);
        return;
      }
    }
    // Shift 传 kShiftMask(=1)，由 librime 自己决定大小写，避免两层都转一次
    const consumed: boolean = sym > 0 && this.safeKey(sym, shift ? 1 : 0);
    // 引擎没接这个字符（会话断开、ascii 态、引擎拒绝）时必须自己上屏，
    // 否则用户看到的就是「点键盘没有任何反应」（真机 2026-12-11 17:49 复现）。
    if (!consumed && !composing) {
      const after = RimeEngine.context();
      if (after.preedit.length === 0 && after.candidates.length === 0) {
        // Shift 要有 PC 键位语义：数字/符号上屏的是「上档字符」（2→@、-→_），
        // 只 toUpperCase() 对数字无效，用户看到 Shift 全失效（真机 2026-12-14 复现）。
        // ALT_CHARS 与长按次要字符共用一张表；硬件键的同一个字符由系统在
        // event.unicodeChar 里给出（shiftSymbol），两条通道结果必须一致。
        let typed: string = base;
        if (shift) {
          const alt: string = altOf(base);
          typed = alt.length > 0 ? alt : base.toUpperCase();
        }
        this.insertAndClear(typed);
        return;
      }
    }
    this.syncEditor(true);
    this.updatePanelVisibility();
  }

  /**
   * 屏幕键盘：**复用候选面板**，只切换页面内容与尺寸。
   *
   * 平台 `PanelType` 只有 SOFT_KEYBOARD / STATUS_BAR 两种，同一类型同一时刻只允许一个面板
   * （真机 2026-12-11 14:11：键盘面板建好之后，候选面板 createPanel 抛
   * "error is out of definition"，按键有引擎响应但用户看不到组字/候选，观感就是「没输入」）。
   * 所以键盘可见时用同一个面板承载全部 UI：页面换成 Keyboard，组字与候选画在键盘页顶部。
   */
  private async ensureKeyboardPanel(retried: boolean = false): Promise<boolean> {
    // 没有绑定编辑框时 createPanel 一定失败（12800003: no edit box bound），
    // 且失败后平台状态容易卡住；先在这里短路，等真正获得焦点再弹。
    if (this.client === undefined) {
      hilog.warn(DOMAIN, TAG, 'keyboard needs focused edit box, skip create');
      return false;
    }
    // 串行化：⌨ 连点时上一轮的 setUiContent/show 还没回来，再进来会并发改同一个面板
    // （真机 12:45 反复显隐后 create keyboard panel failed code=1、键盘窗空白 keys=0）。
    if (this.keyboardSwitching && !retried) {
      hilog.info(DOMAIN, TAG, 'keyboard open already in flight, ignore');
      return false;
    }
    this.keyboardSwitching = true;
    let shown: boolean = false;
    let delegated: boolean = false;
    try {
      await this.createPanelOnce();
      const panel = this.panel;
      if (panel === undefined) {
        return false;
      }
      const d = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      const widthPx: number = Math.round(d.width * 0.98);
      // 键高按屏幕高度比例取，钳在 38~54vp：
      //   折叠屏 2in1 大屏 → 54，平板 → ~48，手机竖屏 → 38~42，一套布局通吃
      const keyHeightVp: number = Math.max(38, Math.min(54, Math.round(d.height / density * 0.055)));
      // 键盘页和候选页共用 panelStorage：keyHeightVp 与组字/候选都走同一个 LocalStorage，
      // 页面才能用 @StorageLink 直接读到引擎发布的状态。
      panelStorage.setOrCreate<number>('keyHeightVp', keyHeightVp);
      const heightPx: number = Math.round((keyboardHeightVp(true, keyHeightVp) + KEYBOARD_STRIP_VP) * density);
      await panel.setUiContent('inputmethod/pages/Keyboard', panelStorage);
      await panel.resize(widthPx, heightPx);
      // 记下键盘窗尺寸：placePanel() 在键盘模式下会按这个尺寸重新钉到底部
      // （面板被系统挪动/重排时也能回到原位）。
      this.panelVpWidth = widthPx / density;
      this.panelVpHeight = heightPx / density;
      this.placeKeyboardPanel(panel);
      await panel.show();
      this.panelVisible = true;
      this.keyboardVisible = true;
      shown = true;
      hilog.info(DOMAIN, TAG, 'keyboard panel %{public}dx%{public}d keyH=%{public}d',
        widthPx, heightPx, keyHeightVp);
      return true;
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'create keyboard panel failed code=%{public}d', err.code);
      // 面板 flake：会话断开 / 装包 / 切应用后，要么本地句柄已被平台作废（show/resize 报 12800003），
      // 要么平台侧还占着上一轮 SOFT_KEYBOARD 槽位（createPanel 报 code=1「error is out of definition」）。
      // 两种情况都只有「销毁旧面板 + 重建」能恢复；原地重试只会一路失败，最后只能 force-stop。
      if (!retried) {
        this.keyboardHidePending = false;
        delegated = true;
        await this.destroyPanelHandle();
        return await this.ensureKeyboardPanel(true);
      }
      // 其它错误（面板正忙/正在切页）不能丢句柄：丢了会留下一个空白键盘窗，
      // 重建又会撞「同类面板已存在」继续 code=1 —— 真机 12:45 的连发就是这个形态。
      this.keyboardHidePending = false;
      this.forceHidePanel();
      return false;
    } finally {
      if (!delegated) {
        // 递归重建那一轮自己会在 finally 里复位，这里别提前放开
        this.keyboardSwitching = false;
      }
      if (shown && this.keyboardHidePending) {
        // 打开过程中用户已经点了「收起」：open 完成后再收，避免和 show 抢同一个面板
        this.keyboardHidePending = false;
        hilog.info(DOMAIN, TAG, 'keyboard hide pending -> hide after open');
        this.hideKeyboardPanel();
      }
    }
  }

  /** 平台作废面板句柄后的复位：下次 createPanelOnce 会重新 createPanel */
  private resetPanelHandle(): void {
    this.panel = undefined;
    this.panelReady = false;
    this.panelVisible = false;
    this.keyboardVisible = false;
    this.keyboardSwitching = false;
    this.keyboardHidePending = false;
  }

  /**
   * 销毁面板并复位句柄。createPanel 之前发现平台侧还占着槽位（code=1）时，
   * 必须先把旧面板 destroyPanel 掉，否则重建永远失败（面板 flake 的根因）。
   * destroyPanel 自身也可能因句柄已失效报 12800003，这里只记日志不抛。
   */
  private async destroyPanelHandle(): Promise<void> {
    const panel = this.panel;
    this.resetPanelHandle();
    if (panel === undefined) {
      return;
    }
    try {
      await inputMethodEngine.getInputMethodAbility().destroyPanel(panel);
      hilog.info(DOMAIN, TAG, 'panel destroyed');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'destroyPanel failed: %{public}s', (e as Error).message);
    }
  }

  private showKeyboardPanel(): void {
    if (!SOFT_KEYBOARD_ENABLED) {
      hilog.info(DOMAIN, TAG, 'soft keyboard disabled, show ignored');
      return;
    }
    this.ensureKeyboardPanel().catch((e: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'show keyboard failed code=%{public}d', e.code);
    });
  }

  private hideKeyboardPanel(): void {
    if (this.keyboardSwitching) {
      // 打开/切换还没完成：记下意图，等那边收尾时再收（不能并发 setUiContent）
      this.keyboardHidePending = true;
      hilog.info(DOMAIN, TAG, 'keyboard hide deferred until open completes');
      return;
    }
    if (!this.keyboardVisible) {
      return;
    }
    // 收窗也置忙：这期间 ⌨ 再点不能和 hide 的 setUiContent/forceHidePanel 抢同一个面板
    this.keyboardSwitching = true;
    this.resetKeyState();
    this.keyboardVisible = false;
    const panel = this.panel;
    if (panel === undefined) {
      this.keyboardSwitching = false;
      return;
    }
    // 切回候选页再收：下次组合时 showPanel 会按候选尺寸重新 resize/摆位
    panel.setUiContent('inputmethod/pages/Panel', panelStorage)
      .then(() => {
        this.forceHidePanel();
      })
      .catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'restore candidate page failed: %{public}s', err.message);
        this.forceHidePanel();
      });
  }

  /** 状态窗「⌨」或长按 中/英：已显示就收，否则弹 */
  private toggleKeyboardPanel(): void {
    // 软键盘暂时屏蔽（2026-12-14）：收起后候选窗 y 轴/宿主输入框宽度有残留问题，先不暴露入口。
    if (!SOFT_KEYBOARD_ENABLED) {
      hilog.info(DOMAIN, TAG, 'soft keyboard disabled, toggle ignored');
      return;
    }
    // 打的是“切换前”的状态，别写成 visible=（真机上会看起来反了）
    hilog.info(DOMAIN, TAG, 'keyboard toggle requested from visible=%{public}s', String(this.keyboardVisible));
    if (this.keyboardVisible) {
      this.hideKeyboardPanel();
    } else {
      this.showKeyboardPanel();
    }
  }

  /** 在启用的方案之间循环切换（复用引擎侧的 cycleSchema，它会把新方案写回设置） */
  private cycleSchema(): void {
    const label: string = RimeEngine.cycleSchema(this.context);
    hilog.info(DOMAIN, TAG, 'hotkey schema -> %{public}s', label);
    RimeEngine.publish();
  }

  /**
   * keyEvent 通道入口：处理成功且带修饰键时，记下物理键码，让并行的 keyDown 通道放行。
   * （keyDown 拿不到 unicodeChar/修饰键，同一物理键会被当裸键再处理一遍 → 重复上屏。）
   */
  private handleKeyEvent(event: InputKeyEvent): boolean {
    const handled: boolean = this.handleKeyEventInner(event);
    const code: number = event.key.code;
    if (event.action === Action.DOWN) {
      this.openKeys.add(code);
      this.openHandled.set(code, handled);
      this.openAt.set(code, Date.now());
    } else if (event.action === Action.UP) {
      this.openKeys.delete(code);
      this.openHandled.delete(code);
      this.openAt.delete(code);
    }
    return handled;
  }

  private handleKeyEventInner(event: InputKeyEvent): boolean {

    hilog.debug(DOMAIN, TAG, 'ev action=%{public}d uni=%{public}d code=%{public}d ctrl=%{public}s alt=%{public}s shift=%{public}s',
      event.action, event.unicodeChar, event.key.code, String(event.ctrlKey), String(event.altKey),
      String(event.shiftKey));
    // 按下与抬起各来一次，只处理按下，否则字符会重复、退格会删两次
    if (event.action !== Action.DOWN) {
      return false;
    }
    // Ctrl / Alt 组合：先问引擎，引擎不认才交给宿主。
    //
    // 官方 key_binder 的价值全在修饰键上（default.yaml:41-47 导入 key_bindings.yaml）：
    // emacs 编辑键 Control+a/e/b/f/n/p/d/k/h/g/y/v、翻页 Alt+v / Control+v、
    // Control+Shift+1..5 的 numbered_mode_switch，以及 switcher 的 Control+grave。
    // 以前这里对 ctrl/alt 一刀切 return false，等于把门焊死，引擎永远看不到它们。
    //
    // 修饰位按 librime 的 RimeModifier 传（third_party/src/librime-1.18.0/src/rime/key_table.h:14-46）：
    // Shift=1<<0、Lock=1<<1、Control=1<<2、Alt=kMod1Mask=1<<3（注意 Alt 是 1<<3，不是 1<<5）。
    if (event.ctrlKey || event.altKey) {
      const combo: number = this.comboKeysym(event);
      if (combo < 0) {
        // 映射不出 keysym 的组合键（功能键等）：原样交给宿主
        return false;
      }
      // keyDown 通道拿不到修饰键状态，会把同一个物理键再当裸键送一遍。
      // 无论引擎认不认，这里都记下 keysym，让 keyDown 直接放行（防 Ctrl+C 变 "c"）。
      this.ctrlSuppressSym = combo;
      this.ctrlSuppressUntil = Date.now() + 80;
      // 密码框 / 地址栏：不把组合键喂给引擎（不组字、不弹方案菜单），照旧交宿主
      if (this.privateMode || this.asciiField) {
        return false;
      }
      // 跨应用肌肉记忆：Ctrl+C/V/X/Z 无条件让给宿主，即便官方 emacs_editing 在组合态
      // 把 Control+v 绑成了 Page_Down（key_bindings.yaml:21）。粘贴语义优先于翻页语义。
      if (event.ctrlKey && !event.shiftKey && !event.altKey &&
        (combo === 0x63 || combo === 0x76 || combo === 0x78 || combo === 0x7a)) {
        hilog.info(DOMAIN, TAG, 'host-reserved ctrl+%{public}s', String.fromCharCode(combo));
        return false;
      }
      const comboMask: number = this.comboMask(event);
      if (RimeEngine.isReady() && this.safeKey(combo, comboMask)) {
        hilog.info(DOMAIN, TAG, 'combo consumed by engine sym=%{public}d mask=%{public}d',
          combo, comboMask);
        this.syncEditor(true);
        this.updatePanelVisibility();
        return true;
      }
      // 引擎不认：再跑我们自己的快捷功能。这些组合在官方 key_binder 里没有绑定，
      // 所以官方 binding 永远优先；Ctrl+Shift+S/F/J/P 也还能用。
      if (event.ctrlKey && event.shiftKey) {
        if (combo === 0x66) {
          hilog.info(DOMAIN, TAG, 'hotkey simplified=%{public}s', String(RimeEngine.toggleSimplified()));
          return true;
        }
        if (combo === 0x6A) {
          this.applyFullShape(!RimeEngine.isFullShape());
          hilog.info(DOMAIN, TAG, 'hotkey full_shape=%{public}s', String(RimeEngine.isFullShape()));
          return true;
        }
        if (combo === 0x70) {
          hilog.info(DOMAIN, TAG, 'hotkey punct=%{public}s', String(RimeEngine.togglePunct()));
          return true;
        }
        if (combo === 0x73) {
          // Ctrl+Shift+S：在已启用方案间循环（全拼 → 双拼 → 双拼辅助码 → 全拼）
          this.cycleSchema();
          return true;
        }
      }
      // 其余 Ctrl/Alt 组合是宿主快捷键（复制、粘贴、切标签、Ctrl+Space…）
      return false;
    }
    // 按住 Shift 打字母：直接上屏大写字母，不进引擎、也不切 ascii 模式。
    // 与「Shift 单击切中英」不冲突：那种情况下期间没有任何字母键，
    // keyUp 里靠 otherKeyDuringShift 区分（这里置位）。
    // 密码框 / 地址栏这类字段不接管：那边 insertTextSync 不可靠，交给宿主自己插入。
    if (!this.privateMode && !this.asciiField && this.isShiftHeld(event)) {
      const upper: string = this.shiftLetter(event);
      if (upper.length > 0) {
        if (this.shiftDownAt > 0) {
          this.otherKeyDuringShift = true;
        }
        this.commitDirect(upper);
        return true;
      }
      // Shift+符号（Shift+2 = '@'、Shift+1 = '!'…）：
      //   ① 非组合态且光标前是英文/数字 → 保持半角，直接写这个符号；
      //   ② 其余情况**送进引擎**，由 punctuator 按 punctuation.yaml 的 half_shape 上屏中文标点
      //      （! → ！、( → （、$ → ￥、^ → ……）。以前这里一律 commitDirect 绕过引擎，
      //      所以中文模式下 Shift+1 永远只出半角 '!'（用户报的缺陷 A）。
      const shifted: string = this.shiftSymbol(event);
      if (shifted.length > 0) {
        if (this.shiftDownAt > 0) {
          this.otherKeyDuringShift = true;
        }
        const shiftSym: number = this.toKeysym(event);
        if (this.asciiPunctAfterAlnum(shiftSym)) {
          this.insertAndClear(shifted);
          return true;
        }
        // 组合态（正在组字）也走引擎，不绕过；sym 通道即 unicodeChar 里的上档字符
        const seqBefore: number = this.commitSeq;
        const consumed: boolean = shiftSym > 0 ? this.processSymbol(shiftSym) : false;
        const afterCtx = RimeEngine.context();
        const composing: boolean = afterCtx.preedit.length > 0 || afterCtx.candidates.length > 0;
        // 「没反应」兜底：既没进组合态、也没真的上屏过 → 回退成直接写这个字符
        if (!composing && this.commitSeq === seqBefore) {
          hilog.info(DOMAIN, TAG, 'shift symbol sym=%{public}d consumed=%{public}s no commit, fallback',
            shiftSym, String(consumed));
          this.commitDirect(shifted);
        }
        return true;
      }
    }
    const sym: number = this.toKeysym(event);
    if (sym < 0) {
      return false;
    }
    // Shift+Enter 是宿主的「软换行/特殊提交」语义（思源笔记等），不能由输入法
    // 统一改成普通换行；原样交给宿主，并标记本次 Shift 不是单击切换。
    if (event.shiftKey && sym === XK_RETURN) {
      this.otherKeyDuringShift = true;
      hilog.info(DOMAIN, TAG, 'shift+enter pass through to host');
      return false;
    }
    return this.processSymbol(sym);
  }

  /** 未就绪时的候选窗提示：首次部署/重新部署/崩溃恢复都走这一条 */
  private readyHint(): string {
    if (!RimeEngine.isReady()) {
      return '输入法准备中…';
    }
    return '';
  }
  private processSymbol(sym: number): boolean {
    // 隐私模式（密码框）：不经过引擎，按键原样交给应用，既不组字也不学习
    if (this.privateMode) {
      return false;
    }
    // 地址栏/邮箱这类字段：字母直接进输入框，回车交给宿主去导航，不在这里组汉字
    if (this.asciiField) {
      return false;
    }
    if (this.shiftDownAt > 0) {
      this.otherKeyDuringShift = true;
    }
    if (!RimeEngine.isReady()) {
      // 未就绪时**必须吞掉按键**：返回 false 会让字符直接上屏（重新部署后
      // 表现为「在别的应用里打出来的全是英文、还没有候选框」）。同时把
      // 初始化踢起来，并让候选窗给出可见提示。
      panelStorage.setOrCreate(KEY_STATUS, this.readyHint());
      RimeEngine.ensureReady(this.context)
        .then((ok: boolean) => {
          hilog.info(DOMAIN, TAG, 'lazy ready ok=%{public}s', String(ok));
          if (ok) {
            panelStorage.setOrCreate(KEY_STATUS, '');
            publishSnapshot(loadSettings(this.context));
          }
        })
        .catch((e: Error) => {
          hilog.warn(DOMAIN, TAG, 'lazy ready failed: %{public}s', e.message);
        });
      return true;
    }
    const now = Date.now();
    const last: number = this.recentKeys.get(sym) ?? 0;
    if (now - last < 20) {
      // 两条通道送来的同一个键：沿用上次的结果，不能一律返回 true，
      // 否则 退格/方向键 会被吞掉，应用那边收不到、删不掉字。
      const prev: boolean = this.recentResult.get(sym) ?? false;
      hilog.debug(DOMAIN, TAG, 'skip dup sym=%{public}d prev=%{public}s', sym, String(prev));
      return prev;
    }
    this.recentKeys.set(sym, now);
    if (this.recentKeys.size > 32) {
      this.recentKeys.clear();
      this.recentResult.clear();
      this.recentKeys.set(sym, now);
    }
    // 数字/英文后打标点要保持半角（"3," 不该变成 "3，"）。数字键在本文件里直接上屏
    // （见下面「数字直插」分支），根本不进引擎，所以 lua 的 commit_history 里没有数字，
    // 只能靠 lastCommittedTail 判。放这里（dup 去重之后）避免两条通道各插一次。
    if (this.shiftDownAt === 0 && this.asciiPunctAfterAlnum(sym)) {
      this.recentResult.set(sym, true);
      hilog.info(DOMAIN, TAG, 'ascii punct after alnum sym=%{public}d', sym);
      this.insertAndClear(String.fromCharCode(sym));
      return true;
    }
    // 非组合态退格：librime 对「空组合」的 BackSpace 也回「已处理」，宿主收不到这个键，
    // 字就删不掉（12-14 真机三载体 0 删即此）。这种情况由 IME 自己删光标前一个字符；
    // 方向是 deleteForward（鸿蒙的 forward=光标前），见 deleteBeforeCursor。
    if (sym === XK_BACKSPACE && this.shiftDownAt === 0 && this.client !== undefined) {
      const backCtx = RimeEngine.context();
      if (backCtx.preedit.length === 0 && backCtx.candidates.length === 0) {
        this.recentResult.set(sym, true);
        const backClient: inputMethodEngine.InputClient = this.client;
        this.enqueueEditorOp(async () => {
          const ok: boolean = await this.deleteBeforeCursor(backClient, 1);
          hilog.info(DOMAIN, TAG, 'idle backspace host delete ok=%{public}s', String(ok));
          this.updatePanelVisibility();
        });
        return true;
      }
    }
    // 回车换行：只有编辑框明确声明 enterKeyType=NEWLINE（多行）时才由 IME 插入 '\n'。
    // Search/单行框的回车可能是「触发搜索/提交」，判定不了就不能接管（不许猜）。
    if (sym === XK_RETURN && this.enterKeyType === inputMethodEngine.ENTER_KEY_TYPE_NEWLINE) {
      const enCtx = RimeEngine.context();
      if (enCtx.preedit.length === 0 && enCtx.candidates.length === 0) {
        this.recentResult.set(sym, true);
        hilog.info(DOMAIN, TAG, 'enter -> newline (enterKeyType=NEWLINE)');
        // 不能直接 insertAndClear：Web 类编辑框（邮件写信正文、备忘录）会收下 '\n' 但不落地
        // （真机 2026-12-14 17:00：len/换行数都不变），必须写完校验、必要时退回宿主键盘动作。
        this.insertNewline(this.client);
        return true;
      }
    }
    // Delete = 删光标后一个字符：组合态交给引擎处理，非组合态还给宿主自己删。
    if (sym === XK_DELETE && RimeEngine.context().preedit.length === 0) {
      this.recentResult.set(sym, false);
      hilog.debug(DOMAIN, TAG, 'delete without composition, pass through');
      return false;
    }
    // 官方 Rime 的 `paging_with_comma_period`（rawfile/rime/key_bindings.yaml:34）：
    // 组合态 `,` 回翻、`.` 前翻。和 `=`/`-` 一样改由这里拦下来走引擎同一套
    // pageNext/pagePrev：交给 rime 的 key_binder 会绕开「面板页号同步」，错配期整页跳。
    // `;`/`'` 官方 key_bindings 里没有绑定，保持标点上屏，不动。
    if ((sym === XK_COMMA || sym === XK_PERIOD) && RimeEngine.context().candidates.length > 0) {
      const punctPage: CandidatePage | null =
        sym === XK_PERIOD ? RimeEngine.pageNext() : RimeEngine.pagePrev();
      hilog.info(DOMAIN, TAG, 'page %{public}s moved=%{public}s (key %{public}s)',
        sym === XK_PERIOD ? 'next' : 'prev', String(punctPage !== null),
        sym === XK_PERIOD ? '.' : ',');
      this.recentResult.set(sym, true);
      this.syncEditor(true);
      this.updatePanelVisibility();
      return true;
    }
    // `=` / `-`（组合态且有候选）：也走引擎翻页，和 PageUp/PageDown 同一条路。
    // rime 的 key_binder 原本把 equal/minus 绑成 Page_Down/Page_Up（rawfile/rime/default.yaml），
    // 那条路绕开 pageNext/pagePrev 的「部署期等待 + publish」：面板页号滞后、错配期整页跳。
    // 现在 rime 侧绑定已删，翻页只在这里发生一次。
    if ((sym === 0x3D || sym === 0x2D) && RimeEngine.context().candidates.length > 0) {
      const eqPage: CandidatePage | null = sym === 0x3D ? RimeEngine.pageNext() : RimeEngine.pagePrev();
      hilog.info(DOMAIN, TAG, 'page %{public}s moved=%{public}s (key %{public}s)',
        sym === 0x3D ? 'next' : 'prev', String(eqPage !== null), sym === 0x3D ? '=' : '-');
      this.recentResult.set(sym, true);
      this.syncEditor(true);
      this.updatePanelVisibility();
      return true;
    }
    // 翻页：直接走引擎的 page_next/page_prev（引擎页 = 显示页）。
    // pageNext/pagePrev 返回 null = 没有更多（或不在组合态），这时**吞掉按键**（返回 true）：
    // 否则 PageUp/PageDown 会跑去滚宿主页面。
    if (sym === XK_NEXT || sym === XK_PRIOR) {
      // 有候选就能翻（组合态，或 Ctrl+` 方案选单：菜单 preedit 为空但有候选列表）
      if (RimeEngine.context().candidates.length === 0) {
        // 非组合态也无候选：翻页键还给宿主（浏览器/编辑器靠它滚页）
        this.recentResult.set(sym, false);
        return false;
      }
      const page: CandidatePage | null = sym === XK_NEXT ? RimeEngine.pageNext() : RimeEngine.pagePrev();
      hilog.info(DOMAIN, TAG, 'page %{public}s moved=%{public}s',
        sym === XK_NEXT ? 'next' : 'prev', String(page !== null));
      this.recentResult.set(sym, true);
      // pageNext/pagePrev 成功时已经 publish 过，这里只同步编辑器与面板可见性。
      this.syncEditor(true);
      this.updatePanelVisibility();
      return true;
    }
    // 数字键选词：n 就是**引擎本页**第 n 个（面板上第 n 个），不做全局序号换算。
    // 越界（设置 5 条却按 7）返回 false，这里吞掉：既不选中看不见的候选，
    // 也不把数字打进输入框。
    if (sym >= 0x31 && sym <= 0x39 && RimeEngine.context().candidates.length > 0) {
      const digit: number = sym - 0x30;
      const picked: boolean = RimeEngine.selectFromDigit(digit);
      hilog.info(DOMAIN, TAG, 'digit %{public}d picked=%{public}s', digit, String(picked));
      this.recentResult.set(sym, true);
      // 越界（picked=false）时**不能**清组合，否则「按 7 无效」会把手心输入的候选清掉。
      this.syncEditor(picked);
      this.updatePanelVisibility();
      return true;
    }
    // 没有候选也没有组合态时的数字键：librime 把 0~9 当选词键，照样回「已消费」，
    // 结果什么都不上屏（真机 2026-12-11 14:30 点「1」没有任何反应）。
    // 这种情况直接写字符，保证「数字键至少能打数字」。
    if (sym >= 0x30 && sym <= 0x39
      && RimeEngine.context().preedit.length === 0
      && RimeEngine.context().candidates.length === 0) {
      this.recentResult.set(sym, true);
      this.insertAndClear(String.fromCharCode(sym));
      return true;
    }
    const consumed: boolean = this.safeKey(sym);
    this.recentResult.set(sym, consumed);
    this.syncEditor(consumed);
    this.updatePanelVisibility();
    return consumed;
  }

  /**
   * 读输入框的隐私属性（密码框在 privateMode 下不进历史、不学习）。
   *
   * 与候选数无关：候选数/翻页的说明见 `onSettingsChanged`（applyPageSize 那一段）。
   */
  private refreshEditorPrivacy(client: inputMethodEngine.InputClient): void {
    client.getEditorAttribute()
      .then((attr: inputMethodEngine.EditorAttribute) => {
        const pattern: number = attr.inputPattern;
        const sensitive: boolean = pattern === inputMethodEngine.PATTERN_PASSWORD;
        if (sensitive !== this.privateMode) {
          hilog.info(DOMAIN, TAG, 'private mode %{public}s (pattern=%{public}d)',
            String(sensitive), pattern);
        }
        this.privateMode = sensitive;
        if (sensitive) {
          RimeEngine.clear();
          this.hidePanel();
        }
      })
      .catch((e: Error) => {
        // 拿不到编辑框属性时按普通输入处理，不能因此把输入法卡死
        hilog.warn(DOMAIN, TAG, 'getEditorAttribute failed: %{public}s', e.message);
        this.privateMode = false;
      });
  }

/**
   * 地址栏/邮箱这类单行字段按「英文直通」处理：网址里不该出现汉字，
   * 而且宿主在这种字段上的 insertText 不一定可靠，交给宿主自己收字符最稳。
   */
  private refreshEditorAscii(client: inputMethodEngine.InputClient): void {
    client.getEditorAttribute()
      .then((attr: inputMethodEngine.EditorAttribute) => {
        const p: number = attr.inputPattern;
        // 本 SDK 没有 PATTERN_URL，地址栏归在 URI 类里
        const fieldLike: boolean = p === inputMethodEngine.PATTERN_URI || p === inputMethodEngine.PATTERN_EMAIL;
        this.asciiField = fieldLike;
        RimeEngine.setFieldAscii(fieldLike);
        // 多行编辑框会把 enterKeyType 声明成 NEWLINE；Search/单行框不是，回车不能乱插
        this.enterKeyType = attr.enterKeyType;
        // 数字/电话/日期类字段：直接给符号层（第一行数字），省一次「符」切换
        const numeric: boolean = p === inputMethodEngine.PATTERN_NUMBER
          || p === inputMethodEngine.PATTERN_NUMBER_DECIMAL
          || p === inputMethodEngine.PATTERN_PHONE
          || p === inputMethodEngine.PATTERN_DATETIME;
        // 只在字段类型变化时推层：每次 inputStart 都推会把用户手点的「符/中英」顶回去（真机 19:45 症状：点符没反应）
        if (p !== this.lastPattern) {
          this.lastPattern = p;
          requestKeyboardLayer(!numeric);
        }
        hilog.info(DOMAIN, TAG, 'editor pattern=%{public}d asciiField=%{public}s enterKey=%{public}d',
          p, String(fieldLike), attr.enterKeyType);
      })
      .catch((e: Error) => {
        hilog.warn(DOMAIN, TAG, 'editor attr for ascii failed: %{public}s', e.message);
      });
  }

  /** 部署戳：<rime-user>/.deployed 的 mtime+size，变了说明 build 被重建过 */
  private deployedStamp(): string {
    try {
      const p: string = `${rimeUserDir(this.context)}/.deployed`;
      const st = fs.statSync(p);
      return `${st.mtime}:${st.size}`;
    } catch (e) {
      return 'none';
    }
  }

  /**
   * 设置窗口有它自己的引擎实例，它点「重新部署」重建的是同一份 build；
   * 本进程的会话还挂在旧 build 上，于是表现为「重新部署不生效、要切一次输入法」。
   * 这里在每次获得焦点时比对部署戳，变了就重建本进程的引擎。
   */
  private reloadIfRebuilt(): void {
    const now: string = this.deployedStamp();
    if (this.lastDeployedStamp.length === 0) {
      this.lastDeployedStamp = now;
      return;
    }
    if (now === this.lastDeployedStamp) {
      return;
    }
    hilog.info(DOMAIN, TAG, 'build changed %{public}s -> %{public}s, reload engine',
      this.lastDeployedStamp, now);
    this.lastDeployedStamp = now;
    panelStorage.setOrCreate(KEY_STATUS, '输入法重新加载中…');
    RimeEngine.retry(this.context);
  }
  /** 引擎调用边界：异常时降级为透传，并触发带退避的重建（M4-T4.3） */
  private safeKey(sym: number, mask: number = 0): boolean {
    try {
      return RimeEngine.key(sym, mask);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'processKey threw, degrade to passthrough: %{public}s', String(e));
      this.degradeCount++;
      if (this.degradeCount <= 3) {
        RimeEngine.requestRetry();
      } else if (this.degradeCount === 4) {
        hilog.error(DOMAIN, TAG, 'engine degraded: passthrough only after %{public}d errors', this.degradeCount);
      }
      return false;
    }
  }

  /**
   * 带修饰键的组合键 → keysym。
   *
   * 不能用 toKeysym()：它的第一优先级是 unicodeChar，而部分客户端把 Ctrl+字母上报成
   * 控制字符（Ctrl+A → 0x01），拿它当 keysym 会让 `accept: Control+a` 永远匹配不上。
   * 所以字母一律按物理键位算成小写（key_binder 里写的也是 Control+a 这种小写形式），
   * 其余可打印字符仍用 unicodeChar（Ctrl+grave → 0x60、Ctrl+[ → 0x5B、
   * Ctrl+Shift+4 → '$' 正好命中 numbered_mode_switch 的 Control+Shift+dollar 别名）。
   */
  private comboKeysym(event: InputKeyEvent): number {
    const code: number = event.key.code;
    if (code >= KEYCODE_A && code <= KEYCODE_Z) {
      return 97 + (code - KEYCODE_A);
    }
    if (event.unicodeChar !== undefined && event.unicodeChar >= 0x20 && event.unicodeChar <= 0x7e) {
      return event.unicodeChar;
    }
    return this.keyCodeToSym(code);
  }

  /**
   * 修饰位 → librime RimeModifier（key_table.h:14-46）：Shift=1、Control=4、Alt=8。
   *
   * TODO(Shift 透传，单独一轮)：这条只服务「Ctrl/Alt 组合」分支。无修饰键路径
   * （`:414` 之后的 Shift+字母 / `processSymbol` 的 `safeKey(sym)`）仍按 mask=0 送引擎，
   * 所以官方 `key_bindings.yaml:59/65` 的 `Shift+space`（windows_compatible_mode_switch
   * 的 toggle full_shape / ascii_mode）目前**不生效** —— 引擎看到的是裸 space。
   * 要做的话得让 `processSymbol` 也带 mask，但那会改变现有 Shift+符号 的行为，
   * 需要和「Shift 单击切中英」「Shift+字母直接上屏」一起回归，别顺手改。
   */
  private comboMask(event: InputKeyEvent): number {
    let m: number = 0;
    if (event.shiftKey) {
      m = m | 1;
    }
    if (event.ctrlKey) {
      m = m | 4;
    }
    if (event.altKey) {
      m = m | 8;
    }
    return m;
  }

  /** inputMethodEngine.KeyEvent.keyCode → X11 keysym */
  private keyCodeToSym(code: number): number {
    if (code === KEYCODE_SPACE) {
      return 0x20;
    }
    // 数字与字母：真机键盘通常带 unicodeChar（toKeysym 第一优先级就会用上），
    // 但注入器、部分把按键按物理键位转发的客户端只给 keyCode、unicodeChar 恒 0。
    // 这两段让它们也能拼音输入/数字选字——否则这类客户端在输入法里等于「打字没反应」。
    // 字母按小写算（与 comboKeysym 的口径一致，key_binder 也写小写）；
    // 大写由上屏路径的 Shift 语义处理，不在这里猜。
    if (code >= KEYCODE_0 && code <= KEYCODE_9) {
      return 0x30 + (code - KEYCODE_0);
    }
    if (code >= KEYCODE_A && code <= KEYCODE_Z) {
      return 0x61 + (code - KEYCODE_A);
    }
    if (code === KEYCODE_DEL) {
      return XK_BACKSPACE;
    }
    if (code === KEYCODE_FORWARD_DEL) {
      // Delete（删光标后一个字符）≠ 退格，keysym 也不同（XK_Delete = 0xFFFF）
      return XK_DELETE;
    }
    // Rime 官方 key_binder：- / , 上一页，= / . 下一页。
    // 这里把**真实标点 keysym** 交给引擎，由 key_binder 与 punctuator 决定：
    //   - 有候选时 -/= 翻页，,/. 按 page 状态翻页（首页的 , 仍是标点，与官方一致）
    //   - 无候选时按标点规则上屏（, → ，  . → 。），不必在 ArkTS 里硬编码
    if (code === KEYCODE_MINUS) {
      return 0x2D;
    }
    if (code === KEYCODE_EQUALS) {
      return 0x3D;
    }
    if (code === KEYCODE_COMMA) {
      return 0x2C;
    }
    if (code === KEYCODE_PERIOD) {
      return 0x2E;
    }
    if (code === KEYCODE_ENTER) {
      return XK_RETURN;
    }
    if (code === KEYCODE_ESCAPE) {
      return XK_ESCAPE;
    }
    if (code === KEYCODE_DPAD_UP) {
      return XK_UP;
    }
    if (code === KEYCODE_DPAD_DOWN) {
      return XK_DOWN;
    }
    if (code === KEYCODE_DPAD_LEFT) {
      return XK_LEFT;
    }
    if (code === KEYCODE_DPAD_RIGHT) {
      return XK_RIGHT;
    }
    if (code === KEYCODE_PAGE_UP) {
      return XK_PRIOR;
    }
    if (code === KEYCODE_PAGE_DOWN) {
      return XK_NEXT;
    }
    if (code === KEYCODE_TAB) {
      return 0xFF09; // XK_Tab
    }
    if (code === KEYCODE_MOVE_HOME) {
      return 0xFF50; // XK_Home
    }
    if (code === KEYCODE_MOVE_END) {
      return 0xFF57; // XK_End
    }
    if (code === KEYCODE_INSERT) {
      return 0xFF63; // XK_Insert
    }
    // 常用标点：部分客户端只给 keyCode、不给 unicodeChar（见 toKeysym 的兜底注释）
    if (code === KEYCODE_GRAVE) {
      return 0x60;
    }
    if (code === KEYCODE_LEFT_BRACKET) {
      return 0x5B;
    }
    if (code === KEYCODE_RIGHT_BRACKET) {
      return 0x5D;
    }
    if (code === KEYCODE_BACKSLASH) {
      return 0x5C;
    }
    if (code === KEYCODE_SEMICOLON) {
      return 0x3B;
    }
    if (code === KEYCODE_APOSTROPHE) {
      return 0x27;
    }
    if (code === KEYCODE_SLASH) {
      return 0x2F;
    }
    return -1;
  }

  /** multimodal KeyEvent → X11 keysym；无法映射返回 -1 */
  private toKeysym(event: InputKeyEvent): number {
    const uc: number = event.unicodeChar;
    // unicodeChar 有三种脏值要挡：0（没有）、0xFFFF（无效占位，直接当 keysym 会变成
    // XK_Delete，退格被当成「删光标后一个字符」——真机 2026-12-11 17:12 复现）、
    // 8（BS 控制码，等价于退格）。
    if (uc !== undefined && uc > 0 && uc !== 0xFFFF) {
      // 控制字符先映射成对应 keysym：直接把 9/13/27 当 keysym 送进引擎，librime 不认，
      // 表现就是「Tab/回车/ESC 没反应」。
      if (uc === 8) {
        return XK_BACKSPACE;
      }
      if (uc === 9) {
        return 0xFF09;
      }
      if (uc === 13) {
        return XK_RETURN;
      }
      if (uc === 27) {
        return XK_ESCAPE;
      }
      return uc;
    }
    const code: number = event.key.code;
    if (code === KEYCODE_DEL) {
      return XK_BACKSPACE;
    }
    if (code === KEYCODE_FORWARD_DEL) {
      return XK_DELETE;
    }
    // 没给 unicodeChar 的客户端（注入器、按物理键位转发的宿主）：用 keyCode 兜底。
    // 字母/数字/标点/方向键/翻页都在 keyCodeToSym 里——只在这里列一部分的话，
    // keyEvent 通道先拿到键却返回 -1（不消费），宿主收到一个键码什么都打不出来。
    const fallback: number = this.keyCodeToSym(code);
    if (fallback >= 0) {
      hilog.info(DOMAIN, TAG, 'keysym fallback code=%{public}d sym=%{public}d', code, fallback);
    }
    return fallback;
  }

  /**
   * 所有编辑框写操作排进一条 Promise 链：delete → insert 的先后必须严格，
   * 否则会出现“拼音删不掉、汉字被吞”。
   */
  private enqueueEditorOp(op: () => Promise<void>): void {
    this.editorChain = this.editorChain.then(op).catch((e: Error) => {
      hilog.error(DOMAIN, TAG, 'editor op failed: %{public}s', e.message);
    });
  }

  /**
   * 插入换行（多行编辑框的回车）。
   *
   * Web 类编辑框（邮件写信正文、备忘录）会「收下」insertText('\n') 但文本不变，
   * 真机 2026-12-14 17:00：正文 len=141/换行 25，插入后仍是 141/25；而系统键盘的回车
   * 走的是 sendKeyFunction(ENTER_KEY_TYPE_NEWLINE)，由宿主自己执行换行。
   * 所以**先走宿主通道**，再用光标索引校验；宿主没动才退回 insertText。
   * （反过来先 insertText 会两头都落地：真机 17:08 邮件正文每次 +2 个索引。）
   */
  private insertNewline(client: inputMethodEngine.InputClient | undefined): void {
    if (client === undefined) {
      return;
    }
    this.enqueueEditorOp(async () => {
      const before: number = await this.readCursorIndex(client);
      await this.deletePreeditAsync(client);
      let via: string = '';
      let hostAccepted: boolean = false;
      try {
        hostAccepted = await client.sendKeyFunction(inputMethodEngine.ENTER_KEY_TYPE_NEWLINE);
        hilog.info(DOMAIN, TAG, 'enter sendKeyFunction newline ok=%{public}s', String(hostAccepted));
        if (hostAccepted) {
          via = 'host';
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'sendKeyFunction newline failed: %{public}s', (e as Error).message);
      }
      // sendKeyFunction 返回 true 就表示宿主已接受这次回车。WPS 等宿主的异步排版
      // 会让光标索引暂时不变，此时再 insertText 会变成「宿主一次 + 补插一次/两次」
      // （真机 WPS Word 回车连续三行）。只有宿主明确拒绝时才走补插，且最多补一次。
      if (!hostAccepted) {
        try {
          client.insertTextSync('\n');
          via = 'sync';
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'insertTextSync newline failed: %{public}s', (e as Error).message);
        }
        const after: number = await this.waitCursorChange(client, before, 3, 40);
        if (via === '' && before >= 0 && after === before) {
          try {
            await client.insertText('\n');
            via = 'async';
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'insertText newline failed: %{public}s', (e as Error).message);
          }
        }
      }
      hilog.info(DOMAIN, TAG, 'enter newline via=%{public}s before=%{public}d',
        via, before);
    });
  }

  /**
   * 上屏文本写入宿主编辑框。
   *
   * 组合态走官方预上屏（setPreviewTextSync）：拼音由宿主渲染、**不在正文里**，
   * 所以这里只需要一次 insertText——按 IME Kit 语义它会「替换并终结」预上屏，
   * 既不必先删拼音，也不该做回读校验/补插（旧实现这两步在微信里正好造成双上屏）。
   * 不支持预上屏的宿主本来就没往正文写拼音，这一次 insertText 同样是干净的。
   */
  private insertAndClear(text: string): void {
    const client = this.client;
    if (client === undefined) {
      return;
    }
    this.noteCommitted(text);
    this.enqueueEditorOp(async () => {
      let via: string = 'sync';
      try {
        client.insertTextSync(text);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'insertTextSync failed: %{public}s', (e as Error).message);
        via = 'async';
        try {
          await client.insertText(text);
        } catch (err) {
          hilog.error(DOMAIN, TAG, 'insertText failed: %{public}s', (err as Error).message);
          pushStatus('上屏失败，请重试');
        }
      }
      // 防御：个别宿主不会在 insert 时清掉预上屏，主动清一次（不支持预上屏则什么都不做）
      this.clearPreview(client);
      hilog.info(DOMAIN, TAG, 'commit text len=%{public}d via=%{public}s preview=%{public}s',
        text.length, via, String(this.previewOk));
      this.updatePanelVisibility();
    });
  }

  /** 清空宿主预上屏（替代旧实现里「删真实文本」的做法；宿主不支持时静默跳过） */
  private clearPreview(client: inputMethodEngine.InputClient): void {
    if (!this.previewOk) {
      return;
    }
    try {
      client.setPreviewTextSync('', this.previewRange());
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'clear preview failed: %{public}s', (e as Error).message);
    }
  }

  /** 预上屏 range：{start:-1,end:-1} = 整段预上屏区（官方语义） */
  private previewRange(): inputMethodEngine.Range {
    return { start: -1, end: -1 } as inputMethodEngine.Range;
  }

  /**
   * 按住 Shift 时的符号键：取 unicodeChar 里的 ASCII 可打印字符（0x21–0x7E），
   * 排除字母（字母走 shiftLetter）与空格。不是可打印符号返回空串。
   */
  private shiftSymbol(event: InputKeyEvent): string {
    const uc: number = event.unicodeChar;
    if (uc === undefined || uc < 0x21 || uc > 0x7E) {
      return '';
    }
    const ch: string = String.fromCharCode(uc);
    if ((uc >= 0x41 && uc <= 0x5A) || (uc >= 0x61 && uc <= 0x7A)) {
      return '';
    }
    return ch;
  }

  /** 按住 Shift 时的字母键：keyCode → 大写字母；不是 A–Z 返回空串 */
  private shiftLetter(event: InputKeyEvent): string {
    const code: number = event.key.code;
    if (code < KEYCODE_A || code > KEYCODE_Z) {
      return '';
    }
    return String.fromCharCode(97 + (code - KEYCODE_A)).toUpperCase();
  }

  /**
   * Shift 是否按住：keyEvent 通道的修饰键最准；keyDown 记下的 shiftDownAt 作兜底
   * （keyUp / inputStart / inputStop 都会复位，避免按住 Shift 切窗导致状态卡住）。
   */
  private isShiftHeld(event: InputKeyEvent): boolean {
    return event.shiftKey || this.shiftDownAt > 0;
  }

  /** 不经引擎直接写一段文本到宿主（Shift+字母的临时英文直上屏） */
  private commitDirect(text: string): void {
    const client = this.client;
    if (client === undefined || text.length === 0) {
      return;
    }
    this.noteCommitted(text);
    this.enqueueEditorOp(async () => {
      try {
        client.insertTextSync(text);
        hilog.debug(DOMAIN, TAG, 'insertTextSync direct len=%{public}d', text.length);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'insertTextSync direct failed: %{public}s', (e as Error).message);
      }
      this.updatePanelVisibility();
    });
  }

  /** 记「最近上屏尾字符」：只留最后 2 个字符，够判「上一个是不是英文/数字」 */
  private noteCommitted(text: string): void {
    if (text.length === 0) {
      return;
    }
    this.lastCommittedTail = text.slice(-2);
    this.commitSeq++;
  }

  /** 光标前最后一个字符是不是 ASCII 字母/数字（决定标点该用半角还是交给引擎） */
  private tailIsAlnum(): boolean {
    if (this.lastCommittedTail.length === 0) {
      return false;
    }
    const c: number = this.lastCommittedTail.charCodeAt(this.lastCommittedTail.length - 1);
    return (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);
  }

  /** 该 keysym 是否属于「数字/英文后应保持半角」的 ASCII 标点集合 */
  private isAsciiPunctSym(sym: number): boolean {
    const ch: string = sym > 0 && sym <= 0x7E ? String.fromCharCode(sym) : '';
    return ch.length > 0 && ',.?;:\'"/\\[]{}()-_+=~@#$%^&*|<>'.includes(ch);
  }

  /** 非组合态 + 光标前是英文/数字 + ASCII 标点 → 该标点按半角直上屏，不进引擎 */
  private asciiPunctAfterAlnum(sym: number): boolean {
    // 全角模式（Ctrl+Shift+J 的 full_shape）：用户要的就是 "3," → "3，"，不能强成半角
    if (RimeEngine.isFullShape()) {
      return false;
    }
    if (!this.isAsciiPunctSym(sym)) {
      return false;
    }
    if (!this.tailIsAlnum()) {
      return false;
    }
    const ctx = RimeEngine.context();
    return ctx.preedit.length === 0 && ctx.candidates.length === 0;
  }

  /**
   * 删光标前的 n 个字符（退格语义）。
   *
   * 鸿蒙 IME Kit 的方向命名与 Android 相反：deleteForward 删光标**前**、deleteBackward
   * 删光标**后**（官方中文文档：deleteForward「删除光标前固定长度的文本……实现退格键
   * 功能」）。12-14 真机上的「假删除」就是方向用反——光标在末尾时向后删没有内容，
   * 接口返回成功但文本不变。
   *
   * 判定不再用 getTextIndexAtCursor（微信恒回 0，不可信），改用 getBackward 取真值：
   * 删前用 getBackward(n+1) 取快照（锚点 + 被删的 n 个字符），算出「删掉后光标前应是
   * 什么」（expected = 快照去掉末 n 个字符）；删后轮询回读，**只有回读值 === expected
   * 才算真删掉**。注意未删掉时回读到的是被删串的末字符，不等于 expected——旧实现
   * 判「回读值 ≠ 锚点」把这种情况当成了删除成功（恒真），已修正。
   * 轮询仍不动时补一次异步 deleteForward；getBackward 抛异常则降级盲删一次。
   */
  private async deleteBeforeCursor(client: inputMethodEngine.InputClient, n: number): Promise<boolean> {
    if (n <= 0) {
      return true;
    }
    // 一次退格只能删一次：sync 和 async 两条路**互斥**，谁先成功就停。
    // 12-14 微信真机：sync 已删、但索引落地慢（>100ms），轮询判「没动」又补了一次
    // async，结果一次 ⌫ 删 2 个字符（汉字/英文都中招）。这里改成回读真值后才补。
    const ctxStr: string | undefined = await this.readBackward(client, n + 1);
    if (ctxStr === undefined) {
      // 拿不到可信文本的宿主只能盲删一次，且不再补刀（补了就是双删）
      try {
        client.deleteForwardSync(n);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'deleteForwardSync failed: %{public}s', (e as Error).message);
      }
      hilog.warn(DOMAIN, TAG, 'deleteBeforeCursor n=%{public}d degraded (getBackward unavailable), blind delete', n);
      return true;
    }
    const probeLen: number = Math.min(n, ctxStr.length);
    const deleted: string = ctxStr.substring(ctxStr.length - probeLen);
    // expected = 删除前快照去掉被删的 n 个字符（= 锚点那 1 个字符，或空串=光标会到文本开头）
    let expected: string = ctxStr.substring(0, ctxStr.length - probeLen);
    if (expected.length === 1 && expected.charCodeAt(0) >= 0xD800 && expected.charCodeAt(0) <= 0xDBFF) {
      expected = ''; // 代理对的高位单独回读会对不上（宿主按整字符返回），退化为比内容
    }
    try {
      client.deleteForwardSync(n);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'deleteForwardSync failed: %{public}s', (e as Error).message);
    }
    // 微信这类宿主的删除落地慢：等足 240ms 再判定，避免误补第二次。
    // 注意：**未删掉时回读 anchor 那一格会拿到被删串的末字符，不等于 expected**，
    // 所以只有「回读值 === expected」才算删成（旧实现判「!== anchor」恒为真，BUG）。
    let got: string | undefined = await this.waitDeleteVerified(client, deleted, expected, 6, 40);
    if (got !== undefined && this.deleteLanded(deleted, expected, got)) {
      hilog.info(DOMAIN, TAG, 'deleteBeforeCursor n=%{public}d expected=%{public}s got=%{public}s verified via=sync',
        n, expected, got);
      return true;
    }
    // sync 空操作：部分宿主的 deleteForwardSync 不生效，异步版可能有效（只补一次）
    try {
      const ok: boolean = await client.deleteForward(n);
      hilog.info(DOMAIN, TAG, 'deleteForward async ok=%{public}s n=%{public}d', String(ok), n);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'deleteForward async failed: %{public}s', (e as Error).message);
    }
    got = await this.waitDeleteVerified(client, deleted, expected, 6, 40);
    if (got !== undefined && this.deleteLanded(deleted, expected, got)) {
      hilog.info(DOMAIN, TAG, 'deleteBeforeCursor n=%{public}d expected=%{public}s got=%{public}s verified via=async',
        n, expected, got);
      return true;
    }
    hilog.warn(DOMAIN, TAG, 'deleteBeforeCursor n=%{public}d expected=%{public}s got=%{public}s unverified',
      n, expected, got === undefined ? '<unavailable>' : got);
    return false;
  }

  /** 删除是否落地：回读值 === 期望值（expected 为空时退化为「被删的那串已不在光标前」） */
  private deleteLanded(deleted: string, expected: string, got: string): boolean {
    if (deleted.length === 0) {
      return true;
    }
    if (expected.length > 0) {
      return got === expected;
    }
    return got !== deleted;
  }

  /**
   * 删除真值校验：轮询回读，直到光标前文本等于 expected（删成了）或轮次用完。
   * 返回最后一次回读值（调用方用 deleteLanded 判定），getBackward 不可用返回 undefined。
   */
  private async waitDeleteVerified(client: inputMethodEngine.InputClient, deleted: string,
    expected: string, tries: number, intervalMs: number): Promise<string | undefined> {
    if (deleted.length === 0) {
      return '';
    }
    let got: string = '';
    for (let i: number = 0; i < tries; i++) {
      const s: string | undefined = await this.readBackward(client,
        expected.length > 0 ? expected.length : deleted.length);
      if (s === undefined) {
        return undefined;
      }
      got = s;
      if (this.deleteLanded(deleted, expected, got)) {
        return got;
      }
      if (i < tries - 1) {
        await sleepMs(intervalMs);
      }
    }
    return got;
  }

  /**
   * 旧「插入真值校验」已删：组合态改走官方预上屏后，上屏只调一次 insertText，
   * 不做 getBackward 回读、也不补异步插入——那套回读+补插正是微信里双上屏的来源。
   */

  /** 读光标前 n 个字符（真值校验用）；接口不可用/抛异常返回 undefined，调用方走降级 */
  private async readBackward(client: inputMethodEngine.InputClient, n: number): Promise<string | undefined> {
    if (n <= 0) {
      return '';
    }
    try {
      const s: string | undefined = await client.getBackward(n);
      return s;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'getBackward failed n=%{public}d: %{public}s', n, (e as Error).message);
      return undefined;
    }
  }

  /** 两串的最长公共后缀长度（预上屏被部分改动时，只删真正还在的那截） */
  private commonSuffixLen(a: string, b: string): number {
    let k: number = 0;
    while (k < a.length && k < b.length && a.charCodeAt(a.length - 1 - k) === b.charCodeAt(b.length - 1 - k)) {
      k++;
    }
    return k;
  }

  /** 轮询光标索引，直到变化或轮次用完；返回最后一次读到的值 */
  private async waitCursorChange(client: inputMethodEngine.InputClient, before: number,
    tries: number, intervalMs: number): Promise<number> {
    let idx: number = await this.readCursorIndex(client);
    for (let i: number = 0; i < tries && before >= 0 && idx === before; i++) {
      await new Promise<void>((resolve: () => void) => {
        setTimeout(() => {
          resolve();
        }, intervalMs);
      });
      idx = await this.readCursorIndex(client);
    }
    return idx;
  }

  private async readCursorIndex(client: inputMethodEngine.InputClient): Promise<number> {
    try {
      return await client.getTextIndexAtCursor();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'cursor index read failed: %{public}s', (e as Error).message);
      return -1;
    }
  }

  /**
   * 删除已写入的预上屏。返回 false 说明该编辑框不支持删除，
   * 此时退回“组合态只显示在面板里”。
   *
   * 不依赖 getTextIndexAtCursor（微信恒回 0）：用 getBackward 取光标前的真实文本，
   * 与记录的 preeditText 比对——全等删 length；只共尾巴就删公共后缀长度；完全不共
   * 说明宿主里已经没有我们的预上屏，不删（删了会吃掉用户正文）。**确认删掉了才清零**
   * preeditLen/preeditText，否则残留的拼音再也没人删。
   */
  private async deletePreeditAsync(client: inputMethodEngine.InputClient): Promise<boolean> {
    const stored: string = this.preeditText;
    const known: number = stored.length > 0 ? stored.length : this.preeditLen;
    if (known === 0) {
      return true;
    }
    let n: number = known;
    if (stored.length > 0) {
      const tail: string | undefined = await this.readBackward(client, stored.length);
      if (tail === undefined) {
        hilog.warn(DOMAIN, TAG, 'preedit delete degraded (getBackward unavailable) blind n=%{public}d', known);
      } else if (tail === stored) {
        n = stored.length;
      } else {
        n = this.commonSuffixLen(stored, tail);
        if (n === 0) {
          // 宿主里光标前不是我们的预上屏（被宿主清掉/换了编辑框）：不删，只把自己的状态清掉，
          // 否则每次上屏都会卡在同一条 mismatch 上，拼音还可能被反复误删。
          hilog.warn(DOMAIN, TAG, 'preedit mismatch stored=%{public}s tail=%{public}s', stored, tail);
          this.preeditLen = 0;
          this.preeditText = '';
          return true;
        }
        hilog.info(DOMAIN, TAG, 'preedit partial match stored=%{public}s tail=%{public}s delete=%{public}d',
          stored, tail, n);
      }
    }
    const ok: boolean = await this.deleteBeforeCursor(client, n);
    if (ok) {
      // 只有确认删成功（或接口不可用的降级盲删）才清零
      this.preeditLen = 0;
      this.preeditText = '';
    } else {
      // 删不掉：别清零（残留拼音必须留给下一次删），也别再往宿主里塞预上屏
      this.inlinePreedit = false;
      hilog.warn(DOMAIN, TAG, '编辑框不支持删除，组合态改在面板显示');
    }
    return ok;
  }

  /**
   * 组合态回显：走官方预上屏（setPreviewTextSync）。
   *
   * 旧实现把拼音用 insertTextSync 真写进宿主正文、上屏前再 deleteForwardSync(n) 删掉；
   * 微信正文这类自绘宿主 getTextIndexAtCursor 恒 0、写入还可能被静默丢弃，于是又加了
   * 回读校验 + 异步补插，结果偶发「汉字上屏两次 + 提示失败」。官方通道下这些都不需要：
   * 组合态由宿主渲染，上屏一次 insertText 就把它替换掉。
   * 宿主不支持（12800011）→ previewOk=false，退化为「拼音只在候选窗显示、宿主零改动」。
   */
  private syncEditor(consumed: boolean): void {
    const client = this.client;
    if (client === undefined) {
      return;
    }
    const ctx = RimeEngine.context();
    if (consumed) {
      hilog.debug(DOMAIN, TAG, 'preedit="%{public}s" cands=%{public}d', ctx.preedit, ctx.candidates.length);
    }
    if (!this.previewOk || this.privateMode) {
      return;
    }
    const preedit: string = consumed ? ctx.preedit : '';
    this.enqueueEditorOp(async () => {
      try {
        client.setPreviewTextSync(preedit, this.previewRange());
        hilog.debug(DOMAIN, TAG, 'preview text len=%{public}d', preedit.length);
      } catch (e) {
        // 12800011：宿主没声明 isTextPreviewSupported。之后一律走面板内显示，宿主不再被写入。
        this.previewOk = false;
        hilog.warn(DOMAIN, TAG, 'setPreviewText unsupported, panel-only preedit: %{public}s', (e as Error).message);
      }
    });
  }

  // ---------------------------------------------------------------- 面板

  /**
   * 状态栏常驻小面板（spike）：只显示中/英。
   * 目的是验证 2in1 上第三方输入法能否创建并常驻 STATUS_BAR 面板。
   */
  // ------------------------------------------------ 状态浮窗位置

  /** 位置文件：只放状态浮窗坐标，避免和 settings-v2.json 的多进程写冲突 */
  private statusPosFile(): string {
    return `${this.context.filesDir}/statusbar-pos.json`;
  }

  private loadStatusPos(): void {
    let raw: string = '';
    try {
      raw = fs.readTextSync(this.statusPosFile()).trim();
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      // 13900002 = ENOENT：全新安装第一次启动没有这个文件，是正常状态，不是故障
      if (err.code === 13900002) {
        hilog.debug(DOMAIN, TAG, 'status pos: no record yet (first run)');
      } else {
        hilog.warn(DOMAIN, TAG, 'status pos load failed code=%{public}d msg=%{public}s', err.code, err.message);
      }
      return;
    }
    const parts: string[] = raw.split(' ');
    const x: number = parts.length >= 2 ? Number(parts[0]) : Number.NaN;
    const y: number = parts.length >= 2 ? Number(parts[1]) : Number.NaN;
    if (Number.isNaN(x) || Number.isNaN(y)) {
      hilog.warn(DOMAIN, TAG, 'status pos parse failed raw=%{public}s', raw);
      return;
    }
    this.statusPosVp = { x: x, y: y };
  }

  /** 纯文本落盘（"x y"，单位 vp）：避免 JSON 解析与多进程写 settings 的冲突 */
  private saveStatusPos(): void {
    const pos: PointVp | undefined = this.statusPosVp;
    if (pos === undefined) {
      return;
    }
    try {
      const file = fs.openSync(this.statusPosFile(), fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE
        | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, `${pos.x} ${pos.y}`);
      fs.closeSync(file);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'status pos save failed');
    }
  }

  /** 当前锚点（px）：记忆位置优先，否则右上角默认位；总是钳制在屏内 */
  private statusAnchorPx(w: number, h: number, density: number): PointVp {
    const d = display.getDefaultDisplaySync();
    const maxX: number = Math.max(0, d.width - w);
    const maxY: number = Math.max(0, d.height - h);
    const pos: PointVp | undefined = this.statusPosVp;
    if (pos === undefined) {
      this.statusAnchorSrc = "default";
      return {
        x: Math.max(0, d.width - w - Math.round(16 * density)),
        y: Math.round(16 * density)
      };
    }
    this.statusAnchorSrc = "mem";
    return {
      x: Math.min(maxX, Math.max(0, Math.round(pos.x * density))),
      y: Math.min(maxY, Math.max(0, Math.round(pos.y * density)))
    };
  }

  private handleStatusDrag(dx: number, dy: number, phase: StatusDragPhase): void {
    const panel = this.statusPanel;
    if (panel === undefined) {
      return;
    }
    const d = display.getDefaultDisplaySync();
    const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
    const w: number = Math.round(this.statusSizeVp.w * density);
    const h: number = Math.round(this.statusSizeVp.h * density);

    if (phase === 'toggleKeyboard') {
      // 长按状态浮窗：召唤/收起屏幕键盘（平板模式没有物理键盘时用）
      this.toggleKeyboardPanel();
      return;
    }

    if (phase === 'reset') {
      // 双击回到右上角默认位：必须用真实尺寸，否则 w/h 传 0 会把窗口推到屏幕右外侧
      this.statusPosVp = undefined;
      try {
        fs.unlinkSync(this.statusPosFile());
      } catch (e) {
        // 文件不存在就算了
      }
      const def: PointVp = this.statusAnchorPx(w, h, density);
      panel.moveTo(def.x, def.y).catch((e: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'status reset moveTo failed code=%{public}d', e.code);
      });
      hilog.info(DOMAIN, TAG, 'status pos reset to default %{public}d,%{public}d', def.x, def.y);
      return;
    }

    if (phase === 'start') {
      this.statusDragging = true;
      // 起点锁存：只用这一次算窗口真实位置。拖动期间 move 会改写 statusPosVp，
      // 后续位移必须基于锁存值，否则局部/状态坐标会随窗口移动自我抵消。
      this.statusDragBase = this.statusAnchorPx(w, h, density);
      this.statusDragAt = 0;
      this.statusDragLastDx = 0;
      this.statusDragLastDy = 0;
      this.statusAppliedX = this.statusDragBase.x;
      this.statusAppliedY = this.statusDragBase.y;
      return;
    }

    if (phase === 'move') {
      // 记住最近一帧：节流只用于合并中间帧，end 一定用最后值收尾
      this.statusDragLastDx = dx;
      this.statusDragLastDy = dy;
      const now: number = Date.now();
      // 跟手优先：首帧立即应用；之后最小间隔 8ms（≈120fps）。
      // 页面已每帧上报，这里只做合并，真正防积压靠 moveStatusPanel 串行化。
      if (this.statusDragAt !== 0 && now - this.statusDragAt < 8) {
        return;
      }
      this.statusDragAt = now;
      this.applyStatusDragTarget();
      return;
    }

    // end：先按最后一帧收尾（即便刚才被节流跳过，最后目标必达），再落盘
    this.statusDragLastDx = dx;
    this.statusDragLastDy = dy;
    this.statusDragAt = 0;
    this.statusDragging = false;
    this.applyStatusDragTarget();
    this.applyPendingStatusSize();
    this.saveStatusPos();
    const pos: PointVp | undefined = this.statusPosVp;
    if (pos !== undefined) {
      hilog.info(DOMAIN, TAG, 'status pos saved %{public}s,%{public}s', String(Math.round(pos.x)),
        String(Math.round(pos.y)));
    }
  }

  /** 起点 + 最近一帧位移 → 窗口目标（钳制屏内），目标变了才发 moveTo */
  private applyStatusDragTarget(): void {
    const d = display.getDefaultDisplaySync();
    const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
    const w: number = Math.round(this.statusSizeVp.w * density);
    const h: number = Math.round(this.statusSizeVp.h * density);
    const maxX: number = Math.max(0, d.width - w);
    const maxY: number = Math.max(0, d.height - h);
    const nx: number = Math.min(maxX, Math.max(0,
      this.statusDragBase.x + Math.round(this.statusDragLastDx * density)));
    const ny: number = Math.min(maxY, Math.max(0,
      this.statusDragBase.y + Math.round(this.statusDragLastDy * density)));
    if (nx === this.statusAppliedX && ny === this.statusAppliedY) {
      return;
    }
    this.statusAppliedX = nx;
    this.statusAppliedY = ny;
    this.statusPosVp = { x: nx / density, y: ny / density };
    hilog.info(DOMAIN, TAG, 'status drag move x=%{public}d y=%{public}d', nx, ny);
    this.moveStatusPanel(nx, ny);
  }

  /**
   * moveTo 串行化：上一次未完成时只更新「最新目标」，resolve 后补发一次。
   * 直接 .moveTo 逐帧排队会让旧帧晚到、新帧早到 → 拖动中回跳/晃动。
   */
  private moveStatusPanel(x: number, y: number): void {
    const panel = this.statusPanel;
    if (panel === undefined || this.statusMoveToPending) {
      this.statusMoveToTarget = { x: x, y: y };
      return;
    }
    this.statusMoveToPending = true;
    panel.moveTo(x, y).then(() => {
      this.statusMoveToPending = false;
      const t: PointVp | undefined = this.statusMoveToTarget;
      this.statusMoveToTarget = undefined;
      if (t !== undefined) {
        this.moveStatusPanel(t.x, t.y);
      }
    }).catch((e: BusinessError) => {
      this.statusMoveToPending = false;
      const t: PointVp | undefined = this.statusMoveToTarget;
      this.statusMoveToTarget = undefined;
      hilog.warn(DOMAIN, TAG, 'status drag moveTo failed code=%{public}d', e.code);
      if (t !== undefined) {
        this.moveStatusPanel(t.x, t.y);
      }
    });
  }

  /** 拖动结束后补一次拖动期间积压的 resize；尺寸变了要按新边界重算位置并落盘 */
  private applyPendingStatusSize(): void {
    const pend: SizeVp | undefined = this.statusSizePendingVp;
    if (pend === undefined) {
      return;
    }
    this.statusSizePendingVp = undefined;
    const panel = this.statusPanel;
    if (panel === undefined) {
      return;
    }
    const d = display.getDefaultDisplaySync();
    const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
    const w: number = Math.max(1, Math.round(pend.w * density));
    const h: number = Math.max(1, Math.round(pend.h * density));
    panel.resize(w, h).then(() => {
      this.applyStatusDragTarget();
      this.saveStatusPos();
      hilog.info(DOMAIN, TAG, 'status size applied at end %{public}dx%{public}d', w, h);
    }).catch((e: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'status resize failed code=%{public}d msg=%{public}s', e.code, e.message);
    });
  }

  private async createStatusBarOnce(): Promise<void> {
    hilog.info(DOMAIN, TAG, 'status create entered ready=%{public}s panel=%{public}s',
      String(this.statusReady), String(this.statusPanel !== undefined));
    if (this.statusReady) {
      // 会话重新开始：面板已建好，直接再显示一次
      const existing = this.statusPanel;
      if (existing !== undefined) {
        // show() 在窗口被平台作废时会**既不 resolve 也不 reject**（真机 2026-12-11 19:16
        // 实测：状态条窗口 dump 为空，日志只有 watchdog force hide，没有任何异常）。
        // 所以这里必须带超时：等不到就当作句柄失效，丢掉重建。
        const refreshed: boolean = await withTimeout(existing.show(), 800);
        if (refreshed) {
          return;
        }
        hilog.warn(DOMAIN, TAG, 'status bar re-show timed out, destroying and rebuilding');
        // 不能只清字段：旧面板没 destroy 时平台槽位仍被占用，重建必失败
        await this.destroyStatusBarHandle();
      } else {
        // 空句柄或句柄已失效：清标志走下面的重建路径
        this.statusPanel = undefined;
        this.statusReady = false;
      }
    }
    try {
      const info: inputMethodEngine.PanelInfo = {
        type: inputMethodEngine.PanelType.STATUS_BAR,
        flag: inputMethodEngine.PanelFlag.FLG_FIXED
      };
      const panel: inputMethodEngine.Panel | undefined = await withTimeoutValue(
        inputMethodEngine.getInputMethodAbility().createPanel(this.context, info), 1500);
      if (panel === undefined) {
        hilog.warn(DOMAIN, TAG, 'status createPanel timed out');
        return;
      }
      hilog.info(DOMAIN, TAG, 'status panel created');
      const d = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      await panel.setUiContent('inputmethod/pages/StatusBar', panelStorage);
      hilog.info(DOMAIN, TAG, 'status content set');
      await panel.resize(Math.round(84 * density), Math.round(30 * density));
      // 位置：有记忆位置就恢复（钳制在屏内），否则默认右上角，避开候选窗
      this.loadStatusPos();
      const start: PointVp = this.statusAnchorPx(Math.round(84 * density),
        Math.round(30 * density), density);
      await panel.moveTo(start.x, start.y);
      const shown: boolean = await withTimeout(panel.show(), 800);
      if (!shown) {
        hilog.warn(DOMAIN, TAG, 'status bar show timed out, dropping handle');
        this.statusPanel = undefined;
        this.statusReady = false;
        return;
      }
      this.statusPanel = panel;
      this.statusReady = true;
      // 状态窗口自己算展开/收起的尺寸（符号面板），这里只负责 resize + 右上角锚定
      RimeEngine.setStatusResizeSink((w: number, h: number) => this.applyStatusSize(w, h));
      // 状态窗里的「⌨」按钮 / 长按 中英：走同一条弹收通道（面板句柄只在扩展侧）
      RimeEngine.setKeyboardToggleSink(() => this.toggleKeyboardPanel());
      // 状态窗「全/半」chip：页面只发请求，持久化 + 引擎选项在这里做
      RimeEngine.setFullShapeRequestSink((on: boolean) => this.applyFullShape(on));
      // 拖动通道：页面只报增量(vp)，这里换算成 px 并 moveTo；松手时钳制 + 落盘
      onStatusDrag((dx: number, dy: number, phase: StatusDragPhase) => {
        this.handleStatusDrag(dx, dy, phase);
      });
      hilog.info(DOMAIN, TAG, 'status bar panel ready at %{public}dx%{public}d', d.width, d.height);
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'status bar panel failed: code=%{public}d msg=%{public}s',
        err.code, err.message);
    }
  }

  private async hideStatusBar(): Promise<void> {
    const panel = this.statusPanel;
    if (panel === undefined) {
      return;
    }
    try {
      await panel.hide();
      hilog.info(DOMAIN, TAG, 'status bar hidden');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'status bar hide failed');
    }
  }

  /**
   * 只用于 create / re-show 超时的兜底：彻底释放状态条句柄后重建。
   * 设置显隐路径**不调用**（同一会话内 hide/destroy 后再 create STATUS_BAR 会超时）。
   * destroyPanel 也可能因句柄已失效报错，这里只记日志不抛。
   */
  private async destroyStatusBarHandle(): Promise<void> {
    const panel = this.statusPanel;
    this.statusPanel = undefined;
    this.statusReady = false;
    if (panel === undefined) {
      return;
    }
    try {
      await inputMethodEngine.getInputMethodAbility().destroyPanel(panel);
      hilog.info(DOMAIN, TAG, 'status bar handle destroyed');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'status bar destroy failed: %{public}s', (e as Error).message);
    }
  }

  /** 串行执行状态条显隐操作：设置页快速连点时不会并发 create/destroy */
  private enqueueStatusBarOp(op: () => Promise<void>): void {
    this.statusBarOp = this.statusBarOp.then(op).catch((e: Error) => {
      hilog.warn(DOMAIN, TAG, 'status bar op failed: %{public}s', e.message);
    });
  }

  /**
   * 折叠状态条：设置关闭时**不 hide / 不 destroy**（同一会话内 hide/destroy 后再 create
   * STATUS_BAR，平台不返回，真机实测 `status createPanel timed out`），只把窗口缩成 1×1。
   * 页面侧靠 panelStorage[KEY_STATUS_HIDDEN] 停止 requestStatusSize，避免被撑回去。
   */
  private async collapseStatusBar(): Promise<void> {
    this.statusBarHidden = true;
    panelStorage.setOrCreate<boolean>(KEY_STATUS_HIDDEN, true);
    const panel = this.statusPanel;
    if (panel === undefined) {
      hilog.info(DOMAIN, TAG, 'status bar collapse deferred (no panel)');
      return;
    }
    try {
      await panel.resize(1, 1);
      hilog.info(DOMAIN, TAG, 'status bar collapsed (setting)');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'status bar collapse resize failed: %{public}s', (e as Error).message);
    }
  }

  /** 恢复状态条：按密度 resize 回 84×30 并恢复记忆位置（不 show、不 create） */
  private async restoreStatusBar(): Promise<void> {
    this.statusBarHidden = false;
    panelStorage.setOrCreate<boolean>(KEY_STATUS_HIDDEN, false);
    const panel = this.statusPanel;
    if (panel === undefined) {
      return;
    }
    try {
      const d = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      const w: number = Math.round(84 * density);
      const h: number = Math.round(30 * density);
      await panel.resize(w, h);
      this.loadStatusPos();
      const pos: PointVp = this.statusAnchorPx(w, h, density);
      await panel.moveTo(pos.x, pos.y);
      hilog.info(DOMAIN, TAG, 'status bar restored (setting)');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'status bar restore failed: %{public}s', (e as Error).message);
    }
  }

  /**
   * 设置事件里的状态条显隐（只动状态窗，不触发部署）。
   *
   * 关闭：折叠成 1×1（不 hide/destroy；同会话内 hide/destroy 后再 create STATUS_BAR 会超时）；
   *       页面靠 panelStorage[KEY_STATUS_HIDDEN] 停止 requestStatusSize。
   * 打开：有句柄就按 84×30 + 记忆位置恢复；无句柄（跨会话/首次）才 createStatusBarOnce。
   * 会话结束 endSession 仍走 hideStatusBar()，跨会话复用；destroyStatusBarHandle 仅用于
   * create/re-show 超时的兜底。
   */
  private applyStatusBarVisibility(want: boolean): void {
    if (!STATUS_BAR_PANEL_ENABLED) {
      return;
    }
    this.enqueueStatusBarOp(async () => {
      if (!want) {
        if (this.statusBarHidden && this.statusPanel !== undefined) {
          hilog.debug(DOMAIN, TAG, 'status bar already collapsed');
          return;
        }
        await this.collapseStatusBar();
        return;
      }
      await this.restoreStatusBar();
      if (this.statusPanel !== undefined) {
        return;
      }
      if (this.client === undefined) {
        hilog.info(DOMAIN, TAG, 'status bar visibility -> visible deferred (no session)');
        return;
      }
      await this.createStatusBarOnce();
      hilog.info(DOMAIN, TAG, 'status bar re-enabled');
    });
  }

  /**
   * 全角/半角统一入口（状态条 chip / Ctrl+Shift+J）：先落设置（跨进程一致），
   * 再打到引擎选项并 publish。设置事件路径不用再处理（applySettings 已含 full_shape）。
   */
  private applyFullShape(on: boolean): void {
    const s: RimeSettings = loadSettings(this.context);
    s.fullShape = on === true;
    const saved: boolean = saveSettings(this.context, s);
    const applied: boolean = RimeEngine.setFullShape(on === true);
    hilog.info(DOMAIN, TAG, 'full_shape setting -> %{public}s saved=%{public}s applied=%{public}s',
      String(on === true), String(saved), String(applied));
  }

  /** 状态窗口按页面报的 vp 尺寸 resize，并保持右上角贴边（展开符号面板时变宽变高） */
  private applyStatusSize(vpWidth: number, vpHeight: number): void {
    const panel = this.statusPanel;
    if (panel === undefined) {
      return;
    }
    try {
      const d = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      const w: number = Math.max(1, Math.round(vpWidth * density));
      const h: number = Math.max(1, Math.round(vpHeight * density));
      this.statusSizeVp = { w: vpWidth, h: vpHeight };
      const anchor: PointVp = this.statusAnchorPx(w, h, density);
      const x: number = anchor.x;
      const y: number = anchor.y;
      hilog.info(DOMAIN, TAG, 'status anchor src=%{public}s x=%{public}d y=%{public}d w=%{public}d h=%{public}d',
        this.statusAnchorSrc, x, y, w, h);
      if (this.statusDragging) {
        // 拖动中不 resize 也不 moveTo：锚点移动会把正在拖的窗口拉回右上角（真机 19:16 松手回跳）
        this.statusSizePendingVp = { w: vpWidth, h: vpHeight };
        hilog.info(DOMAIN, TAG, 'status size deferred (dragging) vp=%{public}sx%{public}s',
          String(vpWidth), String(vpHeight));
        return;
      }
      panel.resize(w, h).then(() => {
        panel.moveTo(x, y).catch((e: BusinessError) => {
          hilog.warn(DOMAIN, TAG, 'status moveTo failed code=%{public}d', e.code);
        });
      }).catch((e: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'status resize failed code=%{public}d msg=%{public}s', e.code, e.message);
      });
      hilog.info(DOMAIN, TAG, 'status size %{public}dx%{public}d vp=%{public}sx%{public}s',
        w, h, String(vpWidth), String(vpHeight));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'apply status size failed');
    }
  }

  /**
   * inputStart 的续段：首装/升级时先把「正在准备词库」面板亮出来，再起引擎。
   *
   * 拆成 async 是因为面板 show 本身是异步的，而 ensureReady 里的部署是同步阻塞
   * NAPI（真机 40~60s 才返回）：必须等面板真正显示、页面渲染过一帧后再调
   * ensureReady，否则用户在整个部署期间只能看到一块空白。
   */
  private async startSession(): Promise<void> {
    // 首装/升级时引擎可能已经 ready（索引随包），但部署还没跑 —— 用 deployPending 判断，
    // 否则面板会被跳过（真机 2026-12-11 17:14 复现：部署 13s、面板一次没出现）。
    const deployPending: boolean = RimeEngine.deployPending();
    const bootPending: boolean = (!RimeEngine.isReady() || deployPending) && !this.privateMode && !this.asciiField
      && !this.keyboardVisible && !this.keyboardSwitching;
    hilog.info(DOMAIN, TAG, 'boot gate pending=%{public}s ready=%{public}s deployPending=%{public}s private=%{public}s ascii=%{public}s kbd=%{public}s/%{public}s',
      String(bootPending), String(RimeEngine.isReady()), String(deployPending), String(this.privateMode),
      String(this.asciiField), String(this.keyboardVisible), String(this.keyboardSwitching));
    if (!bootPending) {
      this.startEngineInit();
      return;
    }
    // 首装面板只在「真首装」（引擎没 ready，或用户目录还没有部署戳）时提前亮。
    // 引擎已就绪且 `.deployed` 在：这是换皮肤/热重载/补丁待部署，deployEngine 通常
    // 100~300ms 就返回（真机 ready 仅 215ms），没有同步阻塞整段部署的风险，
    // 提前 show 面板只会白闪一帧「正在准备词库…」，直接起引擎即可。
    const firstInstall: boolean = !RimeEngine.isReady() || !RimeEngine.hasDeployStamp();
    if (!firstInstall) {
      hilog.info(DOMAIN, TAG, 'boot gate quiet (ready=%{public}s stamp=%{public}s pending=%{public}s) skip boot panel',
        String(RimeEngine.isReady()), String(RimeEngine.hasDeployStamp()), String(deployPending));
      this.startEngineInit();
      return;
    }
    // 真首装：部署是同步阻塞 NAPI（真机 40~60s），面板必须在 deployEngine 之前 show，
    // 且要等页面渲染过一帧，否则用户在整个部署期间只看到一块空白。
    await this.showDeployStatusPanel();
    if (this.client === undefined) {
      // 等面板的这一下里会话已经结束（inputStop）：不要再起引擎、也不要再动面板
      this.deployStatusPanel = false;
      return;
    }
    // 面板 show 完不等于页面已经画过：再让出一帧，否则部署的同步阻塞会把首帧渲染一起吃掉。
    // 这里用 setTimeout 而不是 await Promise：部署一旦开始就永远等不到后者的回调。
    setTimeout(() => {
      this.startEngineInit();
    }, 200);
  }

  /** 真正起引擎：必须在首装提示显示完（或本就不需要提示）之后调用 */
  private startEngineInit(): void {
    if (this.client === undefined) {
      this.deployStatusPanel = false;
      return;
    }
    // 设置必须在建会话前读：候选数/注释/皮肤都在 init 时被用掉，
    // 先 init 后读会先按默认值（9 条）渲染一帧。
    loadSettings(this.context);
    RimeEngine.reconcilePageSize(this.context, prepareUserData(this.context));
    if (STATUS_BAR_PANEL_ENABLED) {
      // 状态栏面板只能在会话内显示（脱离会话 show() 报 12800003），所以在 inputStart 创建。
      // hmrime/show_status_bar=false 时不创建窗口（也不报错）；true 才建/复用。
      this.statusBarWant = loadSettings(this.context).showStatusBar !== false;
      if (this.statusBarWant) {
        // 恢复跨会话不变量：先清折叠键，页面才允许 requestStatusSize
        this.statusBarHidden = false;
        panelStorage.setOrCreate<boolean>(KEY_STATUS_HIDDEN, false);
        this.createStatusBarOnce();
      } else if (this.statusPanel !== undefined) {
        // 已有句柄（跨会话复用的隐藏窗）：折叠，不重建
        void this.collapseStatusBar();
      } else {
        this.statusBarHidden = true;
        panelStorage.setOrCreate<boolean>(KEY_STATUS_HIDDEN, true);
        hilog.info(DOMAIN, TAG, 'status bar disabled by setting, skip create');
      }
    }
    RimeEngine.setCommitSink((text: string) => {
      this.insertAndClear(text);
    });
    RimeEngine.ensureReady(this.context)
      .then((ok: boolean) => {
        hilog.info(DOMAIN, TAG, 'engine ready=%{public}s', String(ok));
        if (!ok) {
          hilog.error(DOMAIN, TAG, 'engine unavailable: %{public}s', RimeEngine.errorMessage());
        }
        // 诊断：会话起始时的中英态。16:05 出现过一次「force-stop 后首会话直接英文上屏」，
        // 之后再没复现；留下这行日志（含字段态）以便下次复现时判断是引擎残留还是字段级 ascii。
        hilog.info(DOMAIN, TAG, 'session start ascii=%{public}s asciiField=%{public}s',
          String(RimeEngine.isAscii()), String(this.asciiField));
        this.lastDeployedStamp = this.deployedStamp();
        RimeEngine.publish();
        this.syncSubtypeSchema();
        // 部署结束（成功或失败）都要把首装提示交还给候选条/看门狗
        this.releaseBootPanel();
      })
      .catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'ensureReady failed: %{public}s', err.message);
        this.releaseBootPanel();
      });
    this.startSettingsPolling();
    this.startUserDictPolling();
    // 与 rime 一致：候选窗只在「有组合、有候选」时出现。
    // 获得焦点就弹窗会一直挂在编辑区上方挡住内容，所以这里先确保它是收起的，
    // 等第一次按键产生 preedit/候选时由 updatePanelVisibility() 拉起。
    // 用 force 版本：切窗时 panelVisible 标志可能是失真的（上一会话未收到 inputStop）。
    // 首装提示还挂在屏上时绝不能走这里：forceHidePanel 会 clearPanelStorage 把提示清掉。
    if (!this.deployStatusPanel) {
      this.forceHidePanel();
      // 切窗/重新聚焦时，上一会话留下的「部署完成」「部署中」会挂在空候选框里，先清空。
      panelStorage.setOrCreate(KEY_STATUS, '');
    }
  }

  /**
   * 引擎未就绪（首装/升级）时，在开始部署之前先把「正在准备词库」静态面板亮出来。
   *
   * 关键顺序：写状态 → 建窗 → show → 让页面渲染一帧 → 再调用方去 ensureReady。
   * 部署一旦开始，JS 线程就停在 deployEngine 里，这之后任何 await/setTimeout
   * 都跑不到，面板再想 show 也没机会——用户看到的就是一片空白。
   */
  private async showDeployStatusPanel(): Promise<void> {
    this.deployStatusPanel = true;
    // 不用 forceHidePanel：它会 hide().then(shrink 4x4)，和下面的 resize+show 抢同一个窗口，
    // 慢到的 4x4 会把刚显示的提示裁成一个小点。这里只复位标志与内容，窗口复用。
    this.panelVisible = false;
    this.keyboardVisible = false;
    this.keyboardSwitching = false;
    this.lastPanelHideAt = Date.now();
    RimeEngine.clearPanelStorage();
    panelStorage.setOrCreate(KEY_STATUS, DEPLOY_WAIT_TEXT);
    try {
      await this.createPanelOnce();
    } catch (e) {
      this.deployStatusPanel = false;
      hilog.warn(DOMAIN, TAG, 'boot panel create failed: %{public}s', (e as Error).message);
      return;
    }
    const panel = this.panel;
    if (panel === undefined) {
      this.deployStatusPanel = false;
      hilog.warn(DOMAIN, TAG, 'boot panel missing after create (panelReady=%{public}s)', String(this.panelReady));
      return;
    }
    try {
      hilog.info(DOMAIN, TAG, 'boot panel created (panelReady=%{public}s)', String(this.panelReady));
      await this.ensurePanelSize(panel);
      await panel.show();
      this.panelVisible = true;
      // 光标位置通常还没到（inputStart 先于 cursorContextChange），先按已知坐标摆；
      // 收到 cursorContextChange 时 panelVisible 会让 placePanel 再修正一次。
      this.placePanel();
      hilog.info(DOMAIN, TAG, 'deploy status panel shown before deploy');
    } catch (e) {
      this.deployStatusPanel = false;
      hilog.warn(DOMAIN, TAG, 'deploy status panel show failed: %{public}s', (e as Error).message);
    }
  }

  /**
   * 引擎就绪/失败后释放首装提示：有组合态就交回候选条，否则收起面板。
   * 部署失败时保留错误条与「重试」，不能一收了之。
   */
  private releaseBootPanel(): void {
    hilog.info(DOMAIN, TAG, 'boot panel release entered active=%{public}s visible=%{public}s',
      String(this.deployStatusPanel), String(this.panelVisible));
    if (!this.deployStatusPanel) {
      return;
    }
    this.deployStatusPanel = false;
    const err: string = String(panelStorage.get<string>(KEY_ERROR) ?? '');
    if (err.length > 0) {
      hilog.info(DOMAIN, TAG, 'deploy status panel released (error kept)');
      this.updatePanelVisibility();
      return;
    }
    panelStorage.setOrCreate(KEY_STATUS, '');
    const ctx = RimeEngine.context();
    if (ctx.preedit.length > 0 || ctx.candidates.length > 0) {
      this.updatePanelVisibility();
      return;
    }
    this.forceHidePanel();
    hilog.info(DOMAIN, TAG, 'deploy status panel released');
  }

  private async createPanelOnce(): Promise<void> {
    if (this.panelReady) {
      return;
    }
    // 优先浮动面板（能跟着光标走）；部分设备/模式只允许固定面板，失败则回退。
    let panel: inputMethodEngine.Panel | undefined = undefined;
    const floating: inputMethodEngine.PanelInfo = {
      type: inputMethodEngine.PanelType.SOFT_KEYBOARD,
      flag: inputMethodEngine.PanelFlag.FLG_FLOATING
    };
    try {
      panel = await inputMethodEngine.getInputMethodAbility().createPanel(this.context, floating);
      hilog.info(DOMAIN, TAG, 'floating panel created');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'floating panel rejected: %{public}s', (e as Error).message);
      const fixed: inputMethodEngine.PanelInfo = {
        type: inputMethodEngine.PanelType.SOFT_KEYBOARD,
        flag: inputMethodEngine.PanelFlag.FLG_FIXED
      };
      panel = await inputMethodEngine.getInputMethodAbility().createPanel(this.context, fixed);
      hilog.info(DOMAIN, TAG, 'fixed panel created');
    }
    this.panel = panel;
    await panel.setUiContent('inputmethod/pages/Panel', panelStorage);
    // 面板尺寸单位是 px，而页面里的字号/内边距是 vp：必须按屏幕密度换算，
    // 否则在 3x 屏上 560x64 只有 187x21 vp，内容会被裁掉（表现为“面板空白”）。
    let width = PANEL_WIDTH;
    let height = PANEL_HEIGHT;
    try {
      const d = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      width = Math.min(this.panelVpWidth * density, d.width);
      // 用「上次/当前上报的高度」而不是固定 72：竖排 9 条候选要 ~210vp，
      // 建窗时先按 72 建再等面板上报，会出现「先按横排高度亮一下就收/压住候选」。
      height = Math.round(Math.max(PANEL_HEIGHT, this.panelVpHeight) * density);
      hilog.info(DOMAIN, TAG, 'display %{public}dx%{public}d density=%{public}s',
        d.width, d.height, String(density));
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'getDefaultDisplaySync failed');
    }
    await panel.resize(Math.round(width), height);
    this.panelReady = true;
    hilog.info(DOMAIN, TAG, 'panel ready %{public}dx%{public}d', width, height);
  }

  /**
   * 面板按内容上报宽度（vp）。窗口 resize 的单位是 px，这里统一换算；
   * 宽度变化后重新摆位，保证右边缘不越界。
   */
  private applyPanelWidth(vpWidth: number): void {
    const panel = this.panel;
    if (panel === undefined) {
      return;
    }
    // 键盘模式下这个面板就是键盘：候选页上报的宽度不能把它缩回候选条尺寸
    if (this.keyboardVisible || this.keyboardSwitching) {
      return;
    }
    // 面板宽度上限不再写死：候选多的时候（page_size=9）内容会超过 560vp，
    // 硬夹到 560 会把最右侧的翻页/候选裁掉。改成「屏幕宽度 - 两侧留白」。
    const d0 = display.getDefaultDisplaySync();
    const density0: number = d0.densityPixels > 0 ? d0.densityPixels : 1;
    const maxVp: number = Math.max(200, Math.floor(d0.width / density0) - 24);
    const clamped: number = Math.max(200, Math.min(vpWidth, maxVp));
    if (Math.abs(clamped - this.panelVpWidth) < 2) {
      return;
    }
    const shrinking: boolean = clamped < this.panelVpWidth;
    this.panelVpWidth = clamped;
    this.schedulePanelResize(shrinking);
  }

  private applyPanelHeight(vpHeight: number): void {
    const panel = this.panel;
    if (panel === undefined) {
      return;
    }
    // 键盘模式下高度由键盘页决定；候选页的空上下文收网同样不能作用在键盘上
    if (this.keyboardVisible || this.keyboardSwitching) {
      return;
    }
    const clamped: number = Math.max(56, Math.min(vpHeight, 360));
    const shrinking: boolean = clamped < this.panelVpHeight;
    this.panelVpHeight = clamped;
    this.schedulePanelResize(shrinking);
  }

  /**
   * 宽高 resize 合并调度：applyPanelWidth/Height 各自只更新缓存宽高，
   * 微任务里跑一次 doPanelResize，把背靠背的两次异步 resize 合并成一次，
   * 避免中间尺寸乱序导致窗口停在错误尺寸。
   *
   * 方向分两路：变大立即（微任务），变小 debounce（等 200ms 内容稳定后再收），
   * 消除「内容已缩小、窗口还没收」那一两帧的空白 + 突然收紧抖动。
   */
  private schedulePanelResize(shrink: boolean): void {
    if (shrink) {
      if (this.shrinkTimer >= 0) {
        clearTimeout(this.shrinkTimer);
      }
      this.shrinkTimer = setTimeout(() => {
        this.shrinkTimer = -1;
        this.doPanelResize();
      }, 200);
      return;
    }
    if (this.resizePending) {
      return;
    }
    this.resizePending = true;
    Promise.resolve().then(() => {
      this.resizePending = false;
      this.doPanelResize();
    });
  }

  private doPanelResize(): void {
    const panel = this.panel;
    if (panel === undefined) {
      return;
    }
    try {
      const d = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      const w: number = Math.round(Math.min(this.panelVpWidth * density, d.width));
      const h: number = Math.round(this.panelVpHeight * density);
      panel.resize(w, h)
        .then(() => {
          hilog.info(DOMAIN, TAG, 'panel resized %{public}dx%{public}d vp=%{public}dx%{public}d',
            w, h, this.panelVpWidth, this.panelVpHeight);
          const ctx = RimeEngine.context();
          // 首装提示还在屏上时不算空：这是部署前唯一能看到进度的地方
          const empty: boolean = ctx.preedit.length === 0 && ctx.candidates.length === 0
            && !this.deployStatusPanel;
          if (empty) {
            // 空内容还挂在屏幕上（切窗、提交完成、状态文字过期）看起来就像"输入法卡住"，
            // 面板自己报高度时就是收网的时机：窗口还在但已经没内容了，直接收起。
            hilog.info(DOMAIN, TAG, 'panel empty, force hide');
            this.forceHidePanel();
            return;
          }
          if (this.panelVisible) {
            this.placePanel();
          }
        })
        .catch((err: Error) => {
          hilog.error(DOMAIN, TAG, 'panel resize failed: %{public}s', err.message);
        });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'doPanelResize failed');
    }
  }

  /** 设置页与扩展不同进程，轮询重读才能让改动在当前会话内生效 */
  private startSettingsPolling(): void {
    if (this.settingsTimer >= 0) {
      return;
    }
    // 不再轮询：跨进程各有一份沙箱文件，轮询会把设置窗口刚推送的值覆盖回旧值
    loadSettings(this.context);
    // 本进程的沙箱里可能还没有设置文件（首次加载/重装），主动向应用进程要一份，
    // 拿到后走 subscribeSettings 的既有路径落盘并打到引擎上。
    requestSettings();
  }

  private stopSettingsPolling(): void {
    if (this.settingsTimer >= 0) {
      clearInterval(this.settingsTimer);
      this.settingsTimer = -1;
      if (this.userDictTimer >= 0) {
        clearInterval(this.userDictTimer);
        this.userDictTimer = -1;
      }
    }
  }

  /** 每 60s 记一次进程内存（PSS，单位 KB），用于长期观察泄漏 */
  /**
   * 执行设置窗口下发的维护请求（部署 / 重置并重装数据 / 清空学习记录）。
   * 这三件事都必须在本进程做：方案数据在本进程沙箱、librime 会话也在本进程。
   * 用序号而不是布尔量，避免"重复点击被合并"和"错过一次请求"。
   */
  private runMaintenance(s: RimeSettings): void {
    if (this.lastDeploySeq < 0 && this.lastResetSeq < 0 && this.lastClearSeq < 0) {
      this.lastDeploySeq = s.deploySeq ?? 0;
      this.lastResetSeq = s.resetSeq ?? 0;
      this.lastClearSeq = s.clearSeq ?? 0;
      return;
    }
    const deploy: boolean = (s.deploySeq ?? 0) > this.lastDeploySeq;
    const reset: boolean = (s.resetSeq ?? 0) > this.lastResetSeq;
    const clear: boolean = (s.clearSeq ?? 0) > this.lastClearSeq;
    this.lastDeploySeq = s.deploySeq ?? this.lastDeploySeq;
    this.lastResetSeq = s.resetSeq ?? this.lastResetSeq;
    this.lastClearSeq = s.clearSeq ?? this.lastClearSeq;
    if (!deploy && !reset && !clear) {
      return;
    }
    const seq: number = reset ? (s.resetSeq ?? 0)
      : (clear ? (s.clearSeq ?? 0) : (s.deploySeq ?? 0));
    if (this.maintenanceBusy) {
      hilog.warn(DOMAIN, TAG, 'maintenance busy, request dropped: deploy=%{public}s reset=%{public}s',
        String(deploy), String(reset));
      writeDeployStatus(this.context, {
        seq: seq, state: 'error', message: 'maintenance busy', updated: Date.now()
      });
      return;
    }
    this.maintenanceBusy = true;
    hilog.info(DOMAIN, TAG, 'maintenance start deploy=%{public}s reset=%{public}s clear=%{public}s seq=%{public}d',
      String(deploy), String(reset), String(clear), seq);
    writeDeployStatus(this.context, {
      seq: seq, state: 'running', message: '部署中', updated: Date.now()
    });
    const task: Promise<void> = reset
      ? RimeEngine.runResetAll(this.context)
      : (clear ? RimeEngine.runResetUser(this.context) : RimeEngine.runRedeploy(this.context));
    task.then(() => {
      hilog.info(DOMAIN, TAG, 'maintenance done seq=%{public}d', seq);
      // 维护会重建 build：回到会话时必须把「用户设置」重新打回引擎，
      // 否则会退回数据默认值（page_size=9、simplifier 关闭 → 繁体），表现为"重新部署后配置变了"。
      this.reapplySettingsAfterMaintenance();
      writeDeployStatus(this.context, {
        seq: seq, state: 'done', message: '部署完成', updated: Date.now()
      });
    }).catch((e: Error) => {
      hilog.error(DOMAIN, TAG, 'maintenance failed: %{public}s', e.message);
      writeDeployStatus(this.context, {
        seq: seq, state: 'error', message: e.message, updated: Date.now()
      });
    }).finally(() => {
      this.maintenanceBusy = false;
    });
  }

  /** 部署/重置完成后把设置重新应用到引擎，并恢复面板 */
  private reapplySettingsAfterMaintenance(): void {
    try {
      const s: RimeSettings = loadSettings(this.context);
      const ok: boolean = RimeEngine.applyLiveSettings(s);
      if (ok) {
        this.applyLearnOption(s.learn);
      }
      hilog.info(DOMAIN, TAG, 'reapply after maintenance limit=%{public}d ok=%{public}s',
        s.candidateLimit, String(ok));
      RimeEngine.applyPageSize(this.context, s.candidateLimit).then((done: boolean) => {
        if (!done) {
          hilog.warn(DOMAIN, TAG, 'page_size %{public}d not applied after maintenance', s.candidateLimit);
        }
        RimeEngine.publish();
        // 部署/重置完成不等于「用户正在输入」：这里如果直接 showPanel，
        // 就会弹出一个只有占位文字（鸿蒙 Rime · 就绪）的空面板。
        // 交回统一可见性判断：有组合/候选才显示。
        this.updatePanelVisibility();
      });
      // 部署是异步的：等它真正写完再对一次账，否则会读到上一轮的编译产物
      setTimeout(() => {
        RimeEngine.reconcilePageSize(this.context, prepareUserData(this.context));
      }, 3000);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'reapply after maintenance failed: %{public}s', (e as Error).message);
    }
  }

  /**
   * 学习开关 live 生效：librime 的 `user_dict` option。
   *
   * RimeEngine.applyLiveSettings 只打 ascii/简繁/标点/方案，`user_dict` 只在 doInit 的
   * applySavedModes 里设过一次，所以设置页切学习要重启才生效。这里补上运行期切换。
   */
  private applyLearnOption(learn: boolean): void {
    if (!RimeEngine.isReady()) {
      // 引擎没起来时不用管：doInit 的 applySavedModes 会按设置文件设 user_dict
      return;
    }
    try {
      if (getOption('user_dict') !== learn) {
        setOption('user_dict', learn);
        hilog.info(DOMAIN, TAG, 'learn -> %{public}s readback=%{public}s',
          String(learn), String(getOption('user_dict')));
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'apply learn option failed: %{public}s', (e as Error).message);
    }
  }

  /**
   * 空面板看门狗。
   *
   * 面板的显示/隐藏在按键路径上有判断，但内容可能被别的路径清空
   * （提交、设置刷新、部署收尾、跨窗口切会话），窗口就会挂着只剩占位文字。
   * 这里用 400ms 轮询兜底：只要「窗口可见 + 上下文为空」就收起，
   * 不依赖任何调用顺序。
   */
  private startPanelWatchdog(): void {
    if (this.panelWatchdog >= 0) {
      return;
    }
    this.panelWatchdog = setInterval(() => {
      // 键盘模式下「上下文为空」是常态（组字条清空），这里收网会把键盘一起藏掉
      if (this.keyboardVisible || this.keyboardSwitching) {
        return;
      }
      const ctx = RimeEngine.context();
      if (ctx.preedit.length > 0 || ctx.candidates.length > 0) {
        return;
      }
      // 部署过程中也不收：状态文字就是用户唯一能看到进度的界面
      const status: string = String(panelStorage.get(KEY_STATUS) ?? '');
      if (status.startsWith('部署')) {
        return;
      }
      // 首装提示是 inputStart 在部署前主动 show 的静态面板：上下文为空是常态，别收
      if (this.deployStatusPanel) {
        return;
      }
      // 不看 panelVisible：平台有时会在我们不知情时把已有窗口重新亮起来，
      // 只有「窗口对象存在 + 上下文为空」这个组合才说明该收。
      // 但要节流：原本每 150ms 无脑 hide + 打日志，日志把 hilog 环形缓冲刷满，
      // 真正的初始化/按键日志被冲掉，排查时抓不到现场。
      if (this.panel !== undefined && Date.now() - this.lastPanelHideAt > 1000) {
        // 已经收过了就别再收：平台在窗口已隐藏时可能仍保留一个 4×4 的「幽灵窗」，
        // 旧逻辑每次都会再 hide 一次 → 15:07 真机出现每 ~1.05s 一条的 watchdog 风暴，
        // hilog 环形缓冲被刷满。已隐藏状态下降频到 30s 一次，且只打 debug。
        if (!this.panelVisible && Date.now() - this.lastPanelHideAt < 30000) {
          return;
        }
        this.lastPanelHideAt = Date.now();
        hilog.debug(DOMAIN, TAG, 'watchdog: empty panel, force hide');
        this.forceHidePanel();
      }
    }, 150);
  }

  private lastPanelHideAt: number = 0;

  private startMemorySampling(): void {
    if (this.memTimer >= 0) {
      return;
    }
    this.memTimer = setInterval(() => {
      try {
        const pss: number = Number(hidebug.getPss());
        hilog.info(DOMAIN, TAG, 'mem pss=%{public}dKB', pss);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'getPss failed');
      }
    }, 60000);
    hilog.info(DOMAIN, TAG, 'memory sampling started');
  }

  /**
   * 用户词典互导：设置页把请求写进共享目录，这里轮询执行（LevelDB 只能在扩展进程打开）。
   * 详见 docs/用户词典互导.md。
   */
  private startUserDictPolling(): void {
    if (this.userDictTimer >= 0) {
      return;
    }
    this.userDictTimer = setInterval(() => {
      this.handleUserDictRequest();
    }, 1500);
  }

  private handleUserDictRequest(): void {
    const req: UserDictRequest | null = readRequest(this.context);
    if (req === null || req.seq <= this.userDictSeq) {
      return;
    }
    this.userDictSeq = req.seq;
    const res: UserDictResult = new UserDictResult();
    res.seq = req.seq;
    try {
      if (req.op === 'export') {
        const out: string = `${exportDir(this.context)}/${req.dict}.userdb.txt`;
        const n: number = userDictExportTo(req.dict, out);
        res.ok = n >= 0;
        res.count = n >= 0 ? n : 0;
        res.path = out;
        res.message = n >= 0 ? `导出 ${n} 条` : '导出失败';
      } else if (req.op === 'import') {
        const n: number = userDictImportFrom(req.dict, req.src);
        res.ok = n >= 0;
        res.count = n >= 0 ? n : 0;
        res.message = n >= 0 ? `导入 ${n} 条` : '导入失败';
      } else if (req.op === 'backup') {
        res.ok = userDictBackupNow(req.dict);
        res.message = res.ok ? '已备份' : '备份失败';
      } else {
        res.message = `未知操作 ${req.op}`;
      }
    } catch (e) {
      res.ok = false;
      res.message = (e as Error).message;
    }
    writeResult(this.context, res);
  }

  /** 显示前按内容重设窗口尺寸（px），避免沿用上次的窄/宽尺寸 */
  private async ensurePanelSize(panel: inputMethodEngine.Panel): Promise<void> {
    try {
      const d = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      // 面板还没上报过宽度时 panelVpWidth 可能是 0，resize(0,h) 会让 show() 直接报
      // 「error is out of definition」——表现就是中文组合态候选窗永远弹不出来。
      const wantVp: number = this.panelVpWidth > 8 ? this.panelVpWidth : 320;
      const w: number = Math.max(1, Math.min(Math.round(wantVp * density), d.width));
      // 高度必须用面板上报过的 panelVpHeight。原来固定写 PANEL_HEIGHT(72)：
      // 面板页在 setUiContent 时已经算好并 resize 成竖排高度，这里又给压回 72vp，
      // 于是「冷启动第一次输入」候选被裁、要等下一次内容变化重新上报才恢复。
      const h: number = Math.max(1, Math.round(Math.max(PANEL_HEIGHT, this.panelVpHeight) * density));
      await panel.resize(w, h);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'ensurePanelSize failed');
    }
  }

  /**
   * 把窗口缩到 4x4（px）。
   *
   * 平台会在点输入框/切窗口时把已存在的候选窗重新亮起来；这时内容已清空、
   * 背景也透明，但窗口本身仍是上次的尺寸。缩到 4x4 后，即便被亮起来，
   * 视觉上也只是 1~2vp 的小点，比"先闪一下再消失"干净得多。
   */
  private shrinkPanel(panel: inputMethodEngine.Panel): void {
    panel.resize(4, 4).catch((err: Error) => {
      hilog.warn(DOMAIN, TAG, 'shrinkPanel failed: %{public}s', err.message);
    });
  }

  private showPanel(): void {
    // 键盘模式下候选由键盘页自己画，不能再把这唯一的面板当候选窗重排
    if (this.keyboardVisible || this.keyboardSwitching) {
      return;
    }
    this.createPanelOnce()
      .then(async () => {
        const panel = this.panel;
        if (panel !== undefined) {
          await this.ensurePanelSize(panel);
          return panel.show().then(() => {
            this.panelVisible = true;
            // show 之后平台可能沿用建窗尺寸，这里按面板上报过的高度再确认一次，
            // 保证「冷启动第一次 show 就是正确高度」，不依赖后续内容变化或 5s 定时器。
            // 只在有内容时重设：applyPanelHeight 遇到空上下文会把面板收起，
            // 而 showPanel 也可能只是为了显示状态/上屏提示。
            const c = RimeEngine.context();
            if (c.preedit.length > 0 || c.candidates.length > 0) {
              this.applyPanelHeight(this.panelVpHeight);
            } else {
              this.placePanel();
            }
            hilog.info(DOMAIN, TAG, 'panel shown at %{public}d,%{public}d', this.caretX, this.caretY);
          });
        }
        return Promise.resolve();
      })
      .catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'showPanel failed: %{public}s', err.message);
      });
  }

  /**
   * 结束当前输入会话。两条入口：
   *   - inputStop：平台正常回调；
   *   - keyboardHide：切应用/切窗口时系统只发这个、不发 inputStop（真机 2026-12-15
   *     实测缓冲区 0 条），没有它引擎会留着上一段 preedit 与 Shift/ascii 状态跨会话。
   *
   * keyboardHide 实测连发两次（2026-12-15 10:19:59.660 / .680）：第二次进来会话已经
   * 清干净了，直接返回——再跑一遍 forceHidePanel/destroyPanelHandle 只会刷一堆
   * 12800003 之类失败日志，还会把同一个面板句柄多销毁一次。
   */
  private endSession(reason: string): void {
    // 轻量幂等判据（不引入新状态）：无组合串、面板已收、没有首装提示面板、没有按着 Shift
    // = 已经干净，只剩清一下面板 storage 防闪旧内容。
    // 只对 keyboardHide 生效：inputStop 是平台正式回调，行为保持原样（每次都完整清理）。
    const idle: boolean = this.preeditLen === 0 && this.preeditText.length === 0 && !this.panelVisible &&
      !this.deployStatusPanel && this.shiftDownAt === 0;
    if (reason === 'keyboardHide' && idle) {
      // 空闲态的 keyboardHide 是平台切面板/收键盘时误发的，不是真正的会话结束：不能清 client，
      // 否则用户继续打字时引擎还在出候选、但上屏因 client undefined 被吞（微信偶发无上屏）。
      hilog.debug(DOMAIN, TAG, 'session end skipped via=%{public}s (already clean)', reason);
      RimeEngine.clearPanelStorage();
      return;
    }
    // client 每次都必须复位：真正的会话结束（inputStop / 非空闲 keyboardHide）不能留旧编辑框引用
    this.client = undefined;
    hilog.info(DOMAIN, TAG, 'session end via=%{public}s', reason);
    RimeEngine.clear();
    RimeEngine.clearPanelStorage();
    this.preeditLen = 0;
    this.preeditText = '';
    // 会话结束时首装提示随面板一起作废，避免下次 inputStart 把 flag 带进来
    this.deployStatusPanel = false;
    this.keyboardHidePending = false;
    // 切走时可能还按着 Shift（keyUp 收不到）：复位，否则回来以后字母全变大写直上屏
    this.shiftDownAt = 0;
    this.otherKeyDuringShift = false;
    this.lastCommittedTail = '';
    this.forceHidePanel();
    // 会话结束，平台会把面板句柄作废：这里主动销毁并复位，
    // 下次会话按需重建。留着旧句柄会在下个会话 show() 时报 12800003，
    // 更糟的是平台侧资源没释放，createPanel 反复失败（面板 flake 的现场）。
    void this.destroyPanelHandle();
    this.hideStatusBar();
  }

  /** 不看内部标志，无条件把候选窗隐藏 */
  private forceHidePanel(): void {
    this.panelVisible = false;
    // 状态一起复位：真机 2026-12-11 15:01 出现过「窗口被系统藏了、keyboardVisible 仍是 true」
    // 的失步，之后点 ⌨ 弹不回来，只能 force-stop。这里兜住。
    const wasKeyboard: boolean = this.keyboardVisible;
    this.keyboardVisible = false;
    // 键盘收起后候选窗必须回到候选尺寸：panelVpHeight 在弹键盘时被改成了键盘高度，
    // 不还原的话物理键盘场景下一次组字会把候选窗撑成键盘那么大（真机 2026-12-14 19:45）。
    if (wasKeyboard) {
      this.panelVpHeight = PANEL_HEIGHT;
      this.panelVpWidth = PANEL_WIDTH;
    }
    this.keyboardSwitching = false;
    this.lastPanelHideAt = Date.now();
    // 先清内容再藏窗口：平台若在这个间隙把窗口亮起来，看到的是空态（透明）
    RimeEngine.clearPanelStorage();
    const panel = this.panel;
    if (panel === undefined) {
      return;
    }
    panel.hide()
      .then(() => {
        this.shrinkPanel(panel);
      })
      .catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'forceHidePanel failed: %{public}s', err.message);
      });
  }

  private hidePanel(): void {
    const panel = this.panel;
    if (panel === undefined || !this.panelVisible) {
      return;
    }
    this.panelVisible = false;
    panel.hide().catch((err: Error) => {
      hilog.error(DOMAIN, TAG, 'hidePanel failed: %{public}s', err.message);
    });
  }

  /** 组合中/有候选才显示面板；其余时候收起来，避免挡住编辑内容 */
  private updatePanelVisibility(): void {
    // 键盘可见时不做候选窗的显隐：唯一的 SOFT_KEYBOARD 面板正被键盘占用，
    // 这里再 show/hide 会把键盘一起藏掉或触发平台拒绝（out of definition）。
    if (this.keyboardVisible || this.keyboardSwitching) {
      return;
    }
    const ctx = RimeEngine.context();
    // 部署中是「有内容」的特例：此时没有组合串也没有候选，
    // 但用户必须在面板里看到「部署中 N/M」，否则会以为输入法卡死。
    const status: string = String(panelStorage.get(KEY_STATUS) ?? '');
    // 首装提示只有状态文字、没有组合串，但它是 inputStart 主动 show 的，算「有内容」
    const busy: boolean = status.startsWith('部署') || this.deployStatusPanel;
    const composing: boolean = ctx.preedit.length > 0 || ctx.candidates.length > 0 || busy;
    if (!composing) {
      // 空面板（只剩状态文字）在切窗后很像「输入法卡住」，一律收起。
      if (this.panelVisible) {
        this.hidePanel();
      }
      return;
    }
    if (!this.panelVisible) {
      this.showPanel();
    }
  }

  /** 面板摆到光标下方；底部放不下时翻到光标上方 */
  private placePanel(): void {
    const panel = this.panel;
    if (panel === undefined) {
      return;
    }
    // 键盘模式：窗口必须钉在屏幕底部，不能跟着光标跑。
    // 真机 2026-12-11 14:45：提交一个字之后键盘跳到光标那一行，
    // 因为走的是候选窗的「贴着光标」摆位。
    if (this.keyboardVisible) {
      this.placeKeyboardPanel(panel);
      return;
    }
    try {
      const d = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      const panelH: number = Math.round(this.panelVpHeight * density);
      const panelW: number = Math.round(this.panelVpWidth * density);
      const left: number = Math.max(0, Math.min(this.caretX, d.width - panelW));
      let top: number = this.caretY + this.caretH + 6;
      if (top + panelH > d.height) {
        top = Math.max(0, this.caretY - panelH - 6);
      }
      panel.moveTo(left, top).catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'moveTo failed: %{public}s', err.message);
      });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'placePanel failed');
    }
  }

  /**
   * 键盘窗固定贴屏幕底部、水平居中；高度用当前窗口高度（= keyboardHeightVp + 组字条）。
   * 抽出来给「建窗」和「每次重排」共用，避免两处算出不同的位置。
   */
  private placeKeyboardPanel(panel: inputMethodEngine.Panel): void {
    try {
      const d = display.getDefaultDisplaySync();
      const density: number = d.densityPixels > 0 ? d.densityPixels : 1;
      const panelW: number = Math.round(this.panelVpWidth * density);
      const panelH: number = Math.round(this.panelVpHeight * density);
      const left: number = Math.max(0, Math.round((d.width - panelW) / 2));
      // 完全贴屏幕底：PC/2in1 没有手势条，留缝会露出后面的应用内容
      const bottomGap: number = 0;
      const top: number = Math.max(0, d.height - panelH - bottomGap);
      panel.moveTo(left, top).catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'keyboard moveTo failed: %{public}s', err.message);
      });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'placeKeyboardPanel failed');
    }
  }

  /**
   * subtype 列表（系统「输入法列表」那几项）→ Rime 方案映射。
   * SDK 没有 onSetSubtype/onSetSubtypeAsync 回调（openharmony 与 hms 都没有），
   * 只能在 inputStart 里读 getCurrentInputMethodSubtype() 对比。
   * 冷启动不覆盖设置文件里的方案：首次只记基线，之后切换才生效。
   */
  private schemaOfSubtype(id: string): string {
    if (id === 'rime_double_pinyin') {
      return 'double_pinyin';
    }
    if (id === 'rime_fuzhu') {
      return 'double_pinyin_fuzhu';
    }
    if (id === 'rime_pinyin') {
      return 'luna_pinyin';
    }
    return '';
  }

  private syncSubtypeSchema(): void {
    try {
      const st: InputMethodSubtype | undefined = inputMethod.getCurrentInputMethodSubtype();
      if (st === undefined || st.id === undefined) {
        return;
      }
      const id: string = st.id;
      if (id === this.lastSubtypeId) {
        return;
      }
      if (this.lastSubtypeId.length === 0) {
        this.lastSubtypeId = id;
        hilog.info(DOMAIN, TAG, 'subtype baseline %{public}s (settings wins)', id);
        return;
      }
      const schema: string = this.schemaOfSubtype(id);
      if (schema.length === 0) {
        this.lastSubtypeId = id;
        return;
      }
      if (!RimeEngine.isReady()) {
        return; // 引擎未就绪：不记基线，下次 inputStart 重试
      }
      const ok: boolean = RimeEngine.applySchema(schema, this.context);
      if (ok) {
        this.lastSubtypeId = id;
      }
      hilog.info(DOMAIN, TAG, 'subtype %{public}s -> schema %{public}s ok=%{public}s', id, schema, String(ok));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'syncSubtypeSchema failed');
    }
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'onDestroy');
    if (this.memTimer >= 0) {
      clearInterval(this.memTimer);
      this.memTimer = -1;
    }
    if (this.panelWatchdog >= 0) {
      clearInterval(this.panelWatchdog);
      this.panelWatchdog = -1;
    }
    this.stopSettingsPolling();
    RimeEngine.logLatency();
    RimeEngine.markSessionEnd(prepareUserData(this.context));
    inputMethodEngine.getKeyboardDelegate().off('keyDown');
    inputMethodEngine.getKeyboardDelegate().off('keyUp');
    inputMethodEngine.getKeyboardDelegate().off('keyEvent');
    inputMethodEngine.getKeyboardDelegate().off('cursorContextChange');
    this.client = undefined;
    this.controller = undefined;
    this.panel = undefined;
    this.panelReady = false;
  }
}
