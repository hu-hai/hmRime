/**
 * Rime 数据准备：把 rawfile 里的方案数据铺到应用沙箱，供 librime 直接读文件路径。
 *
 * librime 只认真实文件路径（RimeTraits.shared_data_dir / user_data_dir），
 * 而 rawfile 不能直接当目录用，所以首次启动时做一次拷贝。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { restoreImportedSchemas, registerAllBuiltins, BUILTIN_SCHEMA_IDS } from './SchemeImport';
// 所有 rime 数据路径统一从共享根派生（扩展与 App 的 filesDir 不是同一份，见 rimeFilesRoot）
import { fileExists, rimeFilesRoot, rimeSharedDir, rimeUserDir } from './RimeConfigWriter';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/EngineData';

/** opencc 简化字数据（官方 prelude 不含，随仓库自带） */
const OPENCC_FILES: string[] = [
  'opencc/t2s.json',
  'opencc/s2t.json',
  'opencc/CJK_Compatibility_Ideographs.ocd2',
  'opencc/TSPhrases.ocd2',
  'opencc/TSCharactersExt.ocd2',
  'opencc/TSCharacters.ocd2'
];

/** rawfile/rime/MANIFEST.json 的结构（由 tools/gen-manifest.js 生成） */
interface PrebuildEntry {
  name: string;
  size: number;
  sha256: string;
}

interface RimeManifest {
  files: string[];
  dataVersion?: string;
  /** 数据内容指纹；内容变了而 dataVersion 没变，tools/verify-prebuild.py 会在构建期拦下 */
  dataHash?: string;
  /** 生成这些索引的 librime 版本；引擎换版本后 .bin 格式可能不兼容，见 seedPrebuild 的戳 */
  rimeVersion?: string;
  prebuild?: PrebuildEntry[];
}

/** 读 MANIFEST.json；读不到返回 null（老包或首次启动），调用方各自回退 */
function readManifest(context: common.Context): RimeManifest | null {
  try {
    const raw = context.resourceManager.getRawFileContentSync('rime/MANIFEST.json');
    const text = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(raw.buffer));
    return JSON.parse(text) as RimeManifest;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read MANIFEST.json failed: %{public}s', (e as BusinessError).message);
    return null;
  }
}

/**
 * 计算一段字节的 sha256（小写 hex），用于校验随包索引没被换/写坏。
 *
 * 失败返回空串表示「算不了」而不是「算出来不一样」：调用方必须把空串当成
 * "unknown"（放行 + 记日志），否则加密框架在个别设备上不可用时会变成
 * 「所有预编译文件都被判为损坏」→ 每个文件都回退现场部署，启动更慢。
 */
function sha256Hex(data: Uint8Array): string {
  try {
    const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
    md.updateSync({ data: data });
    const digest: cryptoFramework.DataBlob = md.digestSync();
    let out: string = '';
    for (let i = 0; i < digest.data.length; i++) {
      out += ('0' + digest.data[i].toString(16)).slice(-2);
    }
    return out;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'sha256 unavailable: %{public}s', (e as BusinessError).message);
    return '';
  }
}

/** 读文件全文（二进制）后算 sha256；读失败返回空串 */
export function fileSha256(path: string): string {
  let fd: fs.File | null = null;
  try {
    const size: number = fs.statSync(path).size;
    fd = fs.openSync(path, fs.OpenMode.READ_ONLY);
    const buf: ArrayBuffer = new ArrayBuffer(size);
    fs.readSync(fd.fd, buf);
    return sha256Hex(new Uint8Array(buf));
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'sha256 %{public}s failed: %{public}s', path, (e as BusinessError).message);
    return '';
  } finally {
    if (fd !== null) {
      try {
        fs.closeSync(fd);
      } catch (e) {
        // 关不上就算了
      }
    }
  }
}

/**
 * 打包数据的版本号，由 tools/gen-manifest.js 写进 MANIFEST.json。
 * 它只决定「沙箱数据目录要不要整目录重铺」，所以允许手写（dict-20261209g 这种可读串）。
 * 数据内容本身有没有跟清单对上，靠 MANIFEST.dataHash + tools/verify-prebuild.py 在构建期保证。
 */
export function packagedDataVersion(context: common.Context): string {
  const manifest: RimeManifest | null = readManifest(context);
  const v: string | undefined = manifest?.dataVersion;
  if (v !== undefined && v.length > 0) {
    return v;
  }
  return DATA_VERSION;
}

/** 生成随包索引用的 librime 版本；老清单没有这个字段时返回空串 */
export function packagedRimeVersion(context: common.Context): string {
  const v: string | undefined = readManifest(context)?.rimeVersion;
  return v !== undefined && v.length > 0 ? v : '';
}

/**
 * 要铺到沙箱的 yaml/词典清单。
 *
 * 数据由官方工具生产（`tools/update-rime-data.ps1` 调 rime-cli），清单落在
 * `rawfile/rime/MANIFEST.json`；这里读清单而不是手写数组，避免"数据更新了、名单没更新"
 * 导致 librime 报 `missing input schema: xxx` 并中断整次部署（踩过两次）。
 */
function rimeFiles(context: common.Context): string[] {
  const files: string[] = [];
  const manifest: RimeManifest | null = readManifest(context);
  if (manifest === null) {
    throw new Error('rime MANIFEST.json missing: 先跑 tools/update-rime-data.ps1');
  }
  for (const name of manifest.files) {
    files.push(name);
  }
  for (const name of OPENCC_FILES) {
    files.push(name);
  }
  return files;
}

