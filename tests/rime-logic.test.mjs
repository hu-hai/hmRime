// 把 ArkTS 里的纯逻辑镜像到这里，用 node --test 跑。
// 目的：这些函数出错的表现都是“真机上看不懂的症状”，但逻辑本身完全可离线验证。
//   listedSchemas 错 → 部署分母错 → 永远等不齐
//   buildComplete 错 → 半成品部署被当成完成 → 只有拼音没有候选
//   panelWidth   错 → 面板右侧被裁

import { mkdirSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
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

// ===================== 懒登记口径（2026-12-15 dd5a06c） =====================
// `double_pinyin_fuzhu`（自然码双拼·辅码）的策略：源表随包、设置页展示保留，但**默认不进
// schema_list**——它的 98MB 表要现场编译约 15s，不该让所有首装用户付这笔钱；用户第一次选中
// 时由 RimeEngine.scheduleLazySchemaDeploy 懒登记 + 现场部署一次。下面分别钉住
// 「展示保留 / 登记移除 / 随包清单不含 / 兜底不含」四件事，任何一处漏改都会 FAIL。

const RIME = 'entry/src/main/resources/rawfile/rime/';
const ETS_COMMON = 'entry/src/main/ets/common/';

function repoText(rel) {
  return readFileSync(new URL('../' + rel, import.meta.url), 'utf8');
}

test('SchemeImport：fuzhu 不再随包（BUILTIN_SCHEMAS 不含）、登记清单单点定义且不含 fuzhu', () => {
  const src = repoText(ETS_COMMON + 'SchemeImport.ets');
  const listBlock = src.match(/export const BUILTIN_SCHEMAS[^=]*=\s*\[[\s\S]*?\n\];/);
  assert.ok(listBlock, '没解析到 BUILTIN_SCHEMAS 块（设置页/状态栏的展示清单）');
  assert.equal(
    listBlock[0].includes("'double_pinyin_fuzhu'"),
    false,
    'BUILTIN_SCHEMAS 不能含 fuzhu：源表已移出随包（dist/hmRime-aux-fuzhu.zip 导入提供），留着只会点出失败',
  );
  assert.ok(listBlock[0].includes("'luna_pinyin'") && listBlock[0].includes("'double_pinyin'"));
  // 2026-12-15 重构：登记清单单点定义在叶子模块 RimeConfigWriter（SchemeImport/Settings/RimeEngine 共用）。
  // 锁三件事：①定义处只有一份字面量且不含 fuzhu；②SchemeImport 是转引不是又抄一份；③别处不得再自定义。
  const rcw = repoText(ETS_COMMON + 'RimeConfigWriter.ets');
  const idsBlock = rcw.match(/export const BUILTIN_SCHEMA_IDS[^=]*=\s*\[[\s\S]*?\];/);
  assert.ok(idsBlock, 'RimeConfigWriter.ets 里没有 BUILTIN_SCHEMA_IDS 字面量（单点定义丢了或被改成引用别处）');
  assert.equal(
    idsBlock[0].includes("'double_pinyin_fuzhu'"),
    false,
    'BUILTIN_SCHEMA_IDS 不能含 fuzhu：首装不该替所有人编 98MB 表',
  );
  assert.ok(idsBlock[0].includes("'luna_pinyin'") && idsBlock[0].includes("'double_pinyin'"));
  assert.ok(
    /export const BUILTIN_SCHEMA_IDS: string\[\] = REGISTERED_SCHEMA_IDS;/.test(src),
    'SchemeImport 应转引 RimeConfigWriter 的 BUILTIN_SCHEMA_IDS（别名 REGISTERED_SCHEMA_IDS），不要再抄字面量',
  );
  for (const f of ['Settings.ets', 'RimeEngine.ets']) {
    assert.equal(
      /export const BUILTIN_SCHEMA_IDS/.test(repoText(ETS_COMMON + f)),
      false,
      `${f} 不应再自行定义 BUILTIN_SCHEMA_IDS（单点定义在 RimeConfigWriter，重复定义会让懒登记口径分叉）`,
    );
  }
});
// 解析 rime yaml 里的 schema_list（支持 `- schema: x` 与 `- {schema: x}`，跳过注释行）
export function parseSchemaListYaml(text) {
  const lines = text.split('\n');
  let start = -1;
  let indent = 0;
  for (let i = 0; i < lines.length; i++) {
    const m = lines[i].replace(/\r$/, '').match(/^(\s*)schema_list:\s*$/);
    if (m) {
      start = i;
      indent = m[1].length;
      break;
    }
  }
  if (start < 0) {
    return [];
  }
  const out = [];
  for (let i = start + 1; i < lines.length; i++) {
    const raw = stripComment(lines[i].replace(/\r$/, ''));
    const t = raw.trim();
    if (t.length === 0) {
      continue;
    }
    const lead = raw.length - raw.replace(/^\s+/, '').length;
    if (!t.startsWith('-')) {
      if (lead <= indent) {
        break;
      }
      continue;
    }
    if (lead <= indent) {
      break;
    }
    const m = t.match(/^-\s*\{?\s*schema\s*:\s*([A-Za-z0-9_./-]+)/);
    if (m) {
      out.push(m[1]);
    }
  }
  return out;
}

test('parseSchemaListYaml 本身可证伪（解析器坏掉时下面两条就失去意义）', () => {
  assert.deepEqual(parseSchemaListYaml('schema_list:\n  - schema: a\n  - schema: b\n'), ['a', 'b']);
  assert.deepEqual(
    parseSchemaListYaml('patch:\n  schema_list:\n    - {schema: a}\n    - {schema: b}\n  other: 1\n'),
    ['a', 'b'],
    '嵌套块里遇到同级其它键要停',
  );
  assert.deepEqual(parseSchemaListYaml('schema_list:\n  - schema: a  # 注释\n'), ['a']);
  assert.deepEqual(parseSchemaListYaml('patch:\n  page_size: 9\n'), []);
});

test('随包 default.yaml / default.custom.yaml 的 schema_list 不含 fuzhu', () => {
  for (const f of ['default.yaml', 'default.custom.yaml']) {
    const ids = parseSchemaListYaml(repoText(RIME + f));
    assert.ok(ids.length >= 2, `${f}: schema_list 只解析到 ${ids.length} 项`);
    assert.ok(ids.includes('luna_pinyin'), `${f}: schema_list 缺 luna_pinyin`);
    assert.ok(ids.includes('double_pinyin'), `${f}: schema_list 缺 double_pinyin`);
    assert.equal(
      ids.includes('double_pinyin_fuzhu'),
      false,
      `${f}: schema_list 不能含 fuzhu（首次选中才懒登记）`,
    );
  }
});

test('EngineData DATA_VERSION=43、与 MANIFEST dataVersion 同源，files=17 / prebuild 仍 7 项', () => {
  const eng = repoText(ETS_COMMON + 'EngineData.ets');
  assert.ok(/const DATA_VERSION = '43';/.test(eng), "EngineData.ets 的 DATA_VERSION 应为 '43'");
  const man = JSON.parse(repoText(RIME + 'MANIFEST.json'));
  // 2026-12-16 E1：新增 hmrime.yaml（自有配置的 base），files 16→17，数据指纹随之变化。
  assert.equal(man.dataVersion, 'd727159abc06b', 'MANIFEST.dataVersion 变了就要同步确认 EngineData 的兜底');
  // 2026-12-15 B 方案：fuzhu 的 schema/dict 移出随包，files 18→16；E1 又加回 hmrime.yaml → 17。
  assert.equal(man.files.length, 17, `MANIFEST.files 应为 17 项（fuzhu 移出 + hmrime.yaml），实际 ${man.files.length}`);
  assert.equal(man.files.includes('hmrime.yaml'), true, 'MANIFEST.files 必须收录 hmrime.yaml（否则部署缺 base 会告警）');
  assert.equal(man.files.some((f) => f.indexOf('double_pinyin_fuzhu') >= 0), false,
    'MANIFEST.files 不能再列 fuzhu（随包已无该方案）');
  // gen-manifest --bump 的派生关系：dataVersion = 'd' + dataHash 前 12 位。
  // 关系断掉说明清单不是由 tools/update-rime-data.ps1 生成的（手改过），预编译校验会失准。
  assert.equal(
    man.dataHash.slice(0, 12),
    man.dataVersion.replace(/^d/, ''),
    'MANIFEST.dataVersion 应等于 dataHash 前 12 位（清单派生关系被破坏）',
  );
  assert.equal(man.prebuild.length, 7, `MANIFEST.prebuild 应为 7 项，实际 ${man.prebuild.length}`);
  assert.ok(man.prebuild.every((e) => typeof e.name === 'string' && e.name.length > 0));
});

test('EngineData 备份跳过索引产物：skipArtifacts + 三后缀 + 调用点传 true', () => {
  const eng = repoText(ETS_COMMON + 'EngineData.ets');
  for (const needle of [
    'function isIndexArtifact(name: string): boolean',
    "name.endsWith('.table.bin') || name.endsWith('.prism.bin') || name.endsWith('.reverse.bin')",
    'function copyTree(src: string, dst: string, skipArtifacts: boolean = false, skipped: number[] = []): boolean',
    'if (skipArtifacts && isIndexArtifact(name)) {',
    'copyTree(build, buildBackupDir(userDir), true, skipped)',
    'guard backup skipped artifacts count=%{public}d',
  ]) {
    assert.ok(eng.includes(needle), `EngineData.ets 里找不到「${needle}」`);
  }
  // 反向：guard backup 处必须真的跳过，写 false 就等于又拷 100MB
  assert.equal(eng.includes('copyTree(build, buildBackupDir(userDir), false'), false,
    'guard backup 的 copyTree 第三参必须是 true（跳过索引产物）');
});
// ===================== 默认皮肤：鸿蒙墨韵成对方案（T3 882ff9d） =====================
// 这一组和上面几组不同：不镜像逻辑，而是**直接跑真实 ArkTS 源码**。
// Node 26 能剥类型直接跑 .mts，所以把 Skin.ets / Settings.ets 拷进临时目录、把 import 指向桩模块，
// 再调 loadBundledSkins / allSkins / skinById / pairedDarkIdOf / flattenYaml / DEFAULT_SETTINGS。
// 唯一替身是文件系统（本组不读用户目录，fs 类调用一律抛错，漏桩会立刻炸），
// 以及从 RimeConfigWriter.ets **原样抽出**的 stripComment / unquote —— 保证 YAML 解析也是真实现。
// 也就是说：Skin.ets 里措辞/分支被改，这里的结论会跟着变，不是「源码里出现过某个字面量」的软断言。
const SKIN_HARNESS_KIT = `export const fileIo = new Proxy({}, { get: () => () => { throw new Error("fileIo stub"); } });
export const commonEventManager = new Proxy({}, { get: () => () => { throw new Error("commonEventManager stub"); } });
export const common = {};
export const hilog = { info() {}, warn() {}, error() {}, debug() {} };
export const util = { TextDecoder: { create: () => ({ decodeToString: (u8: Uint8Array): string => new TextDecoder().decode(u8) }) } };
export class BusinessError extends Error {}
`;
const SKIN_HARNESS_RCW_STUBS = `export const DEFAULT_CUSTOM = "default.custom.yaml";
export class PatchBlock {}
export const atomicWriteText = (..._a: unknown[]): void => { throw new Error("stub"); };
export const ensureDir = (..._a: unknown[]): void => { throw new Error("stub"); };
export const fileExists = (..._a: unknown[]): boolean => false;
export const mergeBlocks = (a: PatchBlock[]): PatchBlock[] => a;
export const readPatchBlocks = (): PatchBlock[] => [];
export const patchUserDefault = (..._a: unknown[]): void => { throw new Error("stub"); };
export const rimeFilesRoot = (): string => { throw new Error("stub"); };
export const rimeUserDir = (): string => { throw new Error("stub"); };
export const rimeSharedDir = (): string => { throw new Error("stub"); };
export const userDefaultCustomPath = (): string => { throw new Error("stub"); };
export const readTextOrEmpty = (..._a: unknown[]): string => "";
`;

function extractFunctionSource(src, header) {
  const at = src.indexOf(header);
  assert.ok(at >= 0, `RimeConfigWriter.ets 里找不到「${header}」`);
  let depth = 0;
  for (let i = src.indexOf('{', at); i < src.length; i += 1) {
    if (src[i] === '{') depth += 1;
    else if (src[i] === '}') {
      depth -= 1;
      if (depth === 0) return src.slice(at, i + 1);
    }
  }
  assert.fail(`花括号不配对：「${header}」`);
}

const ARKTS_HARNESS_DIR = (() => {
  const dir = join(tmpdir(), `hmrime-arkts-${process.pid}`);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, 'kit.mts'), SKIN_HARNESS_KIT);
  const rcw = repoText(ETS_COMMON + 'RimeConfigWriter.ets');
  // BUILTIN_SCHEMA_IDS 用**真实源码里的字面量**（2026-12-15 起单点定义在这里）：
  // Settings.ets 会 import 它，桩缺了会在模块链接期直接炸，桩写死又会让口径漂移。
  const idsLiteral = rcw.match(/export const BUILTIN_SCHEMA_IDS[^=]*=\s*\[[\s\S]*?\];/);
  assert.ok(idsLiteral, 'RimeConfigWriter.ets 缺 BUILTIN_SCHEMA_IDS 字面量（harness 需要它真实导出）');
  writeFileSync(join(dir, 'RimeConfigWriter.mts'), [
    extractFunctionSource(rcw, 'export function stripComment'),
    extractFunctionSource(rcw, 'export function unquote'),
    idsLiteral[0],
    SKIN_HARNESS_RCW_STUBS,
  ].join('\n'));
  // HmrimeConfig：键常量从真实源码抠（防漂移），读写函数给惰性桩——本组只验皮肤/设置默认值，
  // 不碰配置文件；桩缺了 Settings.ets 会在模块链接期 MODULE_NOT_FOUND（2026-12-16 踩过）。
  const hcfg = repoText(ETS_COMMON + 'HmrimeConfig.ets');
  const keyConsts = [...hcfg.matchAll(/^export const (?:HMRIME_VERSION|KEY_[A-Z_]+) = [^\n]*$/gm)]
    .map((m) => m[0]);
  assert.ok(keyConsts.length >= 16, `HmrimeConfig.ets 键常量不足（harness 需要真实导出），实际 ${keyConsts.length}`);
  // hmrimeBlocks 是「决定写哪些块」的纯函数（2026-12-17 首启只写空壳那轮抽出来的），
  // 从真实源码原样抽（连同它用到的 lookupField / renderScalar / fieldBlock），
  // 这样测的是 ArkTS 里的真实现，不是 JS 镜像。文件 I/O 仍由桩挡住。
  writeFileSync(join(dir, 'HmrimeConfig.mts'), [
    ...keyConsts,
    'export class HmrimeField {}',
    'export class HmrimeRaw {}',
    'export class PatchBlock {}',
    extractFunctionSource(hcfg, 'export function lookupField'),
    extractFunctionSource(hcfg, 'function renderScalar'),
    extractFunctionSource(hcfg, 'function fieldBlock'),
    extractFunctionSource(hcfg, 'export function hmrimeBlocks'),
    'export function hmrimeCustomPath(): string { throw new Error("stub"); }',
    'export function readHmrimeRaw(): unknown { return { exists: false, broken: false, version: 0, entries: [], text: "" }; }',
    'export function writeHmrime(): boolean { return true; }',
  ].join('\n'));
  const rewrites = [
    [/from '@kit\.CoreFileKit'/g, "from './kit.mts'"],
    [/from '@kit\.BasicServicesKit'/g, "from './kit.mts'"],
    [/from '@kit\.AbilityKit'/g, "from './kit.mts'"],
    [/from '@kit\.PerformanceAnalysisKit'/g, "from './kit.mts'"],
    [/from '@kit\.ArkTS'/g, "from './kit.mts'"],
    [/from '\.\/RimeConfigWriter'/g, "from './RimeConfigWriter.mts'"],
    [/from '\.\/Skin'/g, "from './Skin.mts'"],
    [/from '\.\/HmrimeConfig'/g, "from './HmrimeConfig.mts'"],
  ];
  for (const [srcRel, outName] of [['Skin.ets', 'Skin.mts'], ['Settings.ets', 'Settings.mts']]) {
    let src = repoText(ETS_COMMON + srcRel);
    for (const [re, to] of rewrites) src = src.replace(re, to);
    writeFileSync(join(dir, outName), src);
  }
  return dir;
})();
const skinSource = await import(pathToFileURL(join(ARKTS_HARNESS_DIR, 'Skin.mts')).href);
skinSource.loadBundledSkins({
  resourceManager: {
    getRawFileContentSync: () => new TextEncoder().encode(repoText('entry/src/main/resources/rawfile/skin/weasel.json')),
  },
});
const settingsSource = await import(pathToFileURL(join(ARKTS_HARNESS_DIR, 'Settings.mts')).href);
// HmrimeConfig.mts 里的 hmrimeBlocks / lookupField / renderScalar / fieldBlock 都是真实源码抽出来的，
// 这一组「决定写哪些块」的测试直接调它们（文件系统由桩挡住，纯函数不碰 fs）。
const hmrimeSource = await import(pathToFileURL(join(ARKTS_HARNESS_DIR, 'HmrimeConfig.mts')).href);
const SKIN_YAML = RIME + 'default.yaml';
const SKIN_CUSTOM_YAML = RIME + 'default.custom.yaml';
const WEASEL_JSON = 'entry/src/main/resources/rawfile/skin/weasel.json';

