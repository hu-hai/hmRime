/**
 * 输入法共享沙箱（data-group-id）的唯一入口：解析 → 探测可写 → 决定 rime 根 → 幂等迁移。
 *
 * ## 背景（已确证，别再翻案）
 * 输入法扩展（InputMethodExtAbility）自 API 12 起跑在**独立沙箱**，它拿到的 filesDir 与
 * 主入口 EntryAbility 的不是同一份物理目录：同一个路径字符串在两个进程里映射到不同目录
 * （2026-12-10 / 2026-12-15 两次真机取证都指向这条，表现为「设置页写进去了、引擎读不到」、
 * 「设置页扫到 7 套皮肤、面板名字是 0」）。正解是共享沙箱：主入口 profile 与扩展
 * module.json5 的 `dataGroupIds` 里写同一个 data-group-id，两个进程用
 * `context.getGroupDir(id)` 访问同一份目录。基础模式下**扩展只读、主入口可写**。
 *
 * ## Phase 2（当前）：id 已下发，开关真正接上
 * - `DATA_GROUP_ID` = AGC 下发的 `group.1516753898738609165`；`module.json5` 的
 *   `dataGroupIds` 由 lead 加（两处必须一致，否则 `getGroupDir` 抛 16000011）。
 * - `prepareSharedDir(ctx)`（进程内一次）：`getGroupDir` → 建 `<group>/rime-user` →
 *   写探针判可写 → 落一行 `[shared] group=… writable=… root=…`。任何异常只记一行
 *   `[shared] group=… code=…` 后按「不可用」处理，**不抛**（输入法不能因为共享目录挂掉）。
 * - `rimeRootDir(ctx, privateRoot)`：可写 → `<group>/rime-user`（两进程同一份，librime 的
 *   userdb/sync 才写得进去）；不可写 → 私有根 + 一行 `[shared] readonly-fallback`
 *   （引擎写私有、皮肤等只读资源读共享根，日志里可判，不做静默半切）。
 * - 迁移 `migratePrivateRime()`：由**可写进程**（EntryAbility）调用一次，异步不阻塞首帧；
 *   只补缺、不覆盖、不删源、坏文件跳过留 `.bak`；幂等标记 `<group>/rime-user/.migrated-to-group`。
 *
 * ## 谁在用同步结论
 * `RimeConfigWriter.rimeFilesRoot()` 读 `SharedRoot.sharedHome()` 覆盖整根（rime-user /
 * rime-shared / custom / 导出…），`Skin.ets` 的读路径读 `SharedRoot.sharedReadHome()`。
 * 两者都只读缓存，不 await——所以必须先有 `prepareSharedDir()` 跑过一次。
 *
 * ## 可测点（tests/ 归 qa，这里只列）
 * - `DATA_GROUP_ID` 非空但 `getGroupDir` 抛 16000011 → `prepareSharedDir` 不抛、`dir=''`、
 *   `rimeRootDir` 返回私有根（模块可用性靠这一条兜住）；
 * - 只读组目录：`probeWritable` 必须 false（access 会返回 true，只能靠真写判）；
 * - `migratePrivateRime` 幂等：第二次 `{ migrated: false, files: 0 }`；
 * - 组目录里已有的文件不被私有根覆盖；私有源文件一个都不删。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { logSharedOnce, probeWritable, setSharedState, SharedState, sharedState } from './SharedRoot';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/SharedDir';

/**
 * AGC「数据组」下发的 id（申请单 461323199073403403，2026-12-16 批）。
 *
 * 必须与 `entry/src/main/module.json5` 的 `dataGroupIds: ["group.…"]` 完全一致，且主入口的
 * profile 必须是 AGC 重新生成（含 data-group-id 授权）的那份——自动签名的 profile 不带这个
 * 值，`getGroupDir` 会抛 16000011（本地能装包，但共享目录永远拿不到）。
 */
export const DATA_GROUP_ID = 'group.1516753898738609165';

/** group 目录下 rime 用户数据子目录名，与私有根同构：`<group>/rime-user` */
const RIME_USER_DIR = 'rime-user';
/** 迁移完成标记（幂等判据），写在 `<group>/rime-user/` 下，两个进程都能看到 */
const MIGRATE_MARK = '.migrated-to-group';
/** 坏文件清单：只记名字与错误码，不含用户数据 */
const MIGRATE_BAD = '.migrate-bad.txt';
/**
 * 跨沙箱照搬没有意义的子目录：
 * - `build` 是 librime 针对本机编译的产物（含路径戳），换沙箱几乎必然要重建；
 * - `log` 只是文本日志，搬过去没有价值。
 * 其余（用户词库、用户补丁、自定义方案、skin）才是真要共享的东西。
 */
