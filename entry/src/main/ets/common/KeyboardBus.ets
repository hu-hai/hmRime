/**
 * 屏幕键盘 → 扩展 的单向通道。
 *
 * 页面跑在面板进程里，扩展在本进程；两者通过模块级函数注册回调，
 * 避免 import 扩展类（那会拖进 extension 上下文）。
 */
import { KeyDef } from './KeyboardLayout';

export type SoftKeyHandler = (key: KeyDef, shift: boolean, caps: boolean) => void;

let handler: SoftKeyHandler | undefined = undefined;

export function registerSoftKeyHandler(h: SoftKeyHandler): void {
  handler = h;
}

export function emitSoftKey(key: KeyDef, shift: boolean, caps: boolean): void {
  if (handler !== undefined) {
    handler(key, shift, caps);
  }
}

/** 键盘请求隐藏自己（收起键） */
export type HideKeyboardHandler = () => void;
let hideHandler: HideKeyboardHandler | undefined = undefined;

export function registerHideKeyboard(h: HideKeyboardHandler): void {
  hideHandler = h;
}

export function requestHideKeyboard(): void {
  if (hideHandler !== undefined) {
    hideHandler();
  }
}

/**
 * 扩展 → 键盘页：按输入框类型切层。
 * 数字/电话/日期这类字段直接进符号层（里面有数字行），普通文本框回字母层；
 * 键盘页常驻内存，所以用订阅而不是重新 setUiContent。
 */
export type KeyboardLayerHandler = (letterLayer: boolean) => void;
let layerHandler: KeyboardLayerHandler | undefined = undefined;
/**
 * 当前字段要求的层。
 * 扩展是在 inputStart 里推层的，那时键盘页还没创建（页面的 aboutToAppear 才注册订阅），
 * 只发事件会丢；所以这里存一份，页面注册时先同步一次。
 */
let wantedLetterLayer: boolean = true;

export function registerKeyboardLayerHandler(h: KeyboardLayerHandler): void {
  layerHandler = h;
  h(wantedLetterLayer);
}

export function requestKeyboardLayer(letterLayer: boolean): void {
  wantedLetterLayer = letterLayer;
  if (layerHandler !== undefined) {
    layerHandler(letterLayer);
  }
}