test('默认皮肤：DEFAULT_SETTINGS.skin 是 harmony_ink_light，且配对深色底真能解析出来', () => {
  assert.equal(settingsSource.DEFAULT_SETTINGS.skin, 'harmony_ink_light');
  assert.equal(skinSource.DEFAULT_SKIN_ID, 'harmony_ink_light');
  const light = skinSource.skinById(skinSource.DEFAULT_SKIN_ID);
  assert.equal(light.id, 'harmony_ink_light', '默认皮肤按 id 查不到 = 会退回 fallback，用户看到的是别的皮肤');
  assert.equal(light.label, '鸿蒙墨韵·浅');
  assert.equal(light.back, '#F2EEE4');
  assert.equal(light.darkBack, '#0E1320', '深色底没解析出来 = 暗色模式下候选窗会是浅色');
  assert.equal(light.darkText, '#F4EFE4');
});

test('默认皮肤：pairedDarkIdOf 指向 harmony_ink_dark，成对深色方案不进 allSkins()', () => {
  assert.equal(skinSource.pairedDarkIdOf('harmony_ink_light'), 'harmony_ink_dark');
  assert.equal(skinSource.pairedDarkIdOf('light'), '', '没有配对的皮肤（素白）必须返回空串，否则会误配到别人的深色');
  const ids = skinSource.allSkins().map((s) => s.id);
  assert.ok(ids.includes('harmony_ink_light'), '默认皮肤必须在皮肤列表里');
  assert.equal(ids.includes('harmony_ink_dark'), false, '成对的深色方案只能当别名，进列表用户就会选到只剩深色的皮肤');
  assert.equal(skinSource.skinById('harmony_ink_dark').id, 'harmony_ink_light', '深色 id 必须被 alias 解析回浅色方案');
  assert.equal(skinSource.allSkins()[0].id, 'light', '列表第一项仍是内置素白：鸿蒙墨韵排在内置四色之后，别指望它在第一行');
});

test('默认皮肤：default.yaml / default.custom.yaml 的 color_scheme 两行与默认设置一致', () => {
  const skinId = settingsSource.DEFAULT_SETTINGS.skin;
  const yaml = skinSource.flattenYaml(repoText(SKIN_YAML));
  assert.equal(yaml.get('style/color_scheme'), skinId, 'default.yaml 浅色方案与 DEFAULT_SETTINGS.skin 不一致');
  assert.equal(
    yaml.get('style/color_scheme_dark'),
    skinSource.pairedDarkIdOf(skinId),
    'default.yaml 深色方案与 pairedDarkIdOf 不一致 -> 暗色模式下加载不到配对皮肤',
  );
  const custom = repoText(SKIN_CUSTOM_YAML);
  assert.ok(custom.includes(`style/color_scheme: ${skinId}`), 'default.custom.yaml 缺浅色方案行');
  assert.ok(custom.includes('style/color_scheme_dark: harmony_ink_dark'), 'default.custom.yaml 缺深色方案行');
});

test('默认皮肤：weasel.json 两个方案都在，浅色 dark:false / 深色 dark:true', () => {
  const weasel = JSON.parse(repoText(WEASEL_JSON));
  assert.equal(weasel.patch['style/color_scheme'], 'harmony_ink_light');
  assert.equal(weasel.patch['style/color_scheme_dark'], 'harmony_ink_dark');
  const schemes = weasel.patch.preset_color_schemes;
  assert.ok(schemes.harmony_ink_light && schemes.harmony_ink_dark, '两个鸿蒙墨韵方案缺一不可');
  assert.equal(schemes.harmony_ink_light.dark, false, '浅色方案不能标成 dark:true');
  assert.equal(schemes.harmony_ink_dark.dark, true, '深色方案必须 dark:true，否则系统切暗色时不会自动换');
  assert.equal(schemes.harmony_ink_light.name, '鸿蒙墨韵·浅 / Harmony Ink Light');
  assert.equal(schemes.harmony_ink_dark.name, '鸿蒙墨韵·深 / Harmony Ink Dark');
});

// ---- 对应 Settings.reconcileSchemaList()：schema_list 残留清理的保留集合 ----
export function schemaListKeep(ids, current, registered, hasUserSource) {
  const keep = [];
  const dropped = [];
  for (const id of ids) {
    if (registered.includes(id) || id === current || hasUserSource(id)) {
      keep.push(id);
    } else {
      dropped.push(id);
    }
  }
  return { keep, dropped };
}

// ---- 对应 RimeEngine.isLazyPending()：懒待编译判定 ----
export function isLazyPending(id, opt) {
  // 本次懒部署目标必须参与这次部署（RimeEngine.lazyDeployTarget）
  if ((opt.forced ?? '') === id) return false;
  if ((opt.artifactSize ?? 0) >= 32) return false;
  if ((opt.userSourceSize ?? 0) >= 32) return false;
  if (opt.registered.includes(id)) return false;
  return (opt.sharedSourceSize ?? 0) >= 32;
}

// ---- 对应 RimeEngine.shouldAutoRegister()：部署前补登记判据（2026-12-17 fuzhu P0） ----
export function shouldAutoRegister(id, listed, hasSource) {
  if (!id || !hasSource) return false;
  return !listed.includes(id);
}

const REGISTERED = ['luna_pinyin', 'double_pinyin'];

test('reconcileSchemaList：残留的 fuzhu 被丢，登记项保留（2026-12-15 部署死循环回归）', () => {
  const r = schemaListKeep(
    ['luna_pinyin', 'double_pinyin', 'double_pinyin_fuzhu'],
    'luna_pinyin',
    REGISTERED,
    () => false,
  );
  assert.deepEqual(r.keep, ['luna_pinyin', 'double_pinyin']);
  assert.deepEqual(r.dropped, ['double_pinyin_fuzhu']);
  assert.equal(
    schemaListKeep(['luna_pinyin'], 'luna_pinyin', REGISTERED, () => false).dropped.length,
    0,
    '没有残留时不能动文件（否则每次启动都改写用户补丁）',
  );
});

test('reconcileSchemaList：当前选中项即使残留也保留（懒待编译靠它触发）', () => {
  const r = schemaListKeep(['luna_pinyin', 'double_pinyin_fuzhu'], 'double_pinyin_fuzhu', REGISTERED, () => false);
  assert.deepEqual(r.keep, ['luna_pinyin', 'double_pinyin_fuzhu']);
  assert.deepEqual(r.dropped, []);
});

test('reconcileSchemaList：用户导入的同 id 方案保留（不能删用户资产）', () => {
  const r = schemaListKeep(['luna_pinyin', 'double_pinyin_fuzhu'], 'luna_pinyin', REGISTERED, (id) => id === 'double_pinyin_fuzhu');
  assert.deepEqual(r.dropped, []);
});

test('isLazyPending：只随包、未登记、无产物 → true；有产物 / 用户导入 / 登记项 → false（口径保留给未来方案）', () => {
  // 2026-12-15 B 方案后 fuzhu 已不在随包，真正会走这套逻辑的是「将来随包但默认不登记」的方案，
  // 所以用合成 id future_scheme 验逻辑本身。
  const F = 'future_scheme';
  assert.equal(isLazyPending(F, { registered: REGISTERED, sharedSourceSize: 4268 }), true);
  assert.equal(isLazyPending(F, { registered: REGISTERED, sharedSourceSize: 4268, artifactSize: 5000 }), false);
  assert.equal(isLazyPending(F, { registered: REGISTERED, sharedSourceSize: 4268, userSourceSize: 4268 }), false);
  assert.equal(isLazyPending('stroke', { registered: REGISTERED, sharedSourceSize: 900 }), true, 'stroke 也属随包未登记');
  assert.equal(isLazyPending('luna_pinyin', { registered: REGISTERED, sharedSourceSize: 4268 }), false, '登记项缺产物是真异常');
  // fuzhu 已移出随包：shared 无源 → 不再是「懒待编译」（导入后由 ensureSchemaListed 登记并正常编译）
  assert.equal(
    isLazyPending('double_pinyin_fuzhu', { registered: REGISTERED, sharedSourceSize: 0 }),
    false,
    'fuzhu 不在随包 → isLazyPending=false；否则导入方案会被当「本次不编」永远 ready 不了',
  );
});

test('isLazyPending：本次懒部署目标必须参与部署，不被「懒待编译跳过」（2026-12-15 14:42 现场）', () => {
  const F = 'future_scheme';
  const base = { registered: REGISTERED, sharedSourceSize: 4268 };
  assert.equal(isLazyPending(F, { ...base, forced: '' }), true, '常规部署里仍是懒待编译');
  assert.equal(
    isLazyPending(F, { ...base, forced: F }),
    false,
    '目标方案被跳过 → 这次部署一个字节都编不出来（ms=356 的空转）',
  );
  assert.equal(
    isLazyPending('stroke', { ...base, sharedSourceSize: 900, forced: F }),
    true,
    '目标只对本单方案生效，不能连带放开别的方案',
  );
});

