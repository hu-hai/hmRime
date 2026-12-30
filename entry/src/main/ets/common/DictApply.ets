/**
 * 自定义词库应用（F 词库导入的第二步）。
 *
 * 导入（SchemeImport.importSchemeFiles）只把用户词库落到 `rime-user/<name>.dict.yaml`；
 * 「应用」时才把它接到某个方案上，做法与桌面 Rime 一致：生成一份包装词库
 * `rime-user/hmrime_merged_<schema>.dict.yaml`（import_tables 顺序引用原始词库 + 用户词库），
 * 再在 `<schema>.custom.yaml` 里用成对标记把 `translator/dictionary` 指向包装词库。
 *
 * 为什么要包装而不是直接改方案本体：`*.schema.yaml` 是用户/随包资产，重铺数据会还原；
 * 包装词库 + custom 补丁都落在 rime-user，且**恢复默认**只需摘标记、删包装。
 *
 * 元数据：`rime-user/hmrime-dict-apply.json`（按 schema 存 mode/original/imports），
 * 用于「已合并 N 个 / 已替换」展示与再次合并时保留已有 imports。损坏按空处理。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { atomicWriteText, fileExists, readTextOrEmpty, rimeSharedDir, rimeUserDir,
  stripComment, unquote } from './RimeConfigWriter';
import { ImportedDict, parseDictHeader, requestRedeploy } from './SchemeImport';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/DictApply';
const META_FILE = 'hmrime-dict-apply.json';
const MERGED_PREFIX = 'hmrime_merged_';
const DICT_SUFFIX = '.dict.yaml';
const BEGIN = '  # >>> hmrime dict (auto) >>>';
const END = '  # <<< hmrime dict (auto) <<<';

/** 某方案当前应用了哪些词库 */
export interface DictApplyMeta {
  schema: string;
  /** merge | replace */
  mode: string;
  /** 方案原始 dictionary（不含 .dict.yaml） */
  original: string;
  /** 参与包装的词库名（不含 .dict.yaml，按 import_tables 顺序；不含 original） */
  imports: string[];
}

export interface DictApplyResult {
  ok: boolean;
  message: string;
}

// ---------------------------------------------------------------- 基础工具

function userDir(context: common.Context): string {
  return rimeUserDir(context);
}

function sharedDir(context: common.Context): string {
  return rimeSharedDir(context);
}

function metaPath(context: common.Context): string {
  return `${userDir(context)}/${META_FILE}`;
}

/**
 * 作废部署戳：即使扩展进程没在会话里处理 deploy_seq，下次 inputStart 也会因缺戳重新部署，
 * 并走首装提示面板（用户能看到「正在重新编译」而不是空白）。不存在忽略，失败只 warn。
 */
function dropDeployStamp(context: common.Context): boolean {
  const path: string = `${userDir(context)}/.deployed`;
  try {
    if (fileExists(path)) {
      fs.unlinkSync(path);
    }
    return true;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'drop deploy stamp failed: %{public}s', (e as Error).message);
    return false;
  }
}

function indentWidth(line: string): number {
  let n: number = 0;
  while (n < line.length && (line.charAt(n) === ' ' || line.charAt(n) === '\t')) {
    n += line.charAt(n) === '\t' ? 2 : 1;
  }
  return n;
}

function fail(message: string): DictApplyResult {
  return { ok: false, message: message } as DictApplyResult;
}

/** 方案 id 只允许字母/数字/下划线/点/连字符（拼进文件名/路径前的硬校验） */
function safeSchemaId(id: string): boolean {
  if (id.length === 0 || id.length > 64) {
    return false;
  }
  for (let i = 0; i < id.length; i++) {
    const c: string = id.charAt(i);
    const ok: boolean = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
      c === '_' || c === '.' || c === '-';
    if (!ok) {
      return false;
    }
  }
  return true;
}

