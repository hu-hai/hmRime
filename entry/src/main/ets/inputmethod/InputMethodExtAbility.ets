/**
 * 输入法扩展：把物理键盘事件转给 librime，并把结果写回宿主编辑框。
 *
 * 按键约定（真机 API 24 实测）：
 * - `on('keyEvent')` 拿到的 multimodal KeyEvent 才有 unicodeChar / ctrlKey / altKey / shiftKey；
 *   `keyDown` / `keyUp` 的 KeyEvent 只有 { keyCode, keyAction }，只做兜底日志。
 * - 返回 true 表示输入法消费，宿主不会再收到这个键。
 */
import { inputMethodEngine } from '@kit.IMEKit';
import { InputMethodExtensionAbility } from '@kit.IMEKit';
import type { KeyEvent as InputKeyEvent } from '@ohos.multimodalInput.keyEvent';
import { Action } from '@ohos.multimodalInput.keyEvent';
import { display } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Want } from '@kit.AbilityKit';
import { RimeEngine, initPanelState, panelStorage, XK_BACKSPACE, XK_RETURN, XK_ESCAPE } from '../common/RimeEngine';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Ext';

const PANEL_WIDTH = 560;
const PANEL_HEIGHT = 64;

/** @ohos.multimodalInput.keyCode 常用值 */
const KEYCODE_DEL = 2055;
const KEYCODE_FORWARD_DEL = 2071;
const KEYCODE_ENTER = 2054;
const KEYCODE_ESCAPE = 2070;
const KEYCODE_SPACE = 2050;

export default class InputMethodExtAbility extends InputMethodExtensionAbility {
  private client: inputMethodEngine.InputClient | undefined = undefined;
  private controller: inputMethodEngine.KeyboardController | undefined = undefined;
  private panel: inputMethodEngine.Panel | undefined = undefined;
  private panelReady: boolean = false;
  private lastUni: number = -1;
  private lastUniTs: number = 0;

  onCreate(want: Want): void {
    hilog.info(DOMAIN, TAG, 'onCreate');
    initPanelState();

    const ime = inputMethodEngine.getInputMethodAbility();
    const kb = inputMethodEngine.getKeyboardDelegate();

    ime.on('inputStart',
      (kbController: inputMethodEngine.KeyboardController, textClient: inputMethodEngine.InputClient) => {
        this.controller = kbController;
        this.client = textClient;
        hilog.info(DOMAIN, TAG, 'inputStart');
        RimeEngine.setCommitSink((text: string) => {
          this.insertAndClear(text);
        });
        RimeEngine.ensureReady(this.context)
          .then((ok: boolean) => {
            hilog.info(DOMAIN, TAG, 'engine ready=%{public}s', String(ok));
            RimeEngine.publish();
          })
          .catch((err: Error) => {
            hilog.error(DOMAIN, TAG, 'ensureReady failed: %{public}s', err.message);
          });
        this.showPanel();
      });

    ime.on('inputStop', () => {
      hilog.info(DOMAIN, TAG, 'inputStop');
      RimeEngine.clear();
      this.client = undefined;
      this.hidePanel();
    });

    kb.on('keyDown', (event: inputMethodEngine.KeyEvent) => {
      return false;
    });

    kb.on('keyUp', (event: inputMethodEngine.KeyEvent) => {
      return false;
    });

    kb.on('keyEvent', (event: InputKeyEvent) => {
      return this.handleKeyEvent(event);
    });

    kb.on('cursorContextChange', (x: number, y: number, height: number) => {
      this.movePanel(x, y);
    });
  }

  // ---------------------------------------------------------------- 按键

