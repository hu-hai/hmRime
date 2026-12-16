#!/usr/bin/env node
/**
 * 输入法共享沙箱（data-group-id）静态自检（不碰设备、不改文件，只读）。
 *
 * 为什么放在 tools/：逻辑单测归 qa 的 tests/，而这批改动的核心不变量是**结构性的**
 * （根解析只有一个入口、只读回退有日志、迁移只补缺不删源、没有 import 环），
 * 用源码断言最直接、最快。运行时验证（getGroupDir 授权、两进程同一物理目录、
 * 扩展只读/可写）必须上真机，归 qa/lead。
 *
 * 用法：node tools/shared-dir-check.mjs     （全 PASS 退出码 0，否则 1）
 *
 * Phase 2 不变量（id 已下发）：
 *  1) `DATA_GROUP_ID` 是 `group.<数字>` 形式，不再为空占位；
 *  2) `module.json5` 若写了 `dataGroupIds` 必须含同一个 id；没写则 INFO 提示（字段归 lead）；
 *     且不允许留 TODO/FIXME；
 *  3) 空 id / getGroupDir 异常时**不抛**：早退在调用之前，异常只记一行 `[shared]` 后按不可用处理；
 *  4) 可写性判定必须真写探针文件（accessSync 在只读组目录上会撒谎），且进程内缓存；
 *  5) 只读回退有 `[shared] readonly-fallback` 一行，且 rimeRootDir 原样返回私有根；
 *  6) 迁移 `migratePrivateRime`：幂等标记 `.migrated-to-group`、目标存在不覆盖、不删源；
 *  7) `EntryAbility` 只在 onWindowStageCreate 之后调用 `initSharedSandbox`（不在 onCreate 碰用户文件）；
 *  8) 没有 import 环：SharedDir / SharedRoot 都不 import RimeConfigWriter；
 *  9) RimeEngine 从 SharedDir 取根、打 `rime root=… source=…`、迁移源用私有根；
 * 10) 皮肤**读**侧走共享只读根、**写**侧仍走 rimeFilesRoot（不许读写混在一条路上）。
 */
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const read = (p) => readFileSync(join(root, p), 'utf8');

let failed = 0;
const pass = (name) => { console.log(`PASS  ${name}`); };
const info = (name, why) => { console.log(`INFO  ${name}\n      ${why}`); };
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
const sharedRoot = read('entry/src/main/ets/common/SharedRoot.ets');
const engine = read('entry/src/main/ets/common/RimeEngine.ets');
const writer = read('entry/src/main/ets/common/RimeConfigWriter.ets');
const skin = read('entry/src/main/ets/common/Skin.ets');
const entryAbility = read('entry/src/main/ets/entryability/EntryAbility.ets');
const moduleJson = read('entry/src/main/module.json5');

const idMatch = /export const DATA_GROUP_ID = '(group\.[0-9]+)';/.exec(shared);
const groupId = idMatch === null ? '' : idMatch[1];

check('1) DATA_GROUP_ID 填的是 AGC 下发的 group.<数字>', () => {
  if (groupId.length === 0) { return "没找到 `export const DATA_GROUP_ID = 'group.<数字>';`"; }
  return '';
});

check('2) module.json5 与 DATA_GROUP_ID 一致（字段归 lead，缺失只 INFO）', () => {
  if (/TODO|FIXME/.test(moduleJson)) { return 'module.json5 里留了 TODO/FIXME 字样'; }
  if (!/dataGroupIds/.test(moduleJson)) {
    info('module.json5 暂无 dataGroupIds', `需要 lead 加 dataGroupIds: ["${groupId}"]，并重签带 data-group-id 授权的 profile`);
    return '';
  }
  if (!moduleJson.includes(groupId)) { return `module.json5 的 dataGroupIds 不含 ${groupId}（两处必须一致，否则 getGroupDir 抛 16000011）`; }
  return '';
});

