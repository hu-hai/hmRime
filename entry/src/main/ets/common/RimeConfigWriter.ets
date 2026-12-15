/**
 * Rime 配置写入器 —— 全应用唯一改 `default.custom.yaml` 的地方。
 *
 * 为什么要有这个文件：`default.custom.yaml` 现在是**用户目录里的官方补丁文件**
 * （CustomizationGuide.md：「在用戶目錄建立文檔 default.custom.yaml」），
 * 它同时被三方读：librime 部署期读、设置页读我们的私有键、用户自己手改。
 * 之前设置页「整份重写」、`registerSchemas` 从 `patch:` 起「整段重写」、
 * `writePageSizePatch` 正则替换，三处各写各的，用户写在里面的注释/其它补丁会被冲掉，
 * 而且任何一次写到一半被杀就留下半截 yaml —— librime 会整份丢弃这个文件，
 * 于是「候选数、schema_list、模糊音」一起静默失效。
 *
 * 这里统一成：
 *  1. **合并式写入**：只替换命中键的段落，其余行（含 # 注释、别的补丁、schema_list）原样保留；
 *  2. **不重复 `patch:`**（wiki 明确警告：同一份文件里不可重复写 patch: 这一行）；
 *  3. **tmp → rename 原子替换**：要么旧内容、要么新内容，不会是半截。
 *
 * 解析只覆盖我们需要的子集：顶层 `patch:` + 两空格缩进的 `key:` 块（值可多级嵌套）。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/ConfigWriter';

/** 官方补丁文件名：librime 只认 `<被加载配置名>.custom.yaml` 这种命名 */
export const DEFAULT_CUSTOM = 'default.custom.yaml';

/**
 * 每页候选数上限（1–9）：既是设置项 `hmrime/candidate_limit` 的合法范围上界，
 * 也是 `menu/page_size` 的上限（官方 luna_pinyin 默认 9，librime 菜单最多 9 条）。
 *
 * 为什么不再固定 9：翻页现在直接走引擎的 page_next/page_prev，引擎「页」必须等于
 * 用户看到的「页」，否则设置 5 时引擎一页 9 条、翻页会整页跳并漏掉 6–9 号候选。
 * 于是 `menu/page_size` 跟随 candidateLimit 一起部署（改候选数会触发一次重部署）。
 * 这里是叶子模块的常量，Settings/RimeEngine 共用，避免循环依赖。
 */
export const MAX_PAGE_SIZE = 9;

/**
 * 默认登记进 schema_list 的内置方案（随包、首装即部署）。
 *
 * double_pinyin_fuzhu **故意不在列**：它的 98MB 表要现场编译约 15s，首装不该替所有人
 * 付这笔钱；用户第一次选中时由 RimeEngine.scheduleLazySchemaDeploy → ensureSchemaListed
 * 懒登记，源文件仍随包。
 *
 * 单点定义在这里（叶子模块，无循环依赖）：SchemeImport / Settings / RimeEngine 共用。
 * 「登记项」= librime 每次部署都必须编出来的方案，缺产物就是真异常；
 * 不在列里的随包方案 = 懒待编译，缺产物属于预期，部署判定要跳过。
 */
export const BUILTIN_SCHEMA_IDS: string[] = ['luna_pinyin', 'double_pinyin'];

/** 沙箱统一完成标记：放在共享根目录下，存在即不再迁移 */
const UNIFIED_MARK = '.sandbox-unified';
/** 每个进程只解析并迁移一次（getApplicationContext + 目录遍历都不便宜） */
let rootCache: string = '';