/** 用户词库文件名校验（扁平名、.dict.yaml、非包装） */
function safeDictFile(name: string): boolean {
  if (name.length === 0 || name.indexOf('/') >= 0 || name.indexOf('\\') >= 0) {
    return false;
  }
  if (!name.toLowerCase().endsWith(DICT_SUFFIX)) {
    return false;
  }
  return !name.startsWith(MERGED_PREFIX);
}

function baseOf(file: string): string {
  return file.substring(0, file.length - DICT_SUFFIX.length);
}

// ---------------------------------------------------------------- 元数据

function readMeta(context: common.Context): Record<string, DictApplyMeta> {
  const text: string = readTextOrEmpty(metaPath(context));
  if (text.trim().length === 0) {
    return {} as Record<string, DictApplyMeta>;
  }
  try {
    const parsed: Record<string, DictApplyMeta> = JSON.parse(text) as Record<string, DictApplyMeta>;
    if (parsed === null || typeof parsed !== 'object') {
      return {} as Record<string, DictApplyMeta>;
    }
    return parsed;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'dict apply meta broken, fallback empty: %{public}s', (e as Error).message);
    return {} as Record<string, DictApplyMeta>;
  }
}

function writeMeta(context: common.Context, meta: Record<string, DictApplyMeta>): boolean {
  const ok: boolean = atomicWriteText(metaPath(context), JSON.stringify(meta) + '\n');
  if (!ok) {
    hilog.error(DOMAIN, TAG, 'write dict apply meta failed');
  }
  return ok;
}

function metaValid(meta: Record<string, DictApplyMeta>, schemaId: string): DictApplyMeta | null {
  if (Object.keys(meta).indexOf(schemaId) < 0) {
    return null;
  }
  const m: DictApplyMeta = meta[schemaId];
  if (m === null || typeof m !== 'object' || typeof m.schema !== 'string') {
    return null;
  }
  const imports: string[] = [];
  if (Array.isArray(m.imports)) {
    for (const v of m.imports) {
      if (typeof v === 'string' && v.length > 0 && imports.indexOf(v) < 0) {
        imports.push(v);
      }
    }
  }
  return {
    schema: m.schema,
    mode: typeof m.mode === 'string' ? m.mode : 'merge',
    original: typeof m.original === 'string' ? m.original : '',
    imports: imports
  } as DictApplyMeta;
}

// ---------------------------------------------------------------- 词库列表 / 方案解析

/**
 * 只读词库头部（最多 maxBytes 字节）用于校验 name/是否有正文。
 * 读不到 `...`（极少数超长头部）才回退整份读取；IO 异常返回空串。
 */
function readDictHead(path: string, maxBytes: number = 16384): string {
  try {
    const st = fs.statSync(path);
    const want: number = Math.max(1, Math.min(st.size, maxBytes));
    const buf: ArrayBuffer = new ArrayBuffer(want);
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    let got: number = 0;
    try {
      got = fs.readSync(file.fd, buf);
    } finally {
      fs.closeSync(file);
    }
    const text: string = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf.slice(0, got)));
    if (text.indexOf('...') >= 0) {
      return text;
    }
    return readTextOrEmpty(path);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read dict head failed: %{public}s', (e as Error).message);
    return '';
  }
}

/**
 * rime-user 里可应用的用户词库（排除包装词库与和随包同名的）。
 *
 * 性能：只 stat 取大小，**不读文件内容**（大词库全文读取会让设置页主线程卡 10s+/ANR）；
 * entries 固定 0 = 未统计，name 直接取文件名去后缀（真正的 name 校验放到应用时）。
 */
