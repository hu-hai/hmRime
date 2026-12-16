// 皮肤「合并写」的离线对照测试。
//
// 为什么这样测：合并逻辑写在 entry/src/main/ets/common/Skin.ets 里，是 ArkTS 模块
// （文件头部 import @kit.CoreFileKit / @kit.AbilityKit …），node 直接 import 不了，
// 也没有 tsc/ArkTS 编译器可用来单独跑它。所以按 tests/rime-logic.test.mjs 的老办法：
// 把**纯文本级**的算法（只吃字符串、不碰文件 IO 与 ArkTS 类型）在这里用 JS 一模一
// 样复制一份做断言；再用「源码守卫」测试确认 Skin.ets 里确实存在同名的导出函数、
// 且 MERGE_KEYS 键表与这里一致，避免两边悄悄走偏。
//
// 对应 Skin.ets：
//   mergeSkinYaml(existingText, s)   目标方案的文本级合并（本文件 mergeSkinYaml）
//   writeSkinMerged(path, skin, text) 合并写落盘（文件不存在 → serializeSkin 骨架）
//
// 要守住的用户需求：从 Weasel 拷来的 weasel.custom.yaml 保存一次之后，文件里我们
// 不认识/没生效的字段（shadow_color / hilited_* / author / style/* / 注释 / 第二个
// 方案段）一个都不能少。

