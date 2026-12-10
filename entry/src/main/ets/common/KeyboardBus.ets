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