/**
 * 全应用共享的数据根目录（所有 rime 数据都在这下面）。
 *
 * 为什么不能直接用 `context.filesDir`：真机 2026-12-10 实测，
 * 扩展进程（InputMethodExtensionAbility）的 `context.filesDir` 是
 * `/data/storage/el2/base/haps/entry/files`，而 `getApplicationContext().filesDir`
 * 是 `/data/storage/el2/base/files` —— 差一层 `haps/entry`。于是设置页与扩展各写一份：
 * 扩展那份有 build/userdb（活），另一份只有 default.custom.yaml 草稿（死），
 * 用户改候选数永远只改到死的那份，表现为「设置 7/8/9 实际永远 6」。
 *
 * 应用级目录是整个应用（含扩展）共享的物理目录，所以统一以它为根；拿不到应用级
 * 上下文时退回模块级（老行为，至少不会把路径写坏）。首次解析时顺带做一次性迁移，
 * 以**原地那份为准**：新根缺什么补什么、两边都有时取 mtime 新的，用户词库整份搬。
 */
export function rimeFilesRoot(context: common.Context): string {
  if (rootCache.length > 0) {
    return rootCache;
  }
  let root: string = '';
  let moduleDir: string = '';
  try {
    moduleDir = context.filesDir;
  } catch (e) {
    moduleDir = '';
  }
  try {
    const app: common.ApplicationContext = context.getApplicationContext();
    if (app !== undefined && app !== null && app.filesDir !== undefined && app.filesDir.length > 0) {
      root = app.filesDir;
    }
  } catch (e) {
    root = '';
  }
  if (root.length === 0) {
    root = moduleDir;
  }
  if (root.length === 0) {
    // 连 filesDir 都读不到：返回空串，调用方各自会退化成相对路径并报错，但不会崩溃
    return '';
  }
  // 应用级根对扩展进程可能**只读**：鸿蒙把扩展关在自己的 storage 域里，
  // 首次部署要在这里 mkdir/open O_CREAT，真机 2026-12-11 实测会被沙箱直接
  // SIGSYS 杀掉（日志里是 `DFX_SignalHandler signo(31) Cpp Crash`，没有任何
  // ArkTS 异常），于是「首装 → 部署 → 输入法进程消失 → 打字没面板」。
  // 所以统一之前先探一次写权限：写不进去就退回本进程的 moduleDir（老行为，
  // 至少部署能跑完；跨进程共享设置由设置事件补齐）。
  if (moduleDir.length > 0 && root !== moduleDir) {
    if (writable(root)) {
      unifySandbox(root, moduleDir);
    } else {
      hilog.warn(DOMAIN, TAG, 'app filesDir not writable here, fall back to module dir');
      root = moduleDir;
    }
  }
  rootCache = root;
  return root;
}

/** 迁移标记：一个进程迁过之后，其它进程再调也只会走 mergeTree 的「缺什么补什么」 */
function sandboxUnified(root: string): boolean {
  try {
    return fs.accessSync(`${root}/${UNIFIED_MARK}`);
  } catch (e) {
    return false;
  }
}

/**
 * 目录是否能**写**（不是能不能读）：扩展进程里应用级根存在但只读，
 * 读探针会全部通过，所以这里真的建一个临时文件再删掉。
 */
function writable(root: string): boolean {
  const probe: string = `${root}/.write-probe`;
  try {
    ensureDir(root);
    const f = fs.openSync(probe, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    fs.writeSync(f.fd, '1');
    fs.closeSync(f);
    fs.unlinkSync(probe);
    return true;
  } catch (e) {
    try {
      fs.unlinkSync(probe);
    } catch (e2) {
      // 删不掉也无所谓，下次启动还会覆盖
    }
    return false;
  }
}

/**
 * 一次性把模块级沙箱（扩展真正在用的那份）合并进共享根。
 *
 * 以旧目录为准而不是反向：旧目录里有 build、用户词库、学习词典，丢了就是用户数据事故；
 * 新根里可能只有设置页写下的 default.custom.yaml，按 mtime 规则自然留下较新的那份。
 * 目录整树用 rename（同一文件系统、原子且保留 inode，引擎即使还开着 fd 也不会读坏），
 * 搬不动再退回逐文件拷。
 */
function unifySandbox(root: string, legacy: string): void {
  if (sandboxUnified(root)) {
    return;
  }
  try {
    ensureDir(root);
    moveOrMerge(`${legacy}/rime-shared`, `${root}/rime-shared`);
    moveOrMerge(`${legacy}/rime-user`, `${root}/rime-user`);
    moveOrMerge(`${legacy}/custom`, `${root}/custom`);
    // 根目录散文件（老设置、导出目录等）不整体搬，避免把无关的临时文件带进来
    try {
      const f = fs.openSync(`${root}/${UNIFIED_MARK}`,
        fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, String(Date.now()));
      fs.closeSync(f);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'write unified mark failed');
    }
    hilog.info(DOMAIN, TAG, 'sandbox unified root=%{public}s from=%{public}s', root, legacy);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'sandbox unify failed: %{public}s', (e as Error).message);
  }
}

