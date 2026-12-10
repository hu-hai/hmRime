import { common } from '@kit.AbilityKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { loadSettings, saveSettings, RimeSettings } from './Settings';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Scheme';

/** 外部导入的一个方案（来自 rime-shared 里的 *.schema.yaml） */
export interface SchemaEntry {
  id: string;
  label: string;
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
  { id: 'double_pinyin', label: '自然码双拼' },
  { id: 'double_pinyin_fuzhu', label: '自然码双拼·辅码' }
];

export const BUILTIN_SCHEMA_IDS: string[] = ['luna_pinyin', 'double_pinyin', 'double_pinyin_fuzhu'];

/** 一次导入的结果，直接展示给用户 */
export interface ImportReport {
  ok: boolean;
  /** 拷贝进来的文件名 */
  imported: string[];
  /** 本次识别到的方案 */
  schemas: SchemaEntry[];
  /** 缺依赖：形如 "xxx.schema.yaml 缺 luna_pinyin.dict.yaml" */
  missing: string[];
  /** 与内置方案同名、因而不覆盖的 yaml（形如 "luna_pinyin.schema.yaml"） */
  conflicts: string[];
  /** 本次写进 rime-user/lua 的脚本（相对 lua/ 的路径） */
  lua: string[];
  /** 给用户看的一句话结论 */
  message: string;
}