check('3) 无 id / 拿不到组目录时不抛（早退在 getGroupDir 之前，异常只记一行）', () => {
  const guard = shared.indexOf('if (DATA_GROUP_ID.length === 0)');
  const call = shared.indexOf('ctx.getGroupDir(');
  if (guard < 0) { return '没找到空 id 的早退分支'; }
  if (call < 0) { return '没找到 ctx.getGroupDir 调用'; }
  if (guard > call) { return `早退分支出现在 getGroupDir 之后（guard@${guard} > call@${call}）`; }
  if (!/try \{\s*\n\s*const got: string \| null = await ctx\.getGroupDir/.test(shared)) { return 'getGroupDir 没有包在 try 里：未授权会抛 16000011 打断启动'; }
  const catchBlock = shared.slice(shared.indexOf('} catch (e) {', call), shared.indexOf('}', shared.indexOf('} catch (e) {', call) + 30));
  if (!/\[shared\] group=%\{public\}s code=%\{public\}s/.test(shared)) { return 'getGroupDir 失败没有一行 `[shared] group=… code=…` 日志'; }
  if (/throw /.test(catchBlock)) { return 'catch 里有 throw：共享目录异常不允许打断输入法启动'; }
  return '';
});

check('4) 可写性必须真写探针（access 在只读组目录上会撒谎）且进程内缓存', () => {
  if (!/export const WRITE_PROBE = '/.test(sharedRoot)) { return 'SharedRoot 缺 WRITE_PROBE 常量'; }
  const fn = sharedRoot.indexOf('export function probeWritable');
  if (fn < 0) { return 'SharedRoot 缺 probeWritable'; }
  const body = sharedRoot.slice(fn, sharedRoot.indexOf('\n}', sharedRoot.indexOf('writableCache.set', fn)));
  if (!/fs\.openSync\(probe, fs\.OpenMode\.CREATE/.test(body)) { return 'probeWritable 没有真写文件（只 accessSync 会把只读目录判成可写）'; }
  if (!/fs\.unlinkSync\(probe\)/.test(body)) { return 'probeWritable 写完没有删探针'; }
  if (!/writableCache\.get\(dir\)/.test(body) || !/writableCache\.set\(dir, ok\)/.test(body)) { return 'probeWritable 没有进程内缓存（每帧探测会伤 IO）'; }
  return '';
});

check('5) 只读回退：一行 readonly-fallback + 原样返回私有根', () => {
  const fn = shared.indexOf('export async function rimeRootDir');
  if (fn < 0) { return '没找到 rimeRootDir'; }
  const body = shared.slice(fn, shared.indexOf('\n}', shared.indexOf('return { root: st.userDir', fn)));
  if (!/source: 'private'/.test(body)) { return "只读分支没有 source: 'private'"; }
  if (!/root: privateRoot/.test(body)) { return '只读分支没有原样返回 privateRoot'; }
  if (!/warnReadonlyOnce\(/.test(body)) { return '只读分支没有打 readonly-fallback'; }
  if (!/\[shared\] readonly-fallback group=%\{public\}s read=%\{public\}s write=%\{public\}s/.test(shared)) { return '缺 `[shared] readonly-fallback group=… read=… write=…` 日志'; }
  if (!/group: st\.dir|userDir|RIME_USER_DIR/.test(body)) { return 'group 分支没有指向组目录里的 rime-user'; }
  return '';
});

check('6) 迁移：幂等标记 + 不覆盖 + 不删源', () => {
  if (!/export async function migratePrivateRime/.test(shared)) { return '没找到 migratePrivateRime'; }
  if (!/const MIGRATE_MARK = '\.migrated-to-group';/.test(shared)) { return "迁移幂等标记必须是 '.migrated-to-group'"; }
  if (!/return none;/.test(shared) || !/migrated: false, files: 0/.test(shared)) { return '幂等分支返回值不对'; }
  if (!/if \(fileExistsLocal\(d\)\) \{\s*\n\s*stat\.skipped \+= 1;/.test(shared)) { return '没有「目标已存在则 skip 不覆盖」分支'; }
  // 不删源：整个文件里 unlink 只允许删「写坏的半截目标」或写探针
  const unlinks = shared.split('\n').map((l, i) => [l, i + 1]).filter(([l]) => l.includes('fs.unlinkSync'));
  for (const [line, no] of unlinks) {
    if (/fs\.unlinkSync\(s\)|fs\.unlinkSync\(priv|fs\.unlinkSync\(src/.test(line)) {
      return `SharedDir.ets:${no} 删了源文件（迁移只复制不删除）：${line.trim()}`;
    }
  }
  if (!/fs\.copyFileSync\(s, d\);/.test(shared)) { return '没找到 copyFileSync(s, d)（只补缺的复制）'; }
  return '';
});

check('7) EntryAbility 在 onWindowStageCreate 之后才初始化共享沙箱', () => {
  if (!/import \{ initSharedSandbox \} from '\.\.\/common\/SharedDir';/.test(entryAbility)) { return 'EntryAbility 没 import initSharedSandbox'; }
  if (!/import \{ privateRimeFilesRoot \} from '\.\.\/common\/RimeConfigWriter';/.test(entryAbility)) { return 'EntryAbility 没 import privateRimeFilesRoot（迁移源）'; }
  const call = entryAbility.indexOf('initSharedSandbox(this.context, privateRimeFilesRoot(this.context))');
  const onCreate = entryAbility.indexOf('onCreate(want: Want)');
  const onWindow = entryAbility.indexOf('onWindowStageCreate(');
  if (call < 0) { return 'EntryAbility 没调用 initSharedSandbox(this.context, privateRimeFilesRoot(this.context))'; }
  if (onWindow < 0) { return '没找到 onWindowStageCreate'; }
  if (call < onWindow) { return '初始化调用出现在 onWindowStageCreate 之前（onCreate 禁止读写用户文件）'; }
  if (onCreate > 0 && call < onCreate) { return '初始化调用出现在 onCreate 里（隐私红线）'; }
  return '';
});

check('8) 没有 import 环：SharedDir / SharedRoot 都不 import RimeConfigWriter', () => {
  if (/from '\.\/RimeConfigWriter'/.test(shared)) { return 'SharedDir 反向 import RimeConfigWriter：会成环（应只依赖 SharedRoot）'; }
  if (/from '\.\/RimeConfigWriter'/.test(sharedRoot)) { return 'SharedRoot import 了 RimeConfigWriter：会成环'; }
  if (!/from '\.\/SharedRoot'/.test(shared)) { return 'SharedDir 没从 SharedRoot 取缓存模块'; }
  if (!/from '\.\/SharedRoot'/.test(writer)) { return 'RimeConfigWriter 没从 SharedRoot 读共享根（切根就没接上）'; }
  return '';
});

check('9) RimeEngine 从 SharedDir 取根 + 一行 root/source 日志 + 迁移源是私有根', () => {
  if (!/from '\.\/SharedDir'/.test(engine)) { return 'RimeEngine.ets 没有 import SharedDir'; }
  if (!/rimeRootDir\(context, priv\)/.test(engine)) { return 'RimeEngine 没调用 rimeRootDir(context, priv)'; }
  if (!/const priv: string = privateRimeUserDir\(context\);/.test(engine)) { return '迁移源必须是 privateRimeUserDir(context)（rimeUserDir 已经是 group 路径）'; }
  if (!/rime root=%\{public\}s source=%\{public\}s/.test(engine)) { return '缺少 `rime root=%{public}s source=%{public}s` 日志'; }
  if (/migratePrivateRime/.test(engine)) { return '引擎里不该再跑迁移：扩展只读搬不动，统一由可写的 EntryAbility 做一次'; }
  return '';
});

check('10) 皮肤读侧走共享只读根、写侧仍走 rimeFilesRoot', () => {
  // 不改 Skin 的 import 面：只读根通过 rimeFilesRoot/rimeUserDir 的 forRead 形参表达，
  // 这样 tests 里「用桩替换 RimeConfigWriter」的 harness 不会因为新导出名而链接失败。
  if (!/export function rimeFilesRoot\(context: common\.Context \| undefined, forRead: boolean = false\): string \{/.test(writer)) { return 'rimeFilesRoot 缺少 forRead 形参（只读根入口），且 ctx 必须容忍 undefined（引擎 ensureReady 前 this.ctx 为空）'; }
  if (!/const group: string = forRead \? sharedReadHome\(\) : sharedHome\(\);/.test(writer)) { return 'rimeFilesRoot 没有按 forRead 在「只读根/可写根」之间分流'; }
  if (!/function skinReadPath\(context: common\.Context\): string \{\s*\n\s*return `\$\{rimeFilesRoot\(context, true\)\}\/\$\{FILE_NAME\}`;/.test(skin)) { return '缺 skinReadPath（读侧注册表路径，必须 forRead=true）'; }
  if (!/function readSkinDir\(context: common\.Context\): string \{\s*\n\s*return `\$\{rimeUserDir\(context, true\)\}\/skin`;/.test(skin)) { return '缺 readSkinDir（读侧皮肤目录，必须 forRead=true）'; }
  if (!/const user: string = `\$\{rimeUserDir\(context, true\)\}`;/.test(skin)) { return 'customCandidates 没走只读根（面板会看不到设置页写的皮肤）'; }
  const save = skin.slice(skin.indexOf('export function saveSkinId'), skin.indexOf('export function saveSkinId') + 600);
  if (!/const path: string = skinPath\(context\);/.test(save)) { return 'saveSkinId 不再写 skinPath：写侧必须留在 rimeFilesRoot'; }
  if (!/function skinDir\(context: common\.Context\): string \{\s*\n\s*return `\$\{rimeUserDir\(context\)\}\/skin`;/.test(skin)) { return 'skinDir（写侧）也必须不带 forRead，否则读写混在一条路上'; }
  return '';
});

if (failed > 0) {
  console.log(`\n${failed} 项 FAIL`);
  process.exit(1);
}
console.log(`\nALL PASS（Phase 2 共享沙箱不变量，id=${groupId}）`);