/**
 * 数据版本的回退值：只有在读不到 rawfile/rime/MANIFEST.json 时才会用到。
 *
 * 权威值是 MANIFEST.json 的 `dataVersion`（由 `tools/update-rime-data.ps1` 调
 * `gen-manifest.js --bump` 在内容变化时自动推进）。这里**不需要**跟着手改，二者也不必相等：
 * 清单在，就用清单；清单不在（老包/被裁掉），用这个常量兜底，效果是多铺一次盘。
 * 改动数据后忘了跑 update-rime-data 时，清单的 dataHash 与文件对不上，verify-prebuild 会拦下。
 */
const DATA_VERSION = '43';


/** 递归删除目录/文件（fileIo 的 rmdirSync 只删空目录，旧实现删不掉，导致旧数据一直残留） */
function removeTree(path: string): void {
  let st: fs.Stat | null = null;
  try {
    st = fs.statSync(path);
  } catch (e) {
    return;
  }
  if (!st.isDirectory()) {
    try {
      fs.unlinkSync(path);
    } catch (e) {
      // 忽略
    }
    return;
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(path);
  } catch (e) {
    names = [];
  }
  for (const name of names) {
    removeTree(`${path}/${name}`);
  }
  try {
    fs.rmdirSync(path);
  } catch (e) {
    // 忽略
  }
}

/** 递归删除目录/文件（fileIo 的 rmdirSync 只删空目录） */
function ensureDir(path: string): void {
  try {
    if (!fs.accessSync(path)) {
      fs.mkdirSync(path);
    }
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'mkdir %{public}s failed: %{public}s', path, (e as BusinessError).message);
  }
}

// ------------------------------------------------ 部署保护带：build.bak + .deploy-marker

/**
 * 部署期间的保护带。
 *
 * 为什么需要：librime 的部署在后台线程里改 build/，而输入法扩展进程会随会话结束
 * 被系统杀掉（用户切走、内存回收）。部署跑到一半被杀，build/ 里就留着「一半产物」：
 * 有词典表没有编译好的 <schema>.schema.yaml，表现是「有拼音没候选」或方案退化成
 * .default。这种现场以前只能整目录清空重来，白等一次 10 秒级部署。
 *
 * 约定（三条，别拆开看）：
 *   1. 备份是**复制** build/ → build.bak，不是改名。改名后新 build 是空目录，
 *      librime 会把 13MB 的 luna_pinyin.table.bin 全部重建（40~60s）；
 *      复制保留索引表，部署只做配置编译（1~3s）。
 *   2. marker 写在 build/ 里面，部署成功才删。marker 还在 = 上次部署没走完，
 *      启动时据此自愈，不必依赖 .session 那种「整个进程崩溃」的粗粒度判断。
 *   3. 回滚顺序必须是「先删半成品、再改名」：rename 不能覆盖非空目录，
 *      而且 librime 增量部署看到残留文件会误判 checksum，反而继续用坏表。
 *
 * 没有 bak（首次部署）时回滚 = 清空 build，让下一次部署从 yaml 重建；
 * 预编译索引由 seedPrebuild 在启动时重新铺，不会因此丢表。
 */
export const DEPLOY_MARKER = '.deploy-marker';

export function buildBackupDir(userDir: string): string {
  return `${userDir}/build.bak`;
}

export function deployMarkerPath(userDir: string): string {
  return `${userDir}/build/${DEPLOY_MARKER}`;
}

function pathExists(path: string): boolean {
  try {
    return fs.accessSync(path);
  } catch (e) {
    return false;
  }
}

/** build 里是否已有编译出来的方案产物（*.schema.yaml）。首装/清数据后为 false。 */
function hasCompiledSchemaIn(build: string): boolean {
  let names: string[] = [];
  try {
    names = fs.listFileSync(build);
  } catch (e) {
    return false;
  }
  for (const name of names) {
    if (name.endsWith('.schema.yaml')) {
      return true;
    }
  }
  return false;
}

/** 备份时跳过的索引产物：可由 rawfile/prebuild 重铺或重新编译得到，没必要每次部署多拷 100MB */
function isIndexArtifact(name: string): boolean {
  return name.endsWith('.table.bin') || name.endsWith('.prism.bin') || name.endsWith('.reverse.bin');
}

/** 递归复制目录（备份用；rename 跨目录不保证原子，且 build 得留在原地继续部署） */
function copyTree(src: string, dst: string, skipArtifacts: boolean = false, skipped: number[] = []): boolean {
  ensureDir(dst);
  let names: string[] = [];
  try {
    names = fs.listFileSync(src);
  } catch (e) {
    return false;
  }
  let ok: boolean = true;
  for (const name of names) {
    if (skipArtifacts && isIndexArtifact(name)) {
      // 回滚后这些文件缺失也不要紧：下次启动 seedPrebuild 会按 manifest 补齐
      skipped[0]++;
      continue;
    }
    const from: string = `${src}/${name}`;
    const to: string = `${dst}/${name}`;
    let st: fs.Stat | null = null;
    try {
      st = fs.statSync(from);
    } catch (e) {
      ok = false;
      continue;
    }
    if (st.isDirectory()) {
      if (!copyTree(from, to, skipArtifacts, skipped)) {
        ok = false;
      }
      continue;
    }
    if (!copyFileChunked(from, to)) {
      ok = false;
    }
  }
  return ok;
}