import { existsSync, readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import assert from 'node:assert/strict';

const HERE = dirname(fileURLToPath(import.meta.url));
const SKIN_ETS = join(HERE, '..', 'entry', 'src', 'main', 'ets', 'common', 'Skin.ets');
const REAL_FIXTURE = 'C:\\Users\\hhk00\\WorkBuddy\\2026-12-15-12-08-59\\app-colors\\候选配置\\weasel.custom.01-焦橙白字.yaml';

// ---- 对应 Skin.ets 的 MERGE_KEYS / MERGE_COLOR_KEYS ----
const MERGE_KEYS = [
  'name', 'back_color', 'text_color', 'hilited_candidate_text_color',
  'hilited_candidate_back_color', 'comment_text_color', 'label_color',
  'border_color', 'corner_radius', 'border_width', 'font_point', 'horizontal'
];
const MERGE_COLOR_KEYS = [
  'back_color', 'text_color', 'hilited_candidate_text_color', 'hilited_candidate_back_color',
  'comment_text_color', 'label_color', 'border_color'
];
const SCHEME_PREFIXES = ['preset_color_schemes/', 'schemes/', 'skins/'];

// ---- 对应 Skin.ets normalizeColor(c, false) / toHex0x(c) ----
export function normalizeColor(raw, bgr = false) {
  let v = String(raw).trim();
  if ((v.startsWith("'") && v.endsWith("'")) || (v.startsWith('"') && v.endsWith('"'))) {
    v = v.substring(1, v.length - 1);
  }
  const fromHex0x = /^0x/i.test(v);
  v = v.replace(/^0x/i, '').replace(/^#/, '');
  let alpha = '';
  if (v.length === 8) {
    alpha = v.substring(0, 2);
    v = v.substring(2);
  } else if (v.length === 7) {
    v = v.substring(1);
  }
  if (!/^[0-9a-fA-F]{6}$/.test(v)) return '';
  if (bgr && fromHex0x) v = `${v.substring(4, 6)}${v.substring(2, 4)}${v.substring(0, 2)}`;
  if (alpha.toUpperCase() === 'FF') alpha = '';
  return `#${alpha}${v}`.toUpperCase();
}

export function toHex0x(c) {
  const n = normalizeColor(c);
  const rgb = n.length === 9 ? n.substring(3) : (n.length === 7 ? n.substring(1) : '');
  if (rgb.length === 0) return '0x000000';
  return `0x${rgb.substring(4, 6)}${rgb.substring(2, 4)}${rgb.substring(0, 2)}`;
}

// ---- 对应 RimeConfigWriter.stripComment() / unquote() ----
export function stripComment(line) {
  let inS = false;
  let inD = false;
  for (let i = 0; i < line.length; i++) {
    const c = line.charAt(i);
    if (c === "'" && !inD) inS = !inS;
    else if (c === '"' && !inS) inD = !inD;
    else if (c === '#' && !inS && !inD) return line.substring(0, i);
  }
  return line;
}

export function unquote(s) {
  const t = String(s).trim();
  if (t.length >= 2) {
    const a = t.charAt(0);
    const b = t.charAt(t.length - 1);
    if ((a === '"' && b === '"') || (a === "'" && b === "'")) return t.substring(1, t.length - 1);
  }
  return t;
}

// ---- 以下对应 Skin.ets 里合并写的私有辅助函数 ----
function indentWidth(line) {
  let n = 0;
  while (n < line.length) {
    const c = line.charAt(n);
    if (c === ' ') n += 1;
    else if (c === '\t') n += 2;
    else break;
  }
  return n;
}

function keyColonAt(line) {
  let inS = false;
  let inD = false;
  for (let i = 0; i < line.length; i++) {
    const c = line.charAt(i);
    if (c === "'" && !inD) inS = !inS;
    else if (c === '"' && !inS) inD = !inD;
    else if (c === ':' && !inS && !inD) return i;
  }
  return -1;
}

function lineKey(line) {
  const body = stripComment(line);
  const colon = keyColonAt(body);
  if (colon <= 0) return '';
  return unquote(body.substring(0, colon));
}

function lineValue(line) {
  const body = stripComment(line);
  const colon = keyColonAt(body);
  if (colon <= 0) return '';
  return unquote(body.substring(colon + 1));
}

function spaces(n) {
  let out = '';
  for (let i = 0; i < n; i++) out += ' ';
  return out;
}

function blockAfter(lines, start, startIndent) {
  let end = lines.length;
  for (let j = start + 1; j < lines.length; j++) {
    const body = stripComment(lines[j]);
    if (body.trim().length === 0) continue;
    if (indentWidth(body) <= startIndent) {
      end = j;
      break;
    }
  }
  let childIndent = startIndent + 2;
  for (let j = start + 1; j < end; j++) {
    const body = stripComment(lines[j]);
    if (body.trim().length === 0) continue;
    childIndent = indentWidth(body);
    break;
  }
  return { start, end, startIndent, childIndent, top: false };
}

function findSchemeBlock(lines, id) {
  const stack = [];
  const indents = [];
  for (let i = 0; i < lines.length; i++) {
    const body = stripComment(lines[i]);
    if (body.trim().length === 0) continue;
    const ind = indentWidth(body);
    while (indents.length > 0 && ind <= indents[indents.length - 1]) {
      indents.pop();
      stack.pop();
    }
    const colon = keyColonAt(body);
    if (colon <= 0) continue;
    const key = unquote(body.substring(0, colon));
    const value = unquote(body.substring(colon + 1));
    let path = stack.length > 0 ? `${stack.join('/')}/${key}` : key;
    if (path.startsWith('patch/')) path = path.substring(6);
    if (value.length === 0) {
      for (const p of SCHEME_PREFIXES) {
        if (path === `${p}${id}`) return blockAfter(lines, i, ind);
      }
      stack.push(key);
      indents.push(ind);
    }
  }
  return null;
}

function findTopLevelBlock(lines) {
  let hits = 0;
  for (const line of lines) {
    const body = stripComment(line);
    if (body.trim().length === 0 || indentWidth(body) !== 0) continue;
    const k = lineKey(line);
    if (k.length > 0 && MERGE_KEYS.indexOf(k) >= 0) hits++;
  }
  if (hits < 2) return null;
  return { start: -1, end: lines.length, startIndent: 0, childIndent: 0, top: true };
}

function mergeValueOf(s, key) {
  switch (key) {
    case 'name': return s.label;
    case 'back_color': return s.back;
    case 'text_color': return s.text;
    case 'hilited_candidate_text_color': return s.accent;
    case 'hilited_candidate_back_color': return s.hilite;
    case 'comment_text_color': return s.commentColor;
    case 'label_color': return s.labelColor;
    case 'border_color': return s.divider;
    case 'corner_radius': return `${Math.round(s.radius)}`;
    case 'border_width': return s.borderWidth === undefined ? '' : `${Math.round(s.borderWidth)}`;
    case 'font_point': return `${Math.round(s.fontPoint)}`;
    case 'horizontal': return s.horizontal ? 'true' : 'false';
    default: return '';
  }
}

function yamlNeedsQuote(v) {
  if (v.length === 0) return true;
  if (v !== v.trim()) return true;
  return /[:#\[\]{}&*!|>%@`]/.test(v) || v.charAt(0) === '"' || v.charAt(0) === "'";
}

function escapeForQuote(v, q) {
  if (q === "'") return v.replace(/'/g, "''");
  return v.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

function formatMergeValue(key, neutral, origRaw, hex0x) {
  if (MERGE_COLOR_KEYS.indexOf(key) < 0) {
    if (key === 'name' && yamlNeedsQuote(neutral)) return `"${escapeForQuote(neutral, '"')}"`;
    return neutral;
  }
  const orig = unquote(origRaw).trim();
  let use0x = hex0x;
  if (orig.startsWith('0x') || orig.startsWith('0X')) use0x = true;
  else if (orig.startsWith('#')) use0x = false;
  if (!use0x) return normalizeColor(neutral);
  // 0xAABBGGRR 风格：原值带 alpha（8 位）就继续带，skin 自己带 alpha 时用 skin 的
  const hx = toHex0x(neutral);
  let alpha = '';
  const norm = normalizeColor(neutral);
  if (norm.length === 9) alpha = norm.substring(1, 3);
  else if (/^0[xX][0-9a-fA-F]{8}$/.test(orig)) alpha = orig.substring(2, 4).toUpperCase();
  return alpha.length === 2 ? `0x${alpha}${hx.substring(2)}` : hx;
}

function rewriteLineValue(line, newValue) {
  const bodyLen = stripComment(line).length;
  const body = line.substring(0, bodyLen);
  const comment = line.substring(bodyLen);
  const colon = keyColonAt(body);
  if (colon <= 0) return line;
  const prefix = body.substring(0, colon + 1);
  const rest = body.substring(colon + 1);
  let lead = '';
  let k = 0;
  while (k < rest.length && (rest.charAt(k) === ' ' || rest.charAt(k) === '\t')) {
    lead += rest.charAt(k);
    k += 1;
  }
  let val = rest.substring(k);
  let trail = '';
  while (val.length > 0) {
    const c = val.charAt(val.length - 1);
    if (c !== ' ' && c !== '\t') break;
    trail = c + trail;
    val = val.substring(0, val.length - 1);
  }
  let q = '';
  if (val.length >= 2) {
    const a = val.charAt(0);
    if ((a === '"' || a === "'") && val.charAt(val.length - 1) === a) q = a;
  }
  let outVal = newValue;
  if (q.length > 0) outVal = `${q}${escapeForQuote(newValue, q)}${q}`;
  else if (yamlNeedsQuote(newValue)) outVal = `"${escapeForQuote(newValue, '"')}"`;
  const gap = trail.length > 0 || comment.trim().length === 0 ? trail : ' ';
  return `${prefix}${lead}${outVal}${gap}${comment}`;
}

function blockUsesHex0x(lines, b) {
  let hex = 0;
  let hash = 0;
  for (let j = b.top ? 0 : b.start + 1; j < b.end; j++) {
    if (MERGE_COLOR_KEYS.indexOf(lineKey(lines[j])) < 0) continue;
    const v = unquote(lineValue(lines[j]));
    if (v.startsWith('0x') || v.startsWith('0X')) hex += 1;
    else if (v.startsWith('#')) hash += 1;
  }
  return hex >= hash;
}

function blockInsertIndex(lines, b) {
  let last = b.top ? -1 : b.start;
  for (let j = b.top ? 0 : b.start + 1; j < b.end; j++) {
    if (stripComment(lines[j]).trim().length > 0) last = j;
  }
  return last + 1;
}

/** 对应 Skin.ets mergeSkinYaml() */
export function mergeSkinYaml(existingText, s) {
  const nl = existingText.indexOf('\r\n') >= 0 ? '\r\n' : '\n';
  const rawLines = existingText.split('\n');
  const lines = [];
  for (const r of rawLines) lines.push(r.endsWith('\r') ? r.substring(0, r.length - 1) : r);
  while (lines.length > 0 && lines[lines.length - 1].trim().length === 0) lines.pop();
  if (lines.length === 0) return '';
  let block = findSchemeBlock(lines, s.id);
  if (block === null) block = findTopLevelBlock(lines);
  if (block === null) return '';
  const hex0x = blockUsesHex0x(lines, block);
  const out = lines.slice();
  const append = [];
  const from = block.top ? 0 : block.start + 1;
  for (const key of MERGE_KEYS) {
    const neutral = mergeValueOf(s, key);
    if (neutral.length === 0) continue;
    let found = false;
    for (let j = from; j < block.end; j++) {
      const body = stripComment(lines[j]);
      if (body.trim().length === 0) continue;
      const ind = indentWidth(body);
      if (block.top ? ind !== 0 : ind <= block.startIndent) continue;
      if (lineKey(lines[j]) !== key) continue;
      const written = formatMergeValue(key, neutral, lineValue(lines[j]), hex0x);
      out[j] = rewriteLineValue(lines[j], written);
      found = true;
    }
    if (!found) {
      const pad = spaces(block.childIndent);
      append.push(`${pad}${key}: ${formatMergeValue(key, neutral, '', hex0x)}`);
    }
  }
  if (append.length > 0) {
    const at = blockInsertIndex(lines, block);
    const merged = [];
    for (let i = 0; i < out.length; i++) {
      if (i === at) for (const a of append) merged.push(a);
      merged.push(out[i]);
    }
    if (at >= out.length) for (const a of append) merged.push(a);
    return merged.join(nl) + nl;
  }
  return out.join(nl) + nl;
}

// ---------------------------------------------------------------- fixture
//
// 真实输入（用户从 Windows 小狼毫拷来的 weasel.custom.yaml，92 行、两个方案、大量
// 行尾注释与注释段）：保留原文，只做断言用。
const FIXTURE = `# ============================================================
# 鸿蒙 PC 输入法 · 配色配置（Rime 小狼毫 / Weasel）
# 方向 01 · 焦橙白字 / BURNT ORANGE
# 高亮 = 深橙底 #C83412 + 暖白字 #FFF7EE（浅深两套共用同一高亮色）
#
# 与基础版相比，只改了下列高亮相关键，其余颜色与版式完全不变：
#   hilited_text_color / hilited_back_color
#   hilited_candidate_back_color / hilited_candidate_text_color
#   hilited_candidate_label_color / hilited_label_color
#   hilited_comment_text_color / hilited_mark_color
#   hilited_candidate_border_color
#
# 对比度（WCAG 2.x）：
#   首选词   #FFF7EE / #C83412 = 5.00 : 1（AA）
#   首选注释 #FFECE2 / #C83412 = 4.64 : 1（AA）
#
# 安装：
#   1. 右键任务栏小狼毫图标 -> 用户文件夹（通常是 %APPDATA%\\Rime）
#   2. 备份原 weasel.custom.yaml，把本文件复制为 weasel.custom.yaml
#      （若原文件有其它自定义，只合并 patch 下的条目，不要整文件覆盖）
#   3. 右键图标 -> 重新部署
#
# 颜色格式：Weasel 默认 ABGR = 0xAABBGGRR（本文件不设 color_format）
# 深色自动切换：Weasel 0.16.0+（Windows 10 1809+）
# ============================================================
patch:
  "style/color_scheme": harmony_ink_light
  "style/color_scheme_dark": harmony_ink_dark

  "preset_color_schemes/harmony_ink_light":
    name: "鸿蒙墨韵·浅 / Harmony Ink Light"
    author: "鸿蒙 PC 输入法 · Color System"
    back_color: 0xFFE4EEF2  # F2EEE4 · 候选窗背景
    border_color: 0xFFC2CFD5  # D5CFC2 · 候选窗边框
    shadow_color: 0x33261812  # 121826 · alpha 33 · 窗口投影（墨色 20%）
    text_color: 0xFF261812  # 121826 · 预编辑文字
    hilited_text_color: 0xFFEEF7FF  # FFF7EE · 预编辑高亮文字（暖白）
    hilited_back_color: 0xFF1234C8  # C83412 · 预编辑高亮底（深橙）
    candidate_back_color: 0xFFE4EEF2  # F2EEE4 · 普通候选底
    candidate_text_color: 0xFF261812  # 121826 · 普通候选文字
    comment_text_color: 0xFF616A6D  # 6D6A61 · 候选注释
    label_color: 0xFF616A6D  # 6D6A61 · 候选序号
    hilited_candidate_back_color: 0xFF1234C8  # C83412 · 首选背景（深橙）
    hilited_candidate_text_color: 0xFFEEF7FF  # FFF7EE · 首选文字（暖白）
    hilited_label_color: 0xFFEEF7FF  # FFF7EE · 首选序号（兼容旧版）
    hilited_candidate_label_color: 0xFFEEF7FF  # FFF7EE · 首选序号
    hilited_comment_text_color: 0xFFE2ECFF  # FFECE2 · 首选注释（暖白）
    hilited_mark_color: 0xFFEEF7FF  # FFF7EE · 首选标记（暖白）
    hilited_candidate_border_color: 0xFF1234C8  # C83412 · 首选边框（与底色一致）
    prevpage_color: 0xFF1234C8  # C83412 · 上一页箭头
    nextpage_color: 0xFF1234C8  # C83412 · 下一页箭头

  "preset_color_schemes/harmony_ink_dark":
    name: "鸿蒙墨韵·深 / Harmony Ink Dark"
    author: "鸿蒙 PC 输入法 · Color System"
    back_color: 0xFF20130E  # 0E1320 · 候选窗背景
    border_color: 0xFF48342A  # 2A3448 · 候选窗边框
    shadow_color: 0x66000000  # 000000 · alpha 66 · 窗口投影（纯黑 40%）
    text_color: 0xFFE4EFF4  # F4EFE4 · 预编辑文字
    hilited_text_color: 0xFFEEF7FF  # FFF7EE · 预编辑高亮文字（暖白）
    hilited_back_color: 0xFF1234C8  # C83412 · 预编辑高亮底（深橙）
    candidate_back_color: 0xFF20130E  # 0E1320 · 普通候选底
    candidate_text_color: 0xFFE4EFF4  # F4EFE4 · 普通候选文字
    comment_text_color: 0xFFB5A39A  # 9AA3B5 · 候选注释
    label_color: 0xFFB5A39A  # 9AA3B5 · 候选序号
    hilited_candidate_back_color: 0xFF1234C8  # C83412 · 首选背景（深橙）
    hilited_candidate_text_color: 0xFFEEF7FF  # FFF7EE · 首选文字（暖白）
    hilited_label_color: 0xFFEEF7FF  # FFF7EE · 首选序号（兼容旧版）
    hilited_candidate_label_color: 0xFFEEF7FF  # FFF7EE · 首选序号
    hilited_comment_text_color: 0xFFE2ECFF  # FFECE2 · 首选注释（暖白）
    hilited_mark_color: 0xFFEEF7FF  # FFF7EE · 首选标记（暖白）
    hilited_candidate_border_color: 0xFF1234C8  # C83412 · 首选边框（与底色一致）
    prevpage_color: 0xFF426BFF  # FF6B42 · 上一页箭头
    nextpage_color: 0xFF426BFF  # FF6B42 · 下一页箭头

  # ----------------------------------------------------------
  # 可选版式：让候选窗比例更接近规范稿，不影响配色本身。
  # 如不需要可整段删除，或参考 weasel.layout.example.yaml。
  # ----------------------------------------------------------
  # "style/horizontal": true
  # "style/inline_preedit": true
  # "style/font_face": "Microsoft YaHei UI"
  # "style/font_point": 15
  # "style/label_font_point": 12
  # "style/comment_font_point": 12
  # "style/layout/margin_x": 14
  # "style/layout/margin_y": 10
  # "style/layout/candidate_spacing": 18
  # "style/layout/hilite_padding_x": 10
  # "style/layout/hilite_padding_y": 6
  # "style/layout/hilite_spacing": 6
  # "style/layout/round_corner": 10
`;

/** 从 fixture 里解析出来、准备写回的皮肤（就是用户改完色之后的那套） */
function fixtureSkin(overrides = {}) {
  return {
    id: 'harmony_ink_light',
    label: '鸿蒙墨韵·浅 / Harmony Ink Light',
    back: '#F2EEE4',
    text: '#121826',
    accent: '#FFF7EE',
    divider: '#D5CFC2',
    hilite: '#C83412',
    labelColor: '#6D6A61',
    commentColor: '#6D6A61',
    radius: 10,
    borderWidth: undefined,
    fontPoint: 15,
    horizontal: true,
    ...overrides
  };
}

/** fixture 里第二套（深色）方案段的原文，用来断言「一个字节都没动」 */
function darkBlockOf(text) {
  const start = text.indexOf('  "preset_color_schemes/harmony_ink_dark":');
  const end = text.indexOf('  # ----------------------------------------------------------', start);
  return text.substring(start, end);
}

// ---------------------------------------------------------------- 断言

test('合并写：不认识的键 / 注释 / 第二个方案段全部保留', () => {
  const merged = mergeSkinYaml(FIXTURE, fixtureSkin({ hilite: '#AA1122' }));
  assert.notEqual(merged, '');
  // 我们完全不管的键
  assert.match(merged, /hilited_mark_color: 0xFFEEF7FF/);
  assert.match(merged, /shadow_color: 0x33261812/);
  assert.match(merged, /author: "鸿蒙 PC 输入法 · Color System"/);
  assert.match(merged, /hilited_label_color: 0xFFEEF7FF/);
  assert.match(merged, /hilited_candidate_label_color: 0xFFEEF7FF/);
  assert.match(merged, /hilited_candidate_border_color: 0xFF1234C8/);
  assert.match(merged, /hilited_text_color: 0xFFEEF7FF/);
  assert.match(merged, /hilited_back_color: 0xFF1234C8/);
  assert.match(merged, /candidate_text_color: 0xFF261812/);
  assert.match(merged, /prevpage_color: 0xFF1234C8/);
  assert.match(merged, /nextpage_color: 0xFF1234C8/);
  // style 段（含明暗配对）
  assert.match(merged, /"style\/color_scheme": harmony_ink_light/);
  assert.match(merged, /"style\/color_scheme_dark": harmony_ink_dark/);
  // 注释行、被注释掉的 style 选项一个不少
  assert.match(merged, /# 方向 01 · 焦橙白字 \/ BURNT ORANGE/);
  assert.match(merged, /# 颜色格式：Weasel 默认 ABGR/);
  assert.match(merged, /  # "style\/layout\/round_corner": 10/);
  // 第二个方案段逐字节不变（含它自己的 back_color/shadow_color/暗色 prevpage）
  assert.equal(darkBlockOf(merged), darkBlockOf(FIXTURE));
  // patch 前缀与空行结构还在（文件开头是整段注释，patch: 在注释之后）
  assert.match(merged, /\npatch:\n {2}"style\/color_scheme": harmony_ink_light\n/);
  assert.ok(merged.startsWith('# ===='));
});

test('合并写：只更新目标方案里我们管得着的键的值，行尾注释保留', () => {
  const merged = mergeSkinYaml(FIXTURE, fixtureSkin({ hilite: '#AA1122' }));
  // 原值是 0xFF1234C8（ABGR，带 alpha）→ 继续带 alpha，只换 RGB 三段
  assert.match(merged, /    hilited_candidate_back_color: 0xFF2211AA  # C83412 · 首选背景（深橙）/);
  // 只看浅色方案段（深色段本来就有同一个旧值，它不该被动）
  const light = merged.substring(
    merged.indexOf('"preset_color_schemes/harmony_ink_light"'),
    merged.indexOf('"preset_color_schemes/harmony_ink_dark"'));
  assert.ok(light.includes('hilited_candidate_back_color: 0xFF2211AA'));
  assert.ok(!light.includes('hilited_candidate_back_color: 0xFF1234C8'));
  // 同一段里没变的颜色保持原样（值 + 注释都不动）
  assert.match(merged, /    back_color: 0xFFE4EEF2  # F2EEE4 · 候选窗背景/);
  assert.match(merged, /    text_color: 0xFF261812  # 121826 · 预编辑文字/);
});

test('合并写：段里缺的已知键追加在段末，顺序与 serializeSkin 一致', () => {
  const merged = mergeSkinYaml(FIXTURE, fixtureSkin());
  // fixture 的两个方案都没写 corner_radius / font_point / horizontal
  const lines = merged.split('\n');
  const at = lines.indexOf('    nextpage_color: 0xFF1234C8  # C83412 · 下一页箭头');
  assert.ok(at > 0);
  assert.equal(lines[at + 1], '    corner_radius: 10');
  assert.equal(lines[at + 2], '    font_point: 15');
  assert.equal(lines[at + 3], '    horizontal: true');
  // 追加后紧跟空行 → 第二个方案段的位置没有被破坏
  assert.equal(lines[at + 4], '');
  // border_width 是 undefined：既不追加也不删
  assert.doesNotMatch(merged, /border_width/);
  // 绝不硬写 dark: false
  assert.doesNotMatch(merged, /^\s*dark:/m);
});

test('合并写是幂等的：同样的内容写第二遍，文本逐字节一致', () => {
  const s = fixtureSkin({ hilite: '#AA1122', radius: 12, fontPoint: 14 });
  const once = mergeSkinYaml(FIXTURE, s);
  const twice = mergeSkinYaml(once, s);
  assert.equal(twice, once);
});

test('合并写：换行风格跟随原文件（CRLF 进来 CRLF 出去）', () => {
  const crlf = FIXTURE.replace(/\n/g, '\r\n');
  const merged = mergeSkinYaml(crlf, fixtureSkin({ hilite: '#AA1122' }));
  assert.ok(!/[^\r]\n/.test(merged), '不应出现裸 LF');
  assert.ok(!merged.includes('\r\r'), '不应出现重复 CR');
  assert.equal(mergeSkinYaml(merged, fixtureSkin({ hilite: '#AA1122' })), merged);
  assert.match(merged, /hilited_mark_color: 0xFFEEF7FF/);
});

test('合并写：文件里没有目标方案段时返回空串（调用方回退骨架写）', () => {
  const other = 'patch:\n  "style/font_point": 14\n  "style/horizontal": true\n';
  assert.equal(mergeSkinYaml(other, fixtureSkin()), '');
  assert.equal(mergeSkinYaml('', fixtureSkin()), '');
});

test('合并写：单方案文件（顶层直接 back_color/...）也能合并且不丢顶层其它键', () => {
  const single = 'id: mine\nauthor: 某人\nback_color: 0xFFE4EEF2\ntext_color: 0xFF261812\n';
  const merged = mergeSkinYaml(single, fixtureSkin({ id: 'mine', back: '#000000' }));
  assert.match(merged, /^id: mine$/m);
  assert.match(merged, /^author: 某人$/m);
  assert.match(merged, /^back_color: 0xFF000000$/m);
  assert.match(merged, /^text_color: 0xFF261812$/m);
  assert.match(merged, /^corner_radius: 10$/m);
});

test('合并写：两段式写法 preset_color_schemes: + <id>: 也能定位', () => {
  const nested = [
    'patch:',
    '  preset_color_schemes:',
    '    mine:',
    '      back_color: 0xFFE4EEF2',
    '      text_color: 0xFF261812',
    '      shadow_color: 0x33261812',
    ''
  ].join('\n');
  const merged = mergeSkinYaml(nested, fixtureSkin({ id: 'mine', text: '#FF0000' }));
  assert.match(merged, /^ {6}text_color: 0xFF0000FF$/m);
  assert.match(merged, /^ {6}shadow_color: 0x33261812$/m);
  assert.match(merged, /^ {6}back_color: 0xFFE4EEF2$/m);
});

test('合并写：只有 #RRGGBB 风格的颜色就继续写 #，不混入 0x', () => {
  const hashFile = [
    'patch:',
    '  "preset_color_schemes/mine":',
    '    back_color: "#FFFFFF"',
    '    text_color: "#202124"',
    ''
  ].join('\n');
  const merged = mergeSkinYaml(hashFile, fixtureSkin({ id: 'mine', back: '#101010' }));
  assert.match(merged, /^ {4}back_color: "#101010"$/m);
  assert.doesNotMatch(merged, /0x101010/);
});

test('源码守卫：Skin.ets 里确实有合并写的导出函数与同一张键表', () => {
  const src = readFileSync(SKIN_ETS, 'utf8');
  assert.ok(src.includes('export function mergeSkinYaml(existingText: string, s: Skin): string'));
  assert.ok(src.includes('export function writeSkinMerged(path: string, skin: Skin, existingText: string): boolean'));
  // saveCustomSkin 必须走合并写（三个保存入口都经过它）
  const save = src.substring(src.indexOf('export function saveCustomSkin'));
  assert.ok(save.substring(0, 2000).includes('writeSkinMerged('));
  // 键表两边一致
  const block = src.substring(src.indexOf('const MERGE_KEYS'), src.indexOf('];', src.indexOf('const MERGE_KEYS')));
  for (const k of MERGE_KEYS) {
    assert.ok(block.includes(`'${k}'`), `MERGE_KEYS 缺少 ${k}`);
  }
  // 合并写里绝不该出现 dark: false 的硬写
  const mergeSrc = src.substring(src.indexOf('export function mergeSkinYaml'));
  assert.ok(!mergeSrc.substring(0, mergeSrc.indexOf('export function writeSkinMerged')).includes('dark: false'));
});

test('合并写：对自己写出的骨架文件（patch + dark: false + source 标记）逐字节不变', () => {
  // 与 serializeSkin() 产出的结构完全一致（颜色 6 位 0xBBGGRR）
  const skeleton = [
    '# 本文件由「橙子Rime输入法 → 设置 → 外观」维护，也可手工编辑；',
    '# 格式与 Weasel（小狼毫）的 weasel.custom.yaml 相同：patch + preset_color_schemes，颜色 0xBBGGRR。',
    '# source: hmrime',
    'patch:',
    '  "preset_color_schemes/u_harmony_ink_light":',
    '    name: 鸿蒙墨韵·浅 / Harmony Ink Light',
    '    back_color: 0xE4EEF2',
    '    text_color: 0x261812',
    '    hilited_candidate_text_color: 0xEEF7FF',
    '    hilited_candidate_back_color: 0x1234C8',
    '    comment_text_color: 0x616A6D',
    '    label_color: 0x616A6D',
    '    border_color: 0xC2CFD5',
    '    corner_radius: 10',
    '    font_point: 15',
    '    horizontal: true',
    '    dark: false',
    ''
  ].join('\n');
  const s = fixtureSkin({ id: 'u_harmony_ink_light' });
  const once = mergeSkinYaml(skeleton, s);
  assert.equal(once, skeleton, '内容没变时合并写必须逐字节还原（不重复键、不动 dark: / 标记）');
  assert.equal((once.match(/^ {4}back_color:/gm) || []).length, 1);
  assert.match(once, /^ {4}dark: false$/m);
  assert.match(once, /# source: hmrime/);
});

test('fixture 与磁盘上的真实文件一致（文件不存在则跳过）', (t) => {
  if (!existsSync(REAL_FIXTURE)) {
    t.skip('真实 fixture 不在本机');
    return;
  }
  const real = readFileSync(REAL_FIXTURE, 'utf8').replace(/\r\n/g, '\n');
  assert.equal(FIXTURE, real);
});