test('shouldAutoRegister：有源却没登记 → 必须登记；已登记 / 无源 / 空 id 不动', () => {
  const listed = ['luna_pinyin', 'double_pinyin'];
  assert.equal(
    shouldAutoRegister('double_pinyin_fuzhu', listed, true),
    true,
    '用户导入的 fuzhu 有源、不在 schema_list → 不登记 librime 永远不编译它（2026-12-17 死循环根因）',
  );
  assert.equal(shouldAutoRegister('double_pinyin_fuzhu', listed, false), false, '没源不能凭空登记');
  assert.equal(shouldAutoRegister('luna_pinyin', listed, true), false, '已登记的不重复写用户补丁');
  assert.equal(shouldAutoRegister('', listed, true), false);
  // 登记之后判据必须翻面：否则每次部署都重复登记 + 判缺产物，又回到死循环
  assert.equal(
    shouldAutoRegister('double_pinyin_fuzhu', [...listed, 'double_pinyin_fuzhu'], true),
    false,
    '已登记 → 不再补登记，产物判据随之成立',
  );
  // 随包有源未登记同样要登记（部署入口再叠加「懒待编译」豁免，随包懒方案走懒部署链路）
  assert.equal(shouldAutoRegister('stroke', listed, true), true, '随包有源未登记也需要登记路径');
});

test('P0 源码口径未漂移：迁移 / 懒待编译 / 两类缺口文案 都在', () => {
  const settings = readFileSync(new URL('../entry/src/main/ets/common/Settings.ets', import.meta.url), 'utf8');
  for (const needle of [
    'function reconcileSchemaList(context: common.Context, s: RimeSettings, text: string): boolean',
    'schema_list: drop stale',
    "if (!reconcileTried && seenContainerKeys.indexOf('schema_list') >= 0) {",
    // 缺陷 2 根因（2026-12-15 14:55 真机复现）：schema_list 是容器键、永远不在 seenKeys 里，
    // 判据必须看落盘文本，否则每次保存都会把 shared 的 2 项补回去。
    'hasListOnDisk = /(^|\\n)[ \\t]*schema_list:/.test(text);',
    'if (!exists || !hasListOnDisk) {',
    'schema_list now=[%{public}s]',
  ]) {
    assert.ok(settings.includes(needle), `Settings.ets 里找不到「${needle}」——迁移口径已漂移`);
  }
  const engine = readFileSync(new URL('../entry/src/main/ets/common/RimeEngine.ets', import.meta.url), 'utf8');
  for (const needle of [
    'private isLazyPending(id: string, userDir: string): boolean',
    'buildReady skip lazy-pending',
    'deploy guard skips lazy-pending',
    '未编译方案(待懒编译)',
    '未编译方案(缺失)',
    'deploy schema list:',
    'this.lazyDeployTarget = id;',
    'id === this.lazyDeployTarget',
    // 门禁放宽（2026-12-15 15:10）：导入方案落在 rime-user，只查 rime-shared 会让「导入后选中即刻生效」
    // 变成「必须重启」；三选一放行（shared / user / build 产物），日志带 source 便于真机复验。
    "source = 'user';",
    'applyLiveSettings: schema %{public}s source=%{public}s',
    // 2026-12-17 P0：有源却没登记进 schema_list 的方案，librime 永远不编译它，
    // 而守卫又判「有源就该有产物」→ 每次部署都失败、点重试还是缺。三条入口一起修。
    'export function shouldAutoRegister(id: string, listed: string[], hasSource: boolean): boolean',
    'deploy auto-register %{public}s (source=%{public}s)',
    'deploy auto-register probe %{public}s: path=%{public}s size=%{public}d keys=[%{public}s]',
    'const unregistered: string[] = this.autoRegisterUnlistedSchemas(userDir);',
    'shouldAutoRegister(id, listed, true) && this.registerSchemaIntoList(id, userDir)',
    'deploy wanted schema %{public}s has no artifact after deploy',
    'retry done ok=%{public}s err=%{public}s artifacts=%{public}s',
  ]) {
    assert.ok(engine.includes(needle), `RimeEngine.ets 里找不到「${needle}」——部署判定口径已漂移`);
  }
  const schemes = readFileSync(new URL('../entry/src/main/ets/common/SchemeImport.ets', import.meta.url), 'utf8');
  for (const needle of ['pendingCompile: boolean', 'listed: deployed.indexOf(id) >= 0', 'userOnDisk.indexOf(n) >= 0']) {
    assert.ok(schemes.includes(needle), `SchemeImport.ets 里找不到「${needle}」——随包方案字段已漂移`);
  }
});

test('rime 根统一到模块级沙箱：两个进程落到同一物理目录（2026-12-15 A 方案）', () => {
  const writer = readFileSync(new URL('../entry/src/main/ets/common/RimeConfigWriter.ets', import.meta.url), 'utf8');

  // 1) 选根优先级：模块级 createModuleContext('entry') → context.filesDir → 应用级
  assert.ok(writer.includes("const MODULE_NAME = 'entry';"), '模块名常量丢失：模块级根是 A 方案的前提');
  assert.match(writer, /createModuleContext\(MODULE_NAME\)/, '必须用 createModuleContext 取模块级 filesDir');
  assert.match(writer, /const cands: string\[\] = \[moduleDir, ctxDir, appDir\];/,
    '选根顺序必须是 module → context → app（顺序错了会退回 app 级两本账）');
  assert.match(writer, /const levels: string\[\] = \['module', 'context', 'app'\];/);

  // 2) 真机验收靠日志：必须能看出实际落到哪一级
  assert.ok(writer.includes('rime root: %{public}s level=%{public}s module=%{public}s ctx=%{public}s app=%{public}s rw=%{public}s entries=%{public}s same=%{public}s'),
    'rime root 首解析行必须一行带全：级别/三绝对路径/rw/目录项/是否落模块级');
  assert.ok(writer.includes('probeWrite(root), firstEntries(root)'), 'rime root 行必须复用写探针与目录项实现');
  const engineSrc = readFileSync(new URL('../entry/src/main/ets/common/RimeEngine.ets', import.meta.url), 'utf8');
  assert.ok(engineSrc.includes('rimeFilesRoot(this.ctx);'), '扩展进程必须在 applyLiveSettings 里也解析一次根，保证首解析行必打');
  // 2b) 取证版：W 级一行读出「绝对路径 + 写探针结果 + 目录前 5 项」（2026-12-15 取证单）
  assert.ok(writer.includes('rime diag root=${chosen} level=${rootLevel} module-same=${same} rw=${rw} entries=${entries}'),
    '缺 rime diag 取证行：绝对路径/写探针/目录项必须在同一行');
  assert.ok(writer.includes(".write-probe-"), '缺写探针文件：无法判定该进程能否写这个根');
  assert.ok(writer.includes('return `fail:${code}`;'), '写探针失败必须带错误码（probeWrite 单点）');
  assert.ok(writer.includes('const code: string = err !== undefined && err !== null ? String(err.code) : String(e);'),
    '写探针失败必须带错误码');

  // 3) 一次性迁移：只复制、不删除、保留 mtime 较新、写标记
  const from = writer.indexOf('function unifySandbox(');
  const to = writer.indexOf('function writeUnifiedMark(');
  assert.ok(from > 0 && to > from, 'unifySandbox 结构变了');
  const migrate = writer.slice(from, to);
  for (const banned of ['fs.renameSync', 'fs.unlinkSync', 'removeTree']) {
    assert.ok(!migrate.includes(banned), `迁移里不能出现 ${banned}（用户要求只复制不删除，旧根留作备份）`);
  }
  assert.ok(writer.includes('unifySandbox keep-newer'), '缺少 keep-newer 日志：无法确认保留了较新那份');
  assert.ok(migrate.includes('unifySandbox migrated into'), '缺少迁移汇总日志');
  const merge = writer.slice(writer.indexOf('function mergeCopyTree('));
  assert.ok(merge.includes('if (dMtime >= sMtime)'), 'keep-newer 规则必须是「目标更新则保留」');
  assert.ok(merge.includes('fs.copyFileSync(s, d);'), '目标缺文件要复制');
  assert.ok(writer.includes("const UNIFIED_MARK = '.unified-module-root';"), '迁移标记丢失');
  assert.ok(!writer.includes('function moveOrMerge('), '旧的 moveOrMerge（rename 搬走旧根）必须删掉');

  // 4) 除 RimeConfigWriter 内部外，不得再用裸 filesDir 拼 rime 路径（pages/ 由 ui 跟进）
  const etsFiles = [];
  const collect = (dir) => {
    for (const ent of readdirSync(dir, { withFileTypes: true })) {
      const p = join(dir, ent.name);
      if (ent.isDirectory()) {
        if (ent.name === 'pages') continue; // ui 域：Settings.ets:202/219 待 ui 改用 rimeFilesRoot
        collect(p);
      } else if (ent.name.endsWith('.ets') && ent.name !== 'RimeConfigWriter.ets') {
        etsFiles.push(p);
      }
    }
  };
  collect(new URL('../entry/src/main/ets', import.meta.url).pathname.replace(/^\/([A-Za-z]:)/, '$1'));
  assert.ok(etsFiles.length > 5, '没扫到 ets 源码');
  const violations = [];
  for (const file of etsFiles) {
    const text = readFileSync(file, 'utf8');
    text.split('\n').forEach((line, i) => {
      if (line.includes('.filesDir') && /\/rime-user|\/rime-shared|\/custom/.test(line)) {
        violations.push(`${file}:${i + 1} ${line.trim()}`);
      }
    });
  }
  assert.deepEqual(violations, [], '仍有裸 filesDir 拼 rime 路径：\n' + violations.join('\n'));
});

// ---------------------------------------------------------------- Skin 配色扩展（2026-12-15 批次）
test('皮肤配色扩展：解析新键 + 8 位色保留 alpha + 回退链', () => {
  const skin = repoText('entry/src/main/ets/common/Skin.ets');
  // 1) 六个新键必须进解析（weasel/squirrel 同名）
  for (const key of ['hilited_candidate_label_color', 'hilited_label_color',
    'hilited_candidate_border_color', 'candidate_back_color', 'prevpage_color', 'nextpage_color']) {
    assert.ok(skin.includes(`'${key}'`), `解析缺键 ${key}`);
  }
  // 2) 8 位色保留 alpha，统一输出 #AARRGGBB
  assert.ok(skin.includes('alpha = v.substring(0, 2)'), '8 位色必须保 alpha 而不是丢弃');
  assert.ok(skin.includes('return `#${alpha}${v}`.toUpperCase()'), '输出必须是 #AARRGGBB（alpha 在前）');
  assert.ok(skin.includes("n.length === 9 ? n.substring(3)"), 'rgbOfColor 必须能跳过 alpha 取 RGB');
  // 3) 回退链：hilitedLabel→label、hilitedBorder→hilite、candidateBack→back、prev/next→accent
  assert.ok(skin.includes('readableOn(baseLabel, hilite, relativeLuminance(hilite) <= 0.5, 4.5)'),
    'hilitedLabel 缺省时必须按首选底收口到 4.5');
  assert.ok(skin.includes('hilitedBorder: dark ? (s.darkHilitedBorder ?? s.darkHilite) : (s.hilitedBorder ?? s.hilite)'),
    'hilitedBorder 回退链必须是 hilite');
  assert.ok(skin.includes('candidateBack: dark ? (s.darkCandidateBack ?? s.darkBack) : (s.candidateBack ?? s.back)'),
    'candidateBack 回退链必须是 back');
  assert.ok(skin.includes('prevpage: dark ? (s.darkPrevpage ?? s.darkAccent) : (s.prevpage ?? s.accent)'),
    'prevpage 回退链必须是 accent');
  // 4) 老事件载荷/旧皮肤缺字段时补齐（面板不会读到 undefined）
  assert.ok(skin.includes('function completeColors('), '缺 completeColors：旧载荷会带 undefined 进渲染');
  // 5) 深色首选态可读性：ensureReadable 必须处理 hilitedLabel-on-hilite
  assert.ok(skin.includes('contrastRatio(p.hilitedLabel, p.hilite) >= 4.5'),
    '首选序号没有对比度收口：深色皮肤会掉到不可读');
  // 6) 圆角夹 0~24
  assert.ok(skin.includes('Math.min(s.radius, 24)'), '候选窗圆角必须夹 24 上限');
});

test('面板渲染：箭头/首选态/圆角/内阴影仍从皮肤取色；chip 不再跟皮肤（只跟系统深浅）', () => {
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  for (const fn of ['prevPageColor()', 'nextPageColor()',
    'hilitedLabelColor()', 'hilitedBorderColor()', 'candidateBackColor()', 'cornerRadiusVp(', 'innerShadowColor()']) {
    assert.ok(panel.includes(fn), `面板缺 ${fn}：该项仍会被硬编码`);
  }
  assert.ok(!panel.includes('chipBackColor()'), 'chip 不能再从皮肤 divider 取色（2026-12-15 用户要求与皮肤解耦）');
  for (const hard of ["'#3C4043'", "'#F1F3F4'", "'#1A73E8'"]) {
    assert.ok(!panel.includes(hard), `面板仍有硬编码色 ${hard}`);
  }
  assert.ok(panel.includes('.border({ width: idx === this.highlighted ? 1.5 : 0, color: this.hilitedBorderColor() })'),
    '首选描边没接 hilitedBorder');
  assert.ok(repoText('entry/src/main/ets/common/Skin.ets').includes('shadow_color'), '内阴影近似必须认 shadow_color');
});

