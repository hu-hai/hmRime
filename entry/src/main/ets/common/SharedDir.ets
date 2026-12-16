/**
 * 输入法共享沙箱（data-group-id）的唯一入口。
 *
 * ## 为什么要这个东西
 * 输入法扩展（InputMethodExtAbility）自 API 12 起跑在**独立沙箱**，它拿到的
 * filesDir 与主入口 EntryAbility 的不是同一份物理目录：同一个路径字符串
 * 在两个进程里映射到不同目录（本仓 2026-12-10 / 2026-12-15 两次真机取证都指向这条，
 * 表现为「设置页写进去了、引擎却读不到」）。官方正解是共享沙箱：主入口 profile 与扩展
 * module.json5 的 `dataGroupIds` 里写**同一个** `data-group-id`，两个进程就能用
 * `context.getGroupDir(dataGroupId)` 访问同一份目录（基础模式下扩展只读、主入口可读写）。
 *
 * ## Phase 1（当前状态：AGC 还没批下 id）
 * - `DATA_GROUP_ID` 是空串 → `resolveSharedDir()` **不进任何系统 API 分支**，直接返回
 *   null；于是 `rimeRootDir()` 原样返回调用方给的私有根，`migratePrivateRime()` 永远
 *   不会被调用。不建目录、不写文件、不改任何路径 —— 引擎行为与改造前逐字节一致。
 * - 结构上把「rime 根从哪来」收拢到本文件：`RimeEngine.doInit` 开头 await 一次
 *   `rimeRootDir()` 并缓存，其余同步链路读缓存，对外签名不变。
 * - 迁移骨架 `migratePrivateRime()` 写好并留了幂等标记，等 id 到手就能用。
 *
 * ## id 到手后要改的地方（别散落在别处找）
 * 1) 本文件 `DATA_GROUP_ID` 填 AGC 下发的 `group.xxxx`；
 * 2) `entry/src/main/module.json5` 给 entry module 加 `"dataGroupIds": ["group.xxxx"]`
 *    （主入口的 profile 也要按共享沙箱要求重签后再烧机）；
 * 3) 会话内 `getGroupDir` 只能拿到目录本身，**写权限要单独验**（基础模式扩展只读）。
 *    Phase 2 必须连同 `EngineData.prepareUserData` / `EngineOptions.userDataDir` 一起切到
 *    group 根，否则会出现「读 group、写私有」的半切状态；另外迁移应当由**主入口**
 *    （EntryAbility，可写）调用，而不是只读的扩展进程。Phase 1 没有 id，不会进这些分支。
 *
 * ## 可测点（tests/ 归 qa，这里只列，不落测试）
 * - `DATA_GROUP_ID === ''` 时 `resolveSharedDir` 必须返回 null 且不调用 `getGroupDir`
 *   （返回 Promise 里没有任何 await 系统调用）；
 * - 同一进程内 `resolveSharedDir` 只查一次系统（`groupDirTried` 缓存），失败不重试；
 * - `rimeRootDir(ctx, priv)` 在无 group 时必须 === priv，且不做 IO；
 * - `migratePrivateRime` 幂等：第二次返回 `{ migrated: false, files: 0 }`；
 * - 迁移不覆盖已存在目标、不删源文件（可用临时目录在 node/ArkTS 侧模拟）。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { atomicWriteText, ensureDir, fileExists } from './RimeConfigWriter';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/SharedDir';

/**
 * AGC「数据组」下发的 id，形如 `group.1234567890`。
 *
 * 空串 = 还没有（Phase 1）：整条共享链路不启用，走各进程私有根。
 * 拿到之后填在这里，并同步 module.json5 的 `dataGroupIds`（两处必须一致，否则
 * `getGroupDir` 抛 16000011）。
 */
export const DATA_GROUP_ID = '';

/** group 目录下 rime 用户数据子目录名，与私有根同构，调用方拿到路径可直接用 */
const RIME_USER_DIR = 'rime-user';

/**
 * 进程内只问系统一次：`getGroupDir` 是跨进程查询，且权限没批时必抛
 * （16000011），每帧重试只会刷日志。失败一次就记下来，本次进程生命周期内不再问。
 */
let groupDirCache: string = '';
let groupDirTried: boolean = false;

/** rime 根：group=共享沙箱（多进程同一份），private=本进程私有沙箱（今天的行为） */
export interface RimeRoot {
  root: string;
  source: 'group' | 'private';
}

/** 迁移结果：migrated 表示这次是否真的搬了文件（幂等：第二次必为 false） */
export interface MigrateResult {
  migrated: boolean;
  files: number;
}

/** 迁移完成标记（幂等判据），写在共享目录里，两个进程都能看到 */
const MIGRATE_MARK = '.migrated-from-private';
/** 坏文件清单：只记名字与错误码，不含用户数据 */
const MIGRATE_BAD = '.migrate-bad.txt';
/**
 * 跨沙箱照搬没有意义的子目录：
 * - `build` 是 librime 针对本机编译的产物（含路径戳），换沙箱几乎必然要重建；
 * - `log` 只是文本日志，搬过去没有价值。
 * 其余（用户词库、用户补丁、自定义方案）才是真要共享的东西。
 */
const SKIP_DIRS: string[] = ['build', 'log'];
/** 递归深度上限：正常 rime-user 不超过 4 层，超过说明有环或异常目录 */
const MAX_DEPTH = 6;

/**
 * 取共享沙箱目录的绝对路径。
 *
 * - 没有 id（Phase 1）→ 直接 null，不调系统 API；
 * - 有 id 但拿不到（未登记 dataGroupIds / 权限未批 / 偶发失败）→ null + 一行 warn；
 * - 拿到 → 返回绝对路径（各进程通用，`/data/storage/el2/group/...` 这种）。
 */