const SKIP_DIRS: string[] = ['build', 'log'];
/** 递归深度上限：正常 rime-user 不超过 4 层，超过说明有环或异常目录 */
const MAX_DEPTH = 6;

/** rime 根：group=共享沙箱（两进程同一份），private=本进程私有沙箱 */
export interface RimeRoot {
  root: string;
  source: 'group' | 'private';
}

/** 迁移结果：migrated 表示这次是否真的搬了文件（幂等：第二次必为 false） */
export interface MigrateResult {
  migrated: boolean;
  files: number;
}

/** 解析进行中的 Promise：同一进程多个调用（引擎 init / EntryAbility / 皮肤）共用一次解析 */
let inflight: Promise<SharedState> | undefined;

/**
 * 解析共享目录，**进程内只跑一次**（并发调用共用同一个 Promise）。
 *
 * 结果同时写入 `SharedRoot` 的缓存，供同步的 `rimeFilesRoot()`/皮肤读路径使用。
 * 返回的 State 里 `dir === ''` 表示共享目录不可用（没有 id / 未授权 / 拿不到），
 * 调用方一律按私有根继续，不允许抛异常打断输入法启动。
 */
export function prepareSharedDir(ctx: common.Context): Promise<SharedState> {
  const done: SharedState = sharedState();
  if (done.ready) {
    return Promise.resolve(done);
  }
  if (inflight !== undefined) {
    return inflight;
  }
  const task: Promise<SharedState> = resolveOnce(ctx);
  inflight = task;
  return task;
}

async function resolveOnce(ctx: common.Context): Promise<SharedState> {
  if (DATA_GROUP_ID.length === 0) {
    // 没有 id：一次系统 API 都不调，行为与改造前逐字节一致
    const off: SharedState = { dir: '', userDir: '', writable: false, ready: true };
    setSharedState(off);
    return off;
  }
  let dir: string = '';
  let failed: boolean = false;
  try {
    const got: string | null = await ctx.getGroupDir(DATA_GROUP_ID);
    dir = got === null || got === undefined ? '' : got;
  } catch (e) {
    // 典型 16000011：profile 没带 data-group-id 授权 / dataGroupIds 没登记。只记一行，不抛。
    hilog.error(DOMAIN, TAG, '[shared] group=%{public}s code=%{public}s', DATA_GROUP_ID, errCode(e));
    failed = true;
    dir = '';
  }
  if (dir.length === 0) {
    if (!failed) {
      hilog.error(DOMAIN, TAG, '[shared] group=%{public}s code=empty', DATA_GROUP_ID);
    }
    const miss: SharedState = { dir: '', userDir: '', writable: false, ready: true };
    setSharedState(miss);
    return miss;
  }
  const userDir: string = `${dir}/${RIME_USER_DIR}`;
  // 组目录本身由系统创建；rime-user 子目录要我们自己建（主入口可写时建，扩展只读时建不出来也没关系）
  ensureDirPath(userDir);
  const writable: boolean = probeWritable(userDir);
  const st: SharedState = { dir: dir, userDir: userDir, writable: writable, ready: true };
  setSharedState(st);
  // 唯一判定行：真机 `hilog | grep '\[shared\]'` 第一眼就看它
  logSharedOnce(DATA_GROUP_ID);
  return st;
}

/**
 * 兼容入口：返回共享目录里 rime 用户目录的绝对路径，不可用（没有 id / 未授权 / 拿不到）→ null。
 *
 * Phase 1 的调用方按「能不能拿到目录」分支，这里保持同样的语义（返回的是 `rime-user`，
 * 不是 group 根——调用方拿到即可直接当 user_data_dir 用）。
 */
export async function resolveSharedDir(ctx: common.Context): Promise<string | null> {
  const st: SharedState = await prepareSharedDir(ctx);
  return st.userDir.length > 0 ? st.userDir : null;
}

/**
 * rime 根的最终解析：共享目录**可写** → `<group>/rime-user`，否则原样回退私有根。
 *
 * 只读分支会打一行 `[shared] readonly-fallback`（进程内一次），把「读共享、写私有」这个
 * 事实显式化：基础模式下扩展对组目录只读，硬切过去只会让 librime 建 userdb 失败。
 */