// ------------------------------------------------ 皮肤切换确定性 + 内置配色并入（2026-12-15 第 3 批）
test('面板颜色每次从最新源重算：颜色指纹参与 changed，切换/同 id 内容变化都会重绘', () => {
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  assert.ok(panel.includes('colorsSignature(this.colorsFor(this.skinId, wantDark))'),
    'pull 必须用「即将生效的 dark」算指纹，否则深浅切换与重绘判定不同步');
  assert.ok(panel.includes('|| colorsChanged'), '颜色变化必须算状态变化，否则组件不重绘、chip 停在旧色');
  assert.ok(panel.includes('this.colorsEpoch++'), '只改颜色时必须有状态变更触发 build');
  assert.ok(panel.includes('panel colors skin=%{public}s back=%{public}s div=%{public}s acc=%{public}s hilite=%{public}s backChanged=%{public}s'),
    '缺 panel colors 取证行：复现时无法判定是没取到新色还是没重绘');
  assert.ok(panel.includes('private colorsFor('), 'colors() 必须单点走 colorsFor(id, dark)');
  assert.ok(!panel.includes('colors cache') && !panel.includes('private cachedColors'),
    '颜色不能被缓存：每次都必须从最新源重算');
});

test('同 id 但皮肤文件内容变了：按 mtime/size 重扫注册表（不依赖 id 变化）', () => {
  const skin = repoText('entry/src/main/ets/common/Skin.ets');
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  assert.ok(skin.includes('function skinFilesStamp('), '缺自定义皮肤来源快照');
  assert.ok(skin.includes('`${st.size}@${st.mtime}`'), '快照必须含 mtime+size：只比 mtime 会漏「同秒覆盖」');
  assert.ok(skin.includes('export function refreshSkinsIfChanged('), '缺 refreshSkinsIfChanged');
  assert.ok(skin.includes('skinRevision++'), '重扫必须推进皮肤版本号');
  assert.ok(panel.includes('refreshSkinsIfChanged(getContext(this) as common.Context)'),
    '面板必须定时检查皮肤文件变化，否则同 id 改内容永远不生效');
});

test('缺字段回退不等于硬编码常量：描边/翻页/首选都回退到本皮肤其它颜色', () => {
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  for (const line of ['return c.length > 0 ? c : this.hintColor();',
    'return c.length > 0 ? c : this.accentColor();',
    'return c.length > 0 ? c : this.highlightColor();']) {
    assert.ok(panel.includes(line), `回退链必须指向皮肤自身颜色：${line}`);
  }
  // chip 是「只跟深浅」的固定两套，不能偷偷读皮肤色
  const chipStart = panel.indexOf('private chipBack(');
  const chipEnd = panel.indexOf('private logChipIfChanged(');
  assert.ok(chipStart > 0 && chipEnd > chipStart, 'chip 取色函数段缺失');
  const chipBlock = panel.slice(chipStart, chipEnd);
  assert.ok(!chipBlock.includes('this.colors()'), 'chip 取名不能读皮肤（否则又和皮肤耦合）');
  // chip 已去描边（用户 2026-12-15 要求），不再有 #1A 半透明描边常量
  for (const c of ["'#FFFFFF'", "'#2E2E2E'", "'#007DFF'", "'#5EA0FF'",
    "'#EBEBEB'", "'#2A2A2A'", "'#1F007DFF'", "'#1F5EA0FF'"]) {
    assert.ok(chipBlock.includes(c), `chip 常量缺 ${c}（浅/深两套 + 按下 + 激活）`);
  }
});

test('内置皮肤并入两组用户配色：id/名称/高亮值/顺序/配对都对', () => {
  const json = JSON.parse(repoText('entry/src/main/resources/rawfile/skin/weasel.json'));
  const s = json.patch.preset_color_schemes;
  assert.deepEqual(Object.keys(s), ['harmony_ink_light', 'harmony_ink_dark', 'harmony_orange_light',
    'harmony_orange_dark', 'harmony_apricot_light', 'harmony_apricot_dark',
    'weasel_apathy', 'weasel_aqua', 'weasel_lost_temple'],
  '内置皮肤顺序必须是 墨韵 → 焦橙 → 杏橙 → 小狼毫三套（allSkins 按此顺序）');
  assert.equal(s.harmony_orange_light.label, '鸿蒙墨韵·焦橙');
  assert.equal(s.harmony_apricot_light.label, '鸿蒙墨韵·杏橙');
  // 01 焦橙白字：深橙底 + 暖白字（值原样取自 weasel.custom.01）
  assert.equal(s.harmony_orange_light.hilited_candidate_back_color, '0xFF1234C8');
  assert.equal(s.harmony_orange_light.hilited_candidate_text_color, '0xFFEEF7FF');
  assert.equal(s.harmony_orange_dark.hilited_candidate_text_color, '0xFFEEF7FF');
  // 03 杏橙墨字：杏橙底 + 墨字（值原样取自 weasel.custom.03）
  assert.equal(s.harmony_apricot_light.hilited_candidate_back_color, '0xFF88A4FF');
  assert.equal(s.harmony_apricot_light.hilited_candidate_text_color, '0xFF261812');
  assert.equal(s.harmony_apricot_dark.hilited_candidate_text_color, '0xFF261812');
  // 只改高亮相关键：底色沿用墨韵
  assert.equal(s.harmony_orange_light.back_color, s.harmony_ink_light.back_color);
  assert.equal(s.harmony_orange_dark.back_color, s.harmony_ink_dark.back_color);
  assert.equal(s.harmony_apricot_light.back_color, s.harmony_ink_light.back_color);
  // 8 位阴影 alpha 原样保留
  assert.equal(s.harmony_orange_light.shadow_color, '0x33261812');
  assert.equal(s.harmony_apricot_dark.shadow_color, '0x66000000');
  // 明暗配对：Skin.ets 的 <base>_light → <base>_dark 命名兜底必须还在
  assert.ok(repoText('entry/src/main/ets/common/Skin.ets').includes('`${id.substring(0, id.length - 6)}_dark`'),
    '缺 <base>_light → <base>_dark 命名配对：新皮肤深色模式不会跟随');
});

test('chip 只跟系统深浅：变时打 chip colors 日志（含 dark/back/glyph）', () => {
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  assert.ok(panel.includes('chip colors dark=%{public}s back=%{public}s glyph=%{public}s'),
    '缺 chip colors 取证行：无法确认 chip 跟的是系统深浅而不是皮肤');
  assert.ok(panel.includes('this.logChipIfChanged();'), 'pull 里必须调用 chip 变化检查（只在变时打一行）');
  const sig = panel.slice(panel.indexOf('private logChipIfChanged('), panel.indexOf('private logChipIfChanged(') + 500);
  assert.ok(sig.includes('this.chipSig'), 'chip 日志必须去重（记忆上次指纹）');
});

test('候选窗外框：宽度走皮肤 border_width（缺省=旧的 1.5vp，显式 0 不画）', () => {
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  const skin = repoText('entry/src/main/ets/common/Skin.ets');
  // 2026-12-16 用户要求：面板外框描边色改用 panelBorder（border_color 优先，缺省回退 shadow_color，
  // 即上一版的 innerShadowColor 行为）；宽度仍只由 border_width 决定
  assert.ok(panel.includes('.border({ width: this.isEmptyPanel() ? 0 : this.windowBorderWidth(), color: this.panelBorderColor() })'),
    '根容器外框必须恢复渲染，宽度由 border_width 决定、颜色由 panelBorder 决定');
  assert.ok(panel.includes('private panelBorderColor(): string'), '缺外框颜色取色方法');
  assert.ok(panel.includes('return c.length > 0 ? c : this.innerShadowColor();'),
    'panelBorder 缺省必须回退 shadow_color（老皮肤外观不变）');
  assert.ok(panel.includes('private windowBorderWidth(): number'), '缺外框宽度取色方法');
  assert.ok(panel.includes('return w === undefined ? DEFAULT_BORDER_WIDTH : w;'),
    '皮肤没写 border_width 时必须回退到旧宽度（不能变成 0，否则老自定义皮肤外观变了）');
  assert.ok(skin.includes('export const DEFAULT_BORDER_WIDTH: number = 1.5;'), 'DEFAULT_BORDER_WIDTH 必须是旧宽度 1.5vp');
  const hil = (panel.match(/width: idx === this\.highlighted \? 1\.5 : 0/g) || []).length;
  assert.ok(hil >= 2, '首选候选 1.5vp 描边必须保留（属于高亮，不是外框），当前 ' + hil + ' 处');
  assert.ok(skin.includes("pick('border_color'"), 'border_color 必须继续解析');
  assert.ok(skin.includes('lines.push(`    border_color: ${toHex0x(s.divider)}`);'),
    'border_color 仍要驱动分隔线/导出（不能退化成外框宽度）');
});

test('内置 9 套 weasel 方案显式 border_width: 0；解析支持数字', () => {
  const json = JSON.parse(repoText('entry/src/main/resources/rawfile/skin/weasel.json'));
  const schemes = json.patch.preset_color_schemes;
  const ids = Object.keys(schemes);
  assert.equal(ids.length, 9, '内置方案应为 9 个，当前 ' + ids.length);
  for (const id of ids) {
    assert.equal(schemes[id].border_width, 0, id + ' 必须显式 border_width: 0（默认看不出外框）');
  }
  const skin = repoText('entry/src/main/ets/common/Skin.ets');
  assert.ok(skin.includes("bag.has('border_width')") && skin.includes("toNumber(bag.get('border_width'))"),
    'border_width 必须按数字解析');
  assert.ok(/bag\.has\('border_width'\)[\s\S]{0,80}: styleDefaults\.borderWidth/.test(skin),
    '方案内没写 border_width 时回退 style/layout/border_width（再没有才是 undefined，走渲染兜底）');
  assert.ok(skin.includes('styleDefaults.borderWidth = toNumber(bw)'),
    'Weasel 官方位置 style/layout/border_width 必须落到 styleDefaults.borderWidth');
  assert.ok(skin.includes('"border_width":0'), '内嵌 WEASEL_FALLBACK 与 rawfile 保持一致，也要有 border_width');
});