/**
 * 分块复制：**不能**用 fs.copyFileSync。
 *
 * 真机 2026-12-11 复盘：首装后 build/ 里是随包预编译的 13MB `luna_pinyin.table.bin`，
 * 部署前保护带要把它复制成 build.bak，`fs.copyFileSync` 在大文件上走 sendfile/splice
 * 这类零拷贝 syscall，而输入法扩展进程的沙箱把这类调用直接判死 —— 进程收到 SIGSYS
 * （hilog 只有 `DFX_SignalHandler signo(31) Cpp Crash`，没有任何 ArkTS 异常），
 * 表现就是「首装点输入框 → 输入法进程消失 → 没有面板」。
 * 用 64KB 的 read/write 循环复制，路径上只有 openat/read/write/close，沙箱放行。
 */
function copyFileChunked(from: string, to: string): boolean {
  let src: fs.File | null = null;
  let dst: fs.File | null = null;
  try {
    src = fs.openSync(from, fs.OpenMode.READ_ONLY);
    dst = fs.openSync(to, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    const buf = new ArrayBuffer(64 * 1024);
    let read: number = 0;
    do {
      read = fs.readSync(src.fd, buf);
      if (read > 0) {
        // writeSync 只收 ArrayBuffer 或 string；传 Uint8Array 会报
        // 「Invalid argument. Write failed. Invalid arraybuffer or options」，
        // 而且此时 openSync(TRUNC) 已经把目标截成 0 字节 —— 备份目录会是一堆空文件，
        // 部署失败回滚时再把空备份 rename 回去，等于把可用 build 删了。
        fs.writeSync(dst.fd, buf.slice(0, read));
      }
    } while (read > 0);
    return true;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'backup copy %{public}s failed: %{public}s', from, (e as BusinessError).message);
    return false;
  } finally {
    if (src !== null) {
      try {
        fs.closeSync(src);
      } catch (e) {
      }
    }
    if (dst !== null) {
      try {
        fs.closeSync(dst);
      } catch (e) {
      }
    }
  }
}

/** 部署前：备份现有 build 并打 marker。返回是否做了备份（首次部署没有旧 build）。 */
export function beginDeployGuard(userDir: string): boolean {
  const build: string = `${userDir}/build`;
  let made: boolean = false;
  hilog.info(DOMAIN, TAG, 'guard: begin exists=%{public}s', String(pathExists(build)));
  if (pathExists(build) && !hasCompiledSchemaIn(build)) {
    // 首装/清数据后：build 里没有编译出来的方案产物，备份拷的是一堆无用索引
    // （预编译表 22.86MB，未来若含 double_pinyin_fuzhu 表会到 100MB+），
    // 而且这种「空备份」本来就会被下面的 incomplete 判定丢掉 —— 直接不做。
    hilog.info(DOMAIN, TAG, 'guard backup skipped (fresh)');
  } else if (pathExists(build)) {
    removeTree(buildBackupDir(userDir));
    hilog.info(DOMAIN, TAG, 'guard: bak cleared');
    const skipped: number[] = [0];
    const copied: boolean = copyTree(build, buildBackupDir(userDir), true, skipped);
    if (skipped[0] > 0) {
      // 索引产物不备份：22.86MB（启用辅码后 120MB+）只在 build 里有意义，
      // 回滚丢了大不了下次启动按 manifest 重铺/重编，比每次部署多拷一遍划算
      hilog.info(DOMAIN, TAG, 'guard backup skipped artifacts count=%{public}d', skipped[0]);
    }
    hilog.info(DOMAIN, TAG, 'guard: copied=%{public}s', String(copied));
    // 备份不完整就不要它：回滚时把半份/空的备份 rename 回 build，
    // 比"不备份"更糟（2026-12-14 真机上两次「部署失败」就是空备份回滚后
    // build 被清空，第三次只能从头重编 25 秒）。
    if (copied && pathExists(`${buildBackupDir(userDir)}/luna_pinyin.schema.yaml`)) {
      made = true;
    } else {
      removeTree(buildBackupDir(userDir));
      hilog.warn(DOMAIN, TAG, 'guard: backup incomplete, discarded');
    }
  } else {
    ensureDir(build);
    hilog.info(DOMAIN, TAG, 'guard: mkdir done');
  }
  try {
    const file = fs.openSync(deployMarkerPath(userDir), fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, `${Date.now()}`);
    fs.closeSync(file);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'write deploy marker failed');
  }
  hilog.info(DOMAIN, TAG, 'guard: end');
  return made;
}

/** 部署成功：删 marker 与备份，当前 build 成为下次的「上次可用版本」 */
export function commitDeployGuard(userDir: string): void {
  try {
    fs.unlinkSync(deployMarkerPath(userDir));
  } catch (e) {
    // 没有就算了
  }
  removeTree(buildBackupDir(userDir));
}

/** 部署失败：有备份就回滚，否则清空半成品。返回是否真的回滚成功。 */
export function rollbackDeployGuard(userDir: string): boolean {
  try {
    fs.unlinkSync(deployMarkerPath(userDir));
  } catch (e) {
    // 同上
  }
  const build: string = `${userDir}/build`;
  const bak: string = buildBackupDir(userDir);
  // 备份必须至少有一个方案编译产物才算「可用」；空备份回滚等于删 build。
  if (!pathExists(bak) || !pathExists(`${bak}/luna_pinyin.schema.yaml`)) {
    removeTree(build);
    return false;
  }
  removeTree(build);
  try {
    fs.renameSync(bak, build);
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'rollback rename failed: %{public}s', (e as BusinessError).message);
    return false;
  }
}

