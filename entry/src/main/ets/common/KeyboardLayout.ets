/**
 * 鸿蒙 PC 软键盘（屏幕键盘）布局定义
 *
 * 设计原则（对齐 2in1 / 平板模式）：
 *  1. 行数 5，全部单行；总高控制在 6×48vp，不遮挡候选窗（候选窗固定在其上方）。
 *  2. 采用「权重」而非固定宽度：字母 1、修饰键 1.4~1.8、空格 6，便于按屏宽自适应。
 *  3. 与物理键盘同码位：发送真实 KeyCode，扩展侧走和硬件按键完全相同的处理路径，
 *     保证 @分号 翻页、Ctrl 组合、Esc 等行为在软硬键盘上一致。
 *  4. 第二层（符号）通过 `符号` 键切换，Esc 返回字母层。
 */

/** 单个键定义 */
export interface KeyDef {
  /** 显示文字：字母/符号原样；功能键用中文短标签 */
  label: string;
  /** KeyCode 数值（0 表示由扩展侧走「文本上屏」或纯 UI 动作） */
  code: number;
  /** 权重（行内 flex-grow） */
  weight: number;
  /** 功能键类型：'' 普通字符 / 'shift' / 'caps' / 'backspace' / 'enter' / 'space' /
   *  'tab' / 'ctrl' / 'alt' / 'layer' / 'ime' / 'hide' */
  action: string;
  /** action 为 '' 时的基准字符（小写），大写由 shift/caps 派生 */
  base?: string;
  /** 长按输入的次要字符（PC 习惯：1→!、[→{），空表示没有 */
  alt?: string;
}

/** 长按次要字符：与 PC 键盘 Shift 后的符号一致，减少切符号层次数 */
const ALT_CHARS: Record<string, string> = {
  '1': '!', '2': '@', '3': '#', '4': '$', '5': '%', '6': '^',
  '7': '&', '8': '*', '9': '(', '0': ')', '-': '_', '=': '+',
  '[': '{', ']': '}', '\\': '|', ';': ':', '\'': '"', ',': '<',
  '.': '>', '/': '?', '`': '~'
};

/**
 * Shift 后该键上屏的次要字符（PC 习惯：2→@、-→_、[→{）；无映射返回空串。
 *
 * 软键盘走「引擎未消费 → 自己上屏」的回退时必须用它，不能只 `toUpperCase()`：
 * 数字/符号没有大小写，`'2'.toUpperCase()` 还是 `'2'`，用户看到的就是「Shift 没生效」
 * （真机 2026-12-14：Shift+2 上屏 `2`，应为 `@`）。
 */
export function altOf(base: string): string {
  const alt: string | undefined = ALT_CHARS[base];
  return alt === undefined ? '' : alt;
}

const K = (label: string, code: number, weight: number = 1, base: string = ''): KeyDef => {
  const alt: string | undefined = ALT_CHARS[label];
  return { label: label, code: code, weight: weight, action: '', base: base === '' ? label : base, alt: alt };
};

const F = (label: string, action: string, weight: number, code: number = 0): KeyDef => {
  return { label: label, code: code, weight: weight, action: action };
};

/** KeyCode 常量（与 @ohos.multimodalInput.keyCode 一致） */
const K_A: number = 2017;
const K_0: number = 2000;
const K_SPACE: number = 2050;
const K_ENTER: number = 2054;
const K_DEL: number = 2055;
const K_TAB: number = 2049;
const K_SHIFT_L: number = 2047;
const K_CTRL_L: number = 2072;
const K_ALT_L: number = 2045;
const K_LEFT: number = 2014;
const K_UP: number = 2012;
const K_DOWN: number = 2013;
const K_RIGHT: number = 2015;
const K_ESC: number = 2070;
const K_CAPS: number = 2046;

/** 字母行：q..p 十键 */
function letterRow(chars: string[]): KeyDef[] {
  const out: KeyDef[] = [];
  for (let i = 0; i < chars.length; i++) {
    out.push(K(chars[i], K_A + (chars[i].charCodeAt(0) - 97), 1, chars[i]));
  }
  return out;
}

