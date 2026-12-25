/**
 * 方案注册表 —— 全应用唯一的「方案来源 + 状态 + 依赖 + 当前生效方案」数据源。
 *
 * 为什么需要（2026-12-23 重构）：此前「内置 / 随包 / 导入」三类方案靠
 * `BUILTIN_SCHEMA_IDS` 硬编码 + `scanSchemas`/`bundledSchemas` 各扫一遍目录/rawfile
 * 派生，三处口径不一致（真机：状态栏 3 个、设置页 2 个）；「当前方案」又有三份互相
 * 打架的状态（`hmrime/schema` 设置文件、librime `user.yaml` 的 previously_selected、
 * 引擎运行态 `schemaId()`）。本文件把这三件事收敛到一份 sidecar JSON：
 *
 *   `<rime-user>/hmrime-schemas.json`
 *
 * librime 不读它，纯我们自己的书。每个方案记：
 *   - source：builtin（内置预置）/ bundled（随包未启用）/ imported（外部导入）；
 *   - listed：是否已登记进 `default.custom.yaml` 的 schema_list；
 *   - built：build/ 里是否已有 `<id>.schema.yaml` 编译产物；
 *   - luaDeps / gramDeps / dictDeps：方案引用的 lua 脚本 / 语法模型 / 词典；
 *   - schemaPath：源 yaml 落在 user 还是 shared 目录；
 *   - importedAt：导入时间戳（builtin/bundled 为 0）。
 *
 * 写操作一律「先写注册表 → 同步 schema_list → 需要时 requestRedeploy」：schema_list
 * 仍是 librime 部署的唯一权威，注册表只是它的镜像 + 附加元数据；reconcile 在启动/
 * 导入/删除/部署后重算 listed/built/name，但保留 source/importedAt/依赖。
 *
 * 本文件是**叶子模块**：只 import `RimeConfigWriter`（路径常量 + 原子写），
 * 不 import Settings / SchemeImport / RimeEngine，避免任何循环依赖。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BUILTIN_SCHEMA_IDS, DEFAULT_CUSTOM, atomicWriteText, readTextOrEmpty,
  rimeUserDir, rimeSharedDir, userDefaultCustomPath } from './RimeConfigWriter';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Registry';

const REGISTRY_FILE = 'hmrime-schemas.json';

/** 方案来源：内置预置 / 随包未启用 / 外部导入 */
export type SchemaSource = 'builtin' | 'bundled' | 'imported';

/** 注册表里一条方案记录 */
export interface SchemaRecord {
  id: string;
  name: string;
  source: SchemaSource;
  listed: boolean;
  built: boolean;
  luaDeps: string[];
  gramDeps: string[];
  dictDeps: string[];
  /** 源 schema.yaml 落在 'user' 还是 'shared' */
  schemaPath: string;
  /** 导入时间戳（ms）；builtin/bundled 恒 0 */
  importedAt: number;
}

/** 注册表整体：version 用于将来结构升级；active 是「当前生效方案」的持久镜像 */
export interface SchemaRegistry {
  version: number;
  active: string;
  entries: SchemaRecord[];
}

/** 从 JSON 反序列化出来的原始结构（字段可能缺失，读回来要逐个校验） */
interface RegistryRaw {
  version?: number;
  active?: string;
  entries?: SchemaRecord[];
}

function registryPath(context: common.Context): string {
  return `${rimeUserDir(context)}/${REGISTRY_FILE}`;
}