/** 目标不存在就整树 rename；存在则逐文件合并 */
function moveOrMerge(src: string, dst: string): void {
  let srcExists: boolean = false;
  try {
    srcExists = fs.accessSync(src);
  } catch (e) {
    srcExists = false;
  }
  if (!srcExists) {
    return;
  }
  let dstExists: boolean = false;
  try {
    dstExists = fs.accessSync(dst);
  } catch (e) {
    dstExists = false;
  }
  if (!dstExists) {
    try {
      fs.renameSync(src, dst);
      return;
    } catch (e) {
      // 跨设备/权限：退回拷
    }
  }
  mergeTree(src, dst);
}

/** 递归合并：缺的补上，两边都有时以 mtime 新的为准（*.userdb 也是这样整份保留较新那份） */
function mergeTree(src: string, dst: string): void {
  let names: string[] = [];
  try {
    names = fs.listFileSync(src);
  } catch (e) {
    return;
  }
  ensureDir(dst);
  for (const n of names) {
    const s: string = `${src}/${n}`;
    const d: string = `${dst}/${n}`;
    let isDir: boolean = false;
    let sMtime: number = 0;
    try {
      const st = fs.statSync(s);
      isDir = st.isDirectory();
      sMtime = st.mtime;
    } catch (e) {
      continue;
    }
    if (isDir) {
      mergeTree(s, d);
      continue;
    }
    let dMtime: number = -1;
    try {
      const dt = fs.statSync(d);
      if (dt.isDirectory()) {
        continue;
      }
      dMtime = dt.mtime;
    } catch (e) {
      dMtime = -1;
    }
    if (dMtime >= sMtime) {
      continue;
    }
    try {
      fs.copyFileSync(s, d);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'merge copy failed: %{public}s', n);
    }
  }
}

/**
 * 沙箱根诊断（只打日志，不改行为）：把「本进程实际选的根」与两个候选根
 * （应用级 filesDir / 模块级 filesDir）各自有没有用户目录、几个方案源、有没有 build
 * 一次打全。
 *
 * 为什么需要它：2026-12-15 真机现场出现「导入的 double_pinyin_fuzhu 落在应用级
 * filesDir，引擎却报 userSchemaFiles=0、方案被标 builtin」。只能靠这行区分两种成因：
 * ① 两个进程选了不同的根（本进程 app-level=false）；② 同一个根但文件不可见
 * （app-level=true 而 app[...schemas=N>0]）。
 */
function dirProfile(dir: string): string {
  if (dir.length === 0) {
    return '-';
  }
  let schemas: number = -1;
  let build: string = 'n';
  let shared: string = 'n';
  try {
    const names: string[] = fs.listFileSync(`${dir}/rime-user`);
    schemas = names.filter((n: string) => n.endsWith('.schema.yaml')).length;
    build = names.indexOf('build') >= 0 ? 'y' : 'n';
  } catch (e) {
    schemas = -1; // -1 = 目录不存在或列不了
  }
  try {
    shared = fs.accessSync(`${dir}/rime-shared`) ? 'y' : 'n';
  } catch (e) {
    shared = 'n';
  }
  return `${dir}[schemas=${schemas} build=${build} shared=${shared}]`;
}

