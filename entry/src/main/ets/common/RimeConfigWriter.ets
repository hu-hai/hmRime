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
import { sharedHome, sharedReadHome } from './SharedRoot';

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

/** 模块名：rime 数据统一落在模块级沙箱（`haps/entry/files`），两个进程才共享同一物理目录 */
const MODULE_NAME = 'entry';
/** 模块级沙箱统一完成标记：放在根目录下，存在即本进程不再做全量迁移 */
const UNIFIED_MARK = '.unified-module-root';
/** 每个进程只解析并迁移一次（上下文查询 + 目录遍历都不便宜） */
let rootCache: string = '';
let rootLevel: string = '';

/**
 * 全应用共享的 rime 家目录（所有 rime 数据都在这下面）。
 *
 * **共享沙箱优先**：data-group-id 可用且本进程可写时，整根切到 `getGroupDir()` 返回的组
 * 目录（`<group>/rime-user`、`<group>/rime-shared`、`<group>/custom`、`<group>/skin.txt`…），
 * 这样主入口与输入法扩展读到的是同一份物理数据；不可写（基础模式下扩展只读）或没有 id
 * 时退回本进程私有根（`privateRimeFilesRoot`），即改造前的落点。
 *
 * `forRead = true` 时改用「只要拿到组目录就用」的只读根（不要求可写）：基础模式下扩展
 * 对组目录只读，写不动，但**皮肤/配色的读**必须看见主入口写的那份，否则就是
 * 「设置页 7 套、面板 names=0」那个老症。读写分叉只在只读沙箱里出现；可写时两者同一路径。
 *
 * 覆盖只在最外层做一次——`rimeUserDir`/`rimeSharedDir`/`Skin`/`Settings`/`EngineData`
 * 全部由它派生，所以「切根」是成套的，不会出现 user 在共享、shared 在私有这种半切。
 */
export function rimeFilesRoot(context: common.Context | undefined, forRead: boolean = false): string {
  const group: string = forRead ? sharedReadHome() : sharedHome();
  if (group.length > 0) {
    return group;
  }
  return privateRimeFilesRoot(context);
}

/**
 * 本进程私有沙箱的 rime 家目录（共享沙箱不可用时的落点，也是迁移的源）。
 *
 * 2026-12-15 真机取证推翻了 2026-12-10 的结论：`/data/storage/el2/base/files`
 * 在两个进程里**落到不同的物理目录**——App 侧只有设置页导入的 yaml，
 * 扩展侧只有 build/userdb/installation.yaml；于是扩展 `statSync` 导入的
 * `double_pinyin_fuzhu.schema.yaml` 直接 `err:13900002`，自定义方案导入全坏，
 * 皮肤 YAML 也永远同步不到候选窗。
 *
 * 现在口径（用户拍板 A 方案）：一律解析到**模块级目录** `haps/entry/files`。
 * 它按 module 而不是按 ability 分配，同一 module 的 UIAbility 与扩展 ability
 * 映射到同一个物理目录，这是唯一能让两个进程真正共享一份 rime-user/rime-shared 的落点。
 *
 * 解析顺序：`context.createModuleContext('entry').filesDir`（模块级）
 *   → `context.filesDir`（扩展进程里本来就是模块级；App 进程里是 app 级）
 *   → `getApplicationContext().filesDir`（最后兜底）。
 * 每一级都先探写权限（2026-12-11 扩展写 app 级根被沙箱 SIGSYS 直接杀过），
 * 不可写就降级到下一级并打日志说明实际落到哪一级。
 *
 * `context` 允许 undefined：引擎 `ensureReady()` 之前 `this.ctx` 还没有值，此时若本进程
 * 已经解析过根（`rootCache`）就直接复用，否则返回空串——调用方都按「未就绪」处理
 * （各自的 fs 访问都有 try/catch，不会因为空路径崩），拿到 Context 后第一次调用即落缓存。
 */