test('系统深浅色即时重绘：Environment.envProp → AppStorage → @StorageProp/@Watch', () => {
test('状态条拖动收尾：拖动中不 resize/moveTo，end 补尺寸、锚点日志带来源', () => {
  const s = repoText('entry/src/main/ets/inputmethod/InputMethodExtAbility.ets');
  assert.ok(s.includes('status anchor src=%{public}s x=%{public}d y=%{public}d w=%{public}d h=%{public}d'),
    'applyStatusSize 必须打锚点来源与值（一眼看出松手后是否被拉回默认位）');
  assert.ok(s.includes('if (this.statusDragging)'), '拖动中必须先判 statusDragging');
  assert.ok(s.includes('status size deferred (dragging)'), '拖动中只记录尺寸，不 resize');
  assert.ok(s.includes('private applyPendingStatusSize()'), 'end 必须补一次积压的 resize');
  assert.ok(s.includes('this.applyPendingStatusSize();'), 'end 分支要调用补尺寸');
  const at = s.indexOf('private moveStatusPanel(');
  assert.ok(at > 0, '缺 moveStatusPanel');
  const body = s.slice(at, at + 900);
  assert.ok(!body.includes('setTimeout'), '串行化里不得再加额外等待（16ms 节流已够）');
});

test('状态条拖动：起点锁存 + 最近帧收尾 + moveTo 串行化（不逐帧排队）', () => {
  const s = repoText('entry/src/main/ets/inputmethod/InputMethodExtAbility.ets');
  assert.ok(s.includes('this.statusDragLastDx = dx'), '必须记住最近一帧位移，节流丢帧后 end 才能收尾');
  assert.ok(s.includes('this.statusDragLastDy = dy'), 'must remember dy');
  assert.ok(s.includes('this.applyStatusDragTarget()'), '位移换算必须走统一入口（move 与 end 共用）');
  assert.ok(s.includes('if (this.statusDragAt !== 0 && now - this.statusDragAt < 8)'),
    '跟手：首帧立即发、之后最小间隔 8ms（不得回到 16ms）');
  assert.ok(s.includes('status drag move x=%{public}d y=%{public}d'), '每次应用必须打 status drag move，供真机统计帧率');
  assert.ok(s.includes('this.statusMoveToPending'), 'moveTo 必须串行化：上一次未完成时只记最新目标');
  assert.ok(s.includes('this.statusMoveToTarget = { x: x, y: y }'), '未完成时只更新最新目标，resolve 后补发');
  assert.ok(s.includes('this.statusAppliedX = this.statusDragBase.x'), 'start 必须锁存起点（不可用被改写的 statusPosVp）');
  assert.ok(!/\n\s*panel\.moveTo\(nx, ny\)/.test(s), '拖动帧不得直接 moveTo（异步积压会回跳）');
});

test('chip 无描边：Panel.ets 不得再有 chipStroke/0.5vp 描边，底色与图标逻辑保留', () => {
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  assert.ok(!panel.includes('chipStroke'), 'chipStroke() 应已删除（用户要求去掉 chip 上那圈 0.5vp 描边）');
  assert.ok(!/\.border\(\{\s*width: 0\.5/.test(panel), 'chip 不得再有 0.5vp 描边');
  for (const fn of ['chipBack()', 'chipGlyph()', 'chipBackPressed()', 'chipActive()']) {
    assert.ok(panel.includes(fn), 'chip 底色/图标/按下/激活逻辑必须保留：' + fn);
  }
});

test('深色跟随不依赖 envProp 成功：refreshDark 必须保留 Configuration 轮询兜底（真机 2026-12-15 实测 envProp=false）', () => {
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  const at = panel.indexOf('private refreshDark(): void');
  assert.ok(at > 0, '缺 refreshDark');
  const body = panel.slice(at, at + 1400);
  assert.ok(body.includes('ctx.resourceManager.getConfigurationSync()'),
    'refreshDark 必须保留 Configuration 兜底：IME 扩展进程 envProp 返回 false，轮询才是真实路径');
  assert.ok(body.includes('isDark = cfg.colorMode === 0;'), '未绑定时必须能从 Configuration 读到当前深浅色');
  assert.ok(panel.includes('this.tick % 8 === 0'), '深色靠 pull() 每 8 tick 轮询 refreshDark（≈640ms 内跟上）');
  assert.ok(panel.includes('colorModeEnvBound = ok;'), 'envProp 返回值只做 best-effort 记录，不得据此报错/降级');
  assert.ok(panel.includes('colorMode env bound ok=%{public}s'), '必须保留绑定结果日志（真机据此判定 false）');
  assert.ok(panel.includes('返回 false'), '注释里要写明实测结论：IME 扩展进程 envProp 返回 false');
});
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  assert.ok(panel.includes("Environment.envProp('colorMode', ColorMode.LIGHT)"), '必须把 colorMode 绑进 AppStorage');
  assert.ok(panel.includes("@StorageProp('colorMode') @Watch('onColorModeEnvChanged') colorMode: ColorMode = ColorMode.LIGHT;"),
    '面板必须用 @StorageProp 订阅并 @Watch 重绘');
  assert.ok(panel.includes('onColorModeEnvChanged(): void'), '缺环境变化回调');
  const body = panel.slice(panel.indexOf('onColorModeEnvChanged(): void'), panel.indexOf('onColorModeEnvChanged(): void') + 600);
  assert.ok(body.includes('this.dark = isDark;'), '回调里必须切 dark');
  assert.ok(body.includes('this.pull();'), '回调里必须触发重绘（pull 会重算颜色并打 chip colors）');
  assert.ok(panel.includes('isDark = this.colorMode === ColorMode.DARK;'),
    'auto 模式下 refreshDark 必须优先读环境变量（旧 Configuration 在面板进程里是旧值）');
});

test('候选文字行盒固定 1.3em：lineHeight===height，上下留白对称（2026-12-15 真机反馈）', () => {
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  assert.ok(panel.includes('const TEXT_BOX_RATIO = 1.3;'), '缺固定行盒比例');
  const lh = (panel.match(/\.lineHeight\(this\.fontSize \* TEXT_BOX_RATIO\)/g) || []).length;
  const hh = (panel.match(/\.height\(this\.fontSize \* TEXT_BOX_RATIO\)/g) || []).length;
  assert.ok(lh >= 2 && hh >= 2, `横/竖两个排布都要固定行盒（lineHeight ${lh} 处 / height ${hh} 处）`);
  assert.ok(panel.includes('.height(this.fontSize * TEXT_BOX_RATIO + 2)'), '竖排行高必须跟行盒同步（+上下各 1vp padding）');
  assert.ok(panel.includes('Math.round(this.fontSize * TEXT_BOX_RATIO) + 2'),
    '上报高度必须跟行盒同步，否则面板高度与实际不符');
  // 探针：真机由 onAreaChange 打实测值，支撑「上面留白比下面多」的量化核查
  assert.ok(panel.includes('cand item h=%{public}s'), '缺候选行实测高度探针');
  assert.ok(panel.includes('cand text box=%{public}s'), '缺文字盒实测高度探针');
});

test('候选行高跟字号走：fontSize 20 时行高 31（文字盒 26 + item padding 2 + 底边 3），不再把首选块压扁', () => {
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  assert.ok(panel.includes('const ROW2_MIN = 26;'), '缺行高下限');
  assert.ok(panel.includes('private candidateRowH(): number'), '缺动态行高方法');
  assert.ok(panel.includes('Math.max(ROW2_MIN, Math.ceil(this.fontSize * TEXT_BOX_RATIO) + 2 + 3)'),
    '行高必须是 max(26, ceil(1.3*font)+5)：固定 26 在 fontSize 20 时首选块被压扁');
  assert.ok(panel.includes('.height(this.candidateRowH())'), '横排候选行必须用它，否则实测 item 高度小于文字盒');
});

test('候选行底边空间 +3vp：两个排布都留出底边，上报高度同步 +3', () => {
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  const pads = (panel.match(/\.padding\(\{ bottom: 3 \}\)/g) || []).length;
  assert.ok(pads >= 2, `候选行容器必须都补底边 3vp（当前 ${pads} 处）`);
  assert.ok(panel.includes('this.candidateRowH() + ROW1_H + 3 + 1 + 5 + 7'), '横排上报高度必须走动态行高');
  assert.ok(panel.includes('n * itemH + 7'), '竖排上报高度必须同步 +3');
});
test('CustomDir 接口契约：4 个导出 / 由 rimeUserDir 派生 custom / 示例不覆盖 / 白名单与空目录错误', () => {
  const src = repoText('entry/src/main/ets/common/CustomDir.ets');
  assert.ok(src.includes('export function customDirView(): string'), '缺 customDirView(): string');
  assert.ok(src.includes('export function listCustomFiles(): string[]'), '缺 listCustomFiles(): string[]');
  assert.ok(src.includes('export function ensureCustomSamples(): CustomSampleResult'), '缺 ensureCustomSamples()');
  assert.ok(src.includes('export async function exportCustomZip(): Promise<string>'),
    'exportCustomZip 必须是 async（zlib 只有异步 compressFile）');
  assert.ok(src.includes('rimeUserDir('), 'custom 目录必须由 rimeUserDir() 派生（扩展读同一根）');
  assert.ok(src.includes("const CUSTOM_SUBDIR = 'custom';"), '子目录名常量缺失');
  assert.ok(src.includes('${rimeUserDir(dirContext())}/${CUSTOM_SUBDIR}'), 'customDirView 必须拼 rimeUserDir/custom');
  assert.ok(src.includes('ensureDir(dir)'), '返回前必须 ensureDirSync（目录不存在时先建）');
  assert.ok(src.includes('.yaml') && src.includes('.txt'), '白名单必须含 .yaml/.txt');
  assert.ok(src.includes("name.indexOf('..') >= 0"), '必须拒绝 .. 路径穿越');
  assert.ok(src.includes('fileExists(path)'), '示例生成必须先做存在性判断');
  assert.ok(src.indexOf('if (fileExists(path))') > 0 && src.includes('skipped.push(name)'),
    '已存在必须跳过而非覆盖');
  assert.ok(src.includes("throw new Error('custom dir empty')"), '空目录必须抛可判定错误 custom dir empty');
  assert.ok(src.includes('zlib.compressFile('), '导出必须真正打 zip');
  assert.ok(src.includes('hmRime-custom-') && src.includes('.zip'), 'zip 名必须是 hmRime-custom-<ts>.zip');
  assert.ok(src.includes('getUserDownloadDir()'), '优先写系统下载目录');
  assert.ok(src.includes('return target;') || src.includes('return zipPath;'), '必须返回实际写入路径');
});

// ===================== 皮肤：未支持键永不丢（2026-12-16 用户要求） =====================
// 用户原话：「不生效的不要给我删掉，保留在 yaml 里面」。四条写路径里三条是纯文本函数：
// ①保存/③重命名都走 mergeSkinYaml，②复制走 carrySchemeText，④删除另一个皮肤只 unlink 自己的文件。
// 这里直接跑真实 Skin.mts 的函数（不是「源码里出现过某字符串」的软断言）。
const UNSUPPORTED_SKIN_YAML = `# 用户从 Weasel 拷来的皮肤（含大量本输入法不认识的键）
patch:
  "preset_color_schemes/u_mine":
    name: 我的皮肤
    author: someone-on-github
    back_color: "#F0F0F0"
    text_color: "#202020"
    hilited_candidate_text_color: "#112233"
    hilited_candidate_back_color: "#445566"
    hilited_text_color: "#AA0000"
    hilited_back_color: "#EEEEEE"
    hilited_comment_text_color: "#00AA00"
    hilited_mark_color: "#AABBCC"
    style/font_face: "Microsoft YaHei"
    style/inline_preedit: false
    style/layout/margin_x: 3
    style/layout/candidate_spacing: 7
    unknown_key: keep-me
`;
const UNSUPPORTED_KEYS = ['author', 'hilited_text_color', 'hilited_back_color', 'hilited_comment_text_color',
  'hilited_mark_color', 'style/font_face', 'style/inline_preedit', 'style/layout/margin_x',
  'style/layout/candidate_spacing', 'unknown_key'];
const TEST_SKIN = {
  id: 'u_mine', label: '我的皮肤', custom: true,
  back: '#F0F0F0', text: '#202020', accent: '#112233', divider: '#CCCCCC', hilite: '#445566',
  labelColor: '#666666', commentColor: '#777777', radius: 6, fontPoint: 14, horizontal: true,
  darkBack: '#101010', darkText: '#EEEEEE', darkAccent: '#223344', darkDivider: '#333333', darkHilite: '#445566',
  darkLabelColor: '#999999', darkCommentColor: '#AAAAAA',
};

test('未支持键永不删：保存(mergeSkinYaml)/复制(carrySchemeText)/重命名三条文本路径都原样保留', () => {
  // ①保存：设置页改颜色后写回
  const saved = skinSource.mergeSkinYaml(UNSUPPORTED_SKIN_YAML, { ...TEST_SKIN, back: '#FEFEFE' });
  for (const key of UNSUPPORTED_KEYS) {
    assert.ok(saved.includes(key), `保存后丢了未支持键 ${key}`);
  }
  assert.ok(saved.includes('back_color: #FEFEFE') || saved.includes('back_color: "#FEFEFE"'), '保存必须真的更新受支持键');
  assert.ok(saved.includes('author: someone-on-github'), 'author 必须原样保留（用户从 Weasel 拷来的出处）');

  // ②复制：新文件整段搬运，只换 id/name
  const copied = skinSource.carrySchemeText(UNSUPPORTED_SKIN_YAML, 'u_mine', 'u_mine_copy', '我的皮肤 副本');
  assert.ok(copied.length > 0, '复制搬运返回空 = 会退回骨架写，未知键全丢');
  assert.ok(copied.includes('preset_color_schemes/u_mine_copy'), '副本必须换新 id');
  assert.ok(copied.includes('name: 我的皮肤 副本'), '副本必须换新标签');
  for (const key of UNSUPPORTED_KEYS) {
    assert.ok(copied.includes(key), `复制后丢了未支持键 ${key}`);
  }
  // 副本可以被重新解析成一套皮肤（搬运结果不是死文本）
  const reparsed = skinSource.parseSkinText(copied, true);
  assert.equal(reparsed.error, '', '搬运结果必须还能被解析');
  assert.ok(reparsed.skins.length > 0 && reparsed.skins[0].id === 'u_mine_copy');

  // ③重命名：改 name 不改其它
  const renamed = skinSource.mergeSkinYaml(UNSUPPORTED_SKIN_YAML, { ...TEST_SKIN, label: '改名了' });
  assert.ok(renamed.includes('name: 改名了'), '重命名必须写进 name');
  for (const key of UNSUPPORTED_KEYS) {
    assert.ok(renamed.includes(key), `重命名后丢了未支持键 ${key}`);
  }

  // ④删除另一个皮肤：只 unlink 自己的文件，不重写别人的 yaml
  const skinSrc = repoText('entry/src/main/ets/common/Skin.ets');
  const del = extractFunctionSource(skinSrc, 'export function deleteCustomSkin');
  assert.ok(del.includes('fs.unlinkSync(path)'), '删除必须只 unlink 目标文件');
  assert.ok(!del.includes('writeSkinMerged') && !del.includes('serializeSkin') && !del.includes('mergeSkinYaml'),
    '删除另一个皮肤不得重写/重排任何 yaml（否则会把别人的未知键洗掉）');
});

// ===================== 皮肤：编码区/首选注释/外框四个键单独生效（2026-12-16） =====================
test('四个新键各自独立解析：写了就用，没写留 undefined（由 colorsOf 回退到上一版表现）', () => {
  const full = skinSource.parseSkinText(`patch:
  "preset_color_schemes/u_full":
    name: 全覆盖
    back_color: "#FFFFFF"
    text_color: "#111111"
    hilited_candidate_text_color: "#123456"
    hilited_candidate_back_color: "#654321"
    comment_text_color: "#333333"
    shadow_color: "#999999"
    hilited_text_color: "#AA0000"
    hilited_back_color: "#EEEEEE"
    hilited_comment_text_color: "#00AA00"
    border_color: "#CCCCCC"
`, true);
  const bare = skinSource.parseSkinText(`patch:
  "preset_color_schemes/u_bare":
    name: 只有老键
    back_color: "#FFFFFF"
    text_color: "#111111"
    hilited_candidate_text_color: "#123456"
    hilited_candidate_back_color: "#654321"
    comment_text_color: "#333333"
    shadow_color: "#999999"
`, true);
  assert.equal(full.error, '');
  assert.equal(bare.error, '');
  const f = full.skins[0];
  const b = bare.skins[0];
  assert.equal(f.codeText, '#AA0000', 'hilited_text_color 必须解析到编码区文字色');
  assert.equal(f.codeBack, '#EEEEEE', 'hilited_back_color 必须解析到编码区底色');
  assert.equal(f.hilitedComment, '#00AA00', 'hilited_comment_text_color 必须解析到首选注释色');
  assert.equal(f.panelBorder, '#CCCCCC', 'border_color 必须解析到面板外框色');
  assert.equal(b.codeText, undefined, '没写 hilited_text_color 必须留 undefined（回退 accent）');
  assert.equal(b.codeBack, undefined, '没写 hilited_back_color 必须留 undefined（不画底色）');
  assert.equal(b.hilitedComment, undefined, '没写 hilited_comment_text_color 必须留 undefined（回退 comment）');
  assert.equal(b.panelBorder, undefined, '没写 border_color 必须留 undefined（回退 shadow_color）');
  // 序列化不得自作聪明写这 4 个键
  const text = skinSource.serializeSkin(f);
  for (const key of ['hilited_text_color', 'hilited_back_color', 'hilited_comment_text_color']) {
    assert.ok(!text.includes(key), `serializeSkin 不得新增 ${key}（用户自己的 yaml 里有什么就留什么）`);
  }
  // 深色套用：配对深色方案里写了，就必须落到 dark* 字段
  const paired = skinSource.parseSkinText(`patch:
  style/color_scheme: pk_light
  style/color_scheme_dark: pk_dark
  "preset_color_schemes/pk_light":
    name: 浅
    back_color: "#FFFFFF"
    text_color: "#111111"
    hilited_text_color: "#AA0000"
    hilited_back_color: "#EEEEEE"
    hilited_comment_text_color: "#00AA00"
    border_color: "#CCCCCC"
  "preset_color_schemes/pk_dark":
    name: 深
    dark: true
    back_color: "#101010"
    text_color: "#EEEEEE"
    text_color_alt: "#EEEEEE"
    hilited_text_color: "#00FF00"
    hilited_back_color: "#202020"
    hilited_comment_text_color: "#0000FF"
    border_color: "#303030"
`, true);
  assert.equal(paired.error, '');
  const light = paired.skins.filter((s) => s.id === 'pk_light')[0];
  assert.ok(light, '配对浅色方案必须存在');
  assert.equal(light.darkCodeText, '#00FF00', '深色方案的 hilited_text_color 必须独立落到 darkCodeText');
  assert.equal(light.darkCodeBack, '#202020', '深色方案的 hilited_back_color 必须独立落到 darkCodeBack');
  assert.equal(light.darkHilitedComment, '#0000FF', '深色方案的 hilited_comment_text_color 必须落到 darkHilitedComment');
  assert.equal(light.darkPanelBorder, '#303030', '深色方案的 border_color 必须落到 darkPanelBorder');
});

test('四个新键的绘制落点与回退链：Panel 用 codeText/codeBack/hilitedComment/panelBorder，缺省回到旧行为', () => {
  const panel = repoText('entry/src/main/ets/inputmethod/pages/Panel.ets');
  const skinSrc = repoText('entry/src/main/ets/common/Skin.ets');
  // 回退链写在一处（colorsOf），值必须与「上一版表现」一致
  assert.ok(skinSrc.includes('codeText: dark ? (s.darkCodeText ?? s.darkAccent) : (s.codeText ?? s.accent)'),
    'codeText 缺省必须回退 accent（编码区文字原来就用 hilited_candidate_text_color）');
  assert.ok(skinSrc.includes("codeBack: dark ? (s.darkCodeBack ?? '') : (s.codeBack ?? '')"),
    'codeBack 缺省必须为空 = 不画底色');
  assert.ok(skinSrc.includes('hilitedComment: dark ? (s.darkHilitedComment ?? s.darkCommentColor) : (s.hilitedComment ?? s.commentColor)'),
    'hilitedComment 缺省必须回退 comment');
  assert.ok(skinSrc.includes('panelBorder: dark ? (s.darkPanelBorder ?? s.darkShadow ?? s.darkHilite)'),
    'panelBorder 缺省必须回退 shadow_color（面板外框颜色原来取 shadow_color）');
  // Panel 侧：编码区文字/首选注释/外框
  assert.ok(panel.includes('private codeTextColor(): string'), 'Panel 缺 codeTextColor');
  assert.ok(panel.includes('private codeBackColor(): string'), 'Panel 缺 codeBackColor（字段保留解析）');
  assert.ok(panel.includes('private hilitedCommentColor(): string'), 'Panel 缺 hilitedCommentColor');
  assert.ok(panel.includes('private panelBorderColor(): string'), 'Panel 缺 panelBorderColor');
  assert.ok(panel.includes('.fontColor(this.codeTextColor())'), '编码区文字必须用 codeText');
  // 用户 2026-12-16 要求：编码区（拼音行）一律不画底色，hilited_back_color 只解析不渲染
  assert.ok(!panel.includes('.backgroundColor(this.codeBackColor()'),
    '编码区不得再用 codeBack 画底色');
  assert.ok(!panel.includes('.borderRadius(this.codeBackColor()'),
    '编码区的 borderRadius 只为底色层服务，必须一并删掉');
  assert.ok(panel.includes('idx === this.highlighted ? this.hilitedCommentColor() : this.hintColor()'),
    '首选候选的注释必须用 hilitedComment，其它候选仍用 comment');
  assert.ok(panel.includes('color: this.panelBorderColor()'), '面板外框描边必须用 panelBorder');
  // 首选候选字色跟高亮走（hilited_candidate_text_color），横排/竖排各一处
  const accentCand = panel.split('idx === this.highlighted ? this.accentColor() : this.mainColor()').length - 1;
  assert.strictEqual(accentCand, 2, '横排/竖排候选字色必须都是 highlighted ? accentColor : mainColor');
  assert.ok(panel.includes('skin colors code=%{public}s accent=%{public}s comment=%{public}s border=%{public}s'),
    '缺真机判定用的 skin colors 一行日志（需带 accent，首选候选字色核对用）');
  assert.ok(!panel.includes('%{public}s codeBack=%{public}s'),
    'skin colors 日志不得再打 codeBack（编码区已不画底色，会误导判定）');
});

// ===================== 皮肤原文逐字节保留（2026-12-16 用户实测：贴小狼毫原文保存后内容丢了） =====================
const RAW_SKIN_MIXED = [
  '# 我从 Weasel 拷来的皮肤\r',
  '# 第二行注释',
  'patch:',
  '  "preset_color_schemes/weasel_apathy":',
  '    name: 我的皮肤   # 行尾注释',
  '    author: someone-on-github',
  '    back_color: "#F0F0F0"',
  '    text_color: 0x202020',
  '    unknown_key: keep-me',
  '    style/layout/margin_x: 3',
  '',
  '  # 段间空行与注释',
  '  "preset_color_schemes/other":',
  '    name: 别的方案',
  '    back_color: "#FFFFFF"',
  '',
].join('\n');

test('原文即真值 a：混排 CRLF/LF + 注释 + 未知键，校验与自映射都不改一个字节', () => {
  const src = RAW_SKIN_MIXED;
  assert.ok(src.includes('\r\n'), '用例本身必须包含 CRLF 行');
  assert.equal(skinSource.skinRawValidate(src), '', '含注释与未知键的 Weasel 原文必须能过校验');
  assert.equal(skinSource.reidentifySchemeText(src, 'weasel_apathy', 'weasel_apathy', '我的皮肤'), src,
    'id 与 name 自映射必须逐字节恒等（证明没有 trim/重排/改行尾/重写引号）');
  const sk = skinSource.rawSkinIdentitySkin(src, 'u_mine');
  assert.ok(sk, '原文必须能归一出一套皮肤');
  assert.equal(sk.id, 'u_mine', 'identity 必须跟随文件名 id（文本里的 weasel_apathy 不改）');
  assert.equal(sk.label, '我的皮肤', '显示名跟随解析结果');
  assert.ok(skinSource.skinRawValidate('# 只有注释\n') !== '', '解析不出方案时必须拒绝');
  const rawFn = extractFunctionSource(repoText('entry/src/main/ets/common/Skin.ets'), 'export function writeSkinRaw');
  assert.ok(rawFn.includes('`${dir}/${rawSkinFileName(cleanId)}`'),
    'writeSkinRaw 必须写 <userDir>/skin/<归一后的文件名 id>.yaml（内置 id 归一成 u_<id>）');
  assert.ok(rawFn.includes('writeSkinFileAtomic('), 'writeSkinRaw 必须原子替换写');
  assert.ok(!rawFn.includes('serializeSkin') && !rawFn.includes('mergeSkinYaml'), 'writeSkinRaw 不得重新序列化/合并');
});

test('原文即真值 b：复制只差「id 路径」与「name 值」两行，其余字节（含 CRLF/注释/未知键）全留', () => {
  const src = RAW_SKIN_MIXED;
  const out = skinSource.reidentifySchemeText(src, 'weasel_apathy', 'u_weasel_apathy_copy', '我的皮肤 副本');
  assert.ok(out.length > 0, '定位不到方案段 = 复制会退回骨架，未知键全丢');
  const a = src.split('\n');
  const b = out.split('\n');
  assert.equal(b.length, a.length, '复制不得增删行');
  const diff = [];
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      diff.push(i);
    }
  }
  assert.equal(diff.length, 2, '复制只允许两行不同，实际差异行：' + JSON.stringify(diff));
  assert.ok(b[diff[0]].includes('preset_color_schemes/u_weasel_apathy_copy'), '第一处差异必须是方案 id 路径');
  assert.ok(b[diff[0]].includes('weasel_apathy_copy') && !b[diff[0]].includes('/weasel_apathy"'), 'id 必须整体替换');
  assert.ok(b[diff[1]].includes('name: 我的皮肤 副本'), '第二处差异必须是 name 的值');
  assert.ok(out.includes('author: someone-on-github'), '未知键 author 必须保留');
  assert.ok(out.includes('unknown_key: keep-me'), '未知键必须保留');
  assert.ok(out.includes('text_color: 0x202020'), '0x 颜色写法必须原样保留');
  assert.ok(out.includes('# 我从 Weasel 拷来的皮肤\r'), 'CRLF 行尾必须原样');
  assert.ok(out.includes('# 行尾注释'), '行尾注释必须保留');
});