export async function rimeRootDir(ctx: common.Context, privateRoot: string): Promise<RimeRoot> {
  const st: SharedState = await prepareSharedDir(ctx);
  if (st.userDir.length === 0) {
    return { root: privateRoot, source: 'private' };
  }
  if (!st.writable) {
    warnReadonlyOnce(st.userDir, privateRoot);
    return { root: privateRoot, source: 'private' };
  }
  return { root: st.userDir, source: 'group' };
}

/** `[shared] readonly-fallback` 只打一次，避免每帧刷日志 */
let readonlyLogged: boolean = false;

function warnReadonlyOnce(groupRoot: string, privateRoot: string): void {
  if (readonlyLogged) {
    return;
  }
  readonlyLogged = true;
  hilog.warn(DOMAIN, TAG, '[shared] readonly-fallback group=%{public}s read=%{public}s write=%{public}s',
    DATA_GROUP_ID, groupRoot, privateRoot);
}

/**
 * 启动期一步到位：解析 + 探测 + （可写时）迁移。给 EntryAbility 用（异步、不阻塞首帧）。
 *
 * `privateFilesRoot` 是本进程的私有 rime 家目录（`privateRimeFilesRoot(ctx)`），迁移源
 * 是 `<privateFilesRoot>/rime-user`。扩展进程只读时这里直接跳过迁移（只补一行日志）。
 */
export async function initSharedSandbox(ctx: common.Context, privateFilesRoot: string): Promise<SharedState> {
  const st: SharedState = await prepareSharedDir(ctx);
  if (st.userDir.length === 0) {
    hilog.warn(DOMAIN, TAG, '[shared] migrate skipped: no group dir');
    return st;
  }
  if (!st.writable) {
    // 只读进程（基础模式下的扩展）不该搬文件：写不进去，白扫一遍还可能把日志撑大
    hilog.info(DOMAIN, TAG, '[shared] migrate skipped: group not writable');
    return st;
  }
  const privateUser: string = privateFilesRoot.length > 0 ? `${privateFilesRoot}/${RIME_USER_DIR}` : '';
  const moved: MigrateResult = await migratePrivateRime(privateUser, st.userDir);
  hilog.info(DOMAIN, TAG, '[shared] migrate migrated=%{public}s files=%{public}d',
    String(moved.migrated), moved.files);
  return st;
}

/**
 * 把私有 rime-user 迁到共享目录（幂等，只补缺）。
 *
 * 规则（防数据事故，逐条都有真机教训）：
 * 1. 目标不存在才复制；目标已有同名文件**不覆盖**（记 skip）——共享目录里的版本可能更新，
 *    私有根只是历史副本，绝不能反向冲掉用户的词库；
 * 2. 源文件一律不删（保留回退路径：万一共享沙箱被 AGC 撤销，应用还能退回私有根）；
 * 3. 坏文件（读/写失败）跳过并尽力另存 `<目标>.bak`，记进 `.migrate-bad.txt`；
 * 4. 幂等：迁过一次就写 `.migrated-to-group`，第二次直接 `{ migrated: false, files: 0 }`；
 *    标记写不进去（只读沙箱）时下次还会再扫，但「只补缺」让重复执行无害；
 * 5. `build`/`log` 不搬（可重建/无价值，见 SKIP_DIRS）。
 */
