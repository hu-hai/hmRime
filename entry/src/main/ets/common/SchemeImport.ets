import { common } from '@kit.AbilityKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { zlib, BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { ALL_FUZZY_GROUPS, fuzzyGroupsOf, loadSettings, parseFuzzyGroups, saveSettings, RimeSettings } from './Settings';
import { BUILTIN_SCHEMA_IDS as REGISTERED_SCHEMA_IDS, DEFAULT_CUSTOM, PatchBlock, atomicWriteText, ensureDir,
  patchKeysAt, readPatchBlocks, readTextOrEmpty, rimeFilesRoot, rimeRootDiagnostics, rimeSharedDir, rimeUserDir,
  stripComment, unquote, userDefaultCustomPath } from './RimeConfigWriter';
import { SchemaSource, SchemaRecord, reconcileSchemas, readRegistry, forgetSchema } from './SchemaRegistry';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Scheme';

/** 方案条目：id + 显示名 + 来源 + 状态（内置/随包/导入统一用这一个结构） */
export interface SchemaEntry {
  id: string;
  label: string;
  source?: SchemaSource;
  /** 是否已登记进 schema_list */
  listed?: boolean;
  /** build/ 里是否已有编译产物 */
  built?: boolean;
  /** 依赖的 lua 脚本 */
  luaDeps?: string[];
  /** 依赖的语法模型（暂未启用） */
  gramDeps?: string[];
}

/**
 * 内置方案表（id + 显示名）——**唯一真源**。
 *
 * RimeEngine 的 `SCHEMAS` / `ENABLED_SCHEMAS` 从这张表派生，`scanSchemas` 也拿它兜底，
 * 三处不会再各写一份常量。历史坑：方案改名/加方案时，状态栏常量改了、
 * 设置页却按设备上的 schema_list 过滤，于是「状态栏 3 个、设置页 2 个」。
 *
 * 新增方案时这里改一行，同时确认 rawfile/rime 下有 `<id>.schema.yaml`、
 * default.custom.yaml 的 patch.schema_list 里有它（RimeEngine 的注释列了完整清单）。
 */
export const BUILTIN_SCHEMAS: SchemaEntry[] = [
  { id: 'luna_pinyin', label: '明月拼音' },
  { id: 'double_pinyin', label: '自然码双拼' }
];

// 默认登记进 schema_list 的内置方案（单点定义在 RimeConfigWriter，避免与 Settings 循环依赖）。
// 2026-12-15 起 double_pinyin_fuzhu **不再随包**（源表与词库移入 `dist/hmRime-aux-fuzhu.zip`，
// 由用户在设置页导入）：默认包只带明月拼音与自然码双拼，首装不为任何人付 98MB 表的编译钱。
// 懒登记/懒编译链路（scheduleLazySchemaDeploy → ensureSchemaListed）保留给「随包但默认不登记」的未来方案。
export const BUILTIN_SCHEMA_IDS: string[] = REGISTERED_SCHEMA_IDS;

/** 本次识别到、可应用的自定义词库（rime-user/*.dict.yaml） */
export interface ImportedDict {
  /** 相对 rime-user 的文件名 */
  file: string;
  /** 词库名（= 文件名去 .dict.yaml，且与头部 name 一致） */
  name: string;
  /** 正文词条数（导入统计用；列表页可为 0 = 未统计） */
  entries: number;
  /** 文件字节数（列表页用它显示大小，不读内容） */
  bytes: number;
  /** 落盘的绝对路径 */
  path: string;
}

/** 一次导入的结果，直接展示给用户 */
export interface ImportReport {
  ok: boolean;
  /** 拷贝进来的文件名 */
  imported: string[];
  /** 本次识别到的方案 */
  schemas: SchemaEntry[];
  /** 本次识别到、可应用的自定义词库 */
  dicts: ImportedDict[];
  /** 缺依赖：形如 "xxx.schema.yaml 缺 luna_pinyin.dict.yaml" */
  missing: string[];
  /** 与内置方案同名、因而不覆盖的 yaml（形如 "luna_pinyin.schema.yaml"） */
  conflicts: string[];
  /** 本次写进 rime-user/lua 的脚本/资源（相对 lua/ 的路径） */
  lua: string[];
  /** 给用户看的一句话结论 */
  message: string;
}

/** Rime 词库头部解析结果（name + 正文条数） */
export interface DictHeaderInfo {
  name: string;
  entries: number;
}

/**
 * 解析 Rime `*.dict.yaml`：头部（`...` 之前）取 `name:`，正文（`...` 之后）数有效词条。
 * 跳过空行与 `#` 注释；没有 `...` 时正文按 0 条处理（不是合法 Rime 词库）。
 */
export function parseDictText(text: string): DictHeaderInfo {
  const head: DictHeadParts = dictHeadParts(text);
  const lines: string[] = text.split('\n');
  let entries: number = 0;
  if (head.bodyStart >= 0) {
    for (let j = head.bodyStart; j < lines.length; j++) {
      const t: string = stripComment(lines[j].replace(/\r$/, '')).trim();
      if (t.length > 0) {
        entries++;
      }
    }
  }
  return { name: head.name, entries: entries } as DictHeaderInfo;
}

/**
 * 只解析头部（不数全文）：name + 「正文是否有至少一行」。
 *
 * 列表页/应用页只需要「name 对不对、有没有词条」，大词库全文 split 会卡 UI；
 * 这里的 entries 只表示 1=有正文 / 0=没有，真实条数用 parseDictText（导入时）。
 */
export function parseDictHeader(text: string): DictHeaderInfo {
  const head: DictHeadParts = dictHeadParts(text);
  if (head.bodyStart < 0) {
    return { name: head.name, entries: 0 } as DictHeaderInfo;
  }
  const lines: string[] = text.split('\n');
  for (let j = head.bodyStart; j < lines.length; j++) {
    const t: string = stripComment(lines[j].replace(/\r$/, '')).trim();
    if (t.length > 0) {
      return { name: head.name, entries: 1 } as DictHeaderInfo;
    }
  }
  return { name: head.name, entries: 0 } as DictHeaderInfo;
}

/** 头部扫描结果：name 与正文起始行号（-1 = 没有 `...`） */
interface DictHeadParts {
  name: string;
  bodyStart: number;
}

function dictHeadParts(text: string): DictHeadParts {
  const lines: string[] = text.split('\n');
  let name: string = '';
  for (let i = 0; i < lines.length; i++) {
    const t: string = stripComment(lines[i].replace(/\r$/, '')).trim();
    if (t === '...') {
      return { name: name, bodyStart: i + 1 } as DictHeadParts;
    }
    if (t.startsWith('name:')) {
      const v: string = unquote(t.substring('name:'.length).trim());
      if (v.length > 0) {
        name = v;
      }
    }
  }
  return { name: name, bodyStart: -1 } as DictHeadParts;
}

export function sharedDir(context: common.Context): string {
  return rimeSharedDir(context);
}

/**
 * 用户数据目录：`<filesDir>/rime-user`（= librime 的 userDataDir）。
 *
 * 外部导入的方案 yaml / 码表 / 配置一律落这里，**不再写 rime-shared**。原因：
 * rime-shared 是「随包数据的投影」，dataVersion 一变 EngineData 就整目录重建它
 * （EngineData.ets 的 prepareRimeData），用户导入的资产会被一起删掉。
 * rime-user 只由用户写，重铺不清。
 *
 * librime 侧也没问题：Service::CreateResourceResolver 是
 * FallbackResourceResolver{root=userDataDir, fallback=sharedDataDir}
 * （third_party/src/librime-1.18.0/src/rime/service.cc:169-172），
 * 所以 `*.schema.yaml`、`*.dict.yaml`、`*.custom.yaml` 在用户目录里都能被找到，
 * 而且是用户目录优先——这本来就是 rime「用户自装方案」的标准位置。
 */
export function userDir(context: common.Context): string {
  return rimeUserDir(context);
}

/**
 * 用户 lua 目录：`<filesDir>/rime-user/lua`（= librime 的 userDataDir/lua）。
 *
 * 为什么是 user 目录而不是 rime-shared：librime-lua 初始化时把 package.path 拼成
 *   <userDataDir>/lua/?.lua; <userDataDir>/lua/?/init.lua; <sharedDataDir>/lua/?.lua; ...
 * （third_party/src/librime-lua-master/src/modules.cc:56-63）
 * user 在前，所以用户导入的同名脚本会盖掉 rawfile 铺进 rime-shared/lua 的内置脚本，
 * 内置脚本也不会被我们的导入逻辑污染（清数据/redeploy 不受影响）。
 * 注意：这里的路径必须和 EngineData.prepareUserData() 的 `<filesDir>/rime-user` 保持一致。
 */
export function userLuaDir(context: common.Context): string {
  return `${userDir(context)}/lua`;
}

function readText(path: string): string {
  const stat = fs.statSync(path);
  const buf: ArrayBuffer = new ArrayBuffer(stat.size);
  const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
  try {
    fs.readSync(file.fd, buf);
  } finally {
    fs.closeSync(file);
  }
  return util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf));
}

function writeText(path: string, text: string): void {
  const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(file.fd, text);
    fs.fsyncSync(file.fd);
  } finally {
    fs.closeSync(file);
  }
}

function exists(path: string): boolean {
  try {
    fs.statSync(path);
    return true;
  } catch (e) {
    return false;
  }
}