export function sharedDir(context: common.Context): string {
  return `${context.filesDir}/rime-shared`;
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
  return `${context.filesDir}/rime-user`;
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

function schemaLabel(id: string, text: string): string {
  const name = scalar(text, 'name');
  const base = name.length > 0 ? name : id;
  // 官方方案的 name 多带 "- 某某" 后缀，取首段更清爽
  const cut = base.indexOf(' - ');
  return cut > 0 ? base.substring(0, cut) : base;
}

/**
 * 会被 librime 真正部署的方案 id = default.yaml 的 schema_list，被 default.custom.yaml 的
 * patch 覆盖（librime 只编译启用列表里的方案）。
 *
 * 扫描磁盘时以它为准：rime-shared 里有 `stroke.schema.yaml` 这种「随包附带但没启用」的方案，
 * 也允许存在用户手工塞进去、没登记进 schema_list 的 yaml —— 这些列进设置页就是死按钮：
 * 点了只写设置，引擎侧 selectSchema 失败、候选还是原来那个。
 */
function deployedSchemaIds(context: common.Context): string[] {
  const dir: string = sharedDir(context);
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
  try {
    const custom: string = readText(`${dir}/default.custom.yaml`);
    const patch: RegExpExecArray | null = new RegExp('^patch:\\s*$([\\s\\S]*)', 'm').exec(custom);
    const body: string = patch !== null ? patch[1] : '';
    if (new RegExp('^\\s*schema_list:\\s*$', 'm').test(body)) {
      collect(body);
    }
  } catch (e) {
    // 没有 default.custom.yaml：退回 default.yaml
  }
  if (ids.length === 0) {
    try {
      collect(readText(`${dir}/default.yaml`));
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
export function scanSchemas(context: common.Context): SchemaEntry[] {
  const out: SchemaEntry[] = [];
  const seen: string[] = [];
  const deployed: string[] = deployedSchemaIds(context);
  // id -> 所在目录（先扫用户目录，后扫随包目录不覆盖，保证「用户目录优先」）
  const files: Map<string, string> = new Map<string, string>();
  const user: string = userDir(context);
  for (const dir of [user, sharedDir(context)]) {
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (e) {
      // 用户目录可能还没建（没导入过东西），跳过
      continue;
    }
    for (const n of names) {
      if (!n.endsWith('.schema.yaml')) {
        continue;
      }
      const id: string = n.substring(0, n.length - '.schema.yaml'.length);
      if (id.length > 0 && !files.has(id)) {
        files.set(id, dir);
      }
    }
  }

  for (const b of BUILTIN_SCHEMAS) {
    if (seen.indexOf(b.id) >= 0) {
      continue;
    }
    let label: string = b.label;
    const dir: string | undefined = files.get(b.id);
    if (dir !== undefined) {
      try {
        label = schemaLabel(b.id, readText(`${dir}/${b.id}.schema.yaml`));
      } catch (e) {
        // 读不出就用表里的名字
      }
    }
    seen.push(b.id);
    out.push({ id: b.id, label: label } as SchemaEntry);
  }

  const extra: SchemaEntry[] = [];
  files.forEach((dir: string, id: string) => {
    if (seen.indexOf(id) >= 0) {
      return;
    }
    // 随包目录里未启用的方案不列（见函数注释第 3 条）
    if (dir !== user && deployed.indexOf(id) < 0) {
      return;
    }
    let label: string = id;
    try {
      label = schemaLabel(id, readText(`${dir}/${id}.schema.yaml`));
    } catch (e) {
      // 读不出就退回 id
    }
    extra.push({ id: id, label: label } as SchemaEntry);
  });
  extra.sort((a: SchemaEntry, b: SchemaEntry) => a.id.localeCompare(b.id));
  for (const e of extra) {
    seen.push(e.id);
    out.push(e);
  }
  hilog.info(DOMAIN, TAG, 'scanSchemas deployed=%{public}d onDisk=%{public}d listed=%{public}s',
    deployed.length, files.size, out.map((s: SchemaEntry) => s.id).join(','));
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
  const tmpZip = `${context.filesDir}/import.zip`;
  const tmpDir = `${context.filesDir}/import-unzip`;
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
      const luaRel: string = safeLuaRel(childRel);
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
    if (rel.includes('/') && !rel.startsWith('opencc/')) {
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
      if (!existsInRime(context, file) && !existsInRime(context, `opencc/${d}`)) {
        missing.push(`${id}.schema.yaml 缺 ${file}`);
      }
    }
    const occ: string = scalar(text, 'opencc_config');
    if (occ.length > 0 && !existsInRime(context, `opencc/${occ}`) && !existsInRime(context, occ)) {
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
 * 把方案写进 default.custom.yaml 的 schema_list（已存在的跳过）。
 *
 * 两个坑（都是真机上会丢菜单的）：
 *  1. 随包的 default.custom.yaml 用 flow 风格 `- {schema: luna_pinyin}` 写列表，
 *     旧正则只认 `- schema:`，于是"已有的内置方案"被当空气，重写后列表只剩新导入的那个
 *     —— 内置方案从菜单消失。
 *  2. 这个文件同时存放 patch 的其它键（menu/page_size 由 RimeEngine.writePageSizePatch 写）。
 *     旧实现从 `patch:` 起整段重写，会把 page_size 抹掉。现在只替换 `schema_list:` 那一段。
 */
function registerSchemas(context: common.Context, ids: string[]): number {
  const path = `${sharedDir(context)}/default.custom.yaml`;
  let text: string = '';
  if (exists(path)) {
    try {
      text = readText(path);
    } catch (e) {
      text = '';
    }
  }
  const listed: string[] = listedSchemas(text);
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

  const lines: string[] = text.split('\n');
  const out: string[] = [];
  let rewritten = false;
  let i = 0;
  while (i < lines.length) {
    const line: string = lines[i];
    const body: string = line.replace(/^[ \t]+/, '');
    if (!rewritten && body === 'schema_list:') {
      // 跳过旧列表项：4 空格缩进的、或以 `-` 开头的（缩进 ≥2）都算；遇到下一个键就停
      i++;
      while (i < lines.length) {
        const next: string = lines[i];
        const nextBody: string = next.replace(/^[ \t]+/, '');
        const indent: number = next.length - nextBody.length;
        if (nextBody.length === 0) {
          i++;
          continue;
        }
        if (indent >= 4 || (nextBody.startsWith('-') && indent >= 2)) {
          i++;
          continue;
        }
        break;
      }
      out.push('  schema_list:');
      for (const id of all) {
        out.push(`    - {schema: ${id}}`);
      }
      rewritten = true;
      continue;
    }
    out.push(line);
    i++;
  }
  if (!rewritten) {
    if (text.indexOf('patch:') < 0) {
      out.push('patch:');
    }
    out.push('  schema_list:');
    for (const id of all) {
      out.push(`    - {schema: ${id}}`);
    }
  }
  let joined: string = out.join('\n').replace(/\n{3,}/g, '\n\n');
  if (!joined.endsWith('\n')) {
    joined = joined + '\n';
  }
  writeText(path, joined);
  hilog.info(DOMAIN, TAG, 'schema_list -> %{public}d 个（新增 %{public}d）', all.length, added.length);
  return added.length;
}

/**
 * 保证内置方案都在 schema_list 里（幂等）。
 *
 * 用在两处：数据重铺之后（随包 default.custom.yaml 覆盖了设备上的旧清单），以及每次
 * 引擎启动（设备上可能留着旧版本清单，少登记了后来新增的方案 —— 那就是设置页少一项的来源）。
 * 返回本次补登记的数量；0 表示清单本来就完整。
 */
export function registerAllBuiltins(context: common.Context): number {
  return registerSchemas(context, BUILTIN_SCHEMA_IDS);
}

/**
 * 重铺 rime-shared 之后，把 rime-user 里的方案重新登记进 schema_list。
 *
 * 为什么需要：schema_list 的 patch 写在 `rime-shared/default.custom.yaml`——那是应用侧
 * 唯一的补丁入口（RimeEngine 的 menu/page_size 也写这个文件，inputmethod/** 里也读它），
 * 所以不能搬去用户目录。而重铺 rime-shared 会把这个文件还原成随包版本；用户导入的
 * yaml 还在 rime-user，但不登记就会从菜单里消失、部署也不会编译它。
 *
 * 由 EngineData.prepareRimeData 在每次重铺后调用；返回重新登记的方案数。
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

/**
 * 模糊音规则（双向）。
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
const FUZZY_RULES: string[] = [
  'fuzz/^zh/z/',
  'fuzz/^z/zh/',
  'fuzz/^ch/c/',
  'fuzz/^c/ch/',
  'fuzz/^sh/s/',
  'fuzz/^s/sh/',
  'fuzz/^n/l/',
  'fuzz/^l/n/',
  'fuzz/ing$/in/',
  'fuzz/in$/ing/',
  'fuzz/ang$/an/',
  'fuzz/an$/ang/'
];

/**
 * 模糊音注入块（含起止标记）。
 *
 * 写法要点（见 third_party/src/librime-1.18.0/src/rime/config_data.cc:108-153）：
 *  - 用 `speller/algebra/@before N` 往列表头**插入**，不能整体替换 `speller/algebra`
 *    ——双拼方案的 algebra 里有 derive/abbrev 规则，替换掉就没有双拼编码了。
 *  - 必须插在 scheme 自带规则**之前**：模糊音要在「全拼拼写」上先生成变体，
 *    再交给双拼的 derive 规则编码，否则变体是双拼码、匹配不上。
 *  - 序号补零到两位：patch 的 key 按字典序应用（ConfigMap 有序），
 *    "@before 10" 若排在 "@before 2" 前面，插入顺序就乱了。
 */
function fuzzyBlockLines(): string[] {
  const out: string[] = [FUZZY_BEGIN];
  for (let i = 0; i < FUZZY_RULES.length; i++) {
    const idx: string = (i < 10 ? '0' : '') + i;
    out.push(`  "speller/algebra/@before ${idx}": "${FUZZY_RULES[i]}"`);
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
function injectFuzzyBlock(text: string): string {
  const lines: string[] = stripFuzzyBlock(text).split('\n');
  const block: string[] = fuzzyBlockLines();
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
 * 按当前设置（Settings.fuzzy）注入 / 撤回模糊音 patch。
 *
 * 返回本次真正改动过的文件数。调用点：部署前（RimeEngine.doInit / runRedeploy）与
 * 设置页切换开关后（applyFuzzySetting）。rime-shared 被重铺后会还原成随包版本
 * （注入块消失），所以每次部署前都要重算一遍，不能只依赖"写一次"。
 *
 * 容器是 `<rime-shared>/<方案 id>.custom.yaml`：librime 读方案补丁走 ResourceResolver
 * 的「用户目录优先」，所以用户自己在 rime-user 里写的同名 custom 会遮蔽这一份——
 * 那种情况下模糊音不生效，这里记一条日志便于排查，不去改用户的文件。
 */
export function syncFuzzyPatches(context: common.Context): number {
  const enabled: boolean = loadSettings(context).fuzzy === true;
  const dir: string = sharedDir(context);
  const ids: string[] = deployedSchemaIds(context);
  let touched = 0;
  for (const id of ids) {
    // 只有方案本体在场才写：schema_list 里可能有已删除方案的残留 id
    if (!exists(`${dir}/${id}.schema.yaml`)) {
      continue;
    }
    const file: string = `${dir}/${id}.custom.yaml`;
    let text: string = '';
    try {
      if (exists(file)) {
        text = readText(file);
      }
    } catch (e) {
      text = '';
    }
    const injected: boolean = text.indexOf(FUZZY_BEGIN) >= 0;
    if (enabled && !injected) {
      try {
        writeText(file, injectFuzzyBlock(text));
        touched++;
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'fuzzy patch %{public}s failed: %{public}s', id,
          friendlyImportError(e as Error));
        continue;
      }
    } else if (!enabled && injected) {
      const next: string = stripFuzzyBlock(text);
      const keys: string[] = next.split('\n')
        .filter((l: string) => l.trim().length > 0 && !l.trim().startsWith('#'));
      try {
        // 整份文件原本就是空 patch 壳（只有我们注入过）：删掉，别留空壳
        if (keys.length === 0 || (keys.length === 1 && keys[0].trim() === 'patch:')) {
          fs.unlinkSync(file);
        } else {
          writeText(file, next.replace(/\n{3,}/g, '\n\n'));
        }
        touched++;
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'fuzzy remove %{public}s failed: %{public}s', id,
          friendlyImportError(e as Error));
      }
      continue;
    }
    if (enabled && exists(`${userDir(context)}/${id}.custom.yaml`)) {
      hilog.warn(DOMAIN, TAG, 'fuzzy shadowed by user custom: %{public}s', id);
    }
  }
  hilog.info(DOMAIN, TAG, 'fuzzy=%{public}s schemas=%{public}d touched=%{public}d',
    String(enabled), ids.length, touched);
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
  const saved: boolean = saveSettings(context, s);
  requestRedeploy(context);
  hilog.info(DOMAIN, TAG, 'fuzzy setting -> %{public}s saved=%{public}s', String(on), String(saved));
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
  hilog.info(DOMAIN, TAG, 'schema removed: %{public}s', id);
  return true;
}

/** 从 default.custom.yaml 的 patch/schema_list 里删掉一个 id（其余条目原样保留） */
function dropFromSchemaList(context: common.Context, id: string): void {
  const path: string = `${sharedDir(context)}/default.custom.yaml`;
  if (!exists(path)) {
    return;
  }
  const text: string = readText(path);
  const pattern = new RegExp(`\\n\\s*-\\s*schema:\\s*${id.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\s*`, 'g');
  const next: string = text.replace(pattern, '\n');
  if (next !== text) {
    writeText(path, next);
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
    ok: false, imported: [], schemas: [], missing: [], conflicts: [], lua: [], message: ''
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
    registerSchemas(context, ids);
  }
  // 放在 registerSchemas 之后：新方案刚登记进 schema_list，这里才扫得到（scanSchemas 只列已启用的）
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
  const needDeploy: boolean = deployInputs.length > 0;
  if (needDeploy) {
    requestRedeploy(context);
  }
  report.ok = report.missing.length === 0 && report.conflicts.length === 0;
  const names: string[] = report.schemas.map((s: SchemaEntry) => s.label);
  const luaNote: string = report.lua.length > 0 ? `，lua 脚本 ${report.lua.length} 个` : '';
  const conflictNote: string = report.conflicts.length > 0
    ? `；${report.conflicts.length} 个方案与内置同名（${report.conflicts.join('、')}），已跳过不覆盖`
    : '';
  // 裸 .txt 拿不准是不是老式码表：不用它触发部署，但要让用户知道可以手动部署（README 这类说明文件不提示）
  const bareTxt: number = written.filter((n: string) => n.toLowerCase().endsWith('.txt') && !isDocFile(n)).length;
  const txtNote: string = (bareTxt > 0 && !needDeploy) ? `另有 ${bareTxt} 个 .txt；若是码表请手动点「重新部署」。` : '';
  if (report.missing.length > 0) {
    report.message = `已导入 ${report.imported.length} 个文件${luaNote}，但有 ${report.missing.length} 处依赖缺失，` +
      '部署会失败；补齐后再点「重新部署」。';
  } else if (!needDeploy) {
    if (report.lua.length > 0) {
      report.message = `已导入 lua 脚本 ${report.lua.length} 个（不重建码表，无需部署）。` +
        '若脚本与已加载的模块同名，重启输入法后生效。';
    } else {
      report.message = `已导入 ${report.imported.length} 个文件，没有需要部署的内容。`;
    }
    report.message = report.message + txtNote;
  } else {
    report.message = `已导入 ${report.imported.length} 个文件${luaNote}，已触发部署。当前方案：${names.join('、')}；` +
      '在设置页「输入方案」里选择后即可使用。';
  }
  if (needDeploy && ids.length === 0) {
    report.message = report.message + '（本次没有 .schema.yaml，只更新了码表/配置）';
  }
  report.message = report.message + conflictNote;
  return report;
}