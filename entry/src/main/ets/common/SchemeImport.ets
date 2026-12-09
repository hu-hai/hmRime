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

/** 一次导入的结果，直接展示给用户 */
export interface ImportReport {
  ok: boolean;
  /** 拷贝进来的文件名 */
  imported: string[];
  /** 本次识别到的方案 */
  schemas: SchemaEntry[];
  /** 缺依赖：形如 "xxx.schema.yaml 缺 luna_pinyin.dict.yaml" */
  missing: string[];
  /** 给用户看的一句话结论 */
  message: string;
}

export function sharedDir(context: common.Context): string {
  return `${context.filesDir}/rime-shared`;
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

/** 扫描 rime-shared 里已存在的方案（含用户刚导入的） */
export function scanSchemas(context: common.Context): SchemaEntry[] {
  const dir = sharedDir(context);
  const out: SchemaEntry[] = [];
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'list shared dir failed');
    return out;
  }
  for (const n of names) {
    if (!n.endsWith('.schema.yaml')) {
      continue;
    }
    const id: string = n.substring(0, n.length - '.schema.yaml'.length);
    let label: string = id;
    try {
      label = schemaLabel(id, readText(`${dir}/${n}`));
    } catch (e) {
      // 读不出就退回 id
    }
    out.push({ id: id, label: label } as SchemaEntry);
  }
  out.sort((a: SchemaEntry, b: SchemaEntry) => a.id.localeCompare(b.id));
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
 * 解压官方方案包。
 *
 * 官方/社区方案包通常是一层目录包着所有文件，这里把"唯一顶层目录"剥掉，
 * 否则 rime 在 rime-shared 根下找不到 *.schema.yaml。
 */
async function extractZip(context: common.Context, uri: string): Promise<string[]> {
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
  // 剥掉唯一顶层目录
  const tops: Set<string> = new Set<string>();
  for (const r of rels) {
    const i = r.indexOf('/');
    tops.add(i > 0 ? r.substring(0, i) : '');
  }
  const topList: string[] = Array.from(tops);
  const strip: string = (tops.size === 1 && !tops.has('')) ? `${topList[0]}/` : '';

  const target = sharedDir(context);
  const written: string[] = [];
  for (const r of rels) {
    if (!r.startsWith(strip)) {
      continue;
    }
    const rel = strip.length > 0 ? r.substring(strip.length) : r;
    if (rel.length === 0) {
      continue;
    }
    const dest = `${target}/${rel}`;
    const parent = dest.substring(0, dest.lastIndexOf('/'));
    if (!exists(parent)) {
      fs.mkdirSync(parent, true);
    }
    copyUri(`${tmpDir}/${r}`, dest);
    written.push(rel);
  }
  return written;
}

/** 校验方案依赖：dictionary 指向的码表、opencc 配置是否都在 */
function validateSchemas(context: common.Context, ids: string[]): string[] {
  const dir = sharedDir(context);
  const missing: string[] = [];
  for (const id of ids) {
    let text = '';
    try {
      text = readText(`${dir}/${id}.schema.yaml`);
    } catch (e) {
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
      if (!exists(`${dir}/${file}`) && !exists(`${dir}/opencc/${d}`)) {
        missing.push(`${id}.schema.yaml 缺 ${file}`);
      }
    }
    const occ: string = scalar(text, 'opencc_config');
    if (occ.length > 0 && !exists(`${dir}/opencc/${occ}`) && !exists(`${dir}/${occ}`)) {
      missing.push(`${id}.schema.yaml 缺 opencc/${occ}`);
    }
  }
  return missing;
}

