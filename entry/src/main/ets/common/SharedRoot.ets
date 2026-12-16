/**
 * 共享沙箱（data-group-id）**只存放解析结果**的极薄模块。
 *
 * 为什么要单独一个文件：`RimeConfigWriter.rimeFilesRoot()` 要给所有 rime 路径做「成套」的
 * 根覆盖（rime-user / rime-shared / custom / skin / 导出…），而解析 `getGroupDir` 是异步、
 * 还要探测写权限。同步的 `rimeFilesRoot()` 不能自己 await，只能读这里缓存的结论。
 * 本文件**不 import 任何业务模块**（只用 fs/hilog），所以 `RimeConfigWriter → SharedRoot`
 * 与 `SharedDir → SharedRoot` 都不成环；SharedDir 才持有 id 与迁移逻辑。
 *
 * 判定口径（`[shared]` 前缀，一行可判）：
 *   `[shared] group=<id> writable=true  root=<group>/rime-user`  → 两进程都用共享根（理想态）
 *   `[shared] group=<id> writable=false root=<group>/rime-user`  → 扩展只读：引擎保持私有根，
 *      皮肤/配置等**只读资源**走共享根，并另打一行 `[shared] readonly-fallback`
 *   `[shared] group=<id> code=<err>`                            → 拿不到共享目录，全私有（老行为）
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/SharedRoot';

/** 写探针文件名：写一次立刻删，用来判定「这个组目录本进程能不能写」 */
export const WRITE_PROBE = '.hmrime-wtest';

/** 进程内的共享沙箱结论（只在 SharedDir 解析后写入一次，之后只读） */
export interface SharedState {
  /** `getGroupDir(DATA_GROUP_ID)` 的绝对路径；空串 = 不可用 */
  dir: string;
  /** `<dir>/rime-user`；空串 = 不可用 */
  userDir: string;
  /** 本进程对该目录是否可写（写探针结论，进程内只探一次） */
  writable: boolean;
  /** 解析是否已经跑完（false = 还没解析，同步调用方应按私有根处理） */
  ready: boolean;
}

let state: SharedState = { dir: '', userDir: '', writable: false, ready: false };
/** 按目录缓存写探针结果：同一进程不重复写文件（每帧探测会刷日志也伤 IO） */
const writableCache: Map<string, boolean> = new Map<string, boolean>();

export function sharedState(): SharedState {
  return state;
}

/** 由 SharedDir 在解析完成后调用一次；外部不要直接改状态 */
export function setSharedState(next: SharedState): void {
  state = next;
}

/**
 * 写权限探测：在 `dir` 里建 `WRITE_PROBE` 写 3 字节再删。
 *
 * 为什么必须真写：`fs.accessSync` 在共享沙箱上对**能读不能写**的目录返回 true（只读组
 * 目录的典型表现），只看 access 会把只读目录当成可写，随后 librime 建 userdb 才失败。
 * 探测失败不抛异常（只读目录 `openSync` 必抛，正好当结论用）。
 */
export function probeWritable(dir: string): boolean {
  if (dir.length === 0) {
    return false;
  }
  const cached: boolean | undefined = writableCache.get(dir);
  if (cached !== undefined) {
    return cached;
  }
  const probe: string = `${dir}/${WRITE_PROBE}`;
  let ok: boolean = false;
  try {
    const file = fs.openSync(probe, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, 'ok1');
    fs.closeSync(file);
    ok = true;
  } catch (e) {
    ok = false;
  }
  try {
    if (fs.accessSync(probe)) {
      fs.unlinkSync(probe);
    }
  } catch (e) {
    // 删不掉（只读/已被别人删）不影响结论：写入成功就已经说明可写
  }
  writableCache.set(dir, ok);
  return ok;
}

/**
 * 同步的「共享家目录」：**只有可写**时才返回 group 目录，否则空串。
 *
 * `RimeConfigWriter.rimeFilesRoot()` 用它做整根覆盖——引擎的 userdb/build/sync 都写在
 * 这个根下面，只读组目录切过去只会让部署失败，所以不可写时宁可不切。
 */
export function sharedHome(): string {
  return state.ready && state.writable && state.dir.length > 0 ? state.dir : '';
}

/**
 * 同步的「共享只读家目录」：只要拿到了 group 目录就返回（不论可写）。
 *
 * 只给**纯读**路径用（皮肤注册表、皮肤目录、custom 候选文件的读取）。基础模式下扩展
 * 对组目录只读：引擎（写侧）留在私有根，但面板必须能看见设置页写进去的皮肤，
 * 否则就是「设置页 7 套、面板 names=0」那个老症。
 */
export function sharedReadHome(): string {
  return state.ready && state.dir.length > 0 ? state.dir : '';
}

/** 一行判定「本进程的共享沙箱状态」，`[shared]` 前缀便于真机 grep */
export function sharedSummary(): string {
  if (!state.ready) {
    return '[shared] unresolved';
  }
  if (state.dir.length === 0) {
    return '[shared] unavailable';
  }
  return `[shared] group-dir=${state.dir} root=${state.userDir} writable=${state.writable}`;
}

/** 解析完成后的第一行日志（只打一次，由 SharedDir 调用） */
export function logSharedOnce(groupId: string): void {
  if (state.dir.length === 0) {
    return;
  }
  hilog.info(DOMAIN, TAG, '[shared] group=%{public}s writable=%{public}s root=%{public}s',
    groupId, String(state.writable), state.userDir);
}