/** 取 yaml 里第一个匹配的标量值（只做导入场景需要的轻量解析，不引 yaml 库） */
function scalar(text: string, key: string): string {
  const re = new RegExp(`(?:^|\\n)\\s*${key}:\\s*([^\\n#]+)`);
  const m = re.exec(text);
  if (m === null) {
    return '';
  }
  return m[1].trim().replace(/^['"]|['"]$/g, '');
}

/**
 * 会被 librime 真正部署的方案 id = default.yaml 的 schema_list，被 default.custom.yaml 的
 * patch 覆盖（librime 只编译启用列表里的方案）。
 *
 * 读的地方有两份，**用户目录优先**（与 librime 的 FallbackResourceResolver 一致）：
 * `rime-user/default.custom.yaml` 存在且写了 schema_list 就用它，否则退回随包
 * `rime-shared/default.custom.yaml`，再退回 `rime-shared/default.yaml`。
 *
 * 扫描磁盘时以它为准：rime-shared 里有 `stroke.schema.yaml` 这种「随包附带但没启用」的方案，
 * 也允许存在用户手工塞进去、没登记进 schema_list 的 yaml —— 这些列进设置页就是死按钮：
 * 点了只写设置，引擎侧 selectSchema 失败、候选还是原来那个。
 */
function deployedSchemaIds(context: common.Context): string[] {
  const shared: string = sharedDir(context);
  const user: string = userDefaultCustomPath(context);
  const ids: string[] = [];
  const collect = (text: string): void => {
    const re: RegExp = new RegExp('(?:-\\s*schema:\\s*|\\{schema:\\s*)([A-Za-z0-9_]+)', 'g');
    let m: RegExpExecArray | null = re.exec(text);
    while (m !== null) {
      if (ids.indexOf(m[1]) < 0) {
        ids.push(m[1]);
      }
      m = re.exec(text);
    }
  };
  // schema_list 段：从 `schema_list:` 起，到「缩进回到同级或更浅」的行为止（其余键不动）
  const readList = (text: string): string => {
    const lines: string[] = text.split('\n');
    const out: string[] = [];
    let base: number = -1;
    for (const line of lines) {
      const body: string = line.replace(/^[ \t]+/, '');
      const indent: number = line.length - body.length;
      if (base < 0) {
        if (body === 'schema_list:') {
          base = indent;
        }
        continue;
      }
      if (body.trim().length === 0) {
        continue;
      }
      if (indent <= base) {
        break;
      }
      out.push(line);
    }
    return out.join('\n');
  };
  for (const path of [user, `${shared}/${DEFAULT_CUSTOM}`]) {
    const text: string = readTextOrEmpty(path);
    if (text.length === 0) {
      continue;
    }
    collect(readList(text));
    if (ids.length > 0) {
      return ids; // 用户目录那份存在就遮蔽随包那份，与 librime 行为一致
    }
  }
  if (ids.length === 0) {
    try {
      collect(readText(`${shared}/default.yaml`));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'read default.yaml failed, list all schemas');
    }
  }
  return ids;
}

/**
 * 扫描用户目录（导入的方案）与随包目录（内置方案）里可用的方案；用户目录优先。
 *
 * 顺序与判据：
 *  1. 内置方案永远按 `BUILTIN_SCHEMAS` 列出（标签也取表里的）。**不再按 schema_list 过滤**：
 *     设置页必须和系统状态栏一致，而状态栏用的是常量表。设备上的
 *     `rime-shared/default.custom.yaml` 只要是旧版本残留（少登记一条），按清单过滤就会
 *     出现「状态栏 3 个、设置页 2 个」——fuzhu 在真机上就是这样丢的。缺 yaml 时
 *     `EngineData.prepareRimeData` 会按需补文件（自愈），所以列出来不会是死按钮。
 *  2. `rime-user/*.schema.yaml` 一律列出。导入时 `registerSchemas` 已经登记过；
 *     万一登记失败，扩展启动时 `restoreImportedSchemas` 还会补，部署也会把它编译进
 *     build/，所以同样不是死按钮。
 *  3. `rime-shared` 里没登记进 schema_list 的 yaml（如随包附带的 `stroke.schema.yaml`）
 *     继续不列：那是「随包但未启用」，选了引擎 `selectSchema` 会失败、候选还是原方案。
 */
/** 读方案记录；注册表为空、或随包名称还是 id（旧缓存）时强制 reconcile 一次 */
function schemaRecords(context: common.Context): SchemaRecord[] {
  const reg = readRegistry(context);
  let need: boolean = reg.entries.length === 0;
  if (!need) {
    for (const e of reg.entries) {
      if (e.source === 'bundled' && e.name === e.id) {
        need = true;
        break;
      }
    }
  }
  return need ? reconcileSchemas(context).entries : reg.entries;
}

export function scanSchemas(context: common.Context): SchemaEntry[] {
  const entries: SchemaRecord[] = schemaRecords(context);
  const out: SchemaEntry[] = [];
  for (const e of entries) {
    if (e.source === 'builtin') {
      out.push({ id: e.id, label: builtinLabel(e.id), source: 'builtin' } as SchemaEntry);
    } else if (e.source === 'imported') {
      // 导入方案一旦登记过就进切换列表（哪怕产物还在编译中），与旧行为一致
      out.push({ id: e.id, label: e.name.length > 0 ? e.name : e.id, source: 'imported' } as SchemaEntry);
    } else {
      // 随包方案：只有「已登记 + 已编译」才能直接切；其余交给「随包方案」卡片懒编译
      if (e.listed && e.built) {
        out.push({ id: e.id, label: e.name.length > 0 ? e.name : e.id, source: 'bundled' } as SchemaEntry);
      }
    }
  }
  hilog.info(DOMAIN, TAG, 'scanSchemas listed=%{public}s',
    out.map((s: SchemaEntry) => s.id).join(','));
  return out;
}

/** 内置方案的显示名（唯一真源 BUILTIN_SCHEMAS） */
function builtinLabel(id: string): string {
  for (const b of BUILTIN_SCHEMAS) {
    if (b.id === id) {
      return b.label;
    }
  }
  return id;
}

/**
 * 全量方案列表（内置 + 随包 + 导入），供设置页「统一方案列表」渲染。
 * 与 scanSchemas 的区别：scanSchemas 只给「可直接切换」的已启用方案；这里把
 * 未启用/待编译的随包方案也一并列出，UI 按 source/listed/built 显示徽标与状态。
 */
export function allSchemaEntries(context: common.Context): SchemaEntry[] {
  const entries: SchemaRecord[] = schemaRecords(context);
  const out: SchemaEntry[] = [];
  for (const e of entries) {
    const label: string = e.source === 'builtin'
      ? builtinLabel(e.id)
      : (e.name.length > 0 ? e.name : e.id);
    out.push({
      id: e.id,
      label: label,
      source: e.source,
      listed: e.listed,
      built: e.built,
      luaDeps: e.luaDeps,
      gramDeps: e.gramDeps
    } as SchemaEntry);
  }
  return out;
}

/**
 * 设置页「随包方案」条目：id + 显示名（来自 yaml 的 schema/name）+ 当前可用状态。
 * 不能直接用 SchemaEntry.label —— 设置页/引擎侧的字段名不同，这里保持精简独立。
 */
export interface BundledSchema {
  id: string;
  name: string;
  /** 是否已登记在 schema_list 里（librime 下次部署会编译它） */
  listed: boolean;
  /** build 目录里是否已有 `<id>.schema.yaml` 产物（≥32B，即已经能切过去用） */
  built: boolean;
  /** 待懒编译 = !built。用户首次选择时才会现场编译（十几秒），设置页需提示耗时 */
  pendingCompile: boolean;
}

/**
 * 列出 rawfile/rime 里随包自带、但用户目录里还没有同名文件的 *.schema.yaml。
 *
 * 为什么需要它：设置页跑在普通 App 进程，只能看到自己的沙箱；而方案文件是引擎
 * （扩展进程）部署进 rime-shared 的。像「笔画」「自然码双拼·辅码」这种随包但默认
 * 不进 schema_list 的方案，设置页扫目录永远扫不到，导致「懒编译」入口不可达。
 * 这里直接反查包内 rawfile。
 *
 * 过滤规则（2026-12-15 修正）：
 *  - 三个内置方案的登记项不列（由 scanSchemas 兜底）；
 *  - **用户目录**已有同名 yaml 的不列（那是用户自己导入的方案，见 scanSchemas）；
 *  - `rime-shared` 里有同名 yaml **不再跳过** —— 那是引擎从 rawfile 铺出去的副本，
 *    跳过会让「随包可选方案」永远为空（真机：随包列表只剩「笔画」，辅码消失）。
 *  - 已登记（listed）但还没有产物（built=false）的**必须列**，交给 UI 显示「首次选择需编译」，
 *    否则一旦 patch 里残留登记项，用户与引擎都没有入口重新选它。
 *
 * 失败（rawfile 读不到等）只打 warn 并返回空数组，绝不抛给调用方。
 */
export async function bundledSchemas(context: common.Context): Promise<BundledSchema[]> {
  const entries: SchemaRecord[] = schemaRecords(context);
  const out: BundledSchema[] = [];
  for (const e of entries) {
    if (e.source !== 'bundled') {
      continue;
    }
    out.push({
      id: e.id,
      name: e.name.length > 0 ? e.name : e.id,
      listed: e.listed,
      built: e.built,
      pendingCompile: !e.built
    } as BundledSchema);
  }
  hilog.info(DOMAIN, TAG, 'bundledSchemas = %{public}s',
    out.map((s: BundledSchema) => `${s.id}:${s.name}(listed=${String(s.listed)},built=${String(s.built)})`).join(','));
  return out;
}

/** 弹出系统文件选择器，返回用户选中的 uri（取消时为空数组） */
export async function pickSchemeFiles(context: common.Context): Promise<string[]> {
  const view = new picker.DocumentViewPicker(context);
  const options = new picker.DocumentSelectOptions();
  options.maxSelectNumber = 30;
  options.fileSuffixFilters = ['yaml', 'yml', 'txt', 'zip'];
  const uris: string[] = await view.select(options);
  return uris;
}

function copyUri(uri: string, dest: string): void {
  const src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
  try {
    fs.copyFileSync(src.fd, dest);
  } finally {
    fs.closeSync(src);
  }
}

// ---------------------------------------------------------------- Rime 配置文件导入
// 为什么需要这条入口：真机上 `<filesDir>/rime-user` 是应用 uid 的 0770 目录，hdc/shell
// 都写不进去，用户没法像 PC 那样把 `default.custom.yaml` / `weasel.custom.yaml` 丢进去。
// 于是「其他平台的配置直接拷过来用」必须有一个从文件选择器落盘的入口。

/**
 * 允许写进 rime-user 的文件名白名单：扁平文件名 + `.yaml`/`.yml`。
 *
 * 首字符不许是 `.`、中间不许出现 `..`、不许有 `/`（`[A-Za-z0-9._-]` 已经排除了 `/` 和 `\`），
 * 三条和在一起就堵死了绝对路径与 `../` 穿越 —— 文件名来自用户选择的 uri，不能当可信输入。
 */
const CONFIG_NAME_RE: RegExp = new RegExp('^[A-Za-z0-9][A-Za-z0-9._-]*\\.ya?ml$');

/** 这两份文件名按官方语义属于「皮肤/外观」，走 Skin.loadCustomSkins 而不是 librime 部署 */
const SKIN_CONFIG_NAMES: string[] = ['weasel.custom.yaml', 'squirrel.custom.yaml'];

export interface ConfigImportResult {
  ok: boolean;
  /** 'rime' = librime 会读的补丁；'skin' = 我们自己的皮肤读取器读的外观配置 */
  kind: string;
  name: string;
  path: string;
  /** 失败原因或成功说明，给设置页直接展示 */
  message: string;
}

/** 弹出系统文件选择器（单个 .yaml/.yml 文件），取消时返回空数组 */
export async function pickConfigFile(context: common.Context): Promise<string[]> {
  const view = new picker.DocumentViewPicker(context);
  const options = new picker.DocumentSelectOptions();
  options.maxSelectNumber = 1;
  options.fileSuffixFilters = ['yaml', 'yml'];
  const uris: string[] = await view.select(options);
  return uris;
}

/** 从 picker 返回的 uri 里取原始文件名（去掉 query、解 %xx） */
export function fileNameFromUri(uri: string): string {
  const q: number = uri.indexOf('?');
  const plain: string = q >= 0 ? uri.substring(0, q) : uri;
  const slash: number = plain.lastIndexOf('/');
  const name: string = slash >= 0 ? plain.substring(slash + 1) : plain;
  try {
    return decodeURIComponent(name);
  } catch (e) {
    return name;
  }
}

export function isSkinConfigName(name: string): boolean {
  return SKIN_CONFIG_NAMES.indexOf(name) >= 0;
}

/** 只校验、不落盘：设置页先拿它给用户看错误，也方便单测 */
export function validateConfigFileName(name: string): string {
  if (name.length === 0) {
    return '文件名为空';
  }
  if (name.indexOf('..') >= 0) {
    return '文件名不能包含 ".."';
  }
  if (name.indexOf('/') >= 0 || name.indexOf('\\') >= 0) {
    return '文件名不能包含路径';
  }
  if (!CONFIG_NAME_RE.test(name)) {
    return '只支持 .yaml / .yml，且文件名只能是字母、数字、点、下划线、连字符';
  }
  return '';
}

/** `*.schema.yaml`：方案本体（不是补丁） */
function isSchemaBodyName(name: string): boolean {
  const lower: string = name.toLowerCase();
  return lower.endsWith('.schema.yaml') || lower.endsWith('.schema.yml');
}

/**
 * `<方案id>.custom.yaml` 且该方案在本机存在 → 方案补丁；否则返回空串。
 *
 * 为什么必须查「存在」：用户随手起的 `custom.hk.yaml` 也匹配这个形状，但它其实是
 * 一份全局配置（真机上的 `rime-user/custom.hk.yaml` 就是这么来的，谁都不读它）。
 */
function schemaPatchTarget(context: common.Context, name: string): string {
  if (isSkinConfigName(name) || name === 'style.custom.yaml') {
    return '';
  }
  const lower: string = name.toLowerCase();
  let id: string = '';
  if (lower.endsWith('.custom.yaml')) {
    id = name.substring(0, name.length - '.custom.yaml'.length);
  } else if (lower.endsWith('.custom.yml')) {
    id = name.substring(0, name.length - '.custom.yml'.length);
  } else {
    return '';
  }
  if (id.length === 0 || id.indexOf('/') >= 0) {
    return '';
  }
  for (const b of BUILTIN_SCHEMA_IDS) {
    if (b === id) {
      return id;
    }
  }
  const found: SchemaEntry[] = scanSchemas(context);
  for (const s of found) {
    if (s.id === id) {
      return id;
    }
  }
  return '';
}

/** 一行开头的缩进宽度（tab 记 2） */
function indentWidth(line: string): number {
  let n: number = 0;
  while (n < line.length && (line.charAt(n) === ' ' || line.charAt(n) === '\t')) {
    n += line.charAt(n) === '\t' ? 2 : 1;
  }
  return n;
}

interface ImportFrame {
  key: string;
  indent: number;
}

/**
 * 把导入文件（有 `patch:` 就只取那一段，没有就整份）拍平成「路径键 → 单行值」。
 *
 * 支持：任意一致缩进（2/3/4 空格都行）、`"引号键"`、行尾注释、`key:` 后带空格换行、
 * `a/b/c` 这种本来就写成路径的键。列表（schema_list 之类）整块保留，只重新缩进。
 *
 * 为什么要拍平：合并进 default.custom.yaml 时，`menu:\n page_size: 5` 与
 * `menu/page_size` 是指向同一个 librime 路径的两种写法；两种同时存在会让补丁顺序
 * 变得依赖 YAML 解析细节，拍成路径键后「同名键覆盖」才有确定语义。
 */
function patchLeafBlocks(text: string): PatchBlock[] {
  const body: string = text.length > 0 && text.charCodeAt(0) === 0xFEFF ? text.substring(1) : text;
  const lines: string[] = body.split('\n');
  let start: number = 0;
  for (let i = 0; i < lines.length; i++) {
    const t: string = stripComment(lines[i]).trim();
    if (new RegExp('^"?patch"?\\s*:\\s*(#.*)?$').test(t)) {
      start = i + 1;
      break;
    }
  }
  let base: number = -1;
  for (let i = start; i < lines.length; i++) {
    if (stripComment(lines[i]).trim().length > 0) {
      base = indentWidth(lines[i]);
      break;
    }
  }
  const out: PatchBlock[] = [];
  walkPatch(lines, start, lines.length, base < 0 ? 0 : base, '', out);
  return out;
}

function walkPatch(lines: string[], from: number, to: number, baseIndent: number,
  prefix: string, out: PatchBlock[]): void {
  let i: number = from;
  while (i < to) {
    const raw: string = lines[i];
    const trimmed: string = stripComment(raw.replace(/\r$/, '')).trim();
    if (trimmed.length === 0) {
      i++;
      continue;
    }
    const ind: number = indentWidth(raw);
    if (ind < baseIndent) {
      return;
    }
    if (ind > baseIndent || trimmed.charAt(0) === '-') {
      i++;
      continue;
    }
    const colon: number = trimmed.indexOf(':');
    if (colon <= 0) {
      i++;
      continue;
    }
    const key: string = unquote(trimmed.substring(0, colon));
    const value: string = unquote(trimmed.substring(colon + 1));
    const path: string = prefix.length > 0 ? `${prefix}/${key}` : key;
    // 子范围：缩进比本行深、属于本键的那些行
    let j: number = i + 1;
    let childIndent: number = -1;
    let childMin: number = -1;
    let hasList: boolean = false;
    while (j < to) {
      const ct: string = stripComment(lines[j]).trim();
      if (ct.length === 0) {
        j++;
        continue;
      }
      const ci: number = indentWidth(lines[j]);
      if (ci <= ind) {
        break;
      }
      if (childIndent < 0) {
        childIndent = ci;
      }
      if (childMin < 0 || ci < childMin) {
        childMin = ci;
      }
      if (ct.charAt(0) === '-') {
        hasList = true;
      }
      j++;
    }
    if (value.length > 0) {
      out.push({ key: path, lines: [`  ${path}: ${value}`] } as PatchBlock);
      i = j;
      continue;
    }
    if (hasList) {
      // 列表值（schema_list / filters 等）：整块保留，按相对缩进重新落到 4 空格下
      const ls: string[] = [`  ${path}:`];
      for (let k = i + 1; k < j; k++) {
        const ct: string = stripComment(lines[k]).trim();
        if (ct.length === 0) {
          continue;
        }
        const pad: string = ' '.repeat(indentWidth(lines[k]) - (childMin < 0 ? 0 : childMin));
        ls.push('    ' + pad + ct);
      }
      out.push({ key: path, lines: ls } as PatchBlock);
      i = j;
      continue;
    }
    if (j === i + 2 || j === i + 1) {
      // 后面没有内容：当作空值键（`key:` 孤立出现）
      out.push({ key: path, lines: [`  ${path}: `] } as PatchBlock);
      i = j;
      continue;
    }
    walkPatch(lines, i + 1, j, childIndent, path, out);
    i = j;
  }
}

const MERGE_HEADER: string[] = [
  '# 鸿蒙 Rime 用户设置（可直接编辑，改完在设置页点「重新部署」或重开设置窗口生效）'
];

function failImport(name: string, msg: string): ConfigImportResult {
  return { ok: false, kind: '', name: name, path: '', message: msg } as ConfigImportResult;
}

/** 把导入内容按 patch 键合并进 `rime-user/default.custom.yaml`（同名键以导入值为准） */
function mergeIntoDefault(context: common.Context, text: string, name: string): ConfigImportResult {
  const blocks: PatchBlock[] = patchLeafBlocks(text);
  if (blocks.length === 0) {
    return failImport(name, `未能从 ${name} 里解析出 patch 键`);
  }
  const path: string = userDefaultCustomPath(context);
  if (!patchKeysAt(path, blocks, MERGE_HEADER)) {
    return failImport(name, '合并写入 default.custom.yaml 失败');
  }
  // 合并只写了导入文件里有的键；hmrime/* 这些「只对存在」的键由设置写入器补齐，
  // 否则会出现「界面显示简体、输出繁体」（文件里没有 hmrime/simplified，shared 版被遮蔽）。
  const first: RimeSettings = loadSettings(context, true);
  // 合并进来的 menu/page_size、schema_list 只有经过一次部署才进 librime 的 build，
  // 不 bump deploy_seq 就会出现「文件里是 5、候选还是 9」——真机就是这么卡住的。
  first.deploySeq = (first.deploySeq ?? 0) + 1;
  saveSettings(context, first);
  const after: RimeSettings = loadSettings(context, true);
  hilog.info(DOMAIN, TAG, 'config merge %{public}s -> %{public}s (%{public}d keys, page_size=%{public}d)',
    name, path, blocks.length, after.candidateLimit);
  return {
    ok: true, kind: 'rime', name: name, path: path,
    message: `已将 ${name} 合并为全局配置（候选数 ${after.candidateLimit}）`
  } as ConfigImportResult;
}

/** 把导入文本原样落进 rime-user/<name>（tmp → rename，中途被杀不留半截 yaml） */
function writeImportAs(context: common.Context, name: string, text: string): ConfigImportResult {
  const dest: string = `${userDir(context)}/${name}`;
  if (!atomicWriteText(dest, text)) {
    return failImport(name, '写入失败');
  }
  return { ok: true, kind: 'rime', name: name, path: dest, message: '' } as ConfigImportResult;
}

/**
 * 导入一份配置文件：先**按内容分类**，再决定是「原样落盘」还是「合并进全局配置」。
 *
 * 真机教训：用户导出的 `custom.hk.yaml` 名字不在任何官方清单里，旧实现按文件名原样
 * 落成 `rime-user/custom.hk.yaml`，librime 不读它、我们也不读它，表现为「导入成功但
 * 毫无变化」。现在除了明确的皮肤/方案文件，其余一律当全局配置合并。
 *
 * 分类表（顺序即优先级）：
 *  - `weasel.custom.yaml` / `squirrel.custom.yaml` / `style.custom.yaml` → 皮肤（Skin 读取）
 *  - `<方案id>.custom.yaml` 且方案存在 → 方案补丁，原样落盘
 *  - `<方案id>.schema.yaml` → 方案本体，原样落盘
 *  - 其余一切 .yaml/.yml（含 `default.custom.yaml`、`default.yaml`、用户随手起的名字）
 *    → 全局配置，按 patch 键合并进 `rime-user/default.custom.yaml`
 */
export function importConfigFile(context: common.Context, uri: string, name: string): ConfigImportResult {
  const bad: string = validateConfigFileName(name);
  if (bad.length > 0) {
    return failImport(name, bad);
  }
  ensureDir(userDir(context));
  let text: string = '';
  try {
    text = readTextOrEmpty(uri);
  } catch (e) {
    return failImport(name, '读取失败：' + friendlyImportError(e as Error));
  }
  if (text.trim().length === 0) {
    return failImport(name, '文件是空的');
  }
  if (isSkinConfigName(name) || name === 'style.custom.yaml') {
    const r: ConfigImportResult = writeImportAs(context, name, text);
    if (r.ok) {
      r.kind = 'skin';
      r.message = `已作为皮肤配置导入 ${name}，面板已换用其中的配色`;
    }
    return r;
  }
  const patchId: string = schemaPatchTarget(context, name);
  if (patchId.length > 0) {
    const r: ConfigImportResult = writeImportAs(context, name, text);
    if (r.ok) {
      r.message = `已作为方案 ${patchId} 的补丁导入，正在重新部署`;
    }
    return r;
  }
  if (isSchemaBodyName(name)) {
    const r: ConfigImportResult = writeImportAs(context, name, text);
    if (r.ok) {
      r.message = `已作为方案 ${name} 导入，正在重新部署`;
    }
    return r;
  }
  hilog.info(DOMAIN, TAG, 'config import %{public}s -> global merge (was name-based)', name);
  return mergeIntoDefault(context, text, name);
}

function listRecursive(dir: string, out: string[], prefix: string): void {
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    return;
  }
  for (const n of names) {
    const full = `${dir}/${n}`;
    const rel = prefix.length > 0 ? `${prefix}/${n}` : n;
    let isDir = false;
    try {
      isDir = fs.statSync(full).isDirectory();
    } catch (e) {
      continue;
    }
    if (isDir) {
      listRecursive(full, out, rel);
    } else {
      out.push(rel);
    }
  }
}