export async function migratePrivateRime(privRoot: string, groupRoot: string): Promise<MigrateResult> {
  const none: MigrateResult = { migrated: false, files: 0 };
  if (privRoot.length === 0 || groupRoot.length === 0 || privRoot === groupRoot) {
    return none;
  }
  // 幂等：已经迁过就别再扫一遍（也避免把用户后来在私有根新增的临时文件又灌一遍）
  if (fileExistsLocal(`${groupRoot}/${MIGRATE_MARK}`)) {
    return none;
  }
  if (!fileExistsLocal(privRoot)) {
    // 全新安装/私有根为空：没有要搬的东西，也算「迁完了」，否则每次启动都白扫
    hilog.info(DOMAIN, TAG, 'migrate: no private root (%{public}s)', privRoot);
    return none;
  }
  // 目标不可写（扩展只读）→ 记一行就放弃，绝不影响输入
  ensureDirPath(groupRoot);
  if (!fileExistsLocal(groupRoot)) {
    hilog.warn(DOMAIN, TAG, 'migrate skipped: group root not writable');
    return none;
  }
  const stat: CopyStat = { copied: 0, skipped: 0, bad: 0, badNames: [] };
  copyInto(privRoot, groupRoot, stat, 0);
  // 幂等标记：哪怕这次一个文件都没拷（目标都已存在）也要记，否则每次启动都白扫一遍
  const markText: string =
    `${new Date().toISOString()} copied=${stat.copied} skipped=${stat.skipped} bad=${stat.bad}\n`;
  if (!writeTextFile(`${groupRoot}/${MIGRATE_MARK}`, markText)) {
    hilog.warn(DOMAIN, TAG, 'migrate mark not written, will retry next start');
  }
  if (stat.badNames.length > 0) {
    writeTextFile(`${groupRoot}/${MIGRATE_BAD}`, stat.badNames.join('\n') + '\n');
  }
  // 一行汇总（真机复验就看它）：copied=0 且 skipped>0 说明目标已经齐了
  hilog.info(DOMAIN, TAG, 'migrate private->group copied=%{public}d skipped=%{public}d bad=%{public}d',
    stat.copied, stat.skipped, stat.bad);
  return { migrated: stat.copied > 0, files: stat.copied };
}

interface CopyStat {
  copied: number;
  skipped: number;
  bad: number;
  badNames: string[];
}

/** 递归合并复制：只补缺、不覆盖、不删源，坏文件单独计数 */
function copyInto(src: string, dst: string, stat: CopyStat, depth: number): void {
  if (depth > MAX_DEPTH) {
    stat.bad += 1;
    stat.badNames.push(src);
    return;
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(src);
  } catch (e) {
    // 整个目录都读不了：按坏目录记一次，不中断其它分支的迁移
    stat.bad += 1;
    stat.badNames.push(src);
    return;
  }
  for (const name of names) {
    if (name === MIGRATE_MARK || name === MIGRATE_BAD) {
      continue;
    }
    const s: string = `${src}/${name}`;
    const d: string = `${dst}/${name}`;
    let isDir: boolean = false;
    try {
      isDir = fs.statSync(s).isDirectory();
    } catch (e) {
      stat.bad += 1;
      stat.badNames.push(s);
      continue;
    }
    if (isDir) {
      if (SKIP_DIRS.indexOf(name) >= 0) {
        stat.skipped += 1;
        continue;
      }
      ensureDirPath(d);
      copyInto(s, d, stat, depth + 1);
      continue;
    }
    // 目标已有同名文件：不覆盖（记 skip）。共享目录里的版本优先，避免把已经累积的
    // 用户词库回退成私有根里的旧副本。
    if (fileExistsLocal(d)) {
      stat.skipped += 1;
      continue;
    }
    try {
      fs.copyFileSync(s, d);
      stat.copied += 1;
    } catch (e) {
      // 坏文件：跳过，尽力把读得到的字节另存为 <目标>.bak 留证；源文件不动
      stat.bad += 1;
      stat.badNames.push(s);
      try {
        fs.copyFileSync(s, `${d}.bak`);
      } catch (e2) {
        // 连 .bak 都写不了（多半是源就坏）：只计数
      }
      // 半截目标不留：下次启动还能再试一遍（源文件仍然在）
      try {
        fs.unlinkSync(d);
      } catch (e3) {
        // 目标本来就没建出来
      }
    }
  }
}

/** 建目录（已存在/建不出来都不抛；失败由后续写入报错） */
function ensureDirPath(path: string): void {
  if (path.length === 0) {
    return;
  }
  try {
    if (!fs.accessSync(path)) {
      fs.mkdirSync(path, true);
    }
  } catch (e) {
    try {
      fs.mkdirSync(path, true);
    } catch (e2) {
      // 并发/只读：忽略
    }
  }
}

function fileExistsLocal(path: string): boolean {
  try {
    fs.statSync(path);
    return true;
  } catch (e) {
    return false;
  }
}

/** 覆盖写一个小文本文件，成功返回 true（不抛） */
function writeTextFile(path: string, text: string): boolean {
  try {
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, text);
    fs.fsyncSync(file.fd);
    fs.closeSync(file);
    return true;
  } catch (e) {
    return false;
  }
}

/** 统一取错误码：BusinessError 有 code，普通 Error 退化成整串 message */
function errCode(e: Error): string {
  const be: BusinessError | null = e as BusinessError | null;
  if (be === null) {
    return String(e);
  }
  const code: string = String(be.code);
  return code === 'undefined' ? String(e) : code;
}