import { inputMethodEngine, InputMethodExtensionAbility } from '@kit.IMEKit';
import type { KeyEvent as InputKeyEvent } from '@ohos.multimodalInput.keyEvent';
import { Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { display } from '@kit.ArkUI';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Ext';

const PANEL_WIDTH = 560;
const PANEL_HEIGHT = 64;

/**
 * 最小输入法扩展骨架（M0 PoC-A）。
 *
 * 实测（HarmonyOS 6.1.1 / API 24 SDK）：
 * - keyDown/keyUp 的 KeyEvent 只有 { keyCode, keyAction }；
 * - 带 unicodeChar / ctrlKey / altKey / shiftKey 的是 on('keyEvent') 的 multimodalInput KeyEvent；
 * - createPanel 只有 Promise 形态，PanelInfo/PanelType/PanelFlag 用 inputMethodEngine 自己的定义；
 * - cursorContextChange 挂在 KeyboardDelegate 上。
 */
export default class InputMethodExtAbility extends InputMethodExtensionAbility {
  private imeAbility: inputMethodEngine.InputMethodAbility | undefined = undefined;
  private keyDelegate: inputMethodEngine.KeyboardDelegate | undefined = undefined;
  private client: inputMethodEngine.InputClient | undefined = undefined;
  private controller: inputMethodEngine.KeyboardController | undefined = undefined;
  private panel: inputMethodEngine.Panel | undefined = undefined;
  private panelReady: boolean = false;

  onCreate(want: Want): void {
    hilog.info(DOMAIN, TAG, 'onCreate');

    const ime = inputMethodEngine.getInputMethodAbility();
    const kb = inputMethodEngine.getKeyboardDelegate();
    this.imeAbility = ime;
    this.keyDelegate = kb;

    ime.on('inputStart',
      (kbController: inputMethodEngine.KeyboardController, textClient: inputMethodEngine.InputClient) => {
        this.controller = kbController;
        this.client = textClient;
        hilog.info(DOMAIN, TAG, 'inputStart');
        try {
          const attr = textClient.getEditorAttributeSync();
          hilog.info(DOMAIN, TAG, 'editor attribute: %{public}s', JSON.stringify(attr));
        } catch (e) {
          hilog.error(DOMAIN, TAG, 'getEditorAttribute failed');
        }
        this.showPanel();
      });

    ime.on('inputStop', () => {
      hilog.info(DOMAIN, TAG, 'inputStop');
      this.client = undefined;
      this.hidePanel();
    });

    kb.on('keyDown', (event: inputMethodEngine.KeyEvent) => {
      hilog.info(DOMAIN, TAG, 'keyDown code=%{public}d action=%{public}d', event.keyCode, event.keyAction);
      return false;
    });

    kb.on('keyUp', (event: inputMethodEngine.KeyEvent) => {
      hilog.info(DOMAIN, TAG, 'keyUp code=%{public}d action=%{public}d', event.keyCode, event.keyAction);
      return false;
    });

    kb.on('keyEvent', (event: InputKeyEvent) => {
      hilog.info(DOMAIN, TAG, 'keyEvent raw=%{public}s', JSON.stringify(event));
      return false;
    });

    kb.on('cursorContextChange', (x: number, y: number, height: number) => {
      hilog.info(DOMAIN, TAG, 'cursorContext x=%{public}d y=%{public}d h=%{public}d', x, y, height);
      this.movePanel(x, y);
    });
  }

  private async createPanelOnce(): Promise<void> {
    if (this.panelReady) {
      return;
    }
    const info: inputMethodEngine.PanelInfo = {
      type: inputMethodEngine.PanelType.SOFT_KEYBOARD,
      flag: inputMethodEngine.PanelFlag.FLG_FIXED
    };
    const panel: inputMethodEngine.Panel =
      await inputMethodEngine.getInputMethodAbility().createPanel(this.context, info);
    this.panel = panel;
    await panel.setUiContent('inputmethod/pages/Panel');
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
    this.keyDelegate?.off('keyDown');
    this.keyDelegate?.off('keyUp');
    this.keyDelegate?.off('keyEvent');
    this.keyDelegate?.off('cursorContextChange');
    this.client = undefined;
    this.controller = undefined;
    this.panel = undefined;
    this.panelReady = false;
  }
}