/**
 * 启动自愈：marker 残留说明上次部署被打断。
 * 有备份 → 回滚到上次可用的 build；没有 → 清空半成品，让本次部署从头编。
 * 返回 'none' | 'restored' | 'cleared'。
 */
export function healInterruptedDeploy(userDir: string): string {
  if (!pathExists(deployMarkerPath(userDir))) {
    return 'none';
  }
  return rollbackDeployGuard(userDir) ? 'restored' : 'cleared';
}

/**
 * 返回 sharedDataDir；重复调用时仅在缺失文件或版本变化时重新拷贝。
 */
/**
 * 随包预编译的索引文件名（由 tools/update-rime-data.ps1 从 rime build 的 build/ 目录拷入）。
 *
 * 为什么随包带索引：首次使用现场编译要读 14MB 词库 + 5.9MB 词频再建表，真机实测 40~300 秒；
 * 而输入法扩展进程会随输入会话结束被销毁，编译到一半被杀就留下半成品 build
 * （表现就是"只有拼音没有候选"）。带官方 rime-cli 编好的索引，首次使用只做一次文件拷贝。
 *
 * 注意：.table.bin 里存的是词条与权重的快照。改了 dict.yaml（比如补词频权重）或方案 yaml
 * 之后必须重新生成这些索引（用 rime-cli build 再拷回 rawfile/rime/prebuild/），
 * 否则设备会直接加载旧表、新数据等于没生效。
 */
export const PREBUILD_FILES: string[] = [
  // 2026-12-15 13:20 撤回 A2（原「stroke 的 table/prism 不随包、首次选中再编」）：
  // 实测首装部署 64.8s（此前 13s），差的 50s 就是现场编 stroke 表；懒编译路径根本不可达。
  // 源码级原因（别再猜）：随包的两个方案 luna_pinyin / double_pinyin 都在 schema.yaml 里写了
  // `dependencies: - stroke`（reverse_lookup 借 stroke 词典反查笔画；导入的 double_pinyin_fuzhu 同样如此），
  // 而 librime 的 workspace_update 会把方案依赖**一并编译**：
  //   third_party/src/librime-1.17.0/src/rime/lever/deployment_tasks.cc:236-245
  //   if (auto dependencies = schema_config->GetList("schema/dependencies")) { ... build_schema(id, true) }
  // 即「stroke 不在 schema_list 里 → 不会被编译」是错的。要真懒编译，得先摘掉这些
  // dependencies 或按方案拆分 shared 目录，属于另一个改造（见 docs/待办清单.md）。
  'stroke.table.bin',
  'stroke.prism.bin',
  'stroke.reverse.bin',
  // luna/double_pinyin 的表也随包预编译：真机首建 13MB 表要 40~60 秒，
  // 期间扩展进程一被杀就永远建不完（表现为「打字没候选」）。
  'luna_pinyin.table.bin',
  'luna_pinyin.prism.bin',
  'luna_pinyin.reverse.bin',
  'double_pinyin.prism.bin'
];

/**
 * 把随包的预编译索引铺进用户 build 目录。
 *
 * 触发条件（任一变化就重铺）：
 *   - MANIFEST.dataVersion（数据内容变了）
 *   - MANIFEST.rimeVersion（引擎换版本：.table.bin 的 format 字段不兼容时 Table::Load 会失败，
 *     librime 转而现场建表，40~300s；所以必须跟着引擎版本重铺，不能只看数据版本）
 *
 * 第二个参数 version 由调用方传数据版本；戳里再拼上 rimeVersion，两者任一变化都会重铺。
 *
 * 硬化点（2026-12 首启慢问题的根因防护）：
 *   1. 戳不匹配时不再 `rmdirSync(buildDir)`（对非空目录是空操作，之前等于没重置），
 *      改成按文件删自己的 7 个 bin + 戳，build 里其它产物交给 librime 的 checksum 自行判断；
 *   2. 每个文件与 MANIFEST.prebuild 的 size/sha256 对一遍，对不上就一个字节都不写
 *      （记 `prebuild rejected` 并删掉盘上那份），让 librime 自己重建，
 *      绝不把「清单说 A、盘上是 B」的表喂给引擎。
 *
 * 返回实际写入的文件数（0 表示盘上内容已与清单一致，只做了校验/跳过）。
 */