export function listImportedDicts(context: common.Context): ImportedDict[] {
  const out: ImportedDict[] = [];
  const dir: string = userDir(context);
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    return out;
  }
  const shared: string = sharedDir(context);
  for (const n of names) {
    if (!n.toLowerCase().endsWith(DICT_SUFFIX) || n.startsWith(MERGED_PREFIX)) {
      continue;
    }
    if (fileExists(`${shared}/${n}`)) {
      continue;
    }
    const full: string = `${dir}/${n}`;
    let size: number = 0;
    try {
      size = fs.statSync(full).size;
    } catch (e) {
      continue;
    }
    if (size <= 0) {
      continue;
    }
    out.push({
      file: n, name: baseOf(n), entries: 0, bytes: size, path: full
    } as ImportedDict);
  }
  hilog.info(DOMAIN, TAG, 'imported dicts=%{public}d', out.length);
  return out;
}

/** 读方案本体（用户目录优先、其次 shared），读不到返回空串 */
function readSchemaSource(context: common.Context, schemaId: string): string {
  for (const dir of [userDir(context), sharedDir(context)]) {
    const text: string = readTextOrEmpty(`${dir}/${schemaId}.schema.yaml`);
    if (text.length > 0) {
      return text;
    }
  }
  return '';
}

/**
 * 从方案源里取 `translator:` 块中的 `dictionary:`。
 *
 * 兼容两种写法：块形式（`translator:` 下缩进的 `dictionary: x`）与 flow 形式
 * （`translator: { dictionary: x }`）。取不到返回空串。
 */
function detectOriginalDictionary(text: string): string {
  const lines: string[] = text.split('\n');
  let inTranslator: boolean = false;
  let baseIndent: number = 0;
  for (const raw of lines) {
    const line: string = stripComment(raw.replace(/\r$/, ''));
    const t: string = line.trim();
    if (t.length === 0) {
      continue;
    }
    if (!inTranslator) {
      if (t === 'translator:') {
        inTranslator = true;
        baseIndent = indentWidth(line);
        continue;
      }
      if (t.startsWith('translator:') && t.indexOf('dictionary:') > 0) {
        const at: number = t.indexOf('dictionary:');
        const v: string = unquote(t.substring(at + 'dictionary:'.length).replace(/[}/,]/g, '').trim());
        return v;
      }
      continue;
    }
    const ind: number = indentWidth(line);
    if (ind <= baseIndent) {
      inTranslator = false;
      continue;
    }
    if (t.startsWith('dictionary:')) {
      return unquote(t.substring('dictionary:'.length).trim());
    }
  }
  return '';
}

/** 方案当前是否可用（存在 schema 源） */
function schemaExists(context: common.Context, schemaId: string): boolean {
  return readSchemaSource(context, schemaId).length > 0;
}

// ---------------------------------------------------------------- custom 补丁

function customPath(context: common.Context, schemaId: string): string {
  return `${userDir(context)}/${schemaId}.custom.yaml`;
}

/** 摘掉本模块注入的成对标记块，其余内容原样保留 */
function stripDictBlock(text: string): string {
  const out: string[] = [];
  let skip: boolean = false;
  for (const line of text.split('\n')) {
    const t: string = line.trim();
    if (t === BEGIN.trim()) {
      skip = true;
      continue;
    }
    if (t === END.trim()) {
      skip = false;
      continue;
    }
    if (!skip) {
      out.push(line);
    }
  }
  return out.join('\n');
}

/** 用户自己是否写了 translator/dictionary（在摘掉我们的块之后判断） */
function hasUserDictKey(text: string): boolean {
  let inTranslator: boolean = false;
  let baseIndent: number = 0;
  for (const raw of text.split('\n')) {
    const line: string = stripComment(raw.replace(/\r$/, ''));
    const t: string = line.trim();
    if (t.length === 0) {
      continue;
    }
    // 扁平键（本应用/其它工具常用写法）
    if (t.startsWith('translator/dictionary:') || t.startsWith('"translator/dictionary":')) {
      return true;
    }
    if (inTranslator) {
      const ind: number = indentWidth(line);
      if (ind <= baseIndent) {
        inTranslator = false; // 退出块，本行按普通行继续判断（可能又是 translator:）
      } else if (t.startsWith('dictionary:') || t.startsWith('"dictionary":')) {
        return true;
      } else {
        continue;
      }
    }
    if (t === 'translator:') {
      inTranslator = true;
      baseIndent = indentWidth(line);
      continue;
    }
    // flow 形式：translator: { dictionary: x }
    if (t.startsWith('translator:') && t.indexOf('dictionary:') > 0) {
      return true;
    }
  }
  return false;
}