/**
 * 规范化 zip 条目名。
 *
 * Windows 的 `ZipFile.CreateFromDirectory`（以及部分第三方打包工具）用 `\` 当目录分隔符，
 * 而且解压出来不是目录树、是一个名字里就带反斜杠的扁平文件：`lua\hmtest.lua`。
 * 所以这里统一把 `\` 当分隔符处理，并去掉 `./` 前缀、合并重复的 `/`。
 *
 * 故意**不**处理 `..`：留给下面的安全校验去拒绝，而不是在这里"修正"成别的路径。
 */
function normRel(rel: string): string {
  let p: string = rel.replace(/\\/g, '/');
  while (p.startsWith('./')) {
    p = p.substring(2);
  }
  p = p.replace(/\/{2,}/g, '/');
  while (p.length > 1 && p.endsWith('/')) {
    p = p.substring(0, p.length - 1);
  }
  return p;
}

/**
 * 相对路径安全校验（方案文件与 lua 脚本共用），返回规范化后的路径；不合法返回空串。
 *
 * zip 是外部输入，条目名不能直接拼进目标路径（zip-slip：`../`、`..\`、绝对路径、盘符）。
 * 只收：相对路径、没有空段 / `.` / `..`、不含 NUL 与 `:`。
 */
function safeRel(rel: string): string {
  const p: string = normRel(rel);
  if (p.length === 0 || p.length > 512) {
    return '';
  }
  if (p.startsWith('/') || new RegExp('^[A-Za-z]:').test(p)) {
    return '';
  }
  const segs: string[] = p.split('/');
  for (const s of segs) {
    if (s.length === 0 || s === '.' || s === '..') {
      return '';
    }
    if (s.indexOf(':') >= 0 || s.indexOf('\u0000') >= 0) {
      return '';
    }
  }
  return p;
}

/**
 * 在 safeRel 之上再要求 `.lua` 后缀（大小写不敏感），返回可安全落盘的相对名。
 * 子目录保留原样：lua/sub/mod.lua 可以通过 require("sub.mod") 命中（Lua 会把模块名里的 . 换成目录分隔符）。
 */
function safeLuaRel(rel: string): string {
  const p: string = safeRel(rel);
  if (p.length === 0 || !p.toLowerCase().endsWith('.lua')) {
    return '';
  }
  return p;
}

/**
 * lua 目录下的任意资源（脚本或数据文件）：只做 safeRel 校验，不限后缀。
 *
 * moran_aux 这类方案会 `Module.open_rime_file('lua/zrmdb.txt')` 读辅助码表；
 * 以前只收 .lua 会把 txt/json 等资源一起滤掉，表现为「导入成功但码表缺失」。
 */
