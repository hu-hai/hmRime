// hmrime 自有配置（rime-user/hmrime.custom.yaml）的离线对照测试。
//
// 为什么这么测：读写逻辑在 entry/src/main/ets/common/{HmrimeConfig,Settings}.ets 里，
// 是 ArkTS 模块（文件头 import @kit.CoreFileKit / @kit.AbilityKit …），node 直接 import 不了。
// 沿用 tests/rime-logic.test.mjs、tests/skin-merge.test.mjs 的老办法：
//   1) 把**纯文本级**的算法（解析、映射、合并、原子写）在这里用 JS 一模一样复刻一份做断言；
//   2) 用「源码守卫」测试确认 .ets 里确实存在那几个键名/分支，避免两边悄悄走偏。
//
// 对应实现：
//   HmrimeConfig.ets  : parseEntries / lookupField / looksLikePatch / readHmrimeRaw / writeHmrime
//   RimeConfigWriter  : stripComment / unquote / splitSections / parseBlocks / rebuild / patchKeysAt
//   Settings.ets      : applySettingValue / parseDetailed / engineBlocks / mirrorBlocks /
//                       hmrimeFieldsOf / writeSettings / loadSettings / MIRROR_V1_KEYS
//
// 要守住的用户可见约定（docs/配置键表.md §6）：
//   - 老键 → 新键的映射一字不差（升级后设置不能丢、不能变默认）；
//   - round-trip 幂等：写两次字节完全相同（否则部署指纹一直在变）；
//   - 用户在这个文件里手写的其它键与注释一个都不能少；
//   - 坏文件先备份 .bak 再回退默认值，不崩、不静默覆盖；
//   - 新文件缺的键回退老位置（Q4 兜底版本）。