/** 读注册表；文件缺失/损坏一律返回空表，不抛（首次使用、老版本升级都会走到） */
export function readRegistry(context: common.Context): SchemaRegistry {
  let text: string = '';
  try {
    text = readTextOrEmpty(registryPath(context));
  } catch (e) {
    return { version: 1, active: '', entries: [] };
  }
  if (text.trim().length === 0) {
    return { version: 1, active: '', entries: [] };
  }
  try {
    const raw: RegistryRaw = JSON.parse(text) as RegistryRaw;
    const out: SchemaRegistry = {
      version: raw.version !== undefined && raw.version !== null ? raw.version : 1,
      active: typeof raw.active === 'string' ? raw.active : '',
      entries: []
    };
    const list: SchemaRecord[] = raw.entries ?? [];
    for (const e of list) {
      if (e === undefined || e === null || typeof e.id !== 'string' || e.id.length === 0) {
        continue;
      }
      out.entries.push({
        id: e.id,
        name: typeof e.name === 'string' ? e.name : e.id,
        source: e.source === 'bundled' || e.source === 'imported' ? e.source : 'builtin',
        listed: e.listed === true,
        built: e.built === true,
        luaDeps: Array.isArray(e.luaDeps) ? e.luaDeps : [],
        gramDeps: Array.isArray(e.gramDeps) ? e.gramDeps : [],
        dictDeps: Array.isArray(e.dictDeps) ? e.dictDeps : [],
        schemaPath: e.schemaPath === 'shared' ? 'shared' : 'user',
        importedAt: typeof e.importedAt === 'number' ? e.importedAt : 0
      });
    }
    return out;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'registry parse failed: %{public}s', String(e));
    return { version: 1, active: '', entries: [] };
  }
}

/** 原子写注册表（失败只记日志，不抛——注册表丢了可由 reconcile 重建） */
export function writeRegistry(context: common.Context, reg: SchemaRegistry): void {
  try {
    const text: string = JSON.stringify(reg);
    atomicWriteText(registryPath(context), text);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'registry write failed: %{public}s', String(e));
  }
}

/** 更新 active 并写盘（幂等；与当前一致则不动文件） */
export function setActiveSchema(context: common.Context, id: string): void {
  const reg: SchemaRegistry = readRegistry(context);
  if (reg.active === id) {
    return;
  }
  reg.active = id;
  writeRegistry(context, reg);
}

/** 当前生效方案（注册表镜像）；没有则空串，调用方回落 settings 文件 */
export function activeSchema(context: common.Context): string {
  return readRegistry(context).active;
}

/** 记录一次导入（合并/新建条目 + 依赖）；导入时间只在首次设置 */
export function recordImportedSchema(context: common.Context, id: string, name: string,
  lua: string[], gram: string[], dict: string[]): void {
  const reg: SchemaRegistry = readRegistry(context);
  let found: SchemaRecord | undefined = undefined;
  for (const e of reg.entries) {
    if (e.id === id) {
      found = e;
      break;
    }
  }
  if (found === undefined) {
    reg.entries.push({
      id: id, name: name.length > 0 ? name : id, source: 'imported',
      listed: true, built: false, luaDeps: lua, gramDeps: gram, dictDeps: dict,
      schemaPath: 'user', importedAt: Date.now()
    });
  } else {
    found.name = name.length > 0 ? name : found.name;
    found.luaDeps = lua;
    found.gramDeps = gram;
    found.dictDeps = dict;
    if (found.importedAt === 0) {
      found.importedAt = Date.now();
    }
  }
  writeRegistry(context, reg);
}

/** 删除一条记录（幂等；文件删除由 SchemeImport.removeSchema 负责） */
export function forgetSchema(context: common.Context, id: string): void {
  const reg: SchemaRegistry = readRegistry(context);
  const next: SchemaRecord[] = [];
  for (const e of reg.entries) {
    if (e.id !== id) {
      next.push(e);
    }
  }
  if (next.length === reg.entries.length) {
    return;
  }
  reg.entries = next;
  writeRegistry(context, reg);
}

// ---------------------------------------------------------------- reconcile 的取真值助手