/** 一行说清「本进程的 rime 根 + 两个候选根的实际内容」，供 init 与导入时打日志 */
export function rimeRootDiagnostics(context: common.Context): string {
  const chosen: string = rimeFilesRoot(context);
  let appDir: string = '';
  let moduleDir: string = '';
  try {
    moduleDir = context.filesDir;
  } catch (e) {
    moduleDir = '';
  }
  try {
    const app: common.ApplicationContext = context.getApplicationContext();
    if (app !== undefined && app !== null && app.filesDir !== undefined) {
      appDir = app.filesDir;
    }
  } catch (e) {
    appDir = '';
  }
  const appLevel: string = chosen.length > 0 && chosen === appDir ? 'true' : 'false';
  return `rime root: ${chosen} app-level=${appLevel} | app=${dirProfile(appDir)} | module=${dirProfile(moduleDir)}`;
}

/**
 * 本进程可见的所有候选 rime 根（应用级在前、模块级在后、去重）。
 *
 * 为什么需要：真机 2026-12-15 发现同一 bundle 的两个进程对 `/data/storage/el2/base/files`
 * 的实际可见内容不一致 —— 设置页导入的 yaml 在扩展进程里 `accessSync` 就是 false，
 * 而 `ls` 物理目录又确实存在。要么是沙箱视图不同，要么是某个进程写到了模块级。
 * 所以「找导入文件」不能只认一个根，要按候选根依次找。
 */
export function rimeCandidateRoots(context: common.Context): string[] {
  const out: string[] = [];
  const push = (d: string): void => {
    if (d.length > 0 && out.indexOf(d) < 0) {
      out.push(d);
    }
  };
  try {
    const app: common.ApplicationContext = context.getApplicationContext();
    if (app !== undefined && app !== null && app.filesDir !== undefined) {
      push(app.filesDir);
    }
  } catch (e) {
    // ignore
  }
  try {
    push(context.filesDir);
  } catch (e) {
    // ignore
  }
  push(rimeFilesRoot(context));
  return out;
}

/**
 * 决定性探针：userDir 全路径 + 目标方案 yaml 的 stat.size + userDir 前若干项。
 * 一句话回答「文件在不在这个目录里」，不用再猜。
 */
export function userSchemaProbe(userDir: string, schemaId: string): string {
  let size: string = 'n/a';
  try {
    const st: fs.Stat = fs.statSync(`${userDir}/${schemaId}.schema.yaml`);
    size = String(st.size);
  } catch (e) {
    const err = e as BusinessError;
    size = `err:${err !== undefined && err !== null ? String(err.code) : 'unknown'}`;
  }
  let list: string = '-';
  try {
    const names: string[] = fs.listFileSync(userDir);
    list = names.slice(0, 10).join('|');
  } catch (e) {
    const err = e as BusinessError;
    list = `err:${err !== undefined && err !== null ? String(err.code) : 'unknown'}`;
  }
  return `probe userDir=${userDir} ${schemaId}.schema.yaml size=${size} entries=${list}`;
}

/** 用户目录（librime user_data_dir）：设置文件与用户补丁的落点 */
export function rimeUserDir(context: common.Context): string {
  return `${rimeFilesRoot(context)}/rime-user`;
}

/** 随包数据目录（librime shared_data_dir） */
export function rimeSharedDir(context: common.Context): string {
  return `${rimeFilesRoot(context)}/rime-shared`;
}

export function userDefaultCustomPath(context: common.Context): string {
  return `${rimeUserDir(context)}/${DEFAULT_CUSTOM}`;
}

export function sharedDefaultCustomPath(context: common.Context): string {
  return `${rimeSharedDir(context)}/${DEFAULT_CUSTOM}`;
}

export function ensureDir(path: string): void {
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
      // 已存在或创建失败（权限/并发）：交给后续写入报错
    }
  }
}