export function seedPrebuild(context: common.Context, userDir: string, version: string): number {
  const buildDir = `${userDir}/build`;
  const stamp = `${buildDir}/.prebuild`;
  const manifest: RimeManifest | null = readManifest(context);
  const expected: Map<string, PrebuildEntry> = new Map<string, PrebuildEntry>();
  if (manifest !== null && manifest.prebuild !== undefined) {
    for (const entry of manifest.prebuild) {
      expected.set(entry.name, entry);
    }
  }
  const rimeVersion: string = packagedRimeVersion(context);
  // 戳 = 数据版本 + 引擎版本：引擎升级后旧表的 format 可能读不了，必须重铺一次
  const stampValue: string = `${version}:rime=${rimeVersion}`;
  let current = '';
  try {
    if (fs.accessSync(stamp)) {
      current = fs.readTextSync(stamp);
    }
  } catch (e) {
    current = '';
  }
  const stampMatches: boolean = current === stampValue;
  if (!stampMatches) {
    // 按文件删：fileIo 的 rmdirSync 只删空目录，对非空 build 目录是空操作，
    // 结果旧索引原地不动、戳却被当成新的 —— 正是「改了词库权重没生效」的形态之一。
    for (const name of PREBUILD_FILES) {
      try {
        if (fs.accessSync(`${buildDir}/${name}`)) {
          fs.unlinkSync(`${buildDir}/${name}`);
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'drop stale prebuild %{public}s failed', name);
      }
    }
    try {
      if (fs.accessSync(stamp)) {
        fs.unlinkSync(stamp);
      }
    } catch (e) {
      // 没有戳就不用删
    }
    hilog.info(DOMAIN, TAG, 'prebuild stamp changed, reseeding (%{public}s -> %{public}s)',
      current, stampValue);
    // 旧版遗留诊断：数据版本 39 曾把 stroke 两张表从包里摘掉（A2），当天撤回（见 PREBUILD_FILES）。
    // 这里仍统计 build 里现成的 stroke 表，只作为「这台设备是否已经编过 stroke」的证据，
    // 不再参与迁移决策——两张表现在随包，下面的删除循环会重铺。
    let legacyStroke = 0;
    const legacyStrokeBins: string[] = ['stroke.table.bin', 'stroke.prism.bin'];
    for (const name of legacyStrokeBins) {
      try {
        if (fs.statSync(`${buildDir}/${name}`).size > 1024) {
          legacyStroke++;
        }
      } catch (e) {
        // 没有就算了
      }
    }
    hilog.info(DOMAIN, TAG, 'prebuild stroke tables present=%{public}d (informational)', legacyStroke);
    // 索引刚被重铺，build 里的配置产物也可能失效，必须让下一轮重新部署：
    // 否则会命中旧的 .deployed 戳而跳过部署，会话拿不到方案（schemaId 退化成 .default）。
    try {
      if (fs.accessSync(`${userDir}/.deployed`)) {
        fs.unlinkSync(`${userDir}/.deployed`);
        hilog.info(DOMAIN, TAG, 'invalidated deploy stamp (prebuild changed)');
      }
    } catch (e) {
      // 没有戳就不用删
    }
  }
  ensureDir(buildDir);
  // 只要 build 里没有编译出来的 default.yaml，就说明配置还没就位，
  // 这种情况必须重新部署（预编译索引只解决词典表，不解决配置）。
  let hasConfig = false;
  try {
    hasConfig = fs.statSync(`${buildDir}/default.yaml`).size > 0;
  } catch (e) {
    hasConfig = false;
  }
  if (!hasConfig) {
    try {
      if (fs.accessSync(`${userDir}/.deployed`)) {
        fs.unlinkSync(`${userDir}/.deployed`);
        hilog.info(DOMAIN, TAG, 'invalidated deploy stamp (no compiled config in build)');
      }
    } catch (e) {
      // 没有戳就不用删
    }
  }
  const started: number = Date.now();
  let copied = 0;
  let kept = 0;
  let rejected = 0;
  let unverified = 0;
  for (const name of PREBUILD_FILES) {
    const target = `${buildDir}/${name}`;
    let present = false;
    try {
      present = fs.statSync(target).size > 1024;
    } catch (e) {
      present = false;
    }
    // 戳匹配且文件在：不读也不校验（每次启动都哈希 22MB 会白白拖慢首帧）
    if (stampMatches && present) {
      continue;
    }
    const want: PrebuildEntry | undefined = expected.get(name);
    // 已经是对的就不重写：覆盖安装后旧索引往往仍然有效，能省掉 22MB 拷贝
    const onDisk: string = present ? fileSha256(target) : '';
    if (present && want !== undefined && onDisk === want.sha256) {
      kept++;
      continue;
    }
    try {
      const content = context.resourceManager.getRawFileContentSync(`rime/prebuild/${name}`);
      // 只有真算出来且对不上才判损；sha256 不可用（空串 = unknown）时放行，
      // 交给 librime 自己的 checksum 兜底，别把「算不了」当成「包坏了」。
      // 首装（present=false）不再对整包重算 sha256：内容直接来自本包，
      // librime 会按内嵌 checksum 兜底；只在「要用新内容覆盖旧表」时验一次。
      let verified = false;
      if (want !== undefined && present) {
        const actual: string = sha256Hex(content);
        verified = actual.length > 0;
        if (actual.length > 0 && actual !== want.sha256) {
          rejected++;
          hilog.error(DOMAIN, TAG,
            'prebuild rejected %{public}s: packaged content mismatch (manifest %{public}s, actual %{public}s)',
            name, want.sha256, actual);
          try {
            if (fs.accessSync(target)) {
              fs.unlinkSync(target);
            }
          } catch (e) {
            // 删不掉就留着，librime 的 checksum 校验会把它判为不符并重建
          }
          continue;
        }
      }
      if (!verified && !present) {
        unverified++;
      }
      const file = fs.openSync(target, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, content.buffer);
      fs.closeSync(file);
      copied++;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'seed %{public}s failed: %{public}s', name, (e as BusinessError).message);
    }
  }
  if (copied + rejected > 0) {
    try {
      const f = fs.openSync(stamp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, stampValue);
      fs.closeSync(f);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'write prebuild stamp failed');
    }
  }
  hilog.info(DOMAIN, TAG, 'stage=bin-copy ms=%{public}d copied=%{public}d kept=%{public}d rejected=%{public}d unverified=%{public}d version=%{public}s',
    Date.now() - started, copied, kept, rejected, unverified, stampValue);
  return copied;
}

let seedErrors: string[] = [];

/** 最近一次铺盘的缺文件列表（空=干净）；给扩展侧显示到面板/日志用 */
export function lastSeedErrors(): string[] {
  return seedErrors;
}