export function privateRimeFilesRoot(context: common.Context | undefined): string {
  if (rootCache.length > 0) {
    return rootCache;
  }
  if (context === undefined) {
    return '';
  }
  const moduleDir: string = moduleFilesDir(context);
  const appDir: string = appFilesDir(context);
  const ctxDir: string = ctxFilesDir(context);
  // 顺序即优先级：模块级 > 本进程 filesDir > 应用级
  const cands: string[] = [moduleDir, ctxDir, appDir];
  const levels: string[] = ['module', 'context', 'app'];
  let root: string = '';
  let level: string = '';
  for (let i = 0; i < cands.length; i++) {
    const c: string = cands[i];
    if (c.length === 0) {
      continue;
    }
    if (writable(c)) {
      root = c;
      level = levels[i];
      break;
    }
    hilog.warn(DOMAIN, TAG, 'rime root candidate not writable: %{public}s level=%{public}s', c, levels[i]);
  }
  if (root.length === 0) {
    root = moduleDir.length > 0 ? moduleDir : (ctxDir.length > 0 ? ctxDir : appDir);
    level = 'fallback';
  }
  if (root.length === 0) {
    // 连 filesDir 都读不到：返回空串，调用方各自会退化成相对路径并报错，但不会崩溃
    return '';
  }
  rootCache = root;
  rootLevel = level;
  // 2026-12-15（lead 要求）：这一行是「不需要引擎 init 也能看到」的取证行——两个进程首次解析根时必打，
  // 且必须是一行 W 级：落在哪一级、三个候选根的绝对路径、这个进程能不能写、目录前 5 项、是否落到模块级。
  hilog.warn(DOMAIN, TAG,
    'rime root: %{public}s level=%{public}s module=%{public}s ctx=%{public}s app=%{public}s rw=%{public}s entries=%{public}s same=%{public}s',
    root, level, moduleDir, ctxDir, appDir, probeWrite(root), firstEntries(root),
    root.length > 0 && moduleDir.length > 0 && root === moduleDir ? 'true' : 'false');
  // 迁移必须在任何 rimeUserDir/rimeSharedDir 被使用之前跑：先把本进程历史上的根并进来
  unifySandbox(root, legacyRoots(context, root));
  return root;
}

/** 本进程历史上可能用过的其它根（迁移来源）；新根本身不算 */
function legacyRoots(context: common.Context, chosen: string): string[] {
  const out: string[] = [];
  const push = (d: string): void => {
    if (d.length > 0 && d !== chosen && out.indexOf(d) < 0) {
      out.push(d);
    }
  };
  push(appFilesDir(context));
  push(ctxFilesDir(context));
  push(moduleFilesDir(context));
  return out;
}

function ctxFilesDir(context: common.Context): string {
  try {
    const d: string = context.filesDir;
    return d !== undefined && d !== null ? d : '';
  } catch (e) {
    return '';
  }
}

function appFilesDir(context: common.Context): string {
  try {
    const app: common.ApplicationContext = context.getApplicationContext();
    if (app !== undefined && app !== null && app.filesDir !== undefined && app.filesDir.length > 0) {
      return app.filesDir;
    }
  } catch (e) {
    // ignore：拿不到应用级上下文时由上一层降级
  }
  return '';
}

/** 模块级 filesDir：`Context.createModuleContext('entry')`（API 12+ 推荐用法） */
function moduleFilesDir(context: common.Context): string {
  try {
    const mod: common.Context = context.createModuleContext(MODULE_NAME);
    if (mod !== undefined && mod !== null && mod.filesDir !== undefined && mod.filesDir.length > 0) {
      return mod.filesDir;
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'createModuleContext(%{public}s) failed: %{public}s', MODULE_NAME, String(e));
  }
  return '';
}