export async function resolveSharedDir(ctx: common.Context): Promise<string | null> {
  if (DATA_GROUP_ID.length === 0) {
    // Phase 1：还没有 id，连查询都不发（未登记 dataGroupIds 时必抛 16000011，只会刷噪音）
    return null;
  }
  if (groupDirTried) {
    return groupDirCache.length > 0 ? groupDirCache : null;
  }
  groupDirTried = true;
  try {
    const got: string | null = await ctx.getGroupDir(DATA_GROUP_ID);
    if (got !== null && got.length > 0) {
      groupDirCache = got;
      hilog.info(DOMAIN, TAG, 'group dir=%{public}s id=%{public}s', got, DATA_GROUP_ID);
      return got;
    }
    hilog.warn(DOMAIN, TAG, 'getGroupDir empty id=%{public}s code=%{public}d', DATA_GROUP_ID, 16000011);
    return null;
  } catch (e) {
    // 典型 16000011 = context 不存在 / 未登记 dataGroupIds / 数据组没授权
    const code: string = errCode(e);
    hilog.warn(DOMAIN, TAG, 'getGroupDir failed id=%{public}s code=%{public}s', DATA_GROUP_ID, code);
    groupDirCache = '';
    return null;
  }
}

/**
 * rime 根的最终解析：共享目录可用 → `<group>/rime-user`，否则原样回退私有根。
 *
 * 只做路径计算，**不建目录、不复制、不写任何文件**（副作用留给调用方显式决定）。
 */
export async function rimeRootDir(ctx: common.Context, privateRoot: string): Promise<RimeRoot> {
  const group: string | null = await resolveSharedDir(ctx);
  if (group === null) {
    return { root: privateRoot, source: 'private' };
  }
  return { root: `${group}/${RIME_USER_DIR}`, source: 'group' };
}

/**
 * 同步版本的 rime 根（读 `resolveSharedDir` 的进程内缓存）。
 *
 * 给「初始化已经 await 过一次」之后的同步调用点用：没有 id 或解析失败时就是
 * `privateRoot`，与改造前完全一致。
 */
export function cachedRimeRoot(privateRoot: string): RimeRoot {
  if (groupDirCache.length === 0) {
    return { root: privateRoot, source: 'private' };
  }
  return { root: `${groupDirCache}/${RIME_USER_DIR}`, source: 'group' };
}

/**
 * 把私有 rime-user 迁到共享目录（骨架，幂等）。
 *
 * 只在 `source === 'group'` 且**目标可写**时才会真的搬东西；规则：
 * 1. 目标不存在才复制；目标已有同名文件**不覆盖**（记 skip），源文件一律不删；
 * 2. 坏文件（读/写失败）跳过并尽力另存 `<目标>.bak`，记进 `.migrate-bad.txt`；
 * 3. 幂等：迁过一次就在共享目录写 `.migrated-from-private`，第二次直接
 *    `{ migrated: false, files: 0 }`；标记写不进去（只读沙箱）则下次还会再试——
 *    但每次都是「只补缺、不覆盖」，重复执行无害；
 * 4. `build`/`log` 两个子目录不搬（可重建/无价值，见 SKIP_DIRS）。
 *
 * 返回的 `files` 是本次真正复制的文件数（不含跳过的）。
 */
export async function migratePrivateRime(privRoot: string, groupRoot: string): Promise<MigrateResult> {
  const none: MigrateResult = { migrated: false, files: 0 };
  if (privRoot.length === 0 || groupRoot.length === 0 || privRoot === groupRoot) {
    return none;
  }
  // 幂等：已经迁过就别再扫一遍（也避免把用户后来在私有根新增的临时文件又灌一遍）
  if (fileExists(`${groupRoot}/${MIGRATE_MARK}`)) {
    return none;
  }
  if (!fileExists(privRoot)) {
    hilog.info(DOMAIN, TAG, 'migrate skipped: no private root to migrate');
    return none;
  }
  // 目标不可写（基础模式下扩展对共享目录只读）→ 记一行就放弃，绝不影响输入
  ensureDir(groupRoot);
  if (!fileExists(groupRoot)) {
    hilog.warn(DOMAIN, TAG, 'migrate skipped: group root not writable');
    return none;
  }
  const stat: CopyStat = { copied: 0, skipped: 0, bad: 0, badNames: [] };
  copyInto(privRoot, groupRoot, stat, 0);
  // 幂等标记：哪怕这次一个文件都没拷（目标都已存在）也要记，否则每次启动都白扫一遍
  const markText: string =
    `${new Date().toISOString()} copied=${stat.copied} skipped=${stat.skipped} bad=${stat.bad}\n`;
  if (!atomicWriteText(`${groupRoot}/${MIGRATE_MARK}`, markText)) {
    hilog.warn(DOMAIN, TAG, 'migrate mark not written, will retry next start');
  }
  if (stat.badNames.length > 0) {
    atomicWriteText(`${groupRoot}/${MIGRATE_BAD}`, stat.badNames.join('\n') + '\n');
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
      ensureDir(d);
      copyInto(s, d, stat, depth + 1);
      continue;
    }
    // 目标已有同名文件：不覆盖（记 skip）。用户的旧数据优先，避免把共享目录里
    // 已经积累的版本回退成私有根里的旧副本。
    if (fileExists(d)) {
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

/** 统一取错误码：BusinessError 有 code，普通 Error 退化成整串 message */
function errCode(e: Error): string {
  const be: BusinessError | null = e as BusinessError | null;
  if (be === null) {
    return String(e);
  }
  const code: string = String(be.code);
  return code === 'undefined' ? String(e) : code;
}