test('原文即真值 c：重命名只差 name 一行，id 与其它字节不动', () => {
  const src = RAW_SKIN_MIXED;
  const out = skinSource.reidentifySchemeText(src, 'weasel_apathy', 'weasel_apathy', '改名了');
  const a = src.split('\n');
  const b = out.split('\n');
  assert.equal(b.length, a.length, '重命名不得增删行');
  const diff = [];
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      diff.push(i);
    }
  }
  assert.equal(diff.length, 1, '重命名只允许 name 一行不同，实际：' + JSON.stringify(diff));
  assert.ok(b[diff[0]].includes('name: 改名了'), 'diff 行必须是 name');
  assert.ok(out.includes('"preset_color_schemes/weasel_apathy"'), 'id 路径不得变');
  assert.ok(out.includes('# 我从 Weasel 拷来的皮肤\r'), '注释与 CRLF 不得变');
});

test('保存/复制/重命名三条路径不再重新序列化：保存走 writeSkinRaw，复制与重命名走 reidentifySchemeText', () => {
  const src = repoText('entry/src/main/ets/common/Skin.ets');
  for (const fn of ['export function writeSkinRaw', 'export function saveSkinText', 'export function copyAsCustom',
    'export function renameCustomSkin']) {
    const body = extractFunctionSource(src, fn);
    assert.ok(body.length > 0, '缺函数 ' + fn);
    assert.ok(!/mergeSkinYaml|serializeSkin|writeSkinMerged/.test(body), fn + ' 不得重新序列化/合并（编辑框原文才是真值）');
  }
  assert.ok(extractFunctionSource(src, 'export function saveSkinText').includes('writeSkinRaw('),
    '「保存并应用」必须逐字节写');
  assert.ok(extractFunctionSource(src, 'export function copyAsCustom').includes('reidentifySchemeText('),
    '复制必须逐字节保留');
  assert.ok(extractFunctionSource(src, 'export function renameCustomSkin').includes('reidentifySchemeText('),
    '重命名必须逐字节保留');
  // 编辑框回填也必须是原文（否则「保存并应用」前就已经被我们的格式覆盖）
  assert.ok(extractFunctionSource(src, 'export function skinText').includes('readOwnSkinText('),
    'skinText 必须优先返回自定义皮肤文件原文');
});