/** 把方案写进 default.custom.yaml 的 schema_list（已存在的跳过） */
function registerSchemas(context: common.Context, ids: string[]): void {
  const dir = sharedDir(context);
  const path = `${dir}/default.custom.yaml`;
  let text: string = '';
  if (exists(path)) {
    try {
      text = readText(path);
    } catch (e) {
      text = '';
    }
  }
  const listed: string[] = [];
  const re = /-\s*schema:\s*([^\s#]+)/g;
  let m: RegExpExecArray | null = re.exec(text);
  while (m !== null) {
    listed.push(m[1]);
    m = re.exec(text);
  }
  const added: string[] = [];
  for (const id of ids) {
    if (listed.indexOf(id) < 0 && added.indexOf(id) < 0) {
      added.push(id);
    }
  }
  if (added.length === 0) {
    return;
  }
  if (text.length === 0) {
    text = 'patch:\n  schema_list:\n';
  }
  let body: string = text;
  if (body.indexOf('schema_list:') < 0) {
    body += 'patch:\n  schema_list:\n';
  }
  for (const id of listed.concat(added)) {
    // 先清掉既有条目，统一重写，避免顺序/缩进混乱
    body = body.replace(new RegExp(`\\n\\s*-\\s*schema:\\s*${id.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\s*`, 'g'), '\n');
  }
  const all: string[] = listed.concat(added);
  const lines: string[] = ['patch:', '  schema_list:'];
  for (const id of all) {
    lines.push(`    - schema: ${id}`);
  }
  const head: number = body.indexOf('patch:');
  const prefix: string = head > 0 ? body.substring(0, head) : '';
  writeText(path, `${prefix}${lines.join('\n')}\n`);
  hilog.info(DOMAIN, TAG, 'schema_list -> %{public}d 个（新增 %{public}d）', all.length, added.length);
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
 */
export function removeSchema(context: common.Context, id: string): boolean {
  if (id.length === 0) {
    return false;
  }
  const dir: string = sharedDir(context);
  const file: string = `${dir}/${id}.schema.yaml`;
  try {
    if (exists(file)) {
      fs.unlinkSync(file);
    }
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'remove %{public}s failed: %{public}s', id, friendlyImportError(e as Error));
    return false;
  }
  dropFromSchemaList(context, id);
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
    ok: false, imported: [], schemas: [], missing: [], message: ''
  } as ImportReport;
  if (uris.length === 0) {
    report.message = '没有选择文件';
    return report;
  }
  const dir = sharedDir(context);
  if (!exists(dir)) {
    fs.mkdirSync(dir, true);
  }
  let extractedOk: number = 0;
  for (const uri of uris) {
    const name: string = uri.substring(uri.lastIndexOf('/') + 1);
    try {
      if (name.toLowerCase().endsWith('.zip')) {
        const written: string[] = await extractZip(context, uri);
        report.imported.push(`${name}（解压 ${written.length} 个文件）`);
        extractedOk++;
      } else {
        copyUri(uri, `${dir}/${name}`);
        report.imported.push(name);
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'import %{public}s failed: %{public}s', name, (e as Error).message);
      report.missing.push(`${name} 拷贝失败：${friendlyImportError(e as Error)}`);
    }
  }

  // 只有本次涉及的方案才校验：用户导入 dict 时也要能看到"还缺哪个"
  const ids: string[] = [];
  for (const n of report.imported) {
    const base: string = n.endsWith('.schema.yaml') ? n.substring(0, n.length - '.schema.yaml'.length) : '';
    if (base.length > 0 && ids.indexOf(base) < 0) {
      ids.push(base);
    }
  }
  report.schemas = scanSchemas(context);
  report.missing = report.missing.concat(validateSchemas(context, ids));

  if (ids.length > 0) {
    registerSchemas(context, ids);
  }

  if (report.imported.length === 0) {
    report.message = '没有文件导入成功';
    return report;
  }
  requestRedeploy(context);
  report.ok = report.missing.length === 0;
  const names: string[] = report.schemas.map((s: SchemaEntry) => s.label);
  if (report.missing.length > 0) {
    report.message = `已导入 ${report.imported.length} 个文件，但有 ${report.missing.length} 处依赖缺失，部署会失败；补齐后再点「重新部署」。`;
  } else {
    report.message = `已导入 ${report.imported.length} 个文件，已触发部署。当前方案：${names.join('、')}；` +
      '在设置页「输入方案」里选择后即可使用。';
  }
  if (extractedOk === 0 && ids.length === 0) {
    report.message = report.message + '（本次没有 .schema.yaml，只更新了码表/配置）';
  }
  return report;
}