/** rawfile/rime/MANIFEST.json 里随包带出的 *.schema.yaml 方案 id */
function manifestSchemaIds(context: common.Context): string[] {
  const out: string[] = [];
  try {
    const raw: Uint8Array = context.resourceManager.getRawFileContentSync('rime/MANIFEST.json');
    const text: string = util.TextDecoder.create('utf-8').decodeToString(raw);
    const re = /"([A-Za-z0-9_.\-]+)\.schema\.ya?ml"/g;
    let m: RegExpExecArray | null = re.exec(text);
    while (m !== null) {
      if (out.indexOf(m[1]) < 0) {
        out.push(m[1]);
      }
      m = re.exec(text);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'manifest schema ids read failed: %{public}s', String(e));
  }
  return out;
}

/** rawfile 里的随包方案 yaml 文本（读不到返回空；用于取可读 name / 依赖） */
function rawfileSchemaText(context: common.Context, id: string): string {
  try {
    const raw: Uint8Array = context.resourceManager.getRawFileContentSync(`rime/${id}.schema.yaml`);
    return util.TextDecoder.create('utf-8').decodeToString(raw);
  } catch (e) {
    return '';
  }
}

/** 目录根下 *.schema.yaml 的方案 id（文件存在性判断，缺目录返回空） */
function dirSchemaIds(dir: string): string[] {
  const out: string[] = [];
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    return out;
  }
  for (const n of names) {
    if (n.endsWith('.schema.yaml') || n.endsWith('.schema.yml')) {
      const cut: number = n.lastIndexOf('.schema.');
      const id: string = cut > 0 ? n.substring(0, cut) : '';
      if (id.length > 0 && out.indexOf(id) < 0) {
        out.push(id);
      }
    }
  }
  return out;
}