// ===================== 内置皮肤保存 → 必须落成 u_<id>.yaml（影子文件防护，2026-12-16） =====================
test('可写 id 归一：内置/随包皮肤必须落成 u_<id>.yaml，u_ 开头永不叠前缀', () => {
  skinSource.registerBuiltinSkinIds(['harmony_ink_light', 'harmony_ink_dark', 'weasel_apathy']);
  assert.equal(skinSource.writableSkinId('u_foo'), 'u_foo', '自定义皮肤（u_ 前缀）原样返回');
  assert.equal(skinSource.writableSkinId('weasel_apathy'), 'u_weasel_apathy', '随包皮肤必须加 u_');
  assert.equal(skinSource.writableSkinId('harmony_ink_light'), 'u_harmony_ink_light', '内置皮肤必须加 u_');
  assert.equal(skinSource.writableSkinId('ink'), 'u_ink', '内置 4 套也要加 u_');
  assert.equal(skinSource.writableSkinId('u_weasel_apathy'), 'u_weasel_apathy', '幂等');
  assert.equal(skinSource.writableSkinId('u_u_weasel_apathy'), 'u_u_weasel_apathy', 'u_ 开头永不叠加、不生成 u__u_');
  assert.equal(skinSource.writableSkinId(''), '', '空 id 返回空串（调用方报错）');
  assert.equal(skinSource.writableSkinId('my_own_skin'), 'my_own_skin', '非内置自定义 id 原样');
  assert.equal(skinSource.rawSkinFileName('weasel_apathy'), 'u_weasel_apathy.yaml', '落盘文件名必须带 u_');
  assert.equal(skinSource.rawSkinFileName('u_weasel_apathy'), 'u_weasel_apathy.yaml', '同名 u_ 文件已存在时直接覆盖，不叠前缀');

  // 写盘路径必须真的走这套归一（源码级，fs 不在 node 测试里）
  const src = repoText('entry/src/main/ets/common/Skin.ets');
  const fn = extractFunctionSource(src, 'export function writeSkinRaw');
  assert.ok(fn.includes('const cleanId: string = writableSkinId(id);'), 'writeSkinRaw 必须先归一再落盘');
  assert.ok(fn.includes('rawSkinFileName(cleanId)'), 'writeSkinRaw 的文件名必须由 rawSkinFileName 决定');
  assert.ok(!fn.includes('safeId(id)'), 'writeSkinRaw 不得直接写未归一的 safeId(id)（会出影子文件）');
  assert.ok(fn.includes('writeSkinFileAtomic('), '仍必须走原子写');
  // 原始文本零改写：写盘参数就是 text 本身
  assert.ok(fn.includes('writeSkinFileAtomic(`${dir}/${rawSkinFileName(cleanId)}`, text)'),
    '写盘实参必须是 text 原文（不 trim/不重新序列化）');
});

test('历史影子文件（无 u_ 前缀且与内置重名）加载时忽略，自定义无前缀文件不受影响', () => {
  skinSource.registerBuiltinSkinIds(['harmony_ink_light', 'harmony_ink_dark', 'weasel_apathy']);
  assert.equal(skinSource.isShadowSkinFile('harmony_ink_light.yaml', ['harmony_ink_light']), true);
  assert.equal(skinSource.isShadowSkinFile('weasel_apathy.yml', ['weasel_apathy']), true);
  assert.equal(skinSource.isShadowSkinFile('light.yaml', ['light']), true, '内置 4 套重名也算影子');
  assert.equal(skinSource.isShadowSkinFile('u_harmony_ink_light.yaml', ['u_harmony_ink_light']), false,
    'u_ 前缀不是影子文件');
  assert.equal(skinSource.isShadowSkinFile('my_own_skin.yaml', ['my_own_skin']), false, '自定义 id 不算影子');
  assert.equal(skinSource.isShadowSkinFile('', ['ink']), false, '空文件名不判定');
  const src = repoText('entry/src/main/ets/common/Skin.ets');
  assert.ok(src.includes('if (isShadowSkinFile(n, [s.id]))'), 'loadSkinDir 必须对每个解析出的方案做影子判定');
  assert.ok(src.includes('ignored shadow skin file'), '忽略影子文件必须留判定日志');
  assert.ok(src.includes('skinFileIds.push(base)'), 'loadSkinDir 必须记录目录里的文件 id（供 writableSkinId 判定历史自定义）');
});

// ===================== hmrime.custom.yaml 首启只写空壳（2026-12-17） =====================
// 用户拍板：首次创建只写 `hmrime/version: 2`，之后只有「真正改过的键」才落盘。
// 为什么能成立：读侧（Settings.ets 的 readHmrimeRaw + applyHmrimeEntries）缺失的键会回落
// 「老键 → DEFAULT_SETTINGS」，所以缺键 = 用默认值，不会读坏。
// 下面直接跑从 HmrimeConfig.ets 原样抽出的纯函数 hmrimeBlocks（不是 JS 镜像）。
const HMRIME_ETS_TEXT = repoText(ETS_COMMON + 'HmrimeConfig.ets');
// 键名从真实源码抠（防漂移）：KEY_VERSION 等常量的值只在这里出现一次
const HMRIME_CONSTS = Object.fromEntries(
  [...HMRIME_ETS_TEXT.matchAll(/^export const (HMRIME_VERSION|KEY_[A-Z_]+) = (.+);$/gm)]
    .map((m) => [m[1], m[2].startsWith("'") ? m[2].slice(1, -1) : Number(m[2])]),
);
const HKEY = HMRIME_CONSTS;
// 与 Settings.ets 的 DEFAULT_SETTINGS 同值（只为让断言可读；纯函数只看字符串是否相等）
const HMRIME_DEFAULT_FIELDS = {
  [HKEY.KEY_CANDIDATE_LIMIT]: '5',
  [HKEY.KEY_LAYOUT]: 'horizontal',
  [HKEY.KEY_ASCII]: 'false',
  [HKEY.KEY_SIMPLIFIED]: 'true',
  [HKEY.KEY_PUNCT]: 'true',
  [HKEY.KEY_LEARN]: 'true',
  [HKEY.KEY_FUZZY]: 'false',
  [HKEY.KEY_COMMENT]: 'false',
  [HKEY.KEY_SCHEMA]: 'double_pinyin',
  [HKEY.KEY_FONT_POINT]: '17',
  [HKEY.KEY_DARK_MODE]: 'auto',
  [HKEY.KEY_SKIN_LIGHT]: 'harmony_ink_light',
  [HKEY.KEY_SKIN_DARK]: '',
  [HKEY.KEY_DEPLOY_SEQ]: '0',
  [HKEY.KEY_RESET_SEQ]: '0',
  [HKEY.KEY_CLEAR_SEQ]: '0',
};
const hfields = (map) => Object.entries(map).map(([key, value]) => ({ key, value: String(value) }));
const diskWithVersion2 = () => hfields({ [HKEY.KEY_VERSION]: '2' });

test('空壳：首启（exists=false）只写 hmrime/version 一块，不写任何叶子键', () => {
  const defaults = hfields(HMRIME_DEFAULT_FIELDS);
  const wanted = hfields(HMRIME_DEFAULT_FIELDS);
  const blocks = hmrimeSource.hmrimeBlocks(false, [], wanted, defaults, true);
  assert.equal(blocks.length, 1,
    `首次创建必须只写 1 块（空壳），实际写了 ${blocks.length} 块：${blocks.map((b) => b.key).join(', ')}`);
  assert.equal(blocks[0].key, HKEY.KEY_VERSION);
  assert.deepEqual(blocks[0].lines, [`  ${HKEY.KEY_VERSION}: 2`], '空壳内容只有 hmrime/version: 2 一行');
  assert.equal(blocks.some((b) => b.key !== HKEY.KEY_VERSION), false, '空壳不得落任何 wanted 叶子键（默认值不该被冻结成用户配置）');
});

test('空壳：文件已有 version:2、wanted 全等于 defaults、磁盘无叶子键 → 0 块（不写盘）', () => {
  const blocks = hmrimeSource.hmrimeBlocks(
    true, diskWithVersion2(), hfields(HMRIME_DEFAULT_FIELDS), hfields(HMRIME_DEFAULT_FIELDS), false);
  assert.deepEqual(blocks, [], '缺键且值=默认值时一个键都不该写（否则每次读盘都产 diff）');
});

test('空壳：同上但 candidateLimit 7≠默认 5 → 恰好写 1 块且键为 candidate_limit', () => {
  const wanted7 = { ...HMRIME_DEFAULT_FIELDS, [HKEY.KEY_CANDIDATE_LIMIT]: '7' };
  const blocks = hmrimeSource.hmrimeBlocks(
    true, diskWithVersion2(), hfields(wanted7), hfields(HMRIME_DEFAULT_FIELDS), false);
  assert.equal(blocks.length, 1, `只该写 candidate_limit，实际：${blocks.map((b) => b.key).join(', ')}`);
  assert.equal(blocks[0].key, HKEY.KEY_CANDIDATE_LIMIT);
  assert.deepEqual(blocks[0].lines, [`  ${HKEY.KEY_CANDIDATE_LIMIT}: 7`]);
});

test('空壳：磁盘已是 ascii: true、wanted 也是 true → 不写；改成 false 才写（逐键 diff 仍生效）', () => {
  const disk = hfields({ [HKEY.KEY_VERSION]: '2', [HKEY.KEY_ASCII]: 'true' });
  const same = hmrimeSource.hmrimeBlocks(true, disk, hfields({ [HKEY.KEY_ASCII]: 'true' }),
    hfields({ [HKEY.KEY_ASCII]: 'true' }), false);
  assert.deepEqual(same, [], '值没变就绝不写盘（幂等 = 部署指纹不抖）');
  const changed = hmrimeSource.hmrimeBlocks(true, disk, hfields({ [HKEY.KEY_ASCII]: 'false' }),
    hfields({ [HKEY.KEY_ASCII]: 'true' }), false);
  assert.equal(changed.length, 1);
  assert.equal(changed[0].key, HKEY.KEY_ASCII);
  assert.deepEqual(changed[0].lines, [`  ${HKEY.KEY_ASCII}: false`]);
});

