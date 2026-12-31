/**
 * 辅助码表管理（rime-lua-aux-code 的码表文件）。
 *
 * 插件格式：每行 `字=码`（UTF-8），`#` 注释与空行忽略。
 * 查找顺序：`<rime-user>/aux_code/*.txt` 优先，其次随包 `<rime-shared>/aux_code/*.txt`。
 * 随包表只读；用户表可导入/编辑/删除，删除后回落到随包表。
 *
 * 与设置的关系：`hmrime/aux_code_dict` 存表名（不含 .txt），applyAuxDictSetting
 * 写设置并请求重新部署（部署期由 SchemeImport 注入 `aux_code/dictionary`）。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { atomicWriteText, ensureDir, fileExists, readTextOrEmpty, rimeSharedDir, rimeUserDir } from './RimeConfigWriter';
import { loadSettings, saveSettings } from './Settings';
import { requestRedeploy } from './SchemeImport';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/AuxCode';
const DIR = 'aux_code';
const SUFFIX = '.txt';

export interface AuxTableInfo {
  name: string;
  entries: number;
  /** bundled = 随包（shared），user = 用户目录 */
  source: string;
}

export interface AuxValidateResult {
  ok: boolean;
  entries: number;
  message: string;
}

export interface AuxImportResult {
  ok: boolean;
  name: string;
  message: string;
}

export interface AuxActionResult {
  ok: boolean;
  message: string;
}

function userAuxDir(context: common.Context): string {
  return `${rimeUserDir(context)}/${DIR}`;
}

function sharedAuxDir(context: common.Context): string {
  return `${rimeSharedDir(context)}/${DIR}`;
}

/** 扁平文件名校验（不含 .txt）；拒绝路径分隔、`..`、控制字符 */
function safeName(name: string): string {
  const v: string = name.trim();
  if (v.length === 0 || v.length > 128) {
    return '';
  }
  if (v.indexOf('/') >= 0 || v.indexOf('\\') >= 0 || v.indexOf('..') >= 0 || v.indexOf(':') >= 0) {
    return '';
  }
  for (let i = 0; i < v.length; i++) {
    if (v.charCodeAt(i) < 0x20) {
      return '';
    }
  }
  return v;
}

function baseName(fileName: string): string {
  const n: string = fileName.trim();
  if (!n.toLowerCase().endsWith(SUFFIX)) {
    return '';
  }
  return safeName(n.substring(0, n.length - SUFFIX.length));
}

/** 统计有效 `key=value` 行（key/value 非空）；不合法行计入 invalid */
function countEntries(text: string): number {
  let entries: number = 0;
  for (const raw of text.split('\n')) {
    const line: string = raw.replace(/\r$/, '').trim();
    if (line.length === 0 || line.startsWith('#')) {
      continue;
    }
    const eq: number = line.indexOf('=');
    if (eq > 0 && eq < line.length - 1) {
      const k: string = line.substring(0, eq).trim();
      const v: string = line.substring(eq + 1).trim();
      if (k.length > 0 && v.length > 0) {
        entries++;
      }
    }
  }
  return entries;
}

/** 扫描 user/shared 的 aux_code/*.txt；同名 user 优先 */
export function listAuxTables(context: common.Context): AuxTableInfo[] {
  const out: AuxTableInfo[] = [];
  const seen: string[] = [];
  const scan = (dir: string, source: string): void => {
    let names: string[] = [];
    try {
      names = fs.listFileSync(dir);
    } catch (e) {
      return;
    }
    for (const n of names) {
      if (!n.toLowerCase().endsWith(SUFFIX)) {
        continue;
      }
      const name: string = safeName(n.substring(0, n.length - SUFFIX.length));
      if (name.length === 0 || seen.indexOf(name) >= 0) {
        continue;
      }
      const path: string = `${dir}/${n}`;
      let size: number = 0;
      try {
        size = fs.statSync(path).size;
      } catch (e) {
        continue;
      }
      if (size <= 0) {
        continue;
      }
      const entries: number = countEntries(readTextOrEmpty(path));
      if (entries <= 0) {
        continue;
      }
      seen.push(name);
      out.push({ name: name, entries: entries, source: source } as AuxTableInfo);
    }
  };
  scan(userAuxDir(context), 'user');
  scan(sharedAuxDir(context), 'bundled');
  return out;
}

/** 读取码表文本（user 优先）；name 不含 .txt */
export function readAuxTable(context: common.Context, name: string): string {
  const safe: string = safeName(name);
  if (safe.length === 0) {
    return '';
  }
  const userPath: string = `${userAuxDir(context)}/${safe}${SUFFIX}`;
  if (fileExists(userPath)) {
    return readTextOrEmpty(userPath);
  }
  const sharedPath: string = `${sharedAuxDir(context)}/${safe}${SUFFIX}`;
  if (fileExists(sharedPath)) {
    return readTextOrEmpty(sharedPath);
  }
  return '';
}