  private handleKeyEvent(event: InputKeyEvent): boolean {
    hilog.info(DOMAIN, TAG, 'ev action=%{public}d uni=%{public}d code=%{public}d ctrl=%{public}s alt=%{public}s',
      event.action, event.unicodeChar, event.key.code, String(event.ctrlKey), String(event.altKey));
    // 按下与抬起各来一次，只处理按下，否则字符会重复、退格会删两次
    if (event.action !== Action.DOWN) {
      return false;
    }
    // 同一字符在 10ms 内重复投递：先记日志并抑制，确认是系统重投后改成按时间窗去重
    const now = Date.now();
    if (event.unicodeChar === this.lastUni && now - this.lastUniTs < 10) {
      hilog.warn(DOMAIN, TAG, 'dup-suppressed uni=%{public}d', event.unicodeChar);
      this.lastUniTs = now;
      return true;
    }
    this.lastUni = event.unicodeChar;
    this.lastUniTs = now;
    if (!RimeEngine.isReady()) {
      return false;
    }
    if (event.ctrlKey || event.altKey) {
      return false;
    }

    const sym: number = this.toKeysym(event);
    if (sym < 0) {
      return false;
    }

    const consumed: boolean = RimeEngine.key(sym, 0);
    this.syncEditor(consumed);
    return consumed;
  }

  /** multimodal KeyEvent → X11 keysym；无法映射返回 -1 */
  private toKeysym(event: InputKeyEvent): number {
    if (event.unicodeChar !== undefined && event.unicodeChar > 0) {
      return event.unicodeChar;
    }
    const code: number = event.key.code;
    if (code === KEYCODE_DEL || code === KEYCODE_FORWARD_DEL) {
      return XK_BACKSPACE;
    }
    if (code === KEYCODE_ENTER) {
      return XK_RETURN;
    }
    if (code === KEYCODE_ESCAPE) {
      return XK_ESCAPE;
    }
    if (code === KEYCODE_SPACE) {
      return 0x20;
    }
    return -1;
  }

  /** 上屏文本写入宿主编辑框 */
  private insertAndClear(text: string): void {
    const client = this.client;
    if (client === undefined) {
      return;
    }
    try {
      client.insertText(text);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'insertText failed: %{public}s', (e as Error).message);
    }
  }

  /**
   * 把组合态回显到编辑框：用预上屏（setPreviewText）显示拼音，
   * 部分编辑框不支持预上屏（12800011），此时降级为只更新候选窗。
   */
  private syncEditor(consumed: boolean): void {
    // 预上屏（setPreviewText）的 range 语义是“被替换的文本范围”，
    // 传 {0,0} 会把文本插到行首、导致光标跳走与内容错乱；MVP 先不预上屏，
    // 组合态只在候选窗里显示拼音。
    const ctx = RimeEngine.context();
    if (consumed) {
      hilog.info(DOMAIN, TAG, 'preedit="%{public}s" cands=%{public}d',
        ctx.preedit, ctx.candidates.length);
    }
  }

  // ---------------------------------------------------------------- 面板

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
    let width = PANEL_WIDTH;
    const height = PANEL_HEIGHT;
    try {
      const d = display.getDefaultDisplaySync();
      width = Math.min(PANEL_WIDTH, d.width);
      hilog.info(DOMAIN, TAG, 'display %{public}dx%{public}d', d.width, d.height);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'getDefaultDisplaySync failed');
    }
    await panel.resize(width, height);
    this.panelReady = true;
    hilog.info(DOMAIN, TAG, 'panel ready %{public}dx%{public}d', width, height);
  }

  private showPanel(): void {
    this.createPanelOnce()
      .then(() => {
        const panel = this.panel;
        if (panel !== undefined) {
          return panel.show();
        }
        return Promise.resolve();
      })
      .catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'showPanel failed: %{public}s', err.message);
      });
  }

  private hidePanel(): void {
    const panel = this.panel;
    if (panel !== undefined) {
      panel.hide().catch((err: Error) => {
        hilog.error(DOMAIN, TAG, 'hidePanel failed: %{public}s', err.message);
      });
    }
  }

  private movePanel(x: number, y: number): void {
    const panel = this.panel;
    if (panel === undefined) {
      return;
    }
    const top = Math.max(0, y - PANEL_HEIGHT);
    panel.moveTo(x, top).catch((err: Error) => {
      hilog.error(DOMAIN, TAG, 'moveTo failed: %{public}s', err.message);
    });
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'onDestroy');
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