test('源码守卫：writeHmrime 把决策交给 hmrimeBlocks，full 分支只 push version 且提前 return', () => {
  const writeSrc = extractFunctionSource(HMRIME_ETS_TEXT, 'export function writeHmrime');
  assert.ok(writeSrc.includes('hmrimeBlocks(exists, entries, wanted, defaults, full)'),
    'writeHmrime 必须调 hmrimeBlocks（决策与 I/O 分离，纯函数才可单测）');
  assert.equal(/for \(const w of wanted\)/.test(writeSrc), false,
    'writeHmrime 里不该再有逐键循环：full 全量写入已改成空壳');
  const pure = extractFunctionSource(HMRIME_ETS_TEXT, 'export function hmrimeBlocks');
  const fullAt = pure.indexOf('if (full)');
  const returnAt = pure.indexOf('return blocks;', fullAt);
  const loopAt = pure.indexOf('for (const w of wanted)');
  assert.ok(fullAt >= 0 && returnAt > fullAt, 'hmrimeBlocks 的 full 分支必须存在且 return');
  assert.ok(loopAt > returnAt, 'full 分支必须提前 return，不能落进逐键 diff');
  const fullBranch = pure.slice(fullAt, returnAt);
  assert.ok(/blocks\.push\(fieldBlock\(\{ key: KEY_VERSION/.test(fullBranch), '空壳分支必须写 version');
  assert.equal(/fieldBlock\(w\)/.test(fullBranch), false, '空壳分支不得写任何 wanted 键');
});

// ===================== YAML 标量引号化（2026-12-17 真机 P0：yaml-cpp `unknown token`） =====================
// 背景：`hmrime/skin_light` 的值是 percent/base64 编码的调色板快照，以 `%` 开头。YAML 的 plain scalar
// 不能以 `%` 开头（指示符），裸拼进 default.custom.yaml 后 librime 报
//   `yaml-cpp: error at line 21, column 22: unknown token`
// → **整份**文件解析失败 → patch 里的 schema_list 全部失效 → 目标方案永不被编译 → 部署失败，
// 候选窗显示「重试」且点重试同样失败。
// 这一组直接调 Settings.ets 的真实导出（settingsSource 由上面的 harness 从源码载入），不是 JS 镜像。
test('yamlScalar：空串写成两个单引号（显式空字符串，不留裸空值）', () => {
  assert.equal(settingsSource.yamlScalar(''), "''");
});

test('yamlScalar：% 开头的调色板快照必须单引号包住（真机 line 21 崩点回归）', () => {
  const out = settingsSource.yamlScalar('%7B%22back');
  assert.equal(out.charAt(0), "'", `没加引号 → 真机必然 unknown token：${out}`);
  assert.equal(out.charAt(out.length - 1), "'");
  assert.equal(out, "'%7B%22back'");
});

test('yamlScalar：安全 plain scalar 原样返回（不给普通值加引号）', () => {
  assert.equal(settingsSource.yamlScalar('luna_pinyin'), 'luna_pinyin');
  assert.equal(settingsSource.yamlScalar('harmony_ink_light'), 'harmony_ink_light');
  assert.equal(settingsSource.yamlScalar('double_pinyin_flypy'), 'double_pinyin_flypy');
  assert.equal(settingsSource.yamlScalar('hmrime-ink_light'), 'hmrime-ink_light');
});

test("yamlScalar：单引号值里的 ' 写成 ''", () => {
  assert.equal(settingsSource.yamlScalar("a'b"), "'a''b'");
});

test('yamlScalar：指示符开头 / `: ` / ` #` / 首尾空白 / 末尾 `:` / 数字或 bool 样值 全部加引号', () => {
  for (const v of ['-dash', '?q', ':c', '#heap', ' key', 'key ', 'a: b', 'a #b', 'a:', '|pipe',
    '@at', '`tick', '[arr]', '{map}', '&anchor', '*alias', '!tag', '123', '1e3', '-0.5', 'true',
    'false', 'null', 'yes', 'on', '~']) {
    const out = settingsSource.yamlScalar(v);
    assert.ok(out.charAt(0) === "'" || out.charAt(0) === '"', `「${v}」必须加引号，实际：${out}`);
  }
});

test('yamlScalar：换行/制表等控制字符走双引号转义（无损；不选「拒绝」以免静默丢值）', () => {
  assert.equal(settingsSource.yamlScalar('a\nb'), '"a\\nb"');
  assert.equal(settingsSource.yamlScalar('a\tb'), '"a\\tb"');
  assert.equal(settingsSource.yamlScalar('a\r\nb'), '"a\\r\\nb"');
  // 双引号分支里 `\` 与 `"` 也必须转义（否则写出来的 YAML 反而坏了）
  assert.equal(settingsSource.yamlScalar('a\n"b\\c'), '"a\\n\\"b\\\\c"');
  // 反例：普通值里的引号/反斜杠在块上下文里是合法 plain scalar，不该被包（保持可读）
  assert.equal(settingsSource.yamlScalar('a"b'), 'a"b');
  assert.equal(settingsSource.yamlScalar('a\\b'), 'a\\b');
});

test("mirrorBlocks：skinLight 以 % 开头 → 生成行是 `  hmrime/skin_light: '%7B'`（真机回归）", () => {
  const s = { ...settingsSource.DEFAULT_SETTINGS, skinLight: '%7B', skinDark: '' };
  const lines = settingsSource.mirrorBlocks(s).flatMap((b) => b.lines);
  assert.ok(lines.includes("  hmrime/skin_light: '%7B'"), `实际行：\n${lines.join('\n')}`);
  assert.ok(lines.includes("  hmrime/skin_dark: ''"), '空皮肤快照写成两个单引号（不留裸空值）');
});

test('mirrorBlocks：普通值不加引号、数字/布尔保持裸值（不回归既有写法）', () => {
  const lines = settingsSource.mirrorBlocks({ ...settingsSource.DEFAULT_SETTINGS }).flatMap((b) => b.lines);
  assert.ok(lines.includes('  style/color_scheme: harmony_ink_light'), '默认皮肤 id 不能被加引号');
  assert.ok(lines.includes('  style/color_scheme_dark: harmony_ink_dark'));
  assert.ok(lines.includes('  hmrime/schema: luna_pinyin'));
  assert.ok(lines.includes('  hmrime/candidate_limit: 5'), '数字必须保持裸值（加引号就变字符串）');
  assert.ok(lines.includes('  hmrime/fuzzy: false'), '布尔必须保持裸值');
});

test('mirrorBlocks：用户自定义皮肤 id 含指示符/冒号也要被引号化（裸拼必炸）', () => {
  const lines = settingsSource.mirrorBlocks({ ...settingsSource.DEFAULT_SETTINGS, skin: '%weird: id' })
    .flatMap((b) => b.lines);
  assert.ok(lines.includes("  style/color_scheme: '%weird: id'"), `实际行：\n${lines.join('\n')}`);
});

test('mirrorBlocks 源码不许再裸拼字符串值（引号化必须单点走 yamlScalar）', () => {
  const src = readFileSync(new URL('../entry/src/main/ets/common/Settings.ets', import.meta.url), 'utf8');
  assert.ok(src.includes('export function yamlScalar(v: string): string'), 'yamlScalar 必须导出（其它写盘点复用）');
  const from = src.indexOf('export function mirrorBlocks');
  const to = src.indexOf('function hmrimeFieldsOf');
  assert.ok(from > 0 && to > from, 'mirrorBlocks 结构变了');
  const mirror = src.slice(from, to);
  for (const bad of ["'  hmrime/skin_light: ' + (s.skinLight", "'  hmrime/skin_dark: ' + (s.skinDark",
    "'  style/color_scheme: ' + s.skin", "'  style/color_scheme_dark: ' + darkId",
    "'  hmrime/schema: ' + s.schema", "'  style/hmrime_dark_mode: ' + s.darkMode",
    "'  style/hmrime_layout: ' + s.layout"]) {
    assert.equal(mirror.includes(bad), false, `mirrorBlocks 又裸拼 YAML 值：${bad}`);
  }
  for (const key of ['hmrime/skin_light', 'hmrime/skin_dark', 'style/color_scheme', 'hmrime/schema']) {
    assert.ok(mirror.includes(`${key}: ' + yamlScalar(`), `${key} 的值必须走 yamlScalar`);
  }
});

test('blockLineOutdated：盘上裸拼的 % 值判「要重写」，规范引号写法判「不用」', () => {
  const block = { key: 'hmrime/skin_light', lines: ["  hmrime/skin_light: '%7B%22back'"] };
  assert.equal(
    settingsSource.blockLineOutdated('patch:\n  hmrime/skin_light: %7B%22back\n', block),
    true,
    '老版本裸拼的坏行（值相同）必须在写盘时被重写，否则装了修复版仍然部署失败',
  );
  assert.equal(settingsSource.blockLineOutdated("patch:\n  hmrime/skin_light: '%7B%22back'\n", block), false);
  assert.equal(settingsSource.blockLineOutdated("patch:\n  hmrime/skin_light: '%7B%22back'  # 注释\n", block), false,
    '行尾注释不应触发重写（用户手写注释要保留）');
  assert.equal(settingsSource.blockLineOutdated('patch:\n  menu/page_size: 5\n', block), false,
    '文件里没有这个键 → 交给 present 逻辑补，不算「非规范」');
});

// ===================== 部署前自愈（2026-12-17 真机 P0 第二轮：坏文件 2600B 一直没被修） =====================
// 上一轮只把「非规范写法要重写」挂在 writeSettings 上，可它只在设置页保存时跑；扩展进程部署前
// 从不保存设置 → 坏文件永远躺在盘上 → 每次部署都在同一行 `unknown token`，重试也没用。
// 这一组钉住「部署前自愈」的判据本身 + 部署入口的调用顺序，任何一处漏挂都会 FAIL。
test('healOutdatedMirror：命中判据只看「盘上写法」，值相同也要判过时（真机 2600B 坏文件回归）', () => {
  // 现场就是这样一行：值和我们内存里的完全相同，只是没加引号 —— sameSetting 判「没变」而跳过，
  // 于是装了修复版也修不好。所以判据必须是「写法」而不是「值」。
  const block = { key: 'hmrime/skin_light', lines: ["  hmrime/skin_light: '%7B'"] };
  assert.equal(settingsSource.blockLineOutdated('  hmrime/skin_light: %7B', block), true,
    '裸拼写法必须判「过时」，否则部署前自愈永远不会触发');
  assert.equal(settingsSource.blockLineOutdated("  hmrime/skin_light: '%7B'", block), false,
    '规范写法必须判「不过时」，否则每次部署都白写一次盘（幂等性破坏）');
});

test('自愈闭合：yamlScalar 生成的块行经 blockLineOutdated 判「不过时」（修完不会再触发）', () => {
  const s = { ...settingsSource.DEFAULT_SETTINGS, skinLight: '%7B', skinDark: '%7B%22dark' };
  const light = settingsSource.mirrorBlocks(s).find((b) => b.key === 'hmrime/skin_light');
  assert.ok(light, 'mirrorBlocks 里没有 hmrime/skin_light 块');
  const healed = light.lines[0];
  assert.equal(healed, "  hmrime/skin_light: '%7B'", `生成行必须已引号化：${healed}`);
  assert.equal(settingsSource.blockLineOutdated(healed, light), false,
    'healOutdatedMirror 写回的就是这一行；若仍判「过时」→ 每次部署都重写盘，幂等性不成立');
  assert.equal(
    settingsSource.blockLineOutdated(`patch:\n${healed}\n  menu/page_size: 9\n`, light),
    false,
    '同一份文件里带 patch: 段与其它键时也必须判「不过时」',
  );
});

test('healOutdatedMirror：导出 + 只碰 SCALAR_MIRROR_KEYS + 部署入口在「读补丁/判 schema_list」之前调用', () => {
  const settings = repoText(ETS_COMMON + 'Settings.ets');
  assert.ok(settings.includes('export function healOutdatedMirror(context: common.Context): string[]'),
    'healOutdatedMirror 必须导出（RimeEngine 部署前调用）');
  assert.ok(settings.includes("hilog.info(DOMAIN, TAG, 'heal mirror keys: %{public}s'"),
    '命中后必须打一行 `heal mirror keys: …`（真机复验判据）');
  assert.ok(
    settings.includes('if (SCALAR_MIRROR_KEYS.indexOf(b.key) >= 0 && blockLineOutdated(text, b))'),
    '只许挑 SCALAR_MIRROR_KEYS 里的块（整份重写会冲掉 schema_list 与用户自己写的补丁）',
  );
  const engine = repoText(ETS_COMMON + 'RimeEngine.ets');
  assert.ok(engine.includes('private mirrorHealed: boolean = false;'), '缺「每进程最多一次」的门闩 mirrorHealed');
  const from = engine.indexOf('private async runDeployOnce(userDir: string): Promise<boolean> {');
  assert.ok(from > 0, 'RimeEngine.runDeployOnce 结构变了');
  const call = engine.indexOf('this.healMirrorOnce();', from);
  const firstRead = engine.indexOf('this.ensureUserSchemaList();', from);
  assert.ok(call > from, 'runDeployOnce 里没有调用自愈（healMirrorOnce）');
  assert.ok(firstRead > from, 'runDeployOnce 里找不到 ensureUserSchemaList（第一次读 default.custom.yaml 的地方）');
  assert.ok(call < firstRead,
    '自愈必须在任何「读 default.custom.yaml / 判 schema_list / 调 librime 编译」之前：坏文件会让后面全部失效');
});

test('doInit 也必须自愈一次：rime root 解析后、deployIfChanged 判定之前（2026-12-17 真机漏点回归）', () => {
  // 真机第二轮：扩展进程 boot 日志里 ready=true 却**完全没有** `deploy pre state` ——
  // deployIfChanged 判「数据没变」直接跳过 runDeployOnce，heal 也跟着被跳过，坏行永远留在盘上。
  // 所以 heal 必须挂在 doInit 这条必然执行的路径上，且排在所有部署相关判定/读补丁之前。
  const engine = repoText(ETS_COMMON + 'RimeEngine.ets');
  const doInit = engine.indexOf('private async doInit(context: common.Context): Promise<boolean> {');
  assert.ok(doInit > 0, 'RimeEngine.doInit 结构变了');
  const root = engine.indexOf('await this.resolveRimeRoot(context);', doInit);
  const heal = engine.indexOf('this.healMirrorOnce();', doInit);
  const syncSettings = engine.indexOf('this.syncDeployTimeSettings(context, userDir);', doInit);
  const deploy = engine.indexOf('await this.deployIfChanged(userDir);', doInit);
  assert.ok(root > doInit, 'doInit 里找不到 resolveRimeRoot：heal 要求 rime root 已解析、ctx 可用');
  assert.ok(heal > doInit, 'doInit 里没有调用自愈（healMirrorOnce）：deployIfChanged 跳过部署时坏行永远修不掉');
  assert.ok(heal > root, 'heal 必须在 rime root 解析之后（否则 ctx/用户目录还没定，写错文件）');
  assert.ok(syncSettings > doInit && deploy > doInit, 'doInit 里找不到设置对账/部署判定锚点');
  assert.ok(heal < syncSettings, 'heal 必须在 syncDeployTimeSettings（第一次 patch default.custom.yaml）之前');
  assert.ok(heal < deploy, 'heal 必须在 deployIfChanged（「要不要部署」的判定）之前');
  // 两个调用点都在：doInit（必然路径）+ runDeployOnce（重试/手动部署路径），幂等由 mirrorHealed 保证
  const total = engine.split('this.healMirrorOnce();').length - 1;
  assert.equal(total, 2, `healMirrorOnce 应恰好有 2 个调用点（doInit + runDeployOnce），实际 ${total}`);
});
