// 把 ArkTS 里的纯逻辑镜像到这里，用 node --test 跑。
// 目的：这些函数出错的表现都是“真机上看不懂的症状”，但逻辑本身完全可离线验证。
//   listedSchemas 错 → 部署分母错 → 永远等不齐
//   buildComplete 错 → 半成品部署被当成完成 → 只有拼音没有候选
//   panelWidth   错 → 面板右侧被裁

import test from 'node:test';
import assert from 'node:assert/strict';

// ---- 对应 RimeEngine.listedSchemas() ----
export function listedSchemas(patchText) {
  const ids = [];
  if (!patchText) return ids;
  const re = /-\s*schema:\s*([A-Za-z0-9_]+)/g;
  let m = re.exec(patchText);
  while (m !== null) {
    ids.push(m[1]);
    m = re.exec(patchText);
  }
  return ids;
}

// ---- 对应 RimeEngine.requiredBuilds() ----
export function requiredBuilds(fileNames, listed) {
  const need = [];
  for (const n of fileNames) {
    if (!n.endsWith('.schema.yaml')) continue;
    const id = n.slice(0, -'.schema.yaml'.length);
    if (listed.length > 0 && !listed.includes(id)) continue;
    need.push(`${id}.table.bin`, `${id}.prism.bin`, `${id}.reverse.bin`);
  }
  return need;
}

// ---- 对应 RimeEngine.buildComplete() 的判定：每个索引都存在且 >1024 字节 ----
export function buildComplete(wanted, statSize) {
  if (wanted.length === 0) return false;
  for (const rel of wanted) {
    const size = statSize(rel);
    if (size === undefined || size === null || size <= 1024) return false;
  }
  return true;
}

// ---- 对应 Panel.reportWidth() 的估算 ----
export const CHIP_W = 26, CHIP_H = 20, GAP = 8, PAD = 20, ARROW_W = 18;

export function textWidth(s) {
  let w = 0;
  for (const ch of s) w += ch.codePointAt(0) > 0x2e80 ? 17 : 9;
  return w;
}

export function panelWidth({ chips, preedit, candidates, hasPager }) {
  const children = [];
  for (let i = 0; i < chips; i++) children.push(CHIP_W);
  if (preedit) children.push(textWidth(preedit));
  if (candidates.length > 0) {
    children.push(1); // 分隔线
    for (const c of candidates) children.push(12 + 6 + textWidth(c));
  }
  if (hasPager) children.push(ARROW_W);
  const inner = children.reduce((a, b) => a + b, 0) + GAP * Math.max(0, children.length - 1);
  return PAD + inner + 12; // 12 = 右侧余量
}

test('listedSchemas 解析 schema_list', () => {
  const custom = 'patch:\n  schema_list:\n    - schema: luna_pinyin\n    - schema: double_pinyin\n';
  assert.deepEqual(listedSchemas(custom), ['luna_pinyin', 'double_pinyin']);
});

test('listedSchemas 空配置返回空数组', () => {
  assert.deepEqual(listedSchemas(''), []);
  assert.deepEqual(listedSchemas('patch:\n  schema_list: []\n'), []);
});

test('requiredBuilds 只统计启用方案（分母 2 方案 = 6 个文件）', () => {
  const files = ['luna_pinyin.schema.yaml', 'double_pinyin.schema.yaml',
    'double_pinyin_flypy.schema.yaml', 'default.yaml'];
  const need = requiredBuilds(files, ['luna_pinyin', 'double_pinyin']);
  assert.equal(need.length, 6);
  assert.ok(need.includes('luna_pinyin.table.bin'));
  assert.ok(!need.some((f) => f.startsWith('double_pinyin_flypy')));
});

test('requiredBuilds 未给 schema_list 时退回全部 .schema.yaml', () => {
  const files = ['a.schema.yaml', 'b.schema.yaml', 'essay.txt'];
  assert.equal(requiredBuilds(files, []).length, 6);
});

test('buildComplete：缺 reverse.bin 判失败（半成品部署）', () => {
  const wanted = ['luna_pinyin.table.bin', 'luna_pinyin.prism.bin', 'luna_pinyin.reverse.bin'];
  const sizes = { 'luna_pinyin.table.bin': 13011380, 'luna_pinyin.prism.bin': 31728 };
  assert.equal(buildComplete(wanted, (f) => sizes[f]), false);
});

test('buildComplete：三个都在且够大判成功', () => {
  const wanted = ['luna_pinyin.table.bin', 'luna_pinyin.prism.bin', 'luna_pinyin.reverse.bin'];
  const sizes = {
    'luna_pinyin.table.bin': 13011380,
    'luna_pinyin.prism.bin': 31728,
    'luna_pinyin.reverse.bin': 252760,
  };
  assert.equal(buildComplete(wanted, (f) => sizes[f]), true);
});

test('buildComplete：0 字节小文件不算完成', () => {
  const wanted = ['a.table.bin'];
  assert.equal(buildComplete(wanted, () => 900), false);
  assert.equal(buildComplete([], () => 999999), false);
});

test('panelWidth：9 个双字候选要明显宽于 5 个', () => {
  const five = panelWidth({ chips: 3, preedit: 'nihao', candidates: ['你好', '拟好', '尼', '泥', '呢'], hasPager: false });
  const nine = panelWidth({ chips: 3, preedit: 'nihao', candidates: Array.from({ length: 9 }, () => '你好'), hasPager: true });
  assert.ok(nine > five, `9 候选 ${nine} 应 > 5 候选 ${five}`);
});

test('panelWidth：包含子元素之间的 GAP（曾漏算导致右侧被裁）', () => {
  const empty = panelWidth({ chips: 3, preedit: '', candidates: [], hasPager: false });
  // 3 芯片 + 2 个间隙 + 内边距 + 余量
  assert.equal(empty, PAD + CHIP_W * 3 + GAP * 2 + 12);
});

test('textWidth：中文按 17vp、英文按 9vp', () => {
  assert.equal(textWidth('ab'), 18);
  assert.equal(textWidth('你'), 17);
  assert.ok(textWidth('你好') > textWidth('ni'));
});