/**
 * 自愈：设备上的 rime-shared 可能不是"当前随包数据"。
 *
 * 典型来源是老版本升上来：`.data-version` 已经写成新版本号，但目录里留着旧清单/旧文件
 * （上一版升级只铺了一部分、或用户提前结束了进程）。主流程见版本号相同就直接 return，
 * 于是「设置页少一个方案」会一直存在，直到用户清数据。
 *
 * 这里只补「内置方案的 *.schema.yaml 缺失或 0 字节」这一种情况，不重铺整目录：
 * 整目录重建会清掉用户用 hdc 推进来的自定义 yaml（文档承诺保留）。schema_list 的
 * 补登记由 `registerAllBuiltins` 幂等完成。
 */
function healSchemeFiles(context: common.Context, sharedDir: string): number {
  const rm = context.resourceManager;
  let healed: number = 0;
  for (const id of BUILTIN_SCHEMA_IDS) {
    const name: string = `${id}.schema.yaml`;
    const target: string = `${sharedDir}/${name}`;
    let ok: boolean = false;
    try {
      ok = fs.statSync(target).size > 0;
    } catch (e) {
      ok = false;
    }
    if (ok) {
      continue;
    }
    try {
      const content: Uint8Array = rm.getRawFileContentSync(`rime/${name}`);
      ensureDir(sharedDir);
      const file = fs.openSync(target, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, content.buffer);
      fs.closeSync(file);
      healed++;
      hilog.warn(DOMAIN, TAG, 'self-heal: restored packaged %{public}s', name);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'self-heal %{public}s failed: %{public}s', name, (e as BusinessError).message);
    }
  }
  return healed;
}

export function prepareRimeData(context: common.Context): string {
  // 必须走 rimeFilesRoot：扩展与 UIAbility 的 context.filesDir 不是同一份
  // （真机 2026-12-10：前者 .../haps/entry/files，后者 .../base/files），
  // rime-shared / rime-user 一旦按各自 filesDir 派生就是两份账。
  const sharedDir = rimeSharedDir(context);
  const stamp = `${sharedDir}/.data-version`;
  // 版本取自 MANIFEST.json 的数据指纹：数据一变就重建沙箱数据目录，不用手改常量
  const version: string = packagedDataVersion(context);
  ensureDir(sharedDir);

  let current = '';
  try {
    if (fs.accessSync(stamp)) {
      current = fs.readTextSync(stamp);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read stamp failed: %{public}s', (e as BusinessError).message);
  }
  if (current === version) {
    // 版本号相同也做一次廉价自检（3 次 statSync + 读一次 default.custom.yaml）：
    // 上次铺盘可能被中断（存储不足/进程被杀），留下"版本号是新的、文件却少一个"的状态
    const healed: number = healSchemeFiles(context, sharedDir);
    const added: number = registerAllBuiltins(context);
    if (healed > 0 || added > 0) {
      hilog.info(DOMAIN, TAG, 'startup self-heal files=%{public}d schema_list=%{public}d', healed, added);
    }
    return sharedDir;
  }

  // 版本变化时重建随包数据目录。**只删上次铺进去的那批文件**（记在 .data-files 清单里），
  // 不整目录 removeTree：用户用 hdc 直接推进 rime-shared 的自定义文件、或者老版本导入物
  // 还留在这里时，整目录删除会连人带数据一起清掉（导入物现在落 rime-user，但历史遗留的
  // 老导入仍在 shared 里，用户还看得见它们）。
  //
  // 没有任何清单（本版第一次铺盘/老版本升级上来）：此时无法分辨"随包文件"和"用户文件"，
  // 退回整目录重建一次做迁移，之后每次都是按清单精确清理，不再碰清单外的文件。
  const listPath = `${sharedDir}/.data-files`;
  let previous: string[] = [];
  try {
    if (fs.accessSync(listPath)) {
      previous = fs.readTextSync(listPath).split('\n').filter((s: string) => s.trim().length > 0);
    }
  } catch (e) {
    previous = [];
  }
  try {
    if (previous.length === 0) {
      removeTree(sharedDir);
      hilog.info(DOMAIN, TAG, 'rebuilt shared dir for data version %{public}s (migration, no file list)',
        version);
    } else {
      let removed = 0;
      for (const name of previous) {
        try {
          if (fs.accessSync(`${sharedDir}/${name}`)) {
            fs.unlinkSync(`${sharedDir}/${name}`);
            removed++;
          }
        } catch (e) {
          // 单文件删不掉不影响重铺：下一步会覆盖同名文件
        }
      }
      hilog.info(DOMAIN, TAG, 'stale files removed=%{public}d for data version %{public}s', removed, version);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'clean shared dir failed: %{public}s', (e as BusinessError).message);
  }
  ensureDir(sharedDir);

  const started: number = Date.now();
  const rm = context.resourceManager;
  for (const name of rimeFiles(context)) {
    const target = `${sharedDir}/${name}`;
    const slash = name.lastIndexOf('/');
    if (slash > 0) {
      ensureDir(`${sharedDir}/${name.substring(0, slash)}`);
    }
    try {
      const content = rm.getRawFileContentSync(`rime/${name}`);
      const file = fs.openSync(target, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, content.buffer);
      fs.closeSync(file);
      hilog.info(DOMAIN, TAG, 'copied %{public}s (%{public}d bytes)', name, content.byteLength);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'copy %{public}s failed: %{public}s', name, (e as BusinessError).message);
    }
  }

  // 铺盘结果必须逐条确认：任何一个清单文件没落地，librime 都会报 missing input schema 并中断整次部署
  const missing: string[] = [];
  for (const name of rimeFiles(context)) {
    try {
      if (fs.statSync(`${sharedDir}/${name}`).size <= 0) {
        missing.push(name);
      }
    } catch (e) {
      missing.push(name);
    }
  }
  try {
    hilog.info(DOMAIN, TAG, 'stage=yaml-copy ms=%{public}d files=%{public}d missing=%{public}d',
      Date.now() - started, rimeFiles(context).length, missing.length);
    hilog.info(DOMAIN, TAG, 'shared files=%{public}d', fs.listFileSync(sharedDir).length);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'list shared failed');
  }
  seedErrors = missing;
  if (missing.length > 0) {
    // 老版本这里是抛错，结果一次拷贝失败就把引擎彻底挡在门外（表现为打字没有任何候选）。
    // 现在改成"记下来继续跑"：librime 缺方案会自己报 missing input schema，比静默失败好查。
    hilog.error(DOMAIN, TAG, 'seed incomplete, missing %{public}d: %{public}s',
      missing.length, missing.join(','));
  }

  // 重铺只动 rime-shared；用户目录的 default.custom.yaml 与导入方案都还在。
  // 仍补登记一次：用户可能删了 schema_list 里的条目，或数据是从老版本（登记在 shared）来的。
  try {
    const restored: number = restoreImportedSchemas(context);
    if (restored > 0) {
      hilog.info(DOMAIN, TAG, 'restored %{public}d imported schema(s) after rebuild', restored);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'restore imported schemas failed: %{public}s', (e as BusinessError).message);
  }

  // 内置方案也补登记一次（幂等）：用户自己写的 default.custom.yaml 可能漏了内置方案，
  // 或者数据是从老版本升级来的（老版把 schema_list 写在随包的 shared 里）。
  try {
    const addedBuiltins: number = registerAllBuiltins(context);
    if (addedBuiltins > 0) {
      hilog.info(DOMAIN, TAG, 'registered %{public}d builtin scheme(s) after rebuild', addedBuiltins);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'register builtin schemas failed: %{public}s', (e as BusinessError).message);
  }

  // 记下这一版铺进去的文件清单：下次重铺只删这份清单里的文件（见上面的重建逻辑），
  // 清单外的用户文件（hdc 推的自定义、老版本导入遗留）一律保留。
  try {
    const lf = fs.openSync(listPath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(lf.fd, rimeFiles(context).join('\n'));
    fs.closeSync(lf);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'write data file list failed: %{public}s', (e as BusinessError).message);
  }

  const file = fs.openSync(stamp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  fs.writeSync(file.fd, version);
  fs.closeSync(file);

  // 方案数据变了就必须作废已编译产物，否则 librime 会继续用旧 table/prism（候选顺序、简繁都还是旧的）。
  const userBuild = `${rimeUserDir(context)}/build`;
  try {
    if (fs.accessSync(userBuild)) {
      removeTree(userBuild);
      hilog.info(DOMAIN, TAG, 'invalidated build dir %{public}s', userBuild);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'invalidate build dir failed: %{public}s', (e as BusinessError).message);
  }

  return sharedDir;
}
/** 用户数据目录（可写）：librime 放 user dict、编译产物与日志 */
export function prepareUserData(context: common.Context): string {
  const userDir = rimeUserDir(context);
  ensureDir(userDir);
  const mirrored: number = mirrorImportedSchemas(context, userDir);
  if (mirrored > 0) {
    hilog.info(DOMAIN, TAG, 'imported schemes mirrored into engine root: %{public}d file(s)', mirrored);
  }
  return userDir;
}

