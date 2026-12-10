/**
 * 状态浮窗拖动通道。
 *
 * StatusBar 页面跑在输入法扩展进程里，但拿不到扩展创建的那个 Panel 句柄；
 * 页面只负责把「拖了多少 vp」报出来，真正的 moveTo / 落盘由扩展做
 * （扩展持有 panel，也才知道窗口尺寸做边界钳制）。
 */
export interface PointVp {
  x: number;
  y: number;
}

export interface SizeVp {
  w: number;
  h: number;
}

export type StatusDragPhase = 'start' | 'move' | 'end' | 'reset' | 'toggleKeyboard';

let handler: ((dx: number, dy: number, phase: StatusDragPhase) => void) | undefined = undefined;

/** 扩展侧注册唯一的拖动处理者 */
export function onStatusDrag(cb: (dx: number, dy: number, phase: StatusDragPhase) => void): void {
  handler = cb;
}

/** 页面侧上报拖动增量（vp）与阶段 */
export function emitStatusDrag(dx: number, dy: number, phase: StatusDragPhase): void {
  if (handler !== undefined) {
    handler(dx, dy, phase);
  }
}