import { mkdtempSync, readFileSync, rmSync, existsSync, writeFileSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import assert from 'node:assert/strict';

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = join(HERE, '..');
const HMRIME_ETS = join(ROOT, 'entry', 'src', 'main', 'ets', 'common', 'HmrimeConfig.ets');
const SETTINGS_ETS = join(ROOT, 'entry', 'src', 'main', 'ets', 'common', 'Settings.ets');
const WRITER_ETS = join(ROOT, 'entry', 'src', 'main', 'ets', 'common', 'RimeConfigWriter.ets');
const BASE_YAML = join(ROOT, 'entry', 'src', 'main', 'resources', 'rawfile', 'rime', 'hmrime.yaml');
const MANIFEST = join(ROOT, 'entry', 'src', 'main', 'resources', 'rawfile', 'rime', 'MANIFEST.json');

// ---- 对应 HmrimeConfig.ets 的键表（v2 规范，顺序 = 写盘顺序）----
export const HMRIME_VERSION = 2;
export const KEY_VERSION = 'hmrime/version';
export const KEY_CANDIDATE_LIMIT = 'hmrime/input/candidate_limit';
export const KEY_LAYOUT = 'hmrime/input/layout';
export const KEY_ASCII = 'hmrime/input/ascii';
export const KEY_SIMPLIFIED = 'hmrime/input/simplified';
export const KEY_PUNCT = 'hmrime/input/punct';
export const KEY_LEARN = 'hmrime/input/learn';
export const KEY_FUZZY = 'hmrime/input/fuzzy';
export const KEY_COMMENT = 'hmrime/input/comment';
export const KEY_SCHEMA = 'hmrime/input/schema';
export const KEY_FONT_POINT = 'hmrime/look/font_point';
export const KEY_DARK_MODE = 'hmrime/look/dark_mode';
export const KEY_SKIN_LIGHT = 'hmrime/look/skin_light';
export const KEY_SKIN_DARK = 'hmrime/look/skin_dark';
export const KEY_DEPLOY_SEQ = 'hmrime/req/deploy_seq';
export const KEY_RESET_SEQ = 'hmrime/req/reset_seq';
export const KEY_CLEAR_SEQ = 'hmrime/req/clear_seq';

export const V2_KEYS = [
  KEY_CANDIDATE_LIMIT, KEY_LAYOUT, KEY_ASCII, KEY_SIMPLIFIED, KEY_PUNCT, KEY_LEARN,
  KEY_FUZZY, KEY_COMMENT, KEY_SCHEMA, KEY_FONT_POINT, KEY_DARK_MODE, KEY_SKIN_LIGHT,
  KEY_SKIN_DARK, KEY_DEPLOY_SEQ, KEY_RESET_SEQ, KEY_CLEAR_SEQ
];

// 老键 → 新键（只有这 16 条；menu/page_size 与 style/color_scheme 是特殊情况，单独处理）
export const V1_TO_V2 = [
  ['hmrime/candidate_limit', KEY_CANDIDATE_LIMIT],
  ['hmrime/ascii', KEY_ASCII],
  ['hmrime/simplified', KEY_SIMPLIFIED],
  ['hmrime/punct', KEY_PUNCT],
  ['hmrime/learn', KEY_LEARN],
  ['hmrime/fuzzy', KEY_FUZZY],
  ['hmrime/comment', KEY_COMMENT],
  ['hmrime/schema', KEY_SCHEMA],
  ['hmrime/font', KEY_FONT_POINT],
  ['style/hmrime_font_point', KEY_FONT_POINT],
  ['hmrime/skin', KEY_SKIN_LIGHT],
  ['hmrime/skin_dark', KEY_SKIN_DARK],
  ['style/hmrime_layout', KEY_LAYOUT],
  ['style/hmrime_dark_mode', KEY_DARK_MODE],
  ['hmrime/deploy_seq', KEY_DEPLOY_SEQ],
  ['hmrime/reset_seq', KEY_RESET_SEQ],
  ['hmrime/clear_seq', KEY_CLEAR_SEQ]
];

// ---- 对应 RimeConfigWriter 的文本工具 ----
export function stripComment(line) {
  let inS = false;
  let inD = false;
  for (let i = 0; i < line.length; i++) {
    const c = line.charAt(i);
    if (c === "'" && !inD) inS = !inS;
    else if (c === '"' && !inS) inD = !inD;
    else if (c === '#' && !inS && !inD && (i === 0 || line.charAt(i - 1) === ' ' || line.charAt(i - 1) === '\t')) {
      return line.substring(0, i);
    }
  }
  return line;
}

export function unquote(s) {
  let v = String(s).trim();
  if (v.length >= 2 && (v.startsWith("'") && v.endsWith("'") || v.startsWith('"') && v.endsWith('"'))) {
    v = v.substring(1, v.length - 1);
  }
  return v;
}

function indentOf(line) {
  let n = 0;
  while (n < line.length && (line.charAt(n) === ' ' || line.charAt(n) === '\t')) {
    n += line.charAt(n) === '\t' ? 2 : 1;
  }
  return n;
}

function splitSections(text) {
  const lines = text.length > 0 ? text.split('\n') : [];
  let patchIdx = -1;
  for (let i = 0; i < lines.length; i++) {
    if (/^patch:\s*(#.*)?$/.test(lines[i])) { patchIdx = i; break; }
  }
  if (patchIdx < 0) {
    const head = [];
    for (const l of lines) { if (l.trim().length > 0 || head.length > 0) head.push(l); }
    while (head.length > 0 && head[head.length - 1].trim().length === 0) head.pop();
    return { head, body: [], tail: [], hasPatch: false };
  }
  const head = lines.slice(0, patchIdx);
  const body = [];
  let tail = [];
  for (let i = patchIdx + 1; i < lines.length; i++) {
    const line = lines[i];
    const t = line.trim();
    if (t.length > 0 && !t.startsWith('#') && indentOf(line) === 0) { tail = lines.slice(i); break; }
    body.push(line);
  }
  return { head, body, tail, hasPatch: true };
}

function parseBlocks(body) {
  const blocks = [];
  let childIndent = -1;
  for (const line of body) {
    const t = line.trim();
    if (t.length === 0 || t.startsWith('#')) {
      if (blocks.length > 0) blocks[blocks.length - 1].lines.push(line);
      continue;
    }
    const ind = indentOf(line);
    if (childIndent < 0) childIndent = ind;
    const isListItem = t.startsWith('-');
    const colon = t.indexOf(':');
    if (!isListItem && ind <= childIndent && colon > 0) {
      blocks.push({ key: unquote(t.substring(0, colon)), lines: [line] });
      continue;
    }
    if (blocks.length === 0) blocks.push({ key: '', lines: [line] });
    else blocks[blocks.length - 1].lines.push(line);
  }
  return blocks;
}

function rebuild(sec, blocks) {
  const out = [];
  for (const l of sec.head) out.push(l);
  out.push('patch:');
  for (const b of blocks) for (const l of b.lines) out.push(l);
  let joined = out.join('\n').replace(/\n{3,}/g, '\n\n');
  joined = joined.replace(/\n+$/, '');
  if (sec.tail.length > 0) joined = joined + '\n\n' + sec.tail.join('\n').replace(/\n+$/, '');
  return joined + '\n';
}

/** 对应 patchKeysAt：同键替换、新键追加，其余内容（含未知键、注释）原样保留 */
export function patchKeysText(text, items, header = []) {
  const sec = splitSections(text);
  const blocks = parseBlocks(sec.body);
  for (const it of items) {
    const i = blocks.findIndex((b) => b.key === it.key);
    if (i >= 0) blocks[i] = { key: it.key, lines: it.lines.slice() };
    else blocks.push({ key: it.key, lines: it.lines.slice() });
  }
  if (!sec.hasPatch && header.length > 0) sec.head = header.concat(sec.head);
  return rebuild(sec, blocks);
}

// ---- 对应 HmrimeConfig 的解析 ----
export function parseEntries(text) {
  const out = [];
  const stack = [];
  const indents = [];
  for (const raw of text.split('\n')) {
    const line = stripComment(raw.replace(/\r$/, ''));
    const t = line.trim();
    if (t.length === 0 || t.startsWith('#')) continue;
    if (t.charAt(0) === '-') continue;
    const ind = indentOf(line);
    while (indents.length > 0 && ind <= indents[indents.length - 1]) { indents.pop(); stack.pop(); }
    const colon = t.indexOf(':');
    if (colon <= 0) continue;
    const key = unquote(t.substring(0, colon));
    const value = unquote(t.substring(colon + 1));
    if (value.length === 0) { stack.push(key); indents.push(ind); continue; }
    let path = stack.length > 0 ? `${stack.join('/')}/${key}` : key;
    if (path.startsWith('patch/')) path = path.substring(6);
    out.push({ key: path, value });
  }
  return out;
}

export function lookupField(entries, key) {
  for (const e of entries) if (e.key === key) return e.value;
  return null;
}

export function looksLikePatch(text) {
  let significant = 0;
  for (const raw of text.split('\n')) {
    const line = raw.replace(/\r$/, '');
    if (line.indexOf('\t') >= 0) return false;
    const t = stripComment(line).trim();
    if (t.length === 0) continue;
    significant++;
    if (t.charAt(0) === '-' || t.endsWith(':')) continue;
    if (t.indexOf(':') < 0) return false;
  }
  return significant >= 0;
}

/** 对应 readHmrimeRaw（文件级：坏文件改名 .bak 后按「不存在」返回） */
export function readHmrimeRaw(path) {
  if (!existsSync(path)) return { exists: false, broken: false, version: 0, entries: [], text: '' };
  const text = readFileSync(path, 'utf8');
  if (!looksLikePatch(text)) {
    try { writeFileSync(path + '.bak', text); rmSync(path, { force: true }); } catch (e) { /* 同实现：不崩 */ }
    return { exists: false, broken: true, version: 0, entries: [], text };
  }
  const entries = parseEntries(text);
  const v = lookupField(entries, KEY_VERSION);
  return { exists: true, broken: false, version: v === null ? 0 : (Number(v) || 0), entries, text };
}

function fieldBlock(field) {
  return { key: field.key, lines: [`  ${field.key}: ${renderScalar(field.value)}`] };
}

/** 对应 renderScalar：空串写成 ''，其余原样（数字/布尔/裸字符串都不加引号） */
export function renderScalar(value) {
  return value.length === 0 ? "''" : value;
}

export const HMRIME_HEADER = [
  '# hmrime 自有配置（本文件由设置页维护，也可手工编辑；键结构见 docs/配置键表.md）',
  '# 顶层只有 patch:；hmrime/* 这些键 librime 不读，由本应用解析'
];

/** 对应 writeHmrime（文件级；返回写进去的键名列表） */
export function writeHmrime(path, wanted, defaults) {
  const exists = existsSync(path);
  const text = exists ? readFileSync(path, 'utf8') : '';
  const entries = exists ? parseEntries(text) : [];
  const rawVersion = exists ? lookupField(entries, KEY_VERSION) : null;
  const onDiskVersion = rawVersion === null ? 0 : (Number(rawVersion) || 0);
  const full = !exists || onDiskVersion < HMRIME_VERSION;
  const blocks = [];
  if (full) blocks.push(fieldBlock({ key: KEY_VERSION, value: String(HMRIME_VERSION) }));
  for (const w of wanted) {
    const disk = exists ? lookupField(entries, w.key) : null;
    // 空串 = 未声明/按约定推导：不盖掉用户手写的非空值（full 分支之前！）
    if (disk !== null && w.value.length === 0 && disk.length > 0) continue;
    if (full) { blocks.push(fieldBlock(w)); continue; }
    if (disk === w.value) continue;
    if (disk === null) {
      const def = lookupField(defaults, w.key);
      if (def !== null && def === w.value) continue;
      blocks.push(fieldBlock(w));
      continue;
    }
    blocks.push(fieldBlock(w));
  }
  if (blocks.length === 0) return [];
  writeFileSync(path, patchKeysText(text, blocks, HMRIME_HEADER), 'utf8');
  return blocks.map((b) => b.key);
}

// ---- 对应 Settings 的设置模型（只复刻与本任务相关的键）----
export const DEFAULT_SETTINGS = {
  candidateLimit: 5, layout: 'horizontal', ascii: false, simplified: true, punct: true,
  learn: true, fuzzy: false, showComment: false, schema: 'double_pinyin',
  fontSize: 17, darkMode: 'auto', skin: 'harmony_ink_light',
  skinLight: '', skinDark: '', deploySeq: 0, resetSeq: 0, clearSeq: 0
};

const num = (raw, fallback) => {
  const n = Number(String(raw).trim());
  return Number.isFinite(n) ? n : fallback;
};
const bool = (raw) => String(raw).trim() === 'true';

/**
 * 对应 applySettingValue：返回「这个键有没有被认出来」。
 * 认得 v2 键、现行 key、历史键名（hmrime/font|skin|dark_mode|layout）三套口径。
 */
export function applySettingValue(out, key, raw) {
  switch (key) {
    case 'menu/page_size': out.candidateLimit = Math.max(1, Math.min(9, num(raw, out.candidateLimit))); return true;
    case 'hmrime/candidate_limit': out.candidateLimit = Math.max(1, Math.min(9, num(raw, out.candidateLimit))); return true;
    case KEY_CANDIDATE_LIMIT: out.candidateLimit = Math.max(1, Math.min(9, num(raw, out.candidateLimit))); return true;
    case 'style/hmrime_font_point':
    case 'hmrime/font':
    case KEY_FONT_POINT: out.fontSize = Math.max(10, Math.min(32, num(raw, out.fontSize))); return true;
    case 'style/hmrime_dark_mode':
    case 'hmrime/dark_mode':
    case KEY_DARK_MODE: out.darkMode = String(raw); return true;
    case 'style/hmrime_layout':
    case 'hmrime/layout':
    case KEY_LAYOUT: out.layout = String(raw); return true;
    case 'hmrime/simplified':
    case KEY_SIMPLIFIED: out.simplified = bool(raw); return true;
    case 'hmrime/punct':
    case KEY_PUNCT: out.punct = bool(raw); return true;
    case 'hmrime/ascii':
    case KEY_ASCII: out.ascii = bool(raw); return true;
    case 'hmrime/comment':
    case KEY_COMMENT: out.showComment = bool(raw); return true;
    case 'hmrime/learn':
    case KEY_LEARN: out.learn = bool(raw); return true;
    case 'hmrime/fuzzy':
    case KEY_FUZZY: out.fuzzy = bool(raw); return true;
    case 'hmrime/schema':
    case KEY_SCHEMA: out.schema = String(raw); return true;
    // 老位置：style/color_scheme 只是「用户声明」，新键 hmrime/look/skin_light 缺失时才采纳（Q5）。
    // parse 阶段先写进 skin；v2 条目随后覆盖，所以顺序天然满足优先关系。
    case 'style/color_scheme': out.skin = String(raw); return true;
    case 'hmrime/skin':
    case KEY_SKIN_LIGHT: out.skin = String(raw); return true;
    case 'hmrime/deploy_seq':
    case KEY_DEPLOY_SEQ: out.deploySeq = num(raw, out.deploySeq); return true;
    case 'hmrime/reset_seq':
    case KEY_RESET_SEQ: out.resetSeq = num(raw, out.resetSeq); return true;
    case 'hmrime/clear_seq':
    case KEY_CLEAR_SEQ: out.clearSeq = num(raw, out.clearSeq); return true;
    default: return false;
  }
}

/** 对应 parseDetailed + applyHmrimeEntries：新文件里出现过的键覆盖老文件的值 */
export function loadModel(oldText, newText) {
  const out = { ...DEFAULT_SETTINGS };
  for (const e of parseEntries(oldText)) applySettingValue(out, e.key, e.value);
  const raw = parseEntries(newText);
  for (const e of raw) applySettingValue(out, e.key, e.value);
  return out;
}

/** 对应 engineBlocks + mirrorBlocks */
export function engineBlocks(s) {
  return [{ key: 'menu/page_size', lines: [`  menu/page_size: ${s.candidateLimit}`] }];
}

export function mirrorBlocks(s) {
  const out = [
    { key: 'hmrime/candidate_limit', lines: [`  hmrime/candidate_limit: ${s.candidateLimit}`] },
    { key: 'style/color_scheme', lines: [`  style/color_scheme: ${s.skin}`] },
    { key: 'style/hmrime_font_point', lines: [`  style/hmrime_font_point: ${s.fontSize}`] },
    { key: 'style/hmrime_dark_mode', lines: [`  style/hmrime_dark_mode: ${s.darkMode}`] },
    { key: 'style/hmrime_layout', lines: [`  style/hmrime_layout: ${s.layout}`] },
    { key: 'hmrime/simplified', lines: [`  hmrime/simplified: ${s.simplified}`] },
    { key: 'hmrime/punct', lines: [`  hmrime/punct: ${s.punct}`] },
    { key: 'hmrime/ascii', lines: [`  hmrime/ascii: ${s.ascii}`] },
    { key: 'hmrime/comment', lines: [`  hmrime/comment: ${s.showComment}`] },
    { key: 'hmrime/learn', lines: [`  hmrime/learn: ${s.learn}`] },
    { key: 'hmrime/fuzzy', lines: [`  hmrime/fuzzy: ${s.fuzzy === true}`] },
    { key: 'hmrime/schema', lines: [`  hmrime/schema: ${s.schema}`] },
    { key: 'hmrime/skin_light', lines: [`  hmrime/skin_light: ${s.skinLight ?? ''}`] },
    { key: 'hmrime/skin_dark', lines: [`  hmrime/skin_dark: ${s.skinDark ?? ''}`] },
    { key: 'hmrime/deploy_seq', lines: [`  hmrime/deploy_seq: ${s.deploySeq ?? 0}`] },
    { key: 'hmrime/reset_seq', lines: [`  hmrime/reset_seq: ${s.resetSeq ?? 0}`] },
    { key: 'hmrime/clear_seq', lines: [`  hmrime/clear_seq: ${s.clearSeq ?? 0}`] }
  ];
  return out;
}

export function hmrimeFieldsOf(s) {
  return [
    { key: KEY_CANDIDATE_LIMIT, value: String(s.candidateLimit) },
    { key: KEY_LAYOUT, value: s.layout },
    { key: KEY_ASCII, value: String(s.ascii) },
    { key: KEY_SIMPLIFIED, value: String(s.simplified) },
    { key: KEY_PUNCT, value: String(s.punct) },
    { key: KEY_LEARN, value: String(s.learn) },
    { key: KEY_FUZZY, value: String(s.fuzzy === true) },
    { key: KEY_COMMENT, value: String(s.showComment) },
    { key: KEY_SCHEMA, value: s.schema },
    { key: KEY_FONT_POINT, value: String(s.fontSize) },
    { key: KEY_DARK_MODE, value: s.darkMode },
    { key: KEY_SKIN_LIGHT, value: s.skin },
    { key: KEY_SKIN_DARK, value: '' },
    { key: KEY_DEPLOY_SEQ, value: String(s.deploySeq ?? 0) },
    { key: KEY_RESET_SEQ, value: String(s.resetSeq ?? 0) },
    { key: KEY_CLEAR_SEQ, value: String(s.clearSeq ?? 0) }
  ];
}

// ---- 测试脚手架 ----
function tmpDir(t) {
  const dir = mkdtempSync(join(tmpdir(), 'hmrime-cfg-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

/** v1 的 default.custom.yaml（用户升级前的那份，含手写注释与未知键） */
const V1_USER_PATCH = [
  '# 用户手写注释：改完重开设置窗口生效',
  'patch:',
  '  # 每页候选数',
  '  menu/page_size: 7',
  '  hmrime/candidate_limit: 7',
  '  style/color_scheme: harmony_ink_light',
  '  style/color_scheme_dark: harmony_ink_dark',
  '  style/hmrime_font_point: 20',
  '  style/hmrime_dark_mode: light',
  '  style/hmrime_layout: vertical',
  '  hmrime/simplified: false',
  '  hmrime/punct: false',
  '  hmrime/ascii: true',
  '  hmrime/comment: true',
  '  hmrime/learn: false',
  '  hmrime/fuzzy: true',
  '  hmrime/schema: double_pinyin_fuzhu',
  '  hmrime/skin_light: <base64>',
  '  hmrime/skin_dark: <base64dark>',
  '  hmrime/deploy_seq: 3',
  '  hmrime/reset_seq: 1',
  '  hmrime/clear_seq: 2',
  '  user/keep_me: 42',
  '  schema_list:',
  '    - {schema: double_pinyin_fuzhu}',
  '    - {schema: luna_pinyin}',
  ''
].join('\n');

test('老→新映射：v1 的每个键都落到 v2 的同名语义上（不丢、不串位）', (t) => {
  const dir = tmpDir(t);
  const cfg = join(dir, 'hmrime.custom.yaml');
  const s = loadModel(V1_USER_PATCH, '');
  assert.equal(s.candidateLimit, 7);
  assert.equal(s.layout, 'vertical');
  assert.equal(s.ascii, true);
  assert.equal(s.simplified, false);
  assert.equal(s.punct, false);
  assert.equal(s.learn, false);
  assert.equal(s.fuzzy, true);
  assert.equal(s.showComment, true);
  assert.equal(s.schema, 'double_pinyin_fuzhu');
  assert.equal(s.fontSize, 20);       // style/hmrime_font_point
  assert.equal(s.darkMode, 'light');  // style/hmrime_dark_mode
  assert.equal(s.skin, 'harmony_ink_light'); // style/color_scheme
  assert.equal(s.deploySeq, 3);
  assert.equal(s.resetSeq, 1);
  assert.equal(s.clearSeq, 2);

  const wrote = writeHmrime(cfg, hmrimeFieldsOf(s), hmrimeFieldsOf(DEFAULT_SETTINGS));
  // 全量：16 个 v2 键 + version
  assert.equal(wrote.length, 17);
  const text = readFileSync(cfg, 'utf8');
  assert.match(text, /^patch:$/m);
  assert.match(text, /^ {2}hmrime\/version: 2$/m);
  assert.match(text, /^ {2}hmrime\/input\/candidate_limit: 7$/m);
  assert.match(text, /^ {2}hmrime\/input\/layout: vertical$/m);
  assert.match(text, /^ {2}hmrime\/input\/ascii: true$/m);
  assert.match(text, /^ {2}hmrime\/look\/font_point: 20$/m);
  assert.match(text, /^ {2}hmrime\/look\/dark_mode: light$/m);
  assert.match(text, /^ {2}hmrime\/look\/skin_light: harmony_ink_light$/m);
  assert.match(text, /^ {2}hmrime\/look\/skin_dark: ''$/m);
  assert.match(text, /^ {2}hmrime\/req\/deploy_seq: 3$/m);
  assert.match(text, /^ {2}hmrime\/req\/reset_seq: 1$/m);
  assert.match(text, /^ {2}hmrime\/req\/clear_seq: 2$/m);
  // 老键不能出现在新文件里（只允许 v2 键 + version）
  for (const [oldKey] of V1_TO_V2) {
    assert.equal(text.includes(`  ${oldKey}:`), false, `老键不该写进新文件: ${oldKey}`);
  }
});

test('老键 hmrime/font 也映射到 hmrime/look/font_point（legacy 读取）', (t) => {
  const dir = tmpDir(t);
  const cfg = join(dir, 'hmrime.custom.yaml');
  const legacy = 'patch:\n  hmrime/font: 22\n';
  const s = loadModel(legacy, '');
  assert.equal(s.fontSize, 22);
  writeHmrime(cfg, hmrimeFieldsOf(s), hmrimeFieldsOf(DEFAULT_SETTINGS));
  assert.match(readFileSync(cfg, 'utf8'), /^ {2}hmrime\/look\/font_point: 22$/m);
});

test('round-trip 幂等：写两次字节完全相同，且第二次一个键都不写', (t) => {
  const dir = tmpDir(t);
  const cfg = join(dir, 'hmrime.custom.yaml');
  const s = loadModel(V1_USER_PATCH, '');
  const first = writeHmrime(cfg, hmrimeFieldsOf(s), hmrimeFieldsOf(DEFAULT_SETTINGS));
  assert.equal(first.length, 17);
  const bytes1 = readFileSync(cfg, 'utf8');
  const mtime1 = statSync(cfg).mtimeMs;
  const second = writeHmrime(cfg, hmrimeFieldsOf(s), hmrimeFieldsOf(DEFAULT_SETTINGS));
  assert.deepEqual(second, [], '第二次不该产生任何 diff（零写入）');
  assert.equal(readFileSync(cfg, 'utf8'), bytes1);
  assert.equal(statSync(cfg).mtimeMs, mtime1, '无 diff 时不能碰文件（否则部署指纹一直变）');

  // 再模拟一次「同一份设置、全新文件」：字节也必须一样（不依赖历史）
  const cfg2 = join(dir, 'hmrime2.custom.yaml');
  writeHmrime(cfg2, hmrimeFieldsOf(s), hmrimeFieldsOf(DEFAULT_SETTINGS));
  assert.equal(readFileSync(cfg2, 'utf8'), bytes1);
});

test('未知键与注释保留：用户手写的其它键、注释、修改都不丢', (t) => {
  const dir = tmpDir(t);
  const cfg = join(dir, 'hmrime.custom.yaml');
  const hand = [
    '# 顶部说明（用户写的）',
    'patch:',
    '  hmrime/version: 2',
    '  # 我的备注：候选数喜欢 8',
    '  hmrime/input/candidate_limit: 8',
    '  myapp/extra_setting: hello',
    '  hmrime/look/skin_dark: my_custom_dark',
    '  other/deep:',
    '    nested: 1',
    ''
  ].join('\n');
  writeFileSync(cfg, hand, 'utf8');
  const s = { ...DEFAULT_SETTINGS, candidateLimit: 7 };
  const wrote = writeHmrime(cfg, hmrimeFieldsOf(s), hmrimeFieldsOf(DEFAULT_SETTINGS));
  // 只有 candidate_limit 变（7 != 8）；skin_dark 空串不能盖掉用户非空值
  assert.deepEqual(wrote, [KEY_CANDIDATE_LIMIT]);
  const text = readFileSync(cfg, 'utf8');
  assert.match(text, /# 顶部说明（用户写的）/);
  assert.match(text, /# 我的备注：候选数喜欢 8/);
  assert.match(text, /^ {2}hmrime\/input\/candidate_limit: 7$/m);
  assert.match(text, /^ {2}myapp\/extra_setting: hello$/m);
  assert.match(text, /^ {2}hmrime\/look\/skin_dark: my_custom_dark$/m);
  assert.match(text, /^ {2}other\/deep:$/m);
  assert.match(text, /^ {4}nested: 1$/m);
  assert.equal((text.match(/candidate_limit:/g) || []).length, 1, '同键替换，不追加重复键');
});

test('坏文件：先备份 .bak，再按默认值回退，不静默覆盖用户原文件', (t) => {
  const dir = tmpDir(t);
  const cfg = join(dir, 'hmrime.custom.yaml');
  const broken = 'patch:\n\thmrime/version: 2\nthis is not yaml at all\n';
  writeFileSync(cfg, broken, 'utf8');
  const raw = readHmrimeRaw(cfg);
  assert.equal(raw.exists, false);
  assert.equal(raw.broken, true);
  assert.equal(raw.version, 0);
  assert.equal(existsSync(cfg), false, '坏文件必须被移走');
  assert.equal(readFileSync(cfg + '.bak', 'utf8'), broken, '.bak 要留原文');

  // 回退默认值后写盘：得到一份干净的 v2 文件
  const s = loadModel('', raw.text);
  assert.deepEqual(s, DEFAULT_SETTINGS);
  writeHmrime(cfg, hmrimeFieldsOf(s), hmrimeFieldsOf(DEFAULT_SETTINGS));
  assert.match(readFileSync(cfg, 'utf8'), /^ {2}hmrime\/version: 2$/m);
});

test('老键兜底读取：新文件缺失的键回退 default.custom.yaml（Q4）', (t) => {
  const dir = tmpDir(t);
  const cfg = join(dir, 'hmrime.custom.yaml');
  writeFileSync(cfg, [
    'patch:',
    '  hmrime/version: 2',
    '  hmrime/input/font_point_placeholder: 1',
    '  hmrime/look/font_point: 24',
    ''
  ].join('\n'), 'utf8');
  const s = loadModel(V1_USER_PATCH, readFileSync(cfg, 'utf8'));
  // 新文件只声明了字号；其余键全部来自老位置
  assert.equal(s.fontSize, 24);
  assert.equal(s.candidateLimit, 7);
  assert.equal(s.schema, 'double_pinyin_fuzhu');
  assert.equal(s.layout, 'vertical');
  assert.equal(s.fuzzy, true);
});

test('Q5：skin_light 缺失时采纳 style/color_scheme，存在时以新键为准', () => {
  const oldText = 'patch:\n  style/color_scheme: legacy_skin\n';
  assert.equal(loadModel(oldText, '').skin, 'legacy_skin');
  const newText = 'patch:\n  hmrime/version: 2\n  hmrime/look/skin_light: new_skin\n';
  assert.equal(loadModel(oldText, newText).skin, 'new_skin');
});

test('skin_dark 空串 = 按约定推导：写盘恒为空串，且不覆盖用户手写的非空值', (t) => {
  const dir = tmpDir(t);
  const cfg = join(dir, 'hmrime.custom.yaml');
  const s = { ...DEFAULT_SETTINGS, skin: 'harmony_ink_light' };
  writeHmrime(cfg, hmrimeFieldsOf(s), hmrimeFieldsOf(DEFAULT_SETTINGS));
  const text = readFileSync(cfg, 'utf8');
  // 空串 = 让面板/引擎按 pairedDarkIdOf(skin_light) 推导，绝不写死推导结果
  assert.match(text, /^ {2}hmrime\/look\/skin_dark: ''$/m);
  assert.equal(text.includes('harmony_ink_dark'), false);
});

test('镜像双写：MIRROR_V1_KEYS 期间老键跟着写回 default.custom.yaml', () => {
  const text = readFileSync(SETTINGS_ETS, 'utf8');
  assert.match(text, /export const MIRROR_V1_KEYS: boolean = true;/);
  const s = loadModel(V1_USER_PATCH, '');
  const start = 'patch:\n  schema_list:\n    - {schema: luna_pinyin}\n';
  const items = engineBlocks(s).concat(mirrorBlocks(s));
  const out = patchKeysText(start, items);
  assert.match(out, /^ {2}menu\/page_size: 7$/m);
  assert.match(out, /^ {2}hmrime\/candidate_limit: 7$/m);
  assert.match(out, /^ {2}style\/color_scheme: harmony_ink_light$/m);
  assert.match(out, /^ {2}style\/hmrime_font_point: 20$/m);
  assert.match(out, /^ {2}hmrime\/schema: double_pinyin_fuzhu$/m);
  assert.match(out, /^ {2}hmrime\/deploy_seq: 3$/m);
  // 引擎键和 schema_list 都得留着
  assert.match(out, /^ {2}schema_list:$/m);
  assert.match(out, /- \{schema: luna_pinyin\}/);
});

test('源码守卫：.ets 里的键表 / 分支与本测试一致', () => {
  const hc = readFileSync(HMRIME_ETS, 'utf8');
  const st = readFileSync(SETTINGS_ETS, 'utf8');
  const rw = readFileSync(WRITER_ETS, 'utf8');

  assert.match(hc, /export const HMRIME_VERSION = 2;/);
  for (const key of V2_KEYS) {
    assert.equal(hc.includes(`'${key}'`), true, `HmrimeConfig.ets 缺键常量: ${key}`);
  }
  // 写盘必须走原子替换（tmp → rename），禁止 TRUNC 覆盖
  assert.match(rw, /const tmp: string = `\$\{path\}\.tmp`;/);
  assert.match(rw, /fs\.renameSync\(tmp, path\)/);
  // Settings 侧的读顺序：先 parse 老文件，再用新文件覆盖
  assert.match(st, /applyHmrimeEntries\(cache, raw\.entries\)/);
  assert.match(st, /const raw: HmrimeRaw = readHmrimeRaw\(context\);/);
  // 每进程一次的迁移（不能轮询重写）
  assert.match(st, /let hmrimeMigrated: boolean = false;/);
  assert.match(st, /if \(hmrimeMigrated\) \{[\s\S]{0,80}return;/);
  // 不再有「每 5 秒重写」的轮询入口
  assert.equal(/setInterval\([\s\S]{0,120}loadSettings/.test(st), false, 'Settings.ets 里不该有定时轮询 loadSettings');
  // 不写 base64 调色板键到新文件
  assert.equal(/skinLight/.test(st.slice(st.indexOf('function hmrimeFieldsOf'), st.indexOf('function hmrimeFieldsOf') + 900)), false);
});

test('base 文件与清单：hmrime.yaml 存在、MANIFEST 收录（否则部署会报 invalid config）', () => {
  assert.equal(existsSync(BASE_YAML), true, '缺 rawfile/rime/hmrime.yaml');
  const base = readFileSync(BASE_YAML, 'utf8');
  assert.match(base, /^hmrime: \{\}$/m);
  const manifest = JSON.parse(readFileSync(MANIFEST, 'utf8'));
  assert.equal(manifest.files.includes('hmrime.yaml'), true, 'MANIFEST.files 必须收录 hmrime.yaml');
  assert.match(manifest.dataVersion, /^[0-9a-f]{12,16}$/);
});