/**
 * 把「应用级 filesDir/rime-user」里用户导入的文件补进本进程引擎实际使用的 rime 用户目录。
 *
 * 为什么需要：2026-12-15 真机现场，设置页导入的 `double_pinyin_fuzhu.{schema,dict}.yaml`
 * 落在应用级 filesDir，扩展进程里的引擎却报 `userSchemaFiles=0`、方案被标 `builtin`，
 * 于是既不编译也不切换（`source=none`）。两边解析出的根如果不同，引擎永远看不到导入结果；
 * 这里做一次「缺什么补什么」的兜底，**只补用户自己放进来的方案/词典/配置**，不碰
 * build、`*.userdb`、`installation.yaml` 与部署戳，已有同名文件不覆盖。
 *
 * 返回拷贝的文件数（0 = 两边同一个根，或应用级根不可读）。
 */
/**
 * 把 srcUserDir 里某个方案的两个源文件（schema + dict）拷进 dstUserDir。
 * 用于「导入落在另一个候选根、引擎当前根看不到」的现场补救（2026-12-15）。
 * 返回实际拷贝的文件数；源文件不存在返回 0。
 */
export function mirrorSchemaFrom(srcUserDir: string, dstUserDir: string, id: string): number {
  if (srcUserDir.length === 0 || dstUserDir.length === 0 || id.length === 0) {
    return 0;
  }
  const files: string[] = [`${id}.schema.yaml`, `${id}.dict.yaml`];
  let copied: number = 0;
  for (let i = 0; i < files.length; i++) {
    const src: string = `${srcUserDir}/${files[i]}`;
    try {
      if (!fileExists(src)) {
        continue;
      }
      const dst: string = `${dstUserDir}/${files[i]}`;
      fs.copyFileSync(src, dst);
      copied += 1;
    } catch (e) {
      const err = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'mirrorSchemaFrom %{public}s failed: %{public}s', files[i],
        err !== undefined && err !== null ? String(err.code) : String(e));
    }
  }
  if (copied > 0) {
    hilog.info(DOMAIN, TAG, 'mirrorSchemaFrom: %{public}s copied %{public}d file(s) -> %{public}s', id, copied, dstUserDir);
  }
  return copied;
}
export function mirrorImportedSchemas(context: common.Context, userDir: string): number {
  let appDir: string = '';
  try {
    const app: common.ApplicationContext = context.getApplicationContext();
    if (app !== undefined && app !== null && app.filesDir !== undefined) {
      appDir = app.filesDir;
    }
  } catch (e) {
    appDir = '';
  }
  if (appDir.length === 0) {
    return 0;
  }
  const src: string = `${appDir}/rime-user`;
  if (src === userDir) {
    return 0; // 同一个根：无需镜像（绝大多数情况）
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(src);
  } catch (e) {
    return 0; // 应用级目录不存在（扩展进程只有模块级，或首次安装）
  }
  let copied: number = 0;
  for (const name of names) {
    if (name.length === 0 || name.indexOf('.') === 0 || name.startsWith('.')) {
      continue; // 隐藏文件/部署戳
    }
    if (name === 'build' || name === 'installation.yaml' || name.endsWith('.userdb')) {
      continue; // 引擎自己的产物与词库，不能跨根搬
    }
    const s: string = `${src}/${name}`;
    const d: string = `${userDir}/${name}`;
    try {
      if (fileExists(d)) {
        continue; // 引擎根已有同名：以它为准
      }
      if (fs.statSync(s).isDirectory()) {
        if (copyTree(s, d)) {
          copied += 1;
        }
      } else {
        fs.copyFileSync(s, d);
        copied += 1;
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'mirror import failed: %{public}s', (e as BusinessError).message);
    }
  }
  return copied;
}

