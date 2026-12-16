#!/usr/bin/env node
/**
 * Phase 1「输入法共享沙箱」骨架的静态自检（不碰设备、不改文件，只读）。
 *
 * 为什么放在 tools/：逻辑单测归 qa 的 tests/，而这一批改动要钉住的核心不变量
 * 「没有 data-group-id 时行为必须与改造前完全一致」是**结构性的**，用源码断言最直接。
 * 真正进运行时验证（getGroupDir 权限/多进程可见性）必须等 AGC 下发 id 后上真机。
 *
 * 用法：node tools/shared-dir-check.mjs     （全 PASS 退出码 0，否则 1）
 *
 * 覆盖的 7 条不变量：
 * 1) `DATA_GROUP_ID` 存在且为空串（Phase 1 占位，id 到手才填）；
 * 2) `resolveSharedDir` 在 DATA_GROUP_ID 为空时**先**返回 null，`getGroupDir` 在其后
 *    （顺序反过来就等于没 id 也去调系统 API，违背「行为不变」）；
 * 3) `rimeRootDir` 拿不到 group 时原样返回 privateRoot（不得改写/拼路径）；
 * 4) `SharedDir.ets` 里不出现 `.filesDir` 拼 rime 路径（RimeConfigWriter 独占该职责）；
 * 5) `RimeEngine.ets` 仍从 SharedDir 取根，且打 `rime root=... source=...` 一行；
 * 6) 迁移骨架 `migratePrivateRime` 具备幂等标记、不覆盖、不删源的写法；
 * 7) `module.json5` 里没有 `dataGroupIds`（还没有 id，加了会误导）。
 */
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (p) => readFileSync(join(root, p), 'utf8');

let failed = 0;
const pass = (name) => { console.log(`PASS  ${name}`); };
const fail = (name, why) => { failed += 1; console.log(`FAIL  ${name}\n      ${why}`); };
const check = (name, fn) => {
  try {
    const why = fn();
    if (typeof why === 'string' && why.length > 0) { fail(name, why); } else { pass(name); }
  } catch (e) {
    fail(name, String(e && e.message ? e.message : e));
  }
};

const shared = read('entry/src/main/ets/common/SharedDir.ets');
const engine = read('entry/src/main/ets/common/RimeEngine.ets');
const moduleJson = read('entry/src/main/module.json5');

check('1) DATA_GROUP_ID 占位为空串', () => {
  if (!/export const DATA_GROUP_ID = '';/.test(shared)) { return '没找到 `export const DATA_GROUP_ID = \'\';`'; }
  return '';
});

check('2) 无 id 时不调 getGroupDir（早退在调用之前）', () => {
  const guard = shared.indexOf('if (DATA_GROUP_ID.length === 0)');
  const call = shared.indexOf('ctx.getGroupDir(');
  if (guard < 0) { return '没找到空 id 的早退分支'; }
  if (call < 0) { return '没找到 ctx.getGroupDir 调用（应实现但只在有 id 时走）'; }
  if (guard > call) { return `早退分支出现在 getGroupDir 之后（guard@${guard} > call@${call}），顺序反了`; }
  const between = shared.slice(guard, call);
  if (!/return null;/.test(between)) { return '早退分支里没有 return null'; }
  return '';
});

check("3) rimeRootDir 回退时原样返回 privateRoot", () => {
  const fn = shared.indexOf('export async function rimeRootDir');
  if (fn < 0) { return '没找到 rimeRootDir'; }
  const body = shared.slice(fn, shared.indexOf('\n}', fn));
  if (!/source: 'private'/.test(body)) { return "回退分支没有 source: 'private'" ; }
  if (!/root: privateRoot/.test(body)) { return '回退分支没有原样返回 privateRoot'; }
  if (!/\/rime-user|RIME_USER_DIR/.test(body)) { return 'group 分支没有拼 rime-user 子目录'; }
  return '';
});

check('4) SharedDir.ets 不碰 .filesDir', () => {
  if (shared.includes('.filesDir')) { return 'SharedDir.ets 出现 .filesDir：rime 路径统一由 RimeConfigWriter 派生'; }
  return '';
});

check('5) RimeEngine 从 SharedDir 取根并打一行 root/source 日志', () => {
  if (!/from '\.\/SharedDir'/.test(engine)) { return 'RimeEngine.ets 没有 import SharedDir'; }
  if (!/rimeRootDir\(context, priv\)/.test(engine)) { return 'RimeEngine 没调用 rimeRootDir(context, priv)'; }
  if (!/rime root=%\{public\}s source=%\{public\}s/.test(engine)) { return '缺少 `rime root=%{public}s source=%{public}s` 日志'; }
  return '';
});

check('6) 迁移骨架：幂等标记 + 不覆盖 + 不删源', () => {
  if (!/export async function migratePrivateRime/.test(shared)) { return '没找到 migratePrivateRime'; }
  if (!/MIGRATE_MARK/.test(shared) || !/migrated: false, files: 0/.test(shared)) { return '缺少幂等标记/幂等返回值'; }
  if (!/if \(fileExists\(d\)\)/.test(shared)) { return '没有「目标已存在不覆盖」分支'; }
  // 源文件绝不删：整个文件里 unlink 只允许出现在「删半截目标」的坏文件分支
  const unlinks = shared.split('\n').map((l, i) => [l, i + 1]).filter(([l]) => l.includes('fs.unlinkSync'));
  for (const [line, no] of unlinks) {
    if (!/fs\.unlinkSync\(d\)/.test(line)) { return `SharedDir.ets:${no} 的 unlink 不是删目标半成品：${line.trim()}`; }
  }
  return '';
});

check('7) module.json5 里没有 dataGroupIds（还没有 id）', () => {
  if (/dataGroupIds/.test(moduleJson)) { return 'module.json5 已经写了 dataGroupIds：AGC 没下发 id，会误导 / 安装失败'; }
  if (/TODO|FIXME/.test(moduleJson)) { return 'module.json5 里留了 TODO/FIXME 字样'; }
  return '';
});

if (failed > 0) {
  console.log(`\n${failed} 项 FAIL`);
  process.exit(1);
}
console.log('\nALL PASS（Phase 1 共享沙箱骨架不变量）');