function injectDictBlock(text: string, schemaId: string): string {
  const lines: string[] = text.split('\n');
  const block: string[] = [BEGIN, `  translator/dictionary: ${MERGED_PREFIX}${schemaId}`, END];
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

/** 只剩空 patch 壳时清掉文件（与模糊音/快捷输入的“不留空壳”习惯一致） */
function dropIfEmptyShell(file: string, text: string): void {
  const keys: string[] = text.split('\n')
    .filter((l: string) => l.trim().length > 0 && !l.trim().startsWith('#'));
  if (keys.length === 0 || (keys.length === 1 && keys[0].trim() === 'patch:')) {
    try {
      if (fileExists(file)) {
        fs.unlinkSync(file);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'drop empty custom failed: %{public}s', (e as Error).message);
    }
    return;
  }
  atomicWriteText(file, text.replace(/\n{3,}/g, '\n\n'));
}

// ---------------------------------------------------------------- 包装词库

function mergedFile(context: common.Context, schemaId: string): string {
  return `${userDir(context)}/${MERGED_PREFIX}${schemaId}${DICT_SUFFIX}`;
}

function buildMergedDict(schemaId: string, tables: string[]): string {
  const lines: string[] = [
    '---',
    `name: ${MERGED_PREFIX}${schemaId}`,
    'version: "1"',
    'sort: by_weight',
    'use_preset_vocabulary: true',
    'import_tables:'
  ];
  for (const t of tables) {
    lines.push(`  - ${t}`);
  }
  lines.push('...', '');
  return lines.join('\n');
}

// ---------------------------------------------------------------- 对外 API

export function currentDictApply(context: common.Context, schemaId: string): DictApplyMeta | null {
  try {
    return metaValid(readMeta(context), schemaId);
  } catch (e) {
    return null;
  }
}

export function dictStatusLabel(context: common.Context, schemaId: string): string {
  const m: DictApplyMeta | null = currentDictApply(context, schemaId);
  if (m === null) {
    return '默认';
  }
  if (m.mode === 'replace') {
    return '已替换';
  }
  return m.imports.length > 0 ? `已合并 ${m.imports.length} 个` : '默认';
}

/**
 * 把用户词库接到方案上。
 *
 * @param mode merge = 原词库 + 已有 imports + 新词库；replace = 只用新词库
 */
export function applyImportedDict(context: common.Context, schemaId: string,
  dictFile: string, mode: string): DictApplyResult {
  try {
    if (!safeSchemaId(schemaId)) {
      return fail('方案 id 不合法');
    }
    if (mode !== 'merge' && mode !== 'replace') {
      return fail('不支持的应用方式');
    }
    if (!safeDictFile(dictFile)) {
      return fail('词库文件名不合法');
    }
    const dictPath: string = `${userDir(context)}/${dictFile}`;
    if (!fileExists(dictPath)) {
      return fail('词库文件不存在，请重新导入');
    }
    const dictName: string = baseOf(dictFile);
    const info = parseDictHeader(readDictHead(dictPath));
    if (info.name.length === 0 || info.name !== dictName || info.entries <= 0) {
      return fail('词库头部 name 与文件名不一致或没有词条');
    }
    let dictBytes: number = 0;
    try {
      dictBytes = fs.statSync(dictPath).size;
    } catch (e) {
      dictBytes = 0;
    }
    if (!schemaExists(context, schemaId)) {
      return fail('方案不存在或找不到方案源文件');
    }
    const original: string = detectOriginalDictionary(readSchemaSource(context, schemaId));
    if (original.length === 0) {
      return fail('无法识别当前方案词库');
    }
    // 用户自己在 custom 里指定过 translator/dictionary：不动它
    const file: string = customPath(context, schemaId);
    const raw: string = readTextOrEmpty(file);
    const stripped: string = stripDictBlock(raw);
    if (hasUserDictKey(stripped)) {
      return fail('当前方案已有自定义词库，请先恢复默认');
    }
    const old: DictApplyMeta | null = metaValid(readMeta(context), schemaId);
    const imports: string[] = [];
    if (mode === 'merge') {
      if (old !== null) {
        for (const v of old.imports) {
          if (imports.indexOf(v) < 0) {
            imports.push(v);
          }
        }
      }
      if (imports.indexOf(dictName) < 0) {
        imports.push(dictName);
      }
    } else {
      imports.push(dictName);
    }
    const tables: string[] = mode === 'merge' ? [original].concat(imports) : imports.slice(0);
    if (!atomicWriteText(mergedFile(context, schemaId), buildMergedDict(schemaId, tables))) {
      return fail('写入包装词库失败');
    }
    if (!atomicWriteText(file, injectDictBlock(stripped, schemaId))) {
      return fail('写入方案词库补丁失败');
    }
    const meta: Record<string, DictApplyMeta> = readMeta(context);
    meta[schemaId] = {
      schema: schemaId, mode: mode, original: original, imports: imports
    } as DictApplyMeta;
    writeMeta(context, meta);
    const dropApply: boolean = dropDeployStamp(context);
    hilog.info(DOMAIN, TAG, 'dict apply drop deploy stamp ok=%{public}s', String(dropApply));
    requestRedeploy(context);
    const label: string = mode === 'merge' ? '已合并' : '已替换';
    hilog.info(DOMAIN, TAG, 'dict apply schema=%{public}s mode=%{public}s imports=%{public}s',
      schemaId, mode, imports.join(','));
    const kb: number = Math.max(1, Math.round(dictBytes / 1024));
    return { ok: true, message: `${label}词库 ${dictName}（${kb} KB），正在重新部署` } as DictApplyResult;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'dict apply failed: %{public}s', (e as Error).message);
    return fail('应用词库失败：' + ((e as Error).message ?? '未知错误'));
  }
}