/** 校验码表文本：至少 1 条合法 `key=value`，且不能有明显坏行 */
export function validateAuxTable(text: string): AuxValidateResult {
  if (text.trim().length === 0) {
    return { ok: false, entries: 0, message: '码表为空' } as AuxValidateResult;
  }
  let entries: number = 0;
  let lineNo: number = 0;
  for (const raw of text.split('\n')) {
    lineNo++;
    const line: string = raw.replace(/\r$/, '').trim();
    if (line.length === 0 || line.startsWith('#')) {
      continue;
    }
    const eq: number = line.indexOf('=');
    if (eq <= 0 || eq >= line.length - 1) {
      return {
        ok: false, entries: entries, message: `第 ${lineNo} 行不是「字=码」格式`
      } as AuxValidateResult;
    }
    if (line.substring(0, eq).trim().length === 0 || line.substring(eq + 1).trim().length === 0) {
      return {
        ok: false, entries: entries, message: `第 ${lineNo} 行字或码为空`
      } as AuxValidateResult;
    }
    entries++;
  }
  if (entries === 0) {
    return { ok: false, entries: 0, message: '没有有效的「字=码」行' } as AuxValidateResult;
  }
  return { ok: true, entries: entries, message: `共 ${entries} 条` } as AuxValidateResult;
}

function readUriText(uri: string): string {
  const file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
  try {
    const st = fs.statSync(uri);
    const size: number = Math.max(1, st.size);
    const buf: ArrayBuffer = new ArrayBuffer(size);
    const got: number = fs.readSync(file.fd, buf);
    return util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf.slice(0, got)));
  } finally {
    fs.closeSync(file);
  }
}

/** 导入用户码表：校验通过才写入 rime-user/aux_code/<name>.txt */
export function importAuxTable(context: common.Context, uri: string,
  fileName: string): AuxImportResult {
  try {
    const name: string = baseName(fileName);
    if (name.length === 0) {
      return { ok: false, name: '', message: '只支持 .txt 文件名' } as AuxImportResult;
    }
    let text: string = '';
    try {
      text = readUriText(uri);
    } catch (e) {
      return { ok: false, name: name, message: '读取文件失败' } as AuxImportResult;
    }
    const v: AuxValidateResult = validateAuxTable(text);
    if (!v.ok) {
      return { ok: false, name: name, message: v.message } as AuxImportResult;
    }
    const dir: string = userAuxDir(context);
    ensureDir(dir);
    const dest: string = `${dir}/${name}${SUFFIX}`;
    const existed: boolean = fileExists(dest);
    if (!atomicWriteText(dest, text)) {
      return { ok: false, name: name, message: '写入码表失败' } as AuxImportResult;
    }
    hilog.info(DOMAIN, TAG, 'aux table imported name=%{public}s entries=%{public}d overwrite=%{public}s',
      name, v.entries, String(existed));
    return {
      ok: true, name: name,
      message: existed ? `已覆盖码表 ${name}（${v.entries} 条）` : `已导入码表 ${name}（${v.entries} 条）`
    } as AuxImportResult;
  } catch (e) {
    return { ok: false, name: '', message: '导入失败：' + ((e as Error).message ?? '未知错误') } as AuxImportResult;
  }
}

/** 保存（编辑）用户码表；校验失败不覆盖旧文件 */
export function saveAuxTable(context: common.Context, name: string,
  text: string): AuxActionResult {
  try {
    const safe: string = safeName(name);
    if (safe.length === 0) {
      return { ok: false, message: '码表名不合法' } as AuxActionResult;
    }
    const v: AuxValidateResult = validateAuxTable(text);
    if (!v.ok) {
      return { ok: false, message: v.message } as AuxActionResult;
    }
    const dir: string = userAuxDir(context);
    ensureDir(dir);
    if (!atomicWriteText(`${dir}/${safe}${SUFFIX}`, text)) {
      return { ok: false, message: '写入码表失败' } as AuxActionResult;
    }
    hilog.info(DOMAIN, TAG, 'aux table saved name=%{public}s entries=%{public}d', safe, v.entries);
    return { ok: true, message: `已保存码表 ${safe}（${v.entries} 条）` } as AuxActionResult;
  } catch (e) {
    return { ok: false, message: '保存失败：' + ((e as Error).message ?? '未知错误') } as AuxActionResult;
  }
}

/** 删除用户码表；内置（shared）表不可删 */
export function deleteAuxTable(context: common.Context, name: string): AuxActionResult {
  try {
    const safe: string = safeName(name);
    if (safe.length === 0) {
      return { ok: false, message: '码表名不合法' } as AuxActionResult;
    }
    const userPath: string = `${userAuxDir(context)}/${safe}${SUFFIX}`;
    if (fileExists(userPath)) {
      fs.unlinkSync(userPath);
      hilog.info(DOMAIN, TAG, 'aux table deleted name=%{public}s', safe);
      return { ok: true, message: `已删除码表 ${safe}` } as AuxActionResult;
    }
    if (fileExists(`${sharedAuxDir(context)}/${safe}${SUFFIX}`)) {
      return { ok: false, message: '内置码表不可删除' } as AuxActionResult;
    }
    return { ok: false, message: '码表不存在' } as AuxActionResult;
  } catch (e) {
    return { ok: false, message: '删除失败：' + ((e as Error).message ?? '未知错误') } as AuxActionResult;
  }
}

/** 选用码表：写设置并请求重新部署（部署期注入 aux_code/dictionary） */
export function applyAuxDictSetting(context: common.Context, name: string): boolean {
  const safe: string = safeName(name);
  if (safe.length === 0) {
    return false;
  }
  const s = loadSettings(context);
  s.auxDict = safe;
  const saved: boolean = saveSettings(context, s);
  requestRedeploy(context);
  hilog.info(DOMAIN, TAG, 'aux dict -> %{public}s saved=%{public}s', safe, String(saved));
  return saved;
}