/** schema_list 里已登记的方案 id（`- schema: x` / `- {schema: x}` 都认） */
function listedSchemaIds(text: string): string[] {
  const out: string[] = [];
  const re = /-\s*(?:\{\s*)?schema\s*:\s*([A-Za-z0-9_.\-]+)/g;
  let m: RegExpExecArray | null = re.exec(text);
  while (m !== null) {
    if (out.indexOf(m[1]) < 0) {
      out.push(m[1]);
    }
    m = re.exec(text);
  }
  return out;
}

/** 设置文件里「想要的方案」：hmrime/schema 优先，否则 schema_list 末项 */
function wantedSchema(text: string): string {
  let liked: string = '';
  let lastListed: string = '';
  for (const raw of text.split('\n')) {
    const line: string = raw.replace(/\r$/, '').trim();
    if (line.length === 0) {
      continue;
    }
    const listed: RegExpMatchArray | null = line.match(/^-\s*\{?\s*schema\s*:\s*([A-Za-z0-9_.\-]+)/);
    if (listed !== null) {
      lastListed = listed[1];
      continue;
    }
    const own: RegExpMatchArray | null = line.match(/^(?:hmrime\/)?schema\s*:\s*([A-Za-z0-9_.\-]+)\s*$/);
    if (own !== null) {
      liked = own[1];
    }
  }
  return liked.length > 0 ? liked : lastListed;
}

/** yaml 里第一个匹配键的标量值（去掉引号与行尾注释） */
function scalarOf(text: string, key: string): string {
  const re = new RegExp(`(?:^|\\n)\\s*${key}\\s*:\\s*([^\\n#]+)`);
  const m: RegExpExecArray | null = re.exec(text);
  if (m === null) {
    return '';
  }
  return m[1].trim().replace(/^['"]|['"]$/g, '');
}

/** 读 yaml 顶层的 schema/name 显示名（取首段，去掉官方 "xxx - 后缀"） */
function schemaNameOf(text: string): string {
  const name: string = scalarOf(text, 'name');
  const base: string = name.length > 0 ? name : '';
  if (base.length === 0) {
    return '';
  }
  const cut: number = base.indexOf(' - ');
  return cut > 0 ? base.substring(0, cut) : base;
}

/** 解析方案依赖：lua 脚本 / 语法模型 / 词典 */
function parseSchemaDeps(text: string): [string[], string[], string[]] {
  const lua: string[] = [];
  const gram: string[] = [];
  const dict: string[] = [];
  const luaRe = /lua_(?:translator|filter)@([A-Za-z0-9_.\-]+)/g;
  let m: RegExpExecArray | null = luaRe.exec(text);
  while (m !== null) {
    if (lua.indexOf(m[1]) < 0) {
      lua.push(m[1]);
    }
    m = luaRe.exec(text);
  }
  const gramVal: string = scalarOf(text, 'grammar');
  if (gramVal.length > 0 && gram.indexOf(gramVal) < 0) {
    gram.push(gramVal);
  }
  const dRe = /(?:^|\n)\s*dictionary\s*:\s*([^\n#]+)/g;
  m = dRe.exec(text);
  while (m !== null) {
    const d: string = m[1].trim().replace(/^['"]|['"]$/g, '');
    if (d.length > 0 && dict.indexOf(d) < 0) {
      dict.push(d);
    }
    m = dRe.exec(text);
  }
  return [lua, gram, dict];
}

/**
 * 重算注册表：从真值（rawfile 清单 + 目录 + schema_list + build 产物）重建每个方案的
 * listed/built/name，但保留 source/importedAt 与依赖；active 缺失时回落设置文件里的
 * wantedSchema。写盘后返回最新注册表。
 */
/**
 * 读 librime `user.yaml` 里的 `var/previously_selected_schema`。
 *
 * 这是**引擎实际选中**的方案（RimeSelectSchema / 方案选单 Ctrl+` 都会写它），
 * 比设置文件里的「期望值」可靠：用户在设置页点了未编译的随包方案时，设置文件会写它，
 * 但 selectSchema 失败、user.yaml 仍是旧方案——「当前」应以 user.yaml 为准。
 */
export function userSelectedSchema(context: common.Context): string {
  try {
    const text: string = readTextOrEmpty(`${rimeUserDir(context)}/user.yaml`);
    if (text.length === 0) {
      return '';
    }
    const m: RegExpExecArray | null =
      /previously_selected_schema\s*:\s*([A-Za-z0-9_.\-]+)/.exec(text);
    return m !== null ? m[1] : '';
  } catch (e) {
    return '';
  }
}

/** 当前实际生效方案：user.yaml 的选择优先，其次注册表 active */
export function currentEffectiveSchema(context: common.Context): string {
  const sel: string = userSelectedSchema(context);
  return sel.length > 0 ? sel : readRegistry(context).active;
}

export function reconcileSchemas(context: common.Context): SchemaRegistry {
  const userDir: string = rimeUserDir(context);
  const sharedDir: string = rimeSharedDir(context);
  const prev: SchemaRegistry = readRegistry(context);

  const builtin: string[] = BUILTIN_SCHEMA_IDS.slice();
  const bundled: string[] = manifestSchemaIds(context);
  const userFiles: string[] = dirSchemaIds(userDir);
  const sharedFiles: string[] = dirSchemaIds(sharedDir);

  // schema_list：用户目录优先，缺失时用 shared 版（与 librime 的 FallbackResourceResolver 一致）
  let listText: string = readTextOrEmpty(userDefaultCustomPath(context));
  if (listedSchemaIds(listText).length === 0) {
    listText = readTextOrEmpty(`${sharedDir}/${DEFAULT_CUSTOM}`);
  }
  const listed: string[] = listedSchemaIds(listText);

  // 需要处理的 id 全集：内置 ∪ 随包 ∪ 用户导入 ∪ 已登记残留
  const allIds: string[] = [];
  const pushId = (id: string): void => {
    if (allIds.indexOf(id) < 0) {
      allIds.push(id);
    }
  };
  for (const id of builtin) {
    pushId(id);
  }
  for (const id of bundled) {
    pushId(id);
  }
  for (const id of userFiles) {
    pushId(id);
  }
  for (const id of listed) {
    pushId(id);
  }

  // 保留旧记录的 source/importedAt/依赖，供下面合并
  const prevMap: Map<string, SchemaRecord> = new Map<string, SchemaRecord>();
  for (const e of prev.entries) {
    prevMap.set(e.id, e);
  }

  const entries: SchemaRecord[] = [];
  for (const id of allIds) {
    const inUser: boolean = userFiles.indexOf(id) >= 0;
    const inShared: boolean = sharedFiles.indexOf(id) >= 0;
    if (!inUser && !inShared && bundled.indexOf(id) < 0 && builtin.indexOf(id) < 0) {
      continue;
    }
    let source: SchemaSource;
    if (builtin.indexOf(id) >= 0) {
      source = 'builtin';
    } else if (bundled.indexOf(id) >= 0) {
      source = 'bundled';
    } else {
      source = 'imported';
    }
    // 读名字：用户目录优先，其次 shared，其次旧记录
    let text: string = '';
    const probeDirs: string[] = inUser ? [`${userDir}`, `${sharedDir}`] : [`${sharedDir}`, `${userDir}`];
    for (const d of probeDirs) {
      try {
        text = fs.readTextSync(`${d}/${id}.schema.yaml`);
        if (text.length > 0) {
          break;
        }
      } catch (e) {
        text = '';
      }
    }
    // 随包方案：共享根在设置进程里可能读不到（根不一致），直接读 rawfile 里的随包 yaml，
    // 保证「随包方案」列表显示可读名称（如「智能ABC双拼」）而不是 double_pinyin_abc。
    if (text.length === 0 && source === 'bundled') {
      text = rawfileSchemaText(context, id);
    }
    const prevRec: SchemaRecord | undefined = prevMap.get(id);
    let luaDeps: string[] = [];
    let gramDeps: string[] = [];
    let dictDeps: string[] = [];
    if (text.length > 0) {
      const parsed: string[][] = parseSchemaDeps(text);
      luaDeps = parsed[0].filter((x: string) => x.length > 0);
      gramDeps = parsed[1].filter((x: string) => x.length > 0);
      dictDeps = parsed[2].filter((x: string) => x.length > 0);
    }
    let built: boolean = false;
    try {
      built = fs.statSync(`${userDir}/build/${id}.schema.yaml`).size >= 32;
    } catch (e) {
      built = false;
    }
    const name: string = text.length > 0 ? (schemaNameOf(text) || (prevRec !== undefined ? prevRec.name : id))
      : (prevRec !== undefined ? prevRec.name : id);
    entries.push({
      id: id,
      name: name,
      source: source,
      listed: listed.indexOf(id) >= 0,
      built: built,
      luaDeps: luaDeps,
      gramDeps: gramDeps,
      dictDeps: dictDeps,
      schemaPath: inUser ? 'user' : 'shared',
      importedAt: prevRec !== undefined ? prevRec.importedAt : 0
    });
  }
  entries.sort((a: SchemaRecord, b: SchemaRecord) => {
    const order: SchemaSource[] = ['builtin', 'bundled', 'imported'];
    const oa: number = order.indexOf(a.source);
    const ob: number = order.indexOf(b.source);
    if (oa !== ob) {
      return oa - ob;
    }
    return a.id.localeCompare(b.id);
  });

  // 「当前」以引擎实际选中（user.yaml）为准，其次上次记录的 active，最后设置文件期望值
  let active: string = userSelectedSchema(context);
  if (active.length === 0) {
    active = prev.active;
  }
  if (active.length === 0) {
    active = wantedSchema(listText);
  }
  const reg: SchemaRegistry = { version: 1, active: active, entries: entries };
  writeRegistry(context, reg);
  hilog.info(DOMAIN, TAG,
    'reconcile entries=%{public}d active=%{public}s listed=%{public}s',
    entries.length, active, listed.join(','));
  return reg;
}

/** 取（必要时先 reconcile 的）方案列表 */
export function listSchemas(context: common.Context): SchemaRecord[] {
  return readRegistry(context).entries.length === 0
    ? reconcileSchemas(context).entries
    : readRegistry(context).entries;
}