/** 迁移标记：写完标记后本进程不再全量比对，后续只靠「缺什么补什么」 */
function sandboxUnified(root: string): boolean {
  try {
    return fs.accessSync(`${root}/${UNIFIED_MARK}`);
  } catch (e) {
    return false;
  }
}

/**
 * 目录是否能**写**（不是能不能读）：扩展进程里某些根存在但只读，
 * 读探针会全部通过，所以这里真的建一个临时文件再删掉。
 */
function writable(root: string): boolean {
  const probe: string = `${root}/.write-probe`;
  try {
    ensureDir(root);
    const f: fs.File = fs.openSync(probe, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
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

/** 目录前若干项（用于取证行；列不了就明确写 unreadable） */
function firstEntries(dir: string): string {
  try {
    const names: string[] = fs.listFileSync(dir).sort().slice(0, 5);
    return names.length > 0 ? names.join(',') : '-';
  } catch (e) {
    return 'unreadable';
  }
}

/**
 * 写探针：在 root 里真写一个文件再读回，返回 `ok` 或 `fail:<code>`。
 * 真机取证要求「同一行里能看出这个进程能不能写这个根」，所以这里不返回 boolean，
 * 文件名带时间戳且写完即删，避免残留和并发互踩。
 */
function probeWrite(root: string): string {
  if (root.length === 0) {
    return 'fail:nopath';
  }
  const probePath: string = `${root}/.write-probe-${Date.now()}`;
  try {
    const f: fs.File = fs.openSync(probePath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(f.fd, 'ok');
    fs.closeSync(f);
    const back: string = fs.readTextSync(probePath);
    let out: string = back === 'ok' ? 'ok' : `bad:${back}`;
    try {
      fs.unlinkSync(probePath);
    } catch (e) {
      out = out + ',unlink-fail';
    }
    return out;
  } catch (e) {
    const err = e as BusinessError;
    const code: string = err !== undefined && err !== null ? String(err.code) : String(e);
    try {
      fs.unlinkSync(probePath);
    } catch (e2) {
      // 清不掉不影响判定
    }
    return `fail:${code}`;
  }
}

/** 一次合并的统计（日志只打汇总 + 前几个被跳过的新文件，避免刷屏） */
class MergeStat {
  files: number = 0;
  bytes: number = 0;
  keptNewer: number = 0;
  keptNames: string[] = [];
}

/**
 * 一次性把本进程历史上用过的根合并进新的模块级根。
 *
 * 规则（用户拍板 A 方案时明确）：
 *  - **只复制、不删除**：旧根原样留作备份，出错可以人工找回；
 *  - 目标不存在 → 复制；两边都有 → **保留 mtime 较新的那份**（用户词库整份留较新的），
 *    被跳过时打 `unifySandbox keep-newer <name>`（只打前 5 个，其余只计数）；
 *  - 完成后在新根写 `.unified-module-root`（含时间与来源根），本进程不再重复全量比对。
 */
function unifySandbox(root: string, legacy: string[]): void {
  if (sandboxUnified(root)) {
    return;
  }
  const stat: MergeStat = new MergeStat();
  try {
    ensureDir(root);
    for (const src of legacy) {
      // rime-shared 是随包数据投影（dataVersion 变了会重建），按同一规则合并即可
      mergeCopyTree(`${src}/rime-shared`, `${root}/rime-shared`, stat);
      mergeCopyTree(`${src}/rime-user`, `${root}/rime-user`, stat);
      mergeCopyTree(`${src}/custom`, `${root}/custom`, stat);
    }
    writeUnifiedMark(root, legacy);
    hilog.info(DOMAIN, TAG,
      'unifySandbox migrated into %{public}s files=%{public}d bytes=%{public}d kept-newer=%{public}d from=%{public}s',
      root, stat.files, stat.bytes, stat.keptNewer, legacy.join(','));
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'unifySandbox failed root=%{public}s err=%{public}s', root, (e as Error).message);
  }
}

function writeUnifiedMark(root: string, legacy: string[]): void {
  try {
    const f: fs.File = fs.openSync(`${root}/${UNIFIED_MARK}`,
      fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    fs.writeSync(f.fd, `time=${Date.now()} from=${legacy.join(',')}`);
    fs.closeSync(f);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'write %{public}s failed: %{public}s', UNIFIED_MARK, String(e));
  }
}

/** 递归复制合并：缺的补上、较新的覆盖、只复制不删除 */
function mergeCopyTree(src: string, dst: string, stat: MergeStat): void {
  let names: string[] = [];
  try {
    names = fs.listFileSync(src);
  } catch (e) {
    return; // 源不存在或列不了：没有可迁移的东西
  }
  ensureDir(dst);
  for (const n of names) {
    if (n.indexOf(UNIFIED_MARK) >= 0) {
      continue;
    }
    const s: string = `${src}/${n}`;
    const d: string = `${dst}/${n}`;
    let sMtime: number = 0;
    let sSize: number = 0;
    let isDir: boolean = false;
    try {
      const st: fs.Stat = fs.statSync(s);
      isDir = st.isDirectory();
      sMtime = st.mtime;
      sSize = st.size;
    } catch (e) {
      continue;
    }
    if (isDir) {
      mergeCopyTree(s, d, stat);
      continue;
    }
    let dMtime: number = -1;
    try {
      const dt: fs.Stat = fs.statSync(d);
      if (dt.isDirectory()) {
        continue;
      }
      dMtime = dt.mtime;
    } catch (e) {
      dMtime = -1;
    }
    if (dMtime >= sMtime) {
      stat.keptNewer += 1;
      if (stat.keptNames.length < 5) {
        stat.keptNames.push(n);
        hilog.info(DOMAIN, TAG, 'unifySandbox keep-newer %{public}s', n);
      }
      continue;
    }
    try {
      fs.copyFileSync(s, d);
      stat.files += 1;
      stat.bytes += sSize;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'unifySandbox copy failed: %{public}s', n);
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

/** 一行说清「本进程的 rime 根 + 模块级/app 级候选根的实际内容」，供 init 与导入时打日志 */
export function rimeRootDiagnostics(context: common.Context): string {
  const chosen: string = rimeFilesRoot(context);
  const moduleDir: string = moduleFilesDir(context);
  const appDir: string = appFilesDir(context);
  const ctxDir: string = ctxFilesDir(context);
  const same: string = chosen.length > 0 && moduleDir.length > 0 && chosen === moduleDir ? 'true' : 'false';
  // 写探针 + 目录项：与 rime root 首次解析行共用同一套实现，两处口径不会漂
  const rw: string = probeWrite(chosen);
  const entries: string = firstEntries(chosen);
  return `rime diag root=${chosen} level=${rootLevel} module-same=${same} rw=${rw} entries=${entries} | module=${moduleDir} | ctx=${ctxDir} | app=${appDir}`;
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

/** 用户目录（librime user_data_dir）：设置文件与用户补丁的落点；`forRead` 见 rimeFilesRoot */
export function rimeUserDir(context: common.Context, forRead: boolean = false): string {
  return `${rimeFilesRoot(context, forRead)}/rime-user`;
}

/** 随包数据目录（librime shared_data_dir） */
export function rimeSharedDir(context: common.Context): string {
  return `${rimeFilesRoot(context)}/rime-shared`;
}

/** 本进程**私有**用户目录：共享沙箱不可写时引擎的落点，也是迁移源（不受共享覆盖影响）。
 *  `context` 可为 undefined（见 privateRimeFilesRoot）：拿不到私有根时返回空串，不拼出 `/rime-user`。 */
export function privateRimeUserDir(context: common.Context | undefined): string {
  const root: string = privateRimeFilesRoot(context);
  return root.length > 0 ? `${root}/rime-user` : '';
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