/**
 * 定制入口：把用户放在 `<filesDir>/custom/` 下的 yaml / lua 覆盖到**用户目录 rime-user**。
 *
 * 用户在设备上通过 hdc 推文件即可定制：
 *   hdc file send my.custom.yaml /data/app/el2/100/base/org.hmrime.ime/haps/entry/files/custom/my.custom.yaml
 * 落点选 rime-user 而不是 rime-shared：用户目录优先（FallbackResourceResolver），
 * 这样定制文件不会被数据重铺覆盖，也能覆盖随包方案；`xxx.custom.yaml` 的 `patch:`
 * 照常叠加到 `xxx.yaml`，与 Rime 其它平台一致。default.custom.yaml 也走这里，
 * 但设置页/引擎自己写它时走 RimeConfigWriter 的合并式写入，两边都只改自己命中的键。
 *
 * 返回「定制文件的指纹」（名字+大小+时间），调用方把它并进部署指纹，
 * 只要用户改了定制文件，就会自动重新部署一次（复用 Rime 自己的部署逻辑）。
 */
export function prepareCustomData(context: common.Context): string {
  const customDir = `${rimeFilesRoot(context)}/custom`;
  ensureDir(customDir);
  const userDir = rimeUserDir(context);
  ensureDir(userDir);
  let names: string[] = [];
  try {
    names = fs.listFileSync(customDir);
  } catch (e) {
    return '';
  }
  const parts: string[] = [];
  for (const name of names) {
    if (!name.endsWith('.yaml')) {
      continue;
    }
    const src = `${customDir}/${name}`;
    const dst = `${userDir}/${name}`;
    try {
      const st = fs.statSync(src);
      fs.copyFileSync(src, dst);
      // 指纹要含内容：size+mtime 在同秒重写同长文件时会漏判 → 用户改了配置却不部署
      // （本机 hdc 推文件、脚本批量改、导入覆盖都可能落在同一秒）。sha256 不可用时退回 size。
      const hash: string = fileSha256(dst);
      parts.push(`${name}:${st.size}:${hash.length > 0 ? hash : 'm' + st.mtime}`);
      hilog.info(DOMAIN, TAG, 'custom override %{public}s (%{public}d bytes)', name, st.size);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'custom %{public}s failed: %{public}s', name, (e as BusinessError).message);
    }
  }
  // lua 脚本：custom/lua/*.lua -> rime-user/lua/*.lua（方案里 lua_filter@*name 要用；
  // librime-lua 的 package.path 里用户目录在 shared 之前）
  const luaSrc = `${customDir}/lua`;
  const luaDst = `${userDir}/lua`;
  try {
    if (fs.accessSync(luaSrc)) {
      ensureDir(luaDst);
      for (const name of fs.listFileSync(luaSrc)) {
        if (!name.endsWith('.lua')) {
          continue;
        }
        try {
          const st = fs.statSync(`${luaSrc}/${name}`);
          fs.copyFileSync(`${luaSrc}/${name}`, `${luaDst}/${name}`);
          const hash: string = fileSha256(`${luaDst}/${name}`);
          parts.push(`lua/${name}:${st.size}:${hash.length > 0 ? hash : 'm' + st.mtime}`);
          hilog.info(DOMAIN, TAG, 'custom lua %{public}s', name);
        } catch (e) {
          hilog.error(DOMAIN, TAG, 'custom lua %{public}s failed: %{public}s', name,
            (e as BusinessError).message);
        }
      }
    }
  } catch (e) {
    // 没有 custom/lua 目录是正常情况
  }
  return parts.join(',');
}