/** 主层：5 行 */
export function buildLetterRows(): KeyDef[][] {
  const r0: KeyDef[] = [];
  const digits: string[] = ['1', '2', '3', '4', '5', '6', '7', '8', '9', '0', '-', '='];
  for (let i = 0; i < digits.length; i++) {
    const d: string = digits[i];
    const code: number = d >= '0' && d <= '9' ? K_0 + Number.parseInt(d, 10) : (d === '-' ? 2002 : 2003);
    r0.push(K(d, code, 1, d));
  }
  r0.push(F('⌫', 'backspace', 1.4, K_DEL));

  const r1: KeyDef[] = [F('Tab', 'tab', 1.4, K_TAB)];
  const r1l: KeyDef[] = letterRow(['q', 'w', 'e', 'r', 't', 'y', 'u', 'i', 'o', 'p']);
  r1l.forEach((k: KeyDef) => r1.push(k));
  r1.push(K('[', 2010, 1, '['));
  r1.push(K(']', 2011, 1, ']'));
  r1.push(K('\\', 2013, 1, '\\'));

  const r2: KeyDef[] = [F('Caps', 'caps', 1.5, K_CAPS)];
  const r2l: KeyDef[] = letterRow(['a', 's', 'd', 'f', 'g', 'h', 'j', 'k', 'l']);
  r2l.forEach((k: KeyDef) => r2.push(k));
  r2.push(K(';', 2004, 1, ';'));
  r2.push(K('\'', 2005, 1, '\''));
  r2.push(F('↵', 'enter', 1.8, K_ENTER));

  const r3: KeyDef[] = [F('⇧', 'shift', 1.8, K_SHIFT_L)];
  const r3l: KeyDef[] = letterRow(['z', 'x', 'c', 'v', 'b', 'n', 'm']);
  r3l.forEach((k: KeyDef) => r3.push(k));
  r3.push(K(',', 2006, 1, ','));
  r3.push(K('.', 2007, 1, '.'));
  r3.push(K('/', 2008, 1, '/'));
  r3.push(F('⇧', 'shift', 1.8, K_SHIFT_L));

  const r4: KeyDef[] = [];
  r4.push(F('中/英', 'ime', 1.3));
  r4.push(F('Ctrl', 'ctrl', 1.2, K_CTRL_L));
  r4.push(F('Alt', 'alt', 1.2, K_ALT_L));
  r4.push(F('空格', 'space', 5.4, K_SPACE));
  r4.push(F('←', 'left', 1, K_LEFT));
  r4.push(F('↑', 'up', 1, K_UP));
  r4.push(F('↓', 'down', 1, K_DOWN));
  r4.push(F('→', 'right', 1, K_RIGHT));
  r4.push(F('符', 'layer', 1.2));
  r4.push(F('收起', 'hide', 1.4));

  return [r0, r1, r2, r3, r4];
}

/** 符号层：5 行；第一行是数字，数字/电话这类输入框按字段类型直接落在这一层 */
export function buildSymbolRows(): KeyDef[][] {
  const row = (labels: string[]): KeyDef[] => {
    const out: KeyDef[] = [];
    for (let i = 0; i < labels.length; i++) {
      out.push(K(labels[i], 2009, 1, labels[i]));
    }
    return out;
  };
  const digits: string[] = ['1', '2', '3', '4', '5', '6', '7', '8', '9', '0'];
  const r0: KeyDef[] = [];
  for (let i = 0; i < digits.length; i++) {
    r0.push(K(digits[i], K_0 + Number.parseInt(digits[i], 10), 1, digits[i]));
  }
  r0.push(F('⌫', 'backspace', 1.4, K_DEL));

  const r1: KeyDef[] = row(['!', '@', '#', '$', '%', '^', '&', '*', '(', ')', '↵']);
  r1[r1.length - 1] = F('↵', 'enter', 1.6, K_ENTER);

  const r2: KeyDef[] = row(['-', '_', '=', '+', '[', ']', '{', '}', '\\', '|']);
  const r3: KeyDef[] = row([';', ':', '\'', '"', ',', '.', '<', '>', '/', '?']);
  const r4: KeyDef[] = [];
  r4.push(F('中/英', 'ime', 1.3));
  r4.push(F('Esc', 'esc', 1.2, K_ESC));
  r4.push(F('空格', 'space', 5.4, K_SPACE));
  r4.push(F('←', 'left', 1, K_LEFT));
  r4.push(F('→', 'right', 1, K_RIGHT));
  r4.push(F('符', 'layer', 1.2));
  r4.push(F('收起', 'hide', 1.4));
  return [r0, r1, r2, r3, r4];
}

/** 键高（vp）：两套布局都是 5 行 × 48 + 间距 */
/**
 * 软键盘总开关。
 * 2026-12-14 起暂时关闭：收起键盘后记事本候选窗 y 轴下移、微信输入框宽度异常，
 * 需要重新设计贴底/复位方案后再打开（见 docs/待办清单.md）。
 * 关闭后状态栏不出现 ⌨ 入口、长按中/英也不弹键盘；页面与扩展代码保留待复用。
 */
export const SOFT_KEYBOARD_ENABLED: boolean = false;
export const KEY_HEIGHT_VP: number = 46;
/** 键盘整体高度（vp）；字母层与符号层行数一致，参数保留给调用方语义 */
export function keyboardHeightVp(letterLayer: boolean, keyHeight: number = KEY_HEIGHT_VP): number {
  return 5 * (keyHeight + 6) + 12;
}