/**
 * 读文本文件，失败返回空串。
 *
 * 两条路径都要走：`fs.readTextSync` 只认本地文件路径，而文件选择器给的是
 * `file://docs/...` 这类 URI —— 对它 readTextSync 直接抛错，这就是"明明有内容却说
 * 文件是空的"的根因（2026-12-10 真机反馈）。URI 只能 open 后按 fd 分块读；
 * 且不能依赖 statSync 的 size（URI 的 stat 常返回 0），必须一直读到返回 0 为止。
 */
export function readTextOrEmpty(path: string): string {
  let text: string = '';
  try {
    text = fs.readTextSync(path);
  } catch (e) {
    text = '';
  }
  if (text.length === 0) {
    text = readByHandle(path);
  }
  // Windows 上拷来的 yaml 带 BOM 很常见；不剥掉的话首行 `patch:` 匹配不上，
  // 我们会在文件末尾再补一个 `patch:` —— 同一份文件两个 patch: 会被 librime 整份丢弃
  return text.length > 0 && text.charCodeAt(0) === 0xFEFF ? text.substring(1) : text;
}

const READ_CHUNK: number = 64 * 1024;

/** 按 fd 分块读到 EOF，兼容 picker 给的 URI（stat 大小不可信）。 */
function readByHandle(path: string): string {
  let opened: fs.File | undefined = undefined;
  try {
    opened = fs.openSync(path, fs.OpenMode.READ_ONLY);
    const chunks: Uint8Array[] = [];
    let total: number = 0;
    while (total < 16 * 1024 * 1024) {
      const buf: ArrayBuffer = new ArrayBuffer(READ_CHUNK);
      const n: number = fs.readSync(opened.fd, buf);
      if (n <= 0) {
        break;
      }
      chunks.push(new Uint8Array(buf.slice(0, n)));
      total += n;
    }
    if (chunks.length === 0) {
      return '';
    }
    const all: Uint8Array = new Uint8Array(total);
    let at: number = 0;
    for (const c of chunks) {
      all.set(c, at);
      at += c.length;
    }
    return util.TextDecoder.create('utf-8').decodeToString(all);
  } catch (e) {
    return '';
  } finally {
    if (opened !== undefined) {
      try {
        fs.closeSync(opened);
      } catch (e) {
        // 关闭失败不影响已读到的内容
      }
    }
  }
}

export function fileExists(path: string): boolean {
  try {
    fs.statSync(path);
    return true;
  } catch (e) {
    return false;
  }
}

/**
 * 去行尾注释：`page_size: 9  # 候选数` → `page_size: 9  `。
 * 引号里的 `#` 不算注释（`name: "a#b"`），单双引号各自跟踪。
 */
export function stripComment(line: string): string {
  let inS: boolean = false;
  let inD: boolean = false;
  for (let i = 0; i < line.length; i++) {
    const c: string = line.charAt(i);
    if (c === "'" && !inD) {
      inS = !inS;
    } else if (c === '"' && !inS) {
      inD = !inD;
    } else if (c === '#' && !inS && !inD) {
      return line.substring(0, i);
    }
  }
  return line;
}

/** 剥掉键/值两端的引号：`"menu/page_size"` → `menu/page_size` */
export function unquote(s: string): string {
  const t: string = s.trim();
  if (t.length >= 2) {
    const a: string = t.charAt(0);
    const b: string = t.charAt(t.length - 1);
    if ((a === '"' && b === '"') || (a === "'" && b === "'")) {
      return t.substring(1, t.length - 1);
    }
  }
  return t;
}

function indentOf(line: string): number {
  let n: number = 0;
  while (n < line.length && (line.charAt(n) === ' ' || line.charAt(n) === '\t')) {
    n += line.charAt(n) === '\t' ? 2 : 1;
  }
  return n;
}

/** patch: 下面的一组键（首行是键行，后续行是它的值/子键） */
export interface PatchBlock {
  key: string;
  lines: string[];
}

