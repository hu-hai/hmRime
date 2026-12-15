// 把 ArkTS 里的纯逻辑镜像到这里，用 node --test 跑。
// 目的：这些函数出错的表现都是“真机上看不懂的症状”，但逻辑本身完全可离线验证。
//   listedSchemas 错 → 部署分母错 → 永远等不齐
//   buildComplete 错 → 半成品部署被当成完成 → 只有拼音没有候选
//   panelWidth   错 → 面板右侧被裁

import { readFileSync } from 'node:fs';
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

// ---- 对应 RimeConfigWriter.ets 的 stripComment()（Settings.ets 里 import 同名函数） ----
// 去行尾注释；引号里的 `#` 不算注释。
export function stripComment(line) {
  let inS = false;
  let inD = false;
  for (let i = 0; i < line.length; i++) {
    const c = line.charAt(i);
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

// ---- 对应 Settings.ets 的 wantedSchemaFromText() ----
// 口径（2026-12-15）：`hmrime/schema:` 是设置页每次保存都写的私有键，优先；取不到回落
// schema_list 的最后一项；都没有返回空串。顺序错了会让「选笔画 → 重启」回落到全拼。
export function wantedSchemaFromText(text) {
  let liked = '';
  let lastListed = '';
  for (const raw of text.split('\n')) {
    const line = stripComment(raw.replace(/\r$/, '')).trim();
    if (line.length === 0) {
      continue;
    }
    const listed = line.match(/^-\s*\{?\s*schema\s*:\s*([A-Za-z0-9_./-]+)/);
    if (listed !== null) {
      lastListed = listed[1];
      continue;
    }
    const own = line.match(/^(?:hmrime\/)?schema\s*:\s*([A-Za-z0-9_./-]+)\s*$/);
    if (own !== null) {
      liked = own[1];
    }
  }
  return liked.length > 0 ? liked : lastListed;
}

// ---- 对应 Settings.ets 的 pendingLazySchema()（2026-12-15 engine-data 1ab985f） ----
// 真机依赖 fs / resourceManager，这里把两者收成注入项，离线跑三条分支：
//   deps.readSettings()   读 default.custom.yaml
//   deps.rawSchema(id)    随包探测（读不到要 throw，对应 getRawFileContentSync 抛 9001005）
//   deps.statBuild(id)    用户目录 build/ 的产物；没有要 throw（对应 fs.statSync ENOENT）
// ArkTS 侧真实表达式由文件末尾的「源码口径未漂移」测试兜住，镜像过期会立刻 FAIL。
export function pendingLazySchema(deps, text = '') {
  let content = text;
  if (content.length === 0) {
    try {
      content = deps.readSettings();
    } catch (e) {
      return '';
    }
  }
  const id = wantedSchemaFromText(content);
  if (id.length === 0) {
    return '';
  }
  let bundled = false;
  try {
    const probe = deps.rawSchema(id);
    bundled = probe.length > 0;
  } catch (e) {
    bundled = false;
  }
  if (!bundled) {
    return '';
  }
  try {
    if (deps.statBuild(id).size >= 32) {
      return '';
    }
  } catch (e) {
    // 没有产物 = 还没部署过，正是待懒编译
  }
  return id;
}

// deps 桩：bundled=随包是否有该 *.schema.yaml；buildBytes=产物体积（undefined=没有产物）
function fakeCtx({ bundled, buildBytes, settingsText = '' }) {
  return {
    readSettings: () => settingsText,
    rawSchema: (id) => {
      if (!bundled) {
        throw new Error(`9001005 rawfile not found: rime/${id}.schema.yaml`);
      }
      return new Uint8Array(1);
    },
    statBuild: (id) => {
      if (buildBytes === undefined) {
        throw new Error(`ENOENT: ${id}.schema.yaml`);
      }
      return { size: buildBytes };
    },
  };
}

test('wantedSchemaFromText：有 hmrime/schema 时取它', () => {
  assert.equal(wantedSchemaFromText('patch:\n  hmrime/schema: stroke\n'), 'stroke');
  assert.equal(wantedSchemaFromText('patch:\r\n  hmrime/schema: stroke\r\n'), 'stroke');
});

test('wantedSchemaFromText：只有 schema_list 时取最后一项', () => {
  assert.equal(wantedSchemaFromText('patch:\n  schema_list:\n    - {schema: stroke}\n'), 'stroke');
  assert.equal(
    wantedSchemaFromText('patch:\n  schema_list:\n    - schema: luna_pinyin\n    - schema: double_pinyin\n'),
    'double_pinyin',
  );
});

test('wantedSchemaFromText：两者都有时 hmrime/schema 优先（别被列表末项覆盖）', () => {
  const t = 'patch:\n  schema_list:\n    - schema: luna_pinyin\n  hmrime/schema: stroke\n';
  assert.equal(wantedSchemaFromText(t), 'stroke');
  // 键写在列表之前也一样：hmrime/schema 优先，不受出现顺序影响
  const t2 = 'patch:\n  hmrime/schema: stroke\n  schema_list:\n    - schema: luna_pinyin\n';
  assert.equal(wantedSchemaFromText(t2), 'stroke');
});

test('wantedSchemaFromText：空文本 / 只有其它键 → 空串', () => {
  assert.equal(wantedSchemaFromText(''), '');
  assert.equal(wantedSchemaFromText('patch:\n  hmrime/candidate_limit: 9\n'), '');
});

test('wantedSchemaFromText：行尾注释不影响取值', () => {
  assert.equal(wantedSchemaFromText('patch:\n  hmrime/schema: stroke  # 用户刚选的\n'), 'stroke');
});

test('pendingLazySchema：随包 + 无编译产物 → 保留 id（回归「选笔画→重启→回全拼」）', () => {
  const deps = fakeCtx({ bundled: true, buildBytes: undefined });
  assert.equal(pendingLazySchema(deps, 'patch:\n  hmrime/schema: stroke\n'), 'stroke');
});

test('pendingLazySchema：随包 + 已有 40B 产物 → 不算待懒编译', () => {
  const deps = fakeCtx({ bundled: true, buildBytes: 40 });
  assert.equal(pendingLazySchema(deps, 'patch:\n  hmrime/schema: stroke\n'), '');
});

test('pendingLazySchema：不随包（rawfile 读不到）→ 空串，交给自愈', () => {
  const deps = fakeCtx({ bundled: false, buildBytes: undefined });
  assert.equal(pendingLazySchema(deps, 'patch:\n  hmrime/schema: custom_only\n'), '');
});

test('pendingLazySchema：text 为空时读盘一次；读不到 / 无 wanted 都返回空串', () => {
  const fromDisk = fakeCtx({ bundled: true, buildBytes: undefined, settingsText: 'patch:\n  hmrime/schema: stroke\n' });
  assert.equal(pendingLazySchema(fromDisk, ''), 'stroke');
  const emptyDisk = fakeCtx({ bundled: true, buildBytes: undefined, settingsText: '' });
  assert.equal(pendingLazySchema(emptyDisk, ''), '');
  const broken = fakeCtx({ bundled: true, buildBytes: undefined });
  broken.readSettings = () => {
    throw new Error('ENOENT: default.custom.yaml');
  };
  assert.equal(pendingLazySchema(broken, ''), '');
});

test('Settings.ets 源码口径未漂移（镜像 / 判据被改时立刻 FAIL）', () => {
  const file = new URL('../entry/src/main/ets/common/Settings.ets', import.meta.url);
  const src = readFileSync(file, 'utf8');
  for (const needle of [
    'export function wantedSchemaFromText(text: string): string',
    "export function pendingLazySchema(context: common.Context, text: string = ''): string",
    'getRawFileContentSync(`rime/${id}.schema.yaml`)',
    '/build/${id}.schema.yaml',
    '.size >= 32',
    'return liked.length > 0 ? liked : lastListed;',
    'if (pending.length > 0) {',
  ]) {
    assert.ok(src.includes(needle), `Settings.ets 里找不到「${needle}」——镜像与源码已不一致`);
  }
});

test('stripComment：引号里的 # 不算注释', () => {
  assert.equal(stripComment('name: "a#b" # 注释'), 'name: "a#b" ');
  assert.equal(stripComment('page_size: 9  # 候选数'), 'page_size: 9  ');
  assert.equal(stripComment('hmrime/schema: stroke'), 'hmrime/schema: stroke');
});