function safeLuaAsset(rel: string): string {
  return safeRel(rel);
}

/**
 * 这个文件会不会影响部署产物（build/ 里的 *.schema.yaml、table.bin、prism.bin、reverse.bin…）。
 *
 * 只认 librime 真正会读的东西：yaml（方案 / *.custom.yaml / default.yaml 等）与 opencc/ 下的词表。
 * README.txt、LICENSE、截图这类随包附带的说明文件即使被拷进 rime-shared 也不会被读，
 * 不能让它们触发一次两分钟的重建（用户导入纯 lua 包时就容易带上这种文件）。
 * 老式 `.dict.txt` 码表仍算部署输入；裸 `.txt` 拿不准，见 importSchemeFiles 里的提示语。
 */
function isDeployInput(rel: string): boolean {
  const low: string = rel.toLowerCase();
  if (low.startsWith('opencc/')) {
    return true;
  }
  if (low.endsWith('.yaml') || low.endsWith('.yml')) {
    return true;
  }
  return low.endsWith('.dict.txt');
}

/**
 * 随包说明文件（README.txt / LICENSE / 说明.txt…）。这类文件既不是部署输入，也不用提示用户部署。
 */
function isDocFile(rel: string): boolean {
  const base: string = rel.substring(rel.lastIndexOf('/') + 1).toLowerCase();
  return new RegExp('^(readme|readme\\.|license|licence|copying|changelog|changes|install|usage|说明|帮助|更新)').test(base);
}

/** extractZip 的产物：落到 rime-user 的文件 + 落到 rime-user/lua 的脚本 + 因同名被跳过的方案 */
interface ExtractResult {
  files: string[];
  lua: string[];
  conflicts: string[];
}

/** 包内一个条目：raw 是解压后磁盘上的真实名字，rel 是规范化并校验过的相对路径 */
interface PkgEntry {
  raw: string;
  rel: string;
}

/**
 * 解压官方方案包。
 *
 * 官方/社区方案包通常是一层目录包着所有文件，这里把"唯一顶层目录"剥掉，
 * 否则 rime 在目标目录根下找不到 *.schema.yaml。
 *
 * 落地位置是 **rime-user**（用户目录），不是 rime-shared：后者会被 EngineData
 * 随 dataVersion 整目录重建，放那里的导入物每次改数据都会丢（见 userDir 注释）。
 *
 * 条目名先过 normRel()：Windows 打的包（`System.IO.Compression.ZipFile.CreateFromDirectory`）
 * 用 `\` 分隔，解压后是扁平文件名 `lua\hmtest.lua`。不做规范化会同时踩两个坑：
 *   - 认不出 lua/，脚本被当成方案文件写进方案目录；
 *   - 目标目录里出现名字带 `\` 的文件（`rime-user/lua\hmtest.lua`），等于整个包失效。
 *
 * 包内的 `lua/*.lua` 单独写进 rime-user/lua（librime-lua 的 package.path 用户目录优先，
 * 见 userLuaDir 的注释）。已经存在的同名脚本会被覆盖成包内版本，但**不删**用户目录里
 * 包内没有的脚本——用户自己放/别的方案带的脚本不能因为导入一次包就消失。
 *
 * 与内置方案同名的 `*.schema.yaml` 不覆盖（会把内置方案顶掉），记进 conflicts 由调用方提示。
 */
async function extractZip(context: common.Context, uri: string): Promise<ExtractResult> {
  // 临时解压目录也放共享根：App 与扩展两个进程都能清理同一处残留
  const tmpRoot: string = rimeFilesRoot(context);
  const tmpZip = `${tmpRoot}/import.zip`;
  const tmpDir = `${tmpRoot}/import-unzip`;
  copyUri(uri, tmpZip);
  try {
    fs.rmdirSync(tmpDir);
  } catch (e) {
    // 不存在就算了
  }
  fs.mkdirSync(tmpDir);
  await zlib.decompressFile(tmpZip, tmpDir);

  const rels: string[] = [];
  listRecursive(tmpDir, rels, '');
  // 先规范化，后面所有判断（顶层目录、lua/ 前缀、落盘路径）都只看规范化后的名字
  const entries: PkgEntry[] = [];
  for (const r of rels) {
    entries.push({ raw: r, rel: normRel(r) } as PkgEntry);
  }
  // 剥掉唯一顶层目录
  const tops: Set<string> = new Set<string>();
  for (const e of entries) {
    const i = e.rel.indexOf('/');
    tops.add(i > 0 ? e.rel.substring(0, i) : '');
  }
  const topList: string[] = Array.from(tops);
  const strip: string = (tops.size === 1 && !tops.has('')) ? `${topList[0]}/` : '';
  // 极端情况：包顶层只有一个 lua/ 目录（纯脚本包）。剥掉顶层后所有条目都是脚本，
  // 不能因为 strip 把 lua/ 前缀吃掉就把 .lua 铺到 rime-shared 根下。
  const stripIsLua: boolean = strip.toLowerCase() === 'lua/';

  const target = userDir(context);
  const luaTarget = userLuaDir(context);
  const files: string[] = [];
  const luaFiles: string[] = [];
  const conflicts: string[] = [];
  for (const e of entries) {
    if (!e.rel.startsWith(strip)) {
      continue;
    }
    const relRaw: string = strip.length > 0 ? e.rel.substring(strip.length) : e.rel;
    if (relRaw.length === 0) {
      continue;
    }
    // 包内 lua/ 目录：写到用户 lua 目录，不再进 rime-shared
    if (stripIsLua || relRaw.toLowerCase().startsWith('lua/')) {
      const childRel: string = stripIsLua ? relRaw : relRaw.substring('lua/'.length);
      const luaRel: string = safeLuaAsset(childRel);
      if (luaRel.length === 0) {
        hilog.warn(DOMAIN, TAG, 'skip unsafe lua entry: %{public}s', e.raw);
        continue;
      }
      const luaDest = `${luaTarget}/${luaRel}`;
      const luaParent = luaDest.substring(0, luaDest.lastIndexOf('/'));
      if (!exists(luaParent)) {
        fs.mkdirSync(luaParent, true);
      }
      copyUri(`${tmpDir}/${e.raw}`, luaDest);
      if (luaFiles.indexOf(luaRel) < 0) {
        luaFiles.push(luaRel);
      }
      continue;
    }
    // 方案文件同样只写规范化 + 校验过的相对路径，否则 `\` 会变成文件名的一部分
    let rel: string = safeRel(relRaw);
    if (rel.length === 0) {
      hilog.warn(DOMAIN, TAG, 'skip unsafe entry: %{public}s', e.raw);
      continue;
    }
    // librime 只读 <userDataDir>/ 与 <sharedDataDir>/ 的根（方案、码表、*.custom.yaml）、
    // 以及 opencc/ 子目录。包里方案若埋在更深一层（如 schemes/xxx.schema.yaml），原样落盘
    // 就是"导入成功、方案却不出现"——真机上表现为「导入后无变化、也没报错」。
    // 所以除 opencc/ 外一律压平到用户目录根（lua 已在上面单独处理）。
    if (rel.includes('/') && !rel.startsWith('opencc/') && !rel.startsWith('aux_code/')) {
      const base: string = rel.substring(rel.lastIndexOf('/') + 1);
      if (base.length > 0 && base !== rel) {
        hilog.info(DOMAIN, TAG, 'flatten nested entry %{public}s -> %{public}s', rel, base);
        rel = base;
      }
    }
    // 与内置方案同名：不覆盖。用户目录的 yaml 在 librime 里优先于随包目录
    // （FallbackResourceResolver root=user），覆盖等于把内置方案顶掉，而菜单里
    // 同 id 只会出现一个、删也删不掉，用户会以为「导入坏了」。跳过并在结果里说明。
    if (!rel.includes('/') && rel.endsWith('.schema.yaml') &&
      exists(`${sharedDir(context)}/${rel}`)) {
      hilog.warn(DOMAIN, TAG, 'built-in schema exists, skip import: %{public}s', rel);
      conflicts.push(rel);
      continue;
    }
    const dest = `${target}/${rel}`;
    const parent = dest.substring(0, dest.lastIndexOf('/'));
    if (!exists(parent)) {
      fs.mkdirSync(parent, true);
    }
    copyUri(`${tmpDir}/${e.raw}`, dest);
    if (files.indexOf(rel) < 0) {
      files.push(rel);
    }
  }
  if (luaFiles.length > 0) {
    hilog.info(DOMAIN, TAG, 'imported %{public}d lua script(s) into user dir', luaFiles.length);
  }
  return { files: files, lua: luaFiles, conflicts: conflicts } as ExtractResult;
}

/** 相对路径在用户目录或随包目录里是否存在（部署时 librime 两个目录都会找） */
function existsInRime(context: common.Context, rel: string): boolean {
  return exists(`${userDir(context)}/${rel}`) || exists(`${sharedDir(context)}/${rel}`);
}

/** 随包数据清单（rawfile/rime/MANIFEST.json 的 files）：导入期判依赖时也算「在」 */
let bundledCache: string[] | null = null;

function bundledFiles(context: common.Context): string[] {
  if (bundledCache !== null) {
    return bundledCache;
  }
  const out: string[] = [];
  try {
    const raw = context.resourceManager.getRawFileContentSync('rime/MANIFEST.json');
    const text: string = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(raw.buffer));
    const re = /"([A-Za-z0-9_.\-\/]+\.(?:yaml|txt|json|bin|ocd2))"/g;
    let m: RegExpExecArray | null = re.exec(text);
    while (m !== null) {
      if (out.indexOf(m[1]) < 0) {
        out.push(m[1]);
      }
      m = re.exec(text);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read bundled manifest failed: %{public}s', (e as BusinessError).message);
  }
  bundledCache = out;
  return out;
}

/**
 * 依赖是否「随包/引擎启动时铺开」。
 *
 * 为什么导入期要认这个：方案里的 `dictionary: stroke`（reverse_lookup 借笔画词典）与
 * opencc 配置都由引擎启动时从 rawfile 铺到 rime-shared，导入那一刻 user/shared 里还没有，
 * 于是用户每导一次就看到「1 处依赖缺失」。凡在随包清单里的一律算在。
 */
function bundledHas(context: common.Context, rel: string): boolean {
  if (rel.startsWith('opencc/')) {
    return true; // opencc 整目录随包固定铺开（EngineData.OPENCC_FILES）
  }
  return bundledFiles(context).indexOf(rel) >= 0;
}

/** 读用户目录优先、随包目录兜底；都读不到返回空串 */
function readRimeText(context: common.Context, rel: string): string {
  for (const dir of [userDir(context), sharedDir(context)]) {
    try {
      return readText(`${dir}/${rel}`);
    } catch (e) {
      // 继续找下一个目录
    }
  }
  return '';
}