interface Sections {
  head: string[];
  body: string[];
  tail: string[];
  hasPatch: boolean;
}

/** 把文件切成「patch: 之前」「patch 内容」「patch 之后（顶层其它键）」三段 */
function splitSections(text: string): Sections {
  const lines: string[] = text.length > 0 ? text.split('\n') : [];
  let patchIdx: number = -1;
  for (let i = 0; i < lines.length; i++) {
    if (new RegExp('^patch:\\s*(#.*)?$').test(lines[i])) {
      patchIdx = i;
      break;
    }
  }
  if (patchIdx < 0) {
    // 没有 patch: —— 整份文件都当前缀，写的时候补一个 patch:
    const head: string[] = [];
    for (const l of lines) {
      if (l.trim().length > 0 || head.length > 0) {
        head.push(l);
      }
    }
    while (head.length > 0 && head[head.length - 1].trim().length === 0) {
      head.pop();
    }
    return { head: head, body: [], tail: [], hasPatch: false } as Sections;
  }
  const head: string[] = lines.slice(0, patchIdx);
  const body: string[] = [];
  let tail: string[] = [];
  for (let i = patchIdx + 1; i < lines.length; i++) {
    const line: string = lines[i];
    const trimmed: string = line.trim();
    // patch 段里再出现「顶格的非注释行」= 用户又写了顶层键：之后的内容原样保留在尾段
    if (trimmed.length > 0 && !trimmed.startsWith('#') && indentOf(line) === 0) {
      tail = lines.slice(i);
      break;
    }
    body.push(line);
  }
  return { head: head, body: body, tail: tail, hasPatch: true } as Sections;
}

/** 把 patch 内容按「两空格缩进的键」切块；缩进更深的行归上一块 */
function parseBlocks(body: string[]): PatchBlock[] {
  const blocks: PatchBlock[] = [];
  let childIndent: number = -1;
  for (const line of body) {
    const trimmed: string = line.trim();
    if (trimmed.length === 0 || trimmed.startsWith('#')) {
      if (blocks.length > 0) {
        blocks[blocks.length - 1].lines.push(line);
      }
      continue;
    }
    const ind: number = indentOf(line);
    if (childIndent < 0) {
      childIndent = ind;
    }
    // `- {schema: x}` 这类列表项不是新块（YAML 允许它与父键同缩进），必须归上一块
    const isListItem: boolean = trimmed.startsWith('-');
    const colon: number = trimmed.indexOf(':');
    const startsBlock: boolean = !isListItem && ind <= childIndent && colon > 0;
    if (startsBlock) {
      blocks.push({ key: unquote(trimmed.substring(0, colon)), lines: [line] } as PatchBlock);
      continue;
    }
    if (blocks.length === 0) {
      blocks.push({ key: '', lines: [line] } as PatchBlock);
    } else {
      blocks[blocks.length - 1].lines.push(line);
    }
  }
  return blocks;
}

/** 把三段 + 块列表拼回文本 */
function rebuild(sec: Sections, blocks: PatchBlock[]): string {
  const out: string[] = [];
  for (const l of sec.head) {
    out.push(l);
  }
  out.push('patch:');
  for (const b of blocks) {
    for (const l of b.lines) {
      out.push(l);
    }
  }
  let joined: string = out.join('\n').replace(/\n{3,}/g, '\n\n');
  joined = joined.replace(/\n+$/, '');
  if (sec.tail.length > 0) {
    joined = joined + '\n\n' + sec.tail.join('\n').replace(/\n+$/, '');
  }
  return joined + '\n';
}