/** 恢复方案默认词库：摘标记、删包装、删元数据并重新部署 */
export function restoreSchemaDict(context: common.Context, schemaId: string): boolean {
  if (!safeSchemaId(schemaId)) {
    return false;
  }
  try {
    const file: string = customPath(context, schemaId);
    const raw: string = readTextOrEmpty(file);
    if (raw.length > 0) {
      const next: string = stripDictBlock(raw);
      if (next !== raw) {
        dropIfEmptyShell(file, next);
      }
    }
    const wrapper: string = mergedFile(context, schemaId);
    try {
      if (fileExists(wrapper)) {
        fs.unlinkSync(wrapper);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'delete merged dict failed: %{public}s', (e as Error).message);
      return false;
    }
    const meta: Record<string, DictApplyMeta> = readMeta(context);
    if (Object.keys(meta).indexOf(schemaId) >= 0) {
      const nextMeta: Record<string, DictApplyMeta> = {} as Record<string, DictApplyMeta>;
      for (const key of Object.keys(meta)) {
        if (key !== schemaId) {
          nextMeta[key] = meta[key];
        }
      }
      writeMeta(context, nextMeta);
    }
    const dropRestore: boolean = dropDeployStamp(context);
    hilog.info(DOMAIN, TAG, 'dict restore drop deploy stamp ok=%{public}s', String(dropRestore));
    requestRedeploy(context);
    hilog.info(DOMAIN, TAG, 'dict restore schema=%{public}s', schemaId);
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'dict restore failed: %{public}s', (e as Error).message);
    return false;
  }
}