/** 校验方案依赖：dictionary 指向的码表、opencc 配置是否都在（用户目录与随包目录都算） */
function validateSchemas(context: common.Context, ids: string[]): string[] {
  const missing: string[] = [];
  for (const id of ids) {
    const text: string = readRimeText(context, `${id}.schema.yaml`);
    if (text.length === 0) {
      continue;
    }
    const dicts: string[] = [];
    const dRe = /(?:^|\n)\s*dictionary:\s*([^\n#]+)/g;
    let m: RegExpExecArray | null = dRe.exec(text);
    while (m !== null) {
      const raw: string = m[1].trim().replace(/^['"]|['"]$/g, '');
      if (raw.length > 0 && dicts.indexOf(raw) < 0) {
        dicts.push(raw);
      }
      m = dRe.exec(text);
    }
    for (const d of dicts) {
      const file: string = d.endsWith('.yaml') || d.endsWith('.txt') ? d : `${d}.dict.yaml`;
      if (!existsInRime(context, file) && !bundledHas(context, file)) {
        missing.push(`${id}.schema.yaml 缺 ${file}`);
      }
    }
    const occ: string = scalar(text, 'opencc_config');
    if (occ.length > 0 && !existsInRime(context, `opencc/${occ}`) && !bundledHas(context, `opencc/${occ}`)) {
      missing.push(`${id}.schema.yaml 缺 opencc/${occ}`);
    }
  }
  return missing;
}

/** 方案 id 允许进 schema_list 的字符集：去掉引号/花括号/空白等 YAML 特殊字符，防止拼出坏条目 */
function safeSchemaId(id: string): string {
  return id.replace(/[^A-Za-z0-9_.\-]/g, '');
}

/** 读 default.custom.yaml 里已登记的方案 id（兼容 `- schema: x` 与 `- {schema: x}` 两种写法） */
function listedSchemas(text: string): string[] {
  const ids: string[] = [];
  const re = /-\s*(?:\{\s*)?schema:\s*([^\s#,}]+)/g;
  let m: RegExpExecArray | null = re.exec(text);
  while (m !== null) {
    const id: string = safeSchemaId(m[1].trim());
    if (id.length > 0 && ids.indexOf(id) < 0) {
      ids.push(id);
    }
    m = re.exec(text);
  }
  return ids;
}

/**
 * 把方案登记进 `rime-user/default.custom.yaml` 的 schema_list（已存在的跳过）。
 *
 * 为什么写到用户目录：schema_list 是 librime 部署期读的官方补丁，按「用户目录优先」解析
 * （`src/rime/resource.cc` 的 FallbackResourceResolver）。放 shared 的话，用户一旦自己放了
 * 一份 `default.custom.yaml`（从其它平台拷过来就是这么干的），整份文件会被遮蔽，
 * 我们登记的方案全部从菜单消失。写用户这份还能与用户自己的补丁共存。
 *
 * 两个坑（都是真机上会丢菜单的）：
 *  1. 列表用 flow 风格 `- {schema: luna_pinyin}` 写，旧正则只认 `- schema:`，
 *     于是"已有的内置方案"被当空气，重写后列表只剩新导入的那个——内置方案从菜单消失。
 *     现在以「用户文件里的列表；用户文件没有 schema_list 就沿用 shared 版的列表」为种子，
 *     再并入新增 id。
 *  2. 这个文件同时存放 patch 的其它键（menu/page_size、模糊音等）与用户注释，
 *     只替换 `schema_list:` 那一段，其余内容原样保留（RimeConfigWriter 的合并式原子写）。
 */
function registerSchemas(context: common.Context, ids: string[]): number {
  const path: string = userDefaultCustomPath(context);
  const userText: string = readTextOrEmpty(path);
  const seedText: string = /(^|\n)[ \t]*schema_list:/.test(userText)
    ? userText
    : readTextOrEmpty(`${sharedDir(context)}/${DEFAULT_CUSTOM}`);
  const listed: string[] = listedSchemas(seedText);
  const added: string[] = [];
  for (const raw of ids) {
    const id: string = safeSchemaId(raw);
    if (id.length > 0 && listed.indexOf(id) < 0 && added.indexOf(id) < 0) {
      added.push(id);
    }
  }
  if (added.length === 0) {
    return 0;
  }
  const all: string[] = listed.concat(added);
  const blockLines: string[] = ['  schema_list:'];
  for (const id of all) {
    blockLines.push(`    - {schema: ${id}}`);
  }
  const ok: boolean = patchKeysAt(path, [{ key: 'schema_list', lines: blockLines } as PatchBlock],
    ['# 鸿蒙 Rime：schema_list 由设置页/导入流程自动维护，其余补丁可随意增删']);
  if (!ok) {
    hilog.error(DOMAIN, TAG, 'write schema_list failed: %{public}s', path);
    return 0;
  }
  hilog.info(DOMAIN, TAG, 'schema_list -> %{public}d 个（新增 %{public}d）', all.length, added.length);
  return added.length;
}

/**
 * 保证内置方案都在 schema_list 里（幂等）。
 *
 * 用在两处：数据重铺之后（老设备上清单登记在 shared，或用户把清单块删了），以及每次
 * 引擎启动（用户手写的 default.custom.yaml 可能少登记了某个方案 —— 那就是设置页少一项的来源）。
 * 返回本次补登记的数量；0 表示清单本来就完整。
 */
export function registerAllBuiltins(context: common.Context): number {
  return registerSchemas(context, BUILTIN_SCHEMA_IDS);
}

/**
 * 按需（懒）登记一个方案：把 id 补进 `default.custom.yaml` 的 schema_list。
 *
 * 用在「源文件随包带、但不默认启用」的方案上（典型是 `stroke` 笔画：设置页一直列出它，
 * 但 `default.yaml` 的 schema_list 里没有，librime 就永远不编译它，选了也切不过去）。
 * 第一次选中时由 RimeEngine 调这里登记，随后作废部署戳、现场部署一次。
 *
 * 返回 true 表示登记后清单里确实有它（本来就登记过也算 true）。
 */
export function ensureSchemaListed(context: common.Context, id: string): boolean {
  const safe: string = safeSchemaId(id);
  if (safe.length === 0) {
    return false;
  }
  const path: string = userDefaultCustomPath(context);
  const userText: string = readTextOrEmpty(path);
  const seedText: string = /(^|\n)[ \t]*schema_list:/.test(userText)
    ? userText
    : readTextOrEmpty(`${sharedDir(context)}/${DEFAULT_CUSTOM}`);
  if (listedSchemas(seedText).indexOf(safe) >= 0) {
    return true;
  }
  const added: number = registerSchemas(context, [safe]);
  // 写完回读确认（不信任返回值）：真机 2026-12-15 出现过「登记成功、随即被设置保存写回 2 项」，
  // 现在 saveSettings 已不再整段重写清单，这一行用于复验 30 秒后是否仍是 3 项。
  const now: string[] = listedSchemas(readTextOrEmpty(path));
  hilog.info(DOMAIN, TAG, 'schema_list now=[%{public}s] added=%{public}d',
    now.join(','), added);
  return now.indexOf(safe) >= 0;
}

/**
 * 重铺 rime-shared 之后，把 rime-user 里的方案重新登记进 schema_list。
 *
 * 为什么需要：schema_list 现在登记在 `rime-user/default.custom.yaml`（librime 官方补丁位置，
 * 用户目录优先），重铺 shared 不会动它；但两种情况仍要补登：用户删了那一行、
 * 或者数据是从老版本（登记写在 shared）升级来的。由 EngineData.prepareRimeData
 * 在每次重铺后调用；返回重新登记的方案数。
 */
export function restoreImportedSchemas(context: common.Context): number {
  let names: string[] = [];
  try {
    names = fs.listFileSync(userDir(context));
  } catch (e) {
    return 0; // 没有用户目录 = 没导入过东西
  }
  const ids: string[] = [];
  for (const n of names) {
    if (!n.endsWith('.schema.yaml')) {
      continue;
    }
    const id: string = n.substring(0, n.length - '.schema.yaml'.length);
    if (id.length > 0) {
      ids.push(id);
    }
  }
  if (ids.length === 0) {
    return 0;
  }
  registerSchemas(context, ids);
  hilog.info(DOMAIN, TAG, 'restored %{public}d imported schema(s) into schema_list', ids.length);
  return ids.length;
}

/** 模糊音注入块的起止标记：开关只增删两行之间的内容，用户自己写的 patch 原样保留 */
const FUZZY_BEGIN = '  # >>> hmrime fuzzy (auto) >>>';
const FUZZY_END = '  # <<< hmrime fuzzy (auto) <<<';

/** 一个模糊音分组：id + 对应 algebra 规则（顺序固定，写盘/展示都按它） */
interface FuzzyGroupRule {
  id: string;
  rules: string[];
}

/**
 * 模糊音分组规则表（与 Settings.FUZZY_GROUP_IDS 的 id 一一对应）。
 *
 * 为什么是「字符串公式」而不是 map 条目：librime 的 Projection::Load 逐项调
 * settings->GetValueAt(i) 并 Cfg::AsString()，map 形式会让整份 algebra 加载失败
 * （third_party/src/librime-1.18.0/src/rime/algo/algebra.cc:54-85）。
 * 公式由 Calculus::Parse 按「首个非字母字符」切分（algo/calculus.cc:32-46），
 * `fuzz` 注册于 calculus.cc:23，Fuzzing::Parse 见 :214 起。
 *
 * 为什么双向：词典里的码是规范拼写（zhong / zao），用户会按近似音反着打
 * （打 zong 找 zhong、打 zhao 找 zao），只有单向就容易"开了像没开"。
 * 代价是反向规则会造出 zao→zhao 这类过生成变体；命中时 Fuzzing 给拼写标
 * kFuzzySpelling 并扣 credibility（kFuzzySpellingPenalty = -log2 ≈ -0.693），
 * 所以模糊候选自然排在精确命中之后。
 *
 * 为什么 zh/z 带 `^` 锚点：不锚定会把音节内部出现的字母也替换掉（噪音过大）。
 */
const FUZZY_GROUP_RULES: FuzzyGroupRule[] = [
  { id: 'zh', rules: ['fuzz/^zh/z/', 'fuzz/^z/zh/'] } as FuzzyGroupRule,
  { id: 'ch', rules: ['fuzz/^ch/c/', 'fuzz/^c/ch/'] } as FuzzyGroupRule,
  { id: 'sh', rules: ['fuzz/^sh/s/', 'fuzz/^s/sh/'] } as FuzzyGroupRule,
  { id: 'an', rules: ['fuzz/ang$/an/', 'fuzz/an$/ang/'] } as FuzzyGroupRule,
  { id: 'en', rules: ['fuzz/eng$/en/', 'fuzz/en$/eng/'] } as FuzzyGroupRule,
  { id: 'in', rules: ['fuzz/ing$/in/', 'fuzz/in$/ing/'] } as FuzzyGroupRule,
  { id: 'nl', rules: ['fuzz/^n/l/', 'fuzz/^l/n/'] } as FuzzyGroupRule,
  { id: 'fh', rules: ['fuzz/^f/h/', 'fuzz/^h/f/'] } as FuzzyGroupRule,
  { id: 'rl', rules: ['fuzz/^r/l/', 'fuzz/^l/r/'] } as FuzzyGroupRule
];

/** 按启用分组展开成 algebra 规则（未知 id 忽略；重复 id 只算一次） */
function fuzzyRulesFor(groups: string[]): string[] {
  const out: string[] = [];
  for (const g of FUZZY_GROUP_RULES) {
    if (groups.indexOf(g.id) < 0) {
      continue;
    }
    for (const r of g.rules) {
      if (out.indexOf(r) < 0) {
        out.push(r);
      }
    }
  }
  return out;
}

/**
 * 模糊音注入块（含起止标记）。
 *
 * 写法要点（见 third_party/src/librime-1.18.0/src/rime/config_data.cc:108-153）：
 *  - 用 `speller/algebra/@before N` 往列表头**插入**，不能整体替换 `speller/algebra`
 *    ——双拼方案的 algebra 里有 derive/abbrev 规则，替换掉就没有双拼编码了。
 *  - 必须插在 scheme 自带规则**之前**：模糊音要在「全拼拼写」上先生成变体，
 *    再交给双拼的 derive 规则编码，否则变体是双拼码、匹配不上。辅码 `;` 段位于
 *    algebra 末尾，头部插入不会影响它（`ni;r` 仍能正常收窄）。
 *  - 序号补零到两位：patch 的 key 按字典序应用（ConfigMap 有序），
 *    "@before 10" 若排在 "@before 2" 前面，插入顺序就乱了。
 */
function fuzzyBlockLines(rules: string[]): string[] {
  const out: string[] = [FUZZY_BEGIN];
  for (let i = 0; i < rules.length; i++) {
    const idx: string = (i < 10 ? '0' : '') + i;
    out.push(`  "speller/algebra/@before ${idx}": "${rules[i]}"`);
  }
  out.push(FUZZY_END);
  return out;
}

/** 从 custom.yaml 文本里摘掉注入块（可能没有），其余内容一字不动 */
function stripFuzzyBlock(text: string): string {
  const out: string[] = [];
  let skip = false;
  for (const line of text.split('\n')) {
    const t: string = line.trim();
    if (t === FUZZY_BEGIN.trim()) {
      skip = true;
      continue;
    }
    if (t === FUZZY_END.trim()) {
      skip = false;
      continue;
    }
    if (!skip) {
      out.push(line);
    }
  }
  return out.join('\n');
}

/**
 * 把注入块插到 `patch:` 那一行后面（没有 patch: 就自己补一个）。
 *
 * 为什么是「注入现有文件」而不是另写一份：随包已经有 luna_pinyin.custom.yaml /
 * double_pinyin.custom.yaml（挂 lua_translator 的 date/time），而一份方案只能有一个
 * `<方案>.custom.yaml`——另写会把随包那份覆盖掉（日期/时间就没了），
 * 所以只能把模糊音追加进同一份的 patch 里，并用起止标记保证可以精确撤回。
 */
function injectFuzzyBlock(text: string, rules: string[]): string {
  const lines: string[] = stripFuzzyBlock(text).split('\n');
  const block: string[] = fuzzyBlockLines(rules);
  const out: string[] = [];
  let inserted: boolean = false;
  for (let i = 0; i < lines.length; i++) {
    if (lines[i].trim().length > 0 || i < lines.length - 1) {
      out.push(lines[i]);
    }
    if (!inserted && lines[i].trim() === 'patch:') {
      for (const b of block) {
        out.push(b);
      }
      inserted = true;
    }
  }
  if (!inserted) {
    out.push('patch:');
    for (const b of block) {
      out.push(b);
    }
  }
  return out.join('\n').replace(/\n+$/, '') + '\n';
}

/**
 * 快捷输入注入块：与模糊音用**不同标记**，互不清除。
 *
 * 为什么不用改写随包 custom 的办法：方案本体里没有 `engine/translators/+`，
 * 各个方案（luna_pinyin_simp/tw/fluency/terra/cangjie5/stroke…）都各有一份
 * `*.custom.yaml` 或根本没有，逐份维护会漏；部署期注入一次就能覆盖**当前部署的全部方案**。
 * 另外随包的 luna_pinyin/double_pinyin custom 过去手写过 date/time，现已移除，
 * 全部 translator 由本注入器提供；用户自己写过的同名项（不带标记）不会被重复添加。
 */
const QUICK_BEGIN = '  # >>> hmrime quick (auto) >>>';
const QUICK_END = '  # <<< hmrime quick (auto) <<<';
/**
 * 部署期统一挂的 translator：date/time 原先只写在 luna_pinyin/double_pinyin 的随包
 * custom 里，其他随包方案（simp/tw/fluency/terra/cangjie5/stroke…）一直没有日期时间。
 * 现在由注入器统一提供三项，随包 custom 里不再手写 translator。
 */
const QUICK_ITEMS: string[] = ['lua_translator@*date', 'lua_translator@*time', 'lua_translator@*quick'];
const QUICK_TAG = 'hmrime-quick-auto';
const QUICK_LIST_KEY = 'engine/translators/+';

/**
 * 摘掉快捷输入注入块：标记块整体删，追加项按行尾标记删；
 * 若 `engine/translators/+:` 下面已没有任何子项，把这个空键也删掉
 * （空/null 列表会让 librime 部署失败）。
 */
function stripQuickBlock(text: string): string {
  const kept: string[] = [];
  let skip = false;
  for (const line of text.split('\n')) {
    const t: string = line.trim();
    if (t === QUICK_BEGIN.trim()) {
      skip = true;
      continue;
    }
    if (t === QUICK_END.trim()) {
      skip = false;
      continue;
    }
    if (skip || line.indexOf(QUICK_TAG) >= 0) {
      continue;
    }
    kept.push(line);
  }
  const out: string[] = [];
  for (let i = 0; i < kept.length; i++) {
    const t: string = stripComment(kept[i]).trim();
    if (t === QUICK_LIST_KEY + ':') {
      // block 形式且没有子项：整行丢掉（否则留一个空列表键）
      const base: number = indentWidth(kept[i]);
      let hasChild: boolean = false;
      for (let j = i + 1; j < kept.length; j++) {
        const ct: string = stripComment(kept[j]).trim();
        if (ct.length === 0) {
          continue;
        }
        if (indentWidth(kept[j]) <= base) {
          break;
        }
        hasChild = true;
        break;
      }
      if (!hasChild) {
        continue;
      }
    }
    out.push(kept[i]);
  }
  return out.join('\n');
}

/** 本次需要补的 translator 行（文件里已有同名项的不重复加） */
function quickItemLines(text: string): string[] {
  const out: string[] = [];
  for (const item of QUICK_ITEMS) {
    if (text.indexOf(item) < 0) {
      out.push('    - ' + item + '  # ' + QUICK_TAG);
    }
  }
  return out;
}

/**
 * 把 date/time/quick 三个 translator 挂进这份 custom（逐个判断，已有不重复加）：
 *  - 已有 block 形式的 `engine/translators/+` → 追加到列表末尾（行尾带标记）；
 *  - 已有 flow 形式 `engine/translators/+: [a, b]` → 展开成 block 再追加；
 *  - 都没有 → 在 `patch:` 后插一个成对标记块。
 */
function injectQuickBlock(text: string): string {
  const items: string[] = quickItemLines(text);
  if (items.length === 0) {
    return text;
  }
  const lines: string[] = text.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const t: string = stripComment(lines[i]).trim();
    if (!t.startsWith(QUICK_LIST_KEY + ':')) {
      continue;
    }
    const after: string = t.substring(QUICK_LIST_KEY.length + 1).trim();
    if (after.length === 0) {
      // block 形式：找到本键的直接子行末尾
      const base: number = indentWidth(lines[i]);
      let last: number = i;
      for (let j = i + 1; j < lines.length; j++) {
        const ct: string = stripComment(lines[j]).trim();
        if (ct.length === 0) {
          continue;
        }
        if (indentWidth(lines[j]) <= base) {
          break;
        }
        last = j;
      }
      for (let k = 0; k < items.length; k++) {
        lines.splice(last + 1 + k, 0, items[k]);
      }
      return lines.join('\n');
    }
    // flow 形式：`[...]` 展开成 block 列表
    if (after.startsWith('[') && after.endsWith(']')) {
      const inner: string = after.substring(1, after.length - 1);
      const expanded: string[] = ['  ' + QUICK_LIST_KEY + ':'];
      for (const raw of inner.split(',')) {
        const v: string = raw.trim();
        if (v.length > 0) {
          expanded.push('    - ' + v);
        }
      }
      for (const it of items) {
        expanded.push(it);
      }
      lines.splice(i, 1);
      for (let k = 0; k < expanded.length; k++) {
        lines.splice(i + k, 0, expanded[k]);
      }
      return lines.join('\n');
    }
    // 其它写法（引用/锚点）不冒险改：留给用户，跳过这一份
    hilog.warn(DOMAIN, TAG, 'quick: unsupported %{public}s form, skip', QUICK_LIST_KEY);
    return text;
  }
  // 没有 translators 键：插成对标记块
  const block: string[] = [QUICK_BEGIN, '  ' + QUICK_LIST_KEY + ':'];
  for (const it of items) {
    block.push(it);
  }
  block.push(QUICK_END);
  const out: string[] = [];
  let inserted: boolean = false;
  for (const line of lines) {
    out.push(line);
    if (!inserted && line.trim() === 'patch:') {
      for (const b of block) {
        out.push(b);
      }
      inserted = true;
    }
  }
  if (!inserted) {
    out.push('patch:');
    for (const b of block) {
      out.push(b);
    }
  }
  return out.join('\n').replace(/\n+$/, '') + '\n';
}

/** 按开关应用快捷输入块（关闭时整体撤回；开启时先摘再挂，保证幂等） */
function applyQuickBlock(text: string, enabled: boolean): string {
  const injected: boolean = text.indexOf(QUICK_TAG) >= 0 || text.indexOf(QUICK_BEGIN) >= 0;
  if (!enabled) {
    return injected ? stripQuickBlock(text) : text;
  }
  return injectQuickBlock(injected ? stripQuickBlock(text) : text);
}

/** 按分组应用模糊音块（空分组 = 整块删除；非空 = 先摘再挂，保证幂等） */
function applyFuzzyBlock(text: string, rules: string[]): string {
  const injected: boolean = text.indexOf(FUZZY_BEGIN) >= 0;
  if (rules.length === 0) {
    return injected ? stripFuzzyBlock(text) : text;
  }
  return injectFuzzyBlock(text, rules);
}

/**
 * 辅助码（rime-lua-aux-code）注入块：独立标记，和模糊音/快捷输入互不清除。
 * 块里的 speller/alphabet 要带 `;`（插件靠它触发提示/学习），从方案本体读取。
 */
const AUX_BEGIN = '  # >>> hmrime aux (auto) >>>';
const AUX_END = '  # <<< hmrime aux (auto) <<<';
const AUX_DEFAULT_DICT = 'ZRM_Aux-code_4.3';

function auxNativeIn(text: string): boolean {
  return text.indexOf('aux_code') >= 0 || text.indexOf('moran_aux') >= 0;
}

/** 摘掉辅助码注入块（保留用户其它 patch） */
function stripAuxBlock(text: string): string {
  const out: string[] = [];
  let skip = false;
  for (const line of text.split('\n')) {
    const t: string = line.trim();
    if (t === AUX_BEGIN.trim()) {
      skip = true;
      continue;
    }
    if (t === AUX_END.trim()) {
      skip = false;
      continue;
    }
    if (!skip) {
      out.push(line);
    }
  }
  return out.join('\n');
}

/** 文本里是否已经有扁平键 key（不解析 YAML，只做行级判断） */
function hasFlatKey(text: string, key: string): boolean {
  for (const raw of text.split('\n')) {
    const t: string = stripComment(raw.replace(/\r$/, '')).trim();
    if (t.startsWith(`${key}:`) || t.startsWith(`"${key}":`)) {
      return true;
    }
  }
  return false;
}

/**
 * 从方案本体取 speller/alphabet（块形式）；去掉引号并确保以 `;` 结尾。
 * 找不到返回空串（此时注入块不带 alphabet 行，避免写坏）。
 */
function auxAlphabetOf(schemaText: string): string {
  const lines: string[] = schemaText.split('\n');
  let inSpeller: boolean = false;
  let baseIndent: number = 0;
  for (const raw of lines) {
    const line: string = stripComment(raw.replace(/\r$/, ''));
    const t: string = line.trim();
    if (t.length === 0) {
      continue;
    }
    if (!inSpeller) {
      if (t === 'speller:') {
        inSpeller = true;
        baseIndent = indentWidth(line);
      }
      continue;
    }
    if (indentWidth(line) <= baseIndent) {
      inSpeller = false;
      continue;
    }
    if (t.startsWith('alphabet:')) {
      let v: string = unquote(t.substring('alphabet:'.length).trim());
      if (v.length === 0) {
        return '';
      }
      if (!v.endsWith(';')) {
        v += ';';
      }
      return v;
    }
  }
  return '';
}

function auxBlockLines(dict: string, alphabet: string, withAlphabet: boolean): string[] {
  const out: string[] = [
    AUX_BEGIN,
    '  "engine/filters/@next": lua_filter@*aux_code',
    `  aux_code/dictionary: ${dict}`,
    '  aux_code/learn_trigger: ";"',
    '  aux_code/no_learn_trigger: ";;"',
    '  aux_code/show_aux_notice: true',
    '  aux_code/update_mode: off'
  ];
  if (withAlphabet && alphabet.length > 0) {
    out.push(`  speller/alphabet: "${alphabet}"`);
  }
  out.push(AUX_END);
  return out;
}

function injectAuxBlock(text: string, dict: string, alphabet: string): string {
  const base: string = stripAuxBlock(text);
  let withAlphabet: boolean = alphabet.length > 0;
  if (withAlphabet && hasFlatKey(base, 'speller/alphabet')) {
    withAlphabet = false;
    hilog.info(DOMAIN, TAG, 'aux alphabet skipped (user custom)');
  }
  const block: string[] = auxBlockLines(dict, alphabet, withAlphabet);
  const src: string[] = base.split('\n');
  const out: string[] = [];
  let inserted: boolean = false;
  for (let i = 0; i < src.length; i++) {
    out.push(src[i]);
    if (!inserted && src[i].trim() === 'patch:') {
      for (const b of block) {
        out.push(b);
      }
      inserted = true;
    }
  }
  if (!inserted) {
    out.push('patch:');
    for (const b of block) {
      out.push(b);
    }
  }
  return out.join('\n').replace(/\n+$/, '') + '\n';
}

/** 按开关应用辅助码块；native 方案（魔然·辅筛）不注入 */
function applyAuxBlock(text: string, enabled: boolean, dict: string, alphabet: string,
  schemaNative: boolean): string {
  const had: boolean = text.indexOf(AUX_BEGIN) >= 0;
  const base: string = had ? stripAuxBlock(text) : text;
  if (!enabled) {
    return had ? base : text;
  }
  if (schemaNative || auxNativeIn(base)) {
    return had ? base : text;
  }
  return injectAuxBlock(base, dict, alphabet);
}

/** 把模糊音 + 快捷输入应用到一份 custom 文件；内容没变返回 false（幂等，不写盘） */
function writePatchedCustom(file: string, rules: string[], quickOn: boolean,
  auxOn: boolean, auxDict: string, alphabet: string, schemaNative: boolean): boolean {
  const text: string = readTextOrEmpty(file);
  let next: string = applyFuzzyBlock(text, rules);
  next = applyQuickBlock(next, quickOn);
  next = applyAuxBlock(next, auxOn, auxDict, alphabet, schemaNative);
  if (next === text) {
    return false;
  }
  const keys: string[] = next.split('\n')
    .filter((l: string) => l.trim().length > 0 && !l.trim().startsWith('#'));
  try {
    // 整份文件只剩空 patch 壳（都是我们注入的）：删掉，别留空壳
    if (keys.length === 0 || (keys.length === 1 && keys[0].trim() === 'patch:')) {
      if (exists(file)) {
        fs.unlinkSync(file);
      }
      return true;
    }
    if (!atomicWriteText(file, next.replace(/\n{3,}/g, '\n\n'))) {
      hilog.error(DOMAIN, TAG, 'patch %{public}s failed', file);
      return false;
    }
    return true;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'patch %{public}s failed: %{public}s', file, friendlyImportError(e as Error));
    return false;
  }
}

/**
 * 部署期注入 / 撤回「模糊音 + 快捷输入」patch（两个块用不同标记，互不清除）。
 *
 * 返回本次真正改动过的文件数。调用点：部署前（RimeEngine.doInit / runRedeploy）与
 * 设置页切换开关后（applyFuzzySetting）。rime-shared 被重铺后会还原成随包版本
 * （注入块消失），所以每次部署前都要重算一遍，不能只依赖"写一次"。
 *
 * 模糊音按当前 `fuzzy_groups`（空 = 关闭；老键 fuzzy=true 已在 Settings 里展开成全部分组）
 * 生成规则；快捷输入按 `quick_input`（默认 true）挂 `lua_translator@*quick`。
 *
 * 用户自己写了 `rime-user/<id>.custom.yaml` 时**不往里注入模糊音规则**（那等于改用户
 * 手写的 algebra，shadow 语义见 docs/模糊音配置.md），只把旧版本可能注入过的模糊块
 * 摘掉，日志记 `fuzzy shadowed by user custom`；快捷输入的 translator 是非破坏性的
 * 列表追加（成对标记，可撤回），仍挂到用户那份上，否则用户自定义过模糊音就永远没有
 * 快捷输入。
 *
 * 其余情况写入哪份 custom（与 librime 的补丁解析顺序一致：用户目录优先）：
 *  1. shared 有同名 custom（随包给内置方案挂 lua_translator/日期时间的那份）→ 注入它；
 *  2. 都没有 → 新建，位置跟方案本体走（用户方案不往 shared 里写）。
 *
 * 幂等性靠「生成结果与原文逐字节比较」：内容没变就不写盘，避免部署指纹无意义地变。
 */
export function syncFuzzyPatches(context: common.Context): number {
  const settings: RimeSettings = loadSettings(context);
  const fuzzyGroups: string = fuzzyGroupsOf(settings);
  const groups: string[] = fuzzyGroups.length > 0 ? fuzzyGroups.split(',') : [];
  const rules: string[] = fuzzyRulesFor(groups);
  const quickOn: boolean = settings.quickInput !== false;
  const auxWant: boolean = settings.auxCode === true;
  const auxDict: string = (settings.auxDict ?? AUX_DEFAULT_DICT).length > 0
    ? (settings.auxDict ?? AUX_DEFAULT_DICT) : AUX_DEFAULT_DICT;
  const shared: string = sharedDir(context);
  const user: string = userDir(context);
  const ids: string[] = deployedSchemaIds(context);
  let touched: number = 0;
  let shadowed: number = 0;
  let auxNative: number = 0;
  for (const id of ids) {
    // 只有方案本体在场才写：schema_list 里可能有已删除方案的残留 id
    const userSchema: string = `${user}/${id}.schema.yaml`;
    const sharedSchema: string = `${shared}/${id}.schema.yaml`;
    if (!exists(userSchema) && !exists(sharedSchema)) {
      continue;
    }
    const schemaText: string = readTextOrEmpty(exists(userSchema) ? userSchema : sharedSchema);
    const alphabet: string = auxAlphabetOf(schemaText);
    const userFile: string = `${user}/${id}.custom.yaml`;
    const sharedFile: string = `${shared}/${id}.custom.yaml`;
    const userHasCustom: boolean = exists(userFile);
    // 新建：跟方案本体走，保证同一套规则（用户方案不往 shared 里写）
    const target: string = userHasCustom ? userFile
      : (exists(sharedFile) ? sharedFile : (exists(userSchema) ? userFile : sharedFile));
    const customNative: boolean = auxNativeIn(stripAuxBlock(readTextOrEmpty(target)));
    const native: boolean = auxNativeIn(schemaText) || customNative;
    let auxOn: boolean = auxWant && !native;
    if (auxWant && native) {
      auxNative++;
      hilog.info(DOMAIN, TAG, 'aux skipped native: %{public}s', id);
    }
    let fileRules: string[] = rules;
    if (userHasCustom) {
      // 用户自带 custom：模糊音让位（只清理旧版本注入的块），快捷/辅助码仍追加
      if (rules.length > 0) {
        shadowed++;
        hilog.info(DOMAIN, TAG, 'fuzzy shadowed by user custom: %{public}s', id);
      }
      fileRules = [];
    }
    if (writePatchedCustom(target, fileRules, quickOn, auxOn, auxDict, alphabet, native)) {
      touched++;
    }
  }
  hilog.info(DOMAIN, TAG,
    'fuzzy=[%{public}s] quick=%{public}s aux=%{public}s native=%{public}d shadowed=%{public}d schemas=%{public}d touched=%{public}d',
    groups.join(','), String(quickOn), String(auxWant), auxNative, shadowed, ids.length, touched);
  return touched;
}

/**
 * 设置页「模糊音」开关的统一入口：落设置 → 请求扩展进程重新部署。
 *
 * 为什么这里**不**直接调 syncFuzzyPatches：这个函数会被设置页（UIAbility 进程）调用，
 * 而 rime-shared 是扩展进程的 filesDir 沙箱（Settings.ets 里记过：两个进程的 filesDir
 * 不是同一个物理目录）。patch 必须写进扩展进程看到的那份 rime-shared，所以实际注入
 * 放在扩展进程的部署路径里做（RimeEngine.doInit / runRedeploy 调 syncFuzzyPatches）。
 *
 * 为什么必须重新部署：`speller/algebra` 是部署期编译进 prism 的（规则决定码表里有哪些
 * 拼写），运行期改不了；所以切换开关后要重跑一次部署才会生效（几秒，词典不重建，
 * 只重编方案配置与 prism）。
 */
export function applyFuzzySetting(context: common.Context, on: boolean): boolean {
  const s: RimeSettings = loadSettings(context);
  s.fuzzy = on === true;
  s.fuzzyGroups = on === true ? ALL_FUZZY_GROUPS : '';
  const saved: boolean = saveSettings(context, s);
  requestRedeploy(context);
  hilog.info(DOMAIN, TAG, 'fuzzy setting -> %{public}s saved=%{public}s', String(on), String(saved));
  return saved;
}

/**
 * 设置页模糊音子页的统一入口：写入分组（逗号分隔）→ 重新部署。
 *
 * 分组串会先规范化（parseFuzzyGroups）：非法 id 丢弃、去重、按固定顺序写盘；
 * 空串 = 关闭（部署期整块删除）。
 */
export function applyFuzzyGroupsSetting(context: common.Context, groups: string): boolean {
  const s: RimeSettings = loadSettings(context);
  const normalized: string = parseFuzzyGroups(groups);
  s.fuzzyGroups = normalized;
  s.fuzzy = normalized.length > 0;
  const saved: boolean = saveSettings(context, s);
  requestRedeploy(context);
  hilog.info(DOMAIN, TAG, 'fuzzy groups -> [%{public}s] saved=%{public}s', normalized, String(saved));
  return saved;
}

/**
 * 设置页「快捷输入」开关的统一入口：写入 quickInput → 重新部署。
 *
 * 走部署而不是运行期判断：`lua_translator@*quick` 挂在方案 custom 里，只有重新部署才会
 * 把 translator 编进方案配置/摘掉；运行期每键判断开关会让每次按键都进 lua。
 */
export function applyQuickInputSetting(context: common.Context, on: boolean): boolean {
  const s: RimeSettings = loadSettings(context);
  s.quickInput = on === true;
  const saved: boolean = saveSettings(context, s);
  requestRedeploy(context);
  hilog.info(DOMAIN, TAG, 'quick input -> %{public}s saved=%{public}s', String(on), String(saved));
  return saved;
}

/**
 * 设置页「辅助码」开关的统一入口：写设置 → 重新部署（部署期注入/摘除 aux 标记块）。
 * 与模糊音/快捷输入一样，patch 必须在扩展进程的部署路径里写（跨进程 filesDir 不同）。
 */
export function applyAuxSetting(context: common.Context, on: boolean): boolean {
  const s: RimeSettings = loadSettings(context);
  s.auxCode = on === true;
  const saved: boolean = saveSettings(context, s);
  requestRedeploy(context);
  hilog.info(DOMAIN, TAG, 'aux code -> %{public}s saved=%{public}s', String(on), String(saved));
  return saved;
}

/** 把常见异常翻译成用户能看懂的短句 */
export function friendlyImportError(e: Error): string {
  const m: string = (e ?? new Error('')).message ?? '';
  const low: string = m.toLowerCase();
  if (low.indexOf('password') >= 0 || low.indexOf('encrypt') >= 0) {
    return '压缩包有密码/加密，暂不支持，请先解压';
  }
  if (low.indexOf('no such file') >= 0 || low.indexOf('enoent') >= 0) {
    return '文件不存在或已被移动';
  }
  if (low.indexOf('permission') >= 0 || low.indexOf('denied') >= 0) {
    return '没有读取权限，换个位置再试';
  }
  if (low.indexOf('unsupported') >= 0 || low.indexOf('format') >= 0) {
    return '不是有效的 zip / yaml，可能是文档或图片';
  }
  if (low.indexOf('no space') >= 0 || low.indexOf('enospc') >= 0) {
    return '存储空间不足';
  }
  return m.length > 0 ? m : '未知错误';
}

/**
 * 删除一个外部方案：从 schema_list 摘掉并删除 schema 文件。
 *
 * 内置方案（RimeEngine.ENABLED_SCHEMAS）不允许删。码表（*.dict.yaml）不删——
 * 可能被别的方案共用，删了会让那些方案部署失败。
 * 用户目录与随包目录都查：老版本的导入物落在 rime-shared，升级后还要能删干净。
 */
export function removeSchema(context: common.Context, id: string): boolean {
  if (id.length === 0) {
    return false;
  }
  let removed = false;
  for (const dir of [userDir(context), sharedDir(context)]) {
    const file: string = `${dir}/${id}.schema.yaml`;
    try {
      if (exists(file)) {
        fs.unlinkSync(file);
        removed = true;
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'remove %{public}s failed: %{public}s', file,
        friendlyImportError(e as Error));
      return false;
    }
  }
  dropFromSchemaList(context, id);
  if (!removed) {
    return false;
  }
  forgetSchema(context, id);
  reconcileSchemas(context);
  hilog.info(DOMAIN, TAG, 'schema removed: %{public}s', id);
  return true;
}

/**
 * 从 default.custom.yaml 的 schema_list 里删掉一个 id（其余条目与注释原样保留）。
 *
 * 两份都查：新版本登记在 `rime-user/`，老版本设备的登记在 `rime-shared/`（升级后要能删干净）。
 * 兼容 `- {schema: x}` / `- schema: x` / `- schema: {name: x}` 三种写法；
 * 只删到行尾，用户给这个条目额外写的嵌套选项（如果有）留在原处。
 */
function dropFromSchemaList(context: common.Context, id: string): void {
  const esc: string = id.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  const patterns: RegExp[] = [
    new RegExp(`[ \\t]*-\\s*\\{\\s*schema:\\s*${esc}\\s*(?:,[^}\\n]*)?\\}\\s*\\n?`, 'g'),
    new RegExp(`[ \\t]*-\\s*schema:\\s*\\{\\s*name:\\s*${esc}\\s*\\}\\s*\\n?`, 'g'),
    new RegExp(`[ \\t]*-\\s*schema:\\s*${esc}\\s*\\n?`, 'g')
  ];
  for (const path of [userDefaultCustomPath(context), `${sharedDir(context)}/${DEFAULT_CUSTOM}`]) {
    const text: string = readTextOrEmpty(path);
    if (text.length === 0) {
      continue;
    }
    let next: string = text;
    for (const p of patterns) {
      next = next.replace(p, '');
    }
    if (next !== text) {
      atomicWriteText(path, next);
    }
  }
}

/** 导入完成后让扩展重跑一次部署（走 settings 的 deploy_seq，和「重新部署」同一条路） */
export function requestRedeploy(context: common.Context): void {
  const s: RimeSettings = loadSettings(context);
  s.deploySeq = (s.deploySeq ?? 0) + 1;
  saveSettings(context, s);
}

/**
 * 导入用户选中的文件。
 *
 * 支持：单个 .yaml/.txt、多个文件、官方/社区方案 .zip 包。
 */
export async function importSchemeFiles(context: common.Context, uris: string[]): Promise<ImportReport> {
  const report: ImportReport = {
    ok: false, imported: [], schemas: [], dicts: [], missing: [], conflicts: [], lua: [], message: ''
  } as ImportReport;
  if (uris.length === 0) {
    report.message = '没有选择文件';
    return report;
  }
  const dir = userDir(context);
  if (!exists(dir)) {
    fs.mkdirSync(dir, true);
  }
  // 真正落进 rime-user 的相对名（zip 解出来的每个文件都记下来，后面据此判断方案/要不要部署）
  const written: string[] = [];
  for (const uri of uris) {
    const name: string = uri.substring(uri.lastIndexOf('/') + 1);
    try {
      if (name.toLowerCase().endsWith('.zip')) {
        const res: ExtractResult = await extractZip(context, uri);
        report.imported.push(`${name}（解压 ${res.files.length + res.lua.length} 个文件）`);
        for (const f of res.files) {
          written.push(f);
        }
        for (const c of res.conflicts) {
          if (report.conflicts.indexOf(c) < 0) {
            report.conflicts.push(c);
          }
        }
        for (const l of res.lua) {
          if (report.lua.indexOf(l) < 0) {
            report.lua.push(l);
          }
        }
      } else {
        // 单文件同样只接受安全相对名：选择器给的 name 万一带路径分隔符，不能直接拼进目标路径
        const safeName: string = safeRel(name);
        if (safeName.length === 0) {
          hilog.warn(DOMAIN, TAG, 'skip unsafe file name: %{public}s', name);
          report.missing.push(`${name} 文件名不合法，已跳过`);
          continue;
        }
        // 与内置方案同名同样跳过，理由见 extractZip 里同名判断的注释
        if (!safeName.includes('/') && safeName.endsWith('.schema.yaml') &&
          exists(`${sharedDir(context)}/${safeName}`)) {
          hilog.warn(DOMAIN, TAG, 'built-in schema exists, skip import: %{public}s', safeName);
          report.conflicts.push(safeName);
          continue;
        }
        copyUri(uri, `${dir}/${safeName}`);
        report.imported.push(safeName);
        written.push(safeName);
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'import %{public}s failed: %{public}s', name, (e as Error).message);
      report.missing.push(`${name} 拷贝失败：${friendlyImportError(e as Error)}`);
    }
  }

  // 落盘校验：解压/拷贝"成功"但文件是 0 字节时（存储不足、源文件被占用），
  // 后面 scanSchemas 不会列它，用户看到的就是「导入后没变化」——这里明确报出来。
  for (const n of written) {
    try {
      if (fs.statSync(`${dir}/${n}`).size <= 0) {
        report.missing.push(`${n} 落盘为空（可能存储空间不足），请重试`);
      }
    } catch (e) {
      report.missing.push(`${n} 未落盘，请重试`);
    }
  }

  // 词库识别：本次写进 rime-user 的 *.dict.yaml（包装用的 hmrime_merged_* 不算用户词库）
  const sharedRime: string = sharedDir(context);
  for (const n of written) {
    const low: string = n.toLowerCase();
    if (n.indexOf('/') >= 0 || !low.endsWith('.dict.yaml')) {
      continue;
    }
    const base: string = n.substring(0, n.length - '.dict.yaml'.length);
    if (base.startsWith('hmrime_merged_')) {
      continue;
    }
    const info: DictHeaderInfo = parseDictText(readTextOrEmpty(`${dir}/${n}`));
    if (info.name.length === 0 || info.name !== base) {
      report.missing.push(`${n}：头部 name（${info.name.length > 0 ? info.name : '空'}）与文件名不一致`);
      continue;
    }
    if (info.entries <= 0) {
      report.missing.push(`${n}：没有词条`);
      continue;
    }
    if (exists(`${sharedRime}/${n}`) || bundledHas(context, n)) {
      report.missing.push(`${n}：同名内置词库，不能覆盖`);
      continue;
    }
    let bytes: number = 0;
    try {
      bytes = fs.statSync(`${dir}/${n}`).size;
    } catch (e) {
      bytes = 0;
    }
    report.dicts.push({
      file: n, name: base, entries: info.entries, bytes: bytes, path: `${dir}/${n}`
    } as ImportedDict);
    hilog.info(DOMAIN, TAG, 'imported dict %{public}s entries=%{public}d', n, info.entries);
  }

  // 只有本次涉及的方案才校验：用户导入 dict 时也要能看到"还缺哪个"
  // 只认目录根下的 *.schema.yaml —— librime 不会去子目录里找方案，
  // 所以 zip 里嵌套的 xxx.schema.yaml 也不算进 schema_list。
  const ids: string[] = [];
  for (const n of written) {
    if (n.indexOf('/') >= 0 || !n.endsWith('.schema.yaml')) {
      continue;
    }
    const base: string = n.substring(0, n.length - '.schema.yaml'.length);
    if (base.length > 0 && ids.indexOf(base) < 0) {
      ids.push(base);
    }
  }
  report.missing = report.missing.concat(validateSchemas(context, ids));

  if (ids.length > 0) {
    // 落盘后立刻确认「导入写到的根」= 「引擎会读的根」（2026-12-15 现场出现两边分叉）
    hilog.info(DOMAIN, TAG, 'import root: %{public}s', rimeRootDiagnostics(context));
    registerSchemas(context, ids);
  }
  // 刷新注册表（记录来源/依赖），再扫已启用列表
  reconcileSchemas(context);
  report.schemas = scanSchemas(context);

  if (report.imported.length === 0) {
    report.message = '没有文件导入成功';
    return report;
  }
  /*
   * 导入后要不要重新部署？
   *
   * 判断依据是「这个文件参不参与 build/ 的编译」：
   *  - lua/*.lua 不参与。方案里的 `lua_translator@*name` / `lua_filter@*name` 只是组件名，
   *    librime-lua 在组件实例化时按 package.path 去 require（modules.cc:56-66），
   *    而 package.path 在 lua 初始化时就已经同时包含 <userDataDir>/lua 与 <sharedDataDir>/lua，
   *    指向的是目录而不是具体文件，所以新写的脚本下次 require 就能被找到，不需要重建码表。
   *  - .schema.yaml / .dict.yaml / .custom.yaml / opencc/* 要参与编译：部署才会把
   *    「方案 + patch」合并编译进 rime-user/build/*.schema.yaml 和 table/prism，
   *    不部署的话方案列表变了、候选还是旧的 —— 必须部署。
   *  - README.txt / LICENSE / 截图这类随包说明文件：librime 不读，只是被拷到 rime-shared，
   *    不算部署输入（否则「只导入一个 lua + 一个 README」的包也会白白重建两分钟）。
   *
   * 因此：只有本次真的往 rime-shared 写了「部署输入」（isDeployInput：yaml / opencc / 老式 dict.txt）
   * 才 requestRedeploy；纯 lua 包、只带说明文档的包都不部署。
   * 已知限制（不在本次范围）：同名 lua 模块若已被当前扩展进程 require 过，会被
   * package.loaded 缓存，重新部署也不会重新加载脚本，需要重启扩展进程才换成新版本。
   */
  const deployInputs: string[] = written.filter((n: string) => isDeployInput(n));
  // 纯词库导入（本次没有新方案）不自动部署：词库要等用户在设置页「应用」后才写包装 dict，
  // 提前部署只会白等一次，而且编译出来的还是旧词库。
  const pureDict: boolean = report.dicts.length > 0 && ids.length === 0;
  const needDeploy: boolean = deployInputs.length > 0 && !pureDict;
  // gram 语法模型：接口预留，暂不实现。文件已落盘，但 octagram 未编译进引擎、也不触发部署。
  const gramFiles: string[] = written.filter((n: string) => n.toLowerCase().endsWith('.gram'));
  if (needDeploy) {
    requestRedeploy(context);
  }
  report.ok = report.missing.length === 0 && report.conflicts.length === 0;
  const names: string[] = report.schemas.map((s: SchemaEntry) => s.label);
  const luaNote: string = report.lua.length > 0 ? `，lua 脚本/资源 ${report.lua.length} 个` : '';
  const gramNote: string = gramFiles.length > 0 ? `，语法模型 ${gramFiles.length} 个（暂未启用）` : '';
  const dictNames: string[] = report.dicts.map((d: ImportedDict) => `${d.name}（${d.entries} 条）`);
  const dictNote: string = dictNames.length > 0 ? `检测到词库 ${dictNames.join('、')}` : '';
  const conflictNote: string = report.conflicts.length > 0
    ? `；${report.conflicts.length} 个方案与内置同名（${report.conflicts.join('、')}），已跳过不覆盖`
    : '';
  // 裸 .txt 拿不准是不是老式码表：不用它触发部署，但要让用户知道可以手动部署（README 这类说明文件不提示）
  const bareTxt: number = written.filter((n: string) => n.toLowerCase().endsWith('.txt') && !isDocFile(n)).length;
  const txtNote: string = (bareTxt > 0 && !needDeploy) ? `另有 ${bareTxt} 个 .txt；若是码表请手动点「重新部署」。` : '';
  if (report.missing.length > 0) {
    report.message = `已导入 ${report.imported.length} 个文件${luaNote}${gramNote}，但有 ${report.missing.length} 处依赖缺失，` +
      '部署会失败；补齐后再点「重新部署」。';
  } else if (!needDeploy) {
    if (pureDict) {
      report.message = `已导入 ${report.imported.length} 个文件${gramNote}；${dictNote}，` +
        '在设置页「输入方案」中应用后再部署。';
    } else if (report.lua.length > 0) {
      report.message = `已导入 lua 脚本/资源 ${report.lua.length} 个${gramNote}（不重建码表，无需部署）。` +
        '若脚本与已加载的模块同名，重启输入法后生效。';
    } else {
      report.message = `已导入 ${report.imported.length} 个文件${gramNote}，没有需要部署的内容。`;
    }
    report.message = report.message + txtNote;
  } else {
    report.message = `已导入 ${report.imported.length} 个文件${luaNote}${gramNote}，已触发部署。当前方案：${names.join('、')}；` +
      '在设置页「输入方案」里选择后即可使用。';
  }
  if (dictNote.length > 0 && !pureDict) {
    report.message = report.message + `；${dictNote}`;
  }
  if (needDeploy && ids.length === 0) {
    report.message = report.message + '（本次没有 .schema.yaml，只更新了码表/配置）';
  }
  report.message = report.message + conflictNote;
  return report;
}