/** 原子写：先写 .tmp 再 rename；失败时退回直接写（不打补丁的文件也不能丢） */
export function atomicWriteText(path: string, text: string): boolean {
  const slash: number = path.lastIndexOf('/');
  if (slash > 0) {
    ensureDir(path.substring(0, slash));
  }
  const tmp: string = `${path}.tmp`;
  try {
    const f = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
      // fsync 在个别实现/老设备上会抛（13900020 之类），不能因此让整次写入失败：
      // 内容已 write 完，掉电最坏是回到旧文件，原子性仍由 tmp→rename 保证
      try {
        fs.fsyncSync(f.fd);
      } catch (e3) {
        hilog.warn(DOMAIN, TAG, 'fsync skipped: %{public}s', String(e3));
      }
    } finally {
      fs.closeSync(f);
    }
    try {
      fs.renameSync(tmp, path);
    } catch (e) {
      // 个别实现不允许 rename 覆盖：先删目标再改名（窗口极小，且 tmp 内容完整）
      try {
        fs.unlinkSync(path);
      } catch (e2) {
        // 目标本来就不存在
      }
      fs.renameSync(tmp, path);
    }
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'atomic write %{public}s failed: %{public}s', path, String(e));
    try {
      fs.unlinkSync(tmp);
    } catch (e2) {
      // 没有 tmp 就算了
    }
    return false;
  }
}

/** 读一份 default.custom.yaml 的 patch 块（迁移用；文件不存在返回空表） */
export function readPatchBlocks(path: string): PatchBlock[] {
  const sec: Sections = splitSections(readTextOrEmpty(path));
  return parseBlocks(sec.body);
}

/** 合并：base 在前，over 里的同名键替换 base 的块，over 独有的追加在后 */
export function mergeBlocks(base: PatchBlock[], over: PatchBlock[]): PatchBlock[] {
  const out: PatchBlock[] = [];
  for (const b of base) {
    out.push({ key: b.key, lines: b.lines.slice() } as PatchBlock);
  }
  for (const o of over) {
    const i: number = out.findIndex((b: PatchBlock) => b.key === o.key);
    if (i >= 0) {
      out[i] = { key: o.key, lines: o.lines.slice() } as PatchBlock;
    } else {
      out.push({ key: o.key, lines: o.lines.slice() } as PatchBlock);
    }
  }
  return out;
}

/**
 * 把若干块写进指定文件的 `patch:` 下（同键替换、不同键追加），保留其余内容。
 *
 * @param header 文件不存在时写在最前面的注释行（可空）
 */
export function patchKeysAt(path: string, items: PatchBlock[], header?: string[]): boolean {
  const text: string = readTextOrEmpty(path);
  const sec: Sections = splitSections(text);
  const blocks: PatchBlock[] = parseBlocks(sec.body);
  for (const it of items) {
    const i: number = blocks.findIndex((b: PatchBlock) => b.key === it.key);
    if (i >= 0) {
      blocks[i] = { key: it.key, lines: it.lines.slice() } as PatchBlock;
    } else {
      blocks.push({ key: it.key, lines: it.lines.slice() } as PatchBlock);
    }
  }
  if (!sec.hasPatch && header !== undefined && header.length > 0) {
    sec.head = header.concat(sec.head);
  }
  const ok: boolean = atomicWriteText(path, rebuild(sec, blocks));
  if (ok) {
    hilog.info(DOMAIN, TAG, 'patched %{public}d key(s) -> %{public}s', items.length, path);
  }
  return ok;
}

/** 删掉某个键的块（模糊音撤回这类场景用） */
export function removeKeyAt(path: string, key: string): boolean {
  const text: string = readTextOrEmpty(path);
  if (text.length === 0) {
    return false;
  }
  const sec: Sections = splitSections(text);
  const blocks: PatchBlock[] = parseBlocks(sec.body).filter((b: PatchBlock) => b.key !== key);
  return atomicWriteText(path, rebuild(sec, blocks));
}

/** 改用户目录里的 default.custom.yaml（设置页/引擎的常规入口） */
export function patchUserDefault(context: common.Context, items: PatchBlock[], header?: string[]): boolean {
  return patchKeysAt(userDefaultCustomPath(context), items, header);
}