# Offline regression test for "import a YAML config file" (SchemeImport.ets + RimeConfigWriter.ets).
#
# Device bug: the user imported a file named `custom.hk.yaml` whose *content* was
#   patch:
#      menu/page_size: 5
#      style/color_scheme: apathy_demo
#      "preset_color_schemes/apathy_demo":
#         back_color: 0x2B2B2B
# (3-space indent, a trailing space after the colon, a quoted path key).
# Because the name was not on any whitelist the app wrote it as `rime-user/custom.hk.yaml`
# and nothing read it -> "import succeeded but nothing changed".
# The fix: classify by file name only for the known shapes (skin / schema patch / schema body),
# and merge everything else into `rime-user/default.custom.yaml` with the writer.
#
# Usage: powershell -ExecutionPolicy Bypass -File scripts\test-import-config-merge.ps1
$ErrorActionPreference = 'Stop'
chcp 65001 | Out-Null

$root = Split-Path -Parent $PSScriptRoot
$writerSrc = Join-Path $root 'entry\src\main\ets\common\RimeConfigWriter.ets'
$schemeSrc = Join-Path $root 'entry\src\main\ets\common\SchemeImport.ets'
$tmpDir = Join-Path $root 'scripts\.tmp'
$tmp = Join-Path $tmpDir 'import-config-merge-test.ts'
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

function Get-Body([string]$path) {
  $text = (Get-Content $path -Encoding UTF8) -join "`n"
  return ($text -replace '(?ms)^import\b.*?;', '')
}

$writerBody = Get-Body $writerSrc
# SchemeImport keeps its own DOMAIN/TAG; the writer's copies stay (same values anyway).
$schemeBody = (Get-Body $schemeSrc) -replace '(?m)^const DOMAIN = .*$', '' -replace '(?m)^const TAG = .*$', ''

$stub = @'
import assert from 'node:assert/strict';
const store = new Map<string, string>();
const fs: any = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  readTextSync(p: string) { if (!store.has(p)) { throw new Error('ENOENT ' + p); } return store.get(p); },
  accessSync(p: string) { if (!store.has(p)) { throw new Error('ENOENT ' + p); } return true; },
  mkdirSync() {},
  statSync(p: string) { if (!store.has(p)) { throw new Error('ENOENT ' + p); } return { mtime: 0, size: 0 }; },
  openSync(p: string) { if (!store.has(p)) { store.set(p, ''); } return { fd: p }; },
  writeSync(fd: string, text: string) { store.set(fd, text); },
  fsyncSync() {},
  closeSync() {},
  renameSync(a: string, b: string) { store.set(b, store.get(a) as string); store.delete(a); },
  unlinkSync(p: string) { store.delete(p); },
};
const hilog: any = { info() {}, warn() {}, error() {} };
function put(p: string, text: string) { store.set(p, text); }
function get(p: string): string { return store.get(p) as string; }
'@

$tests = @'
const ctx: any = { filesDir: '/files' };
const P = '/files/rime-user/default.custom.yaml';

// ------------------------------------------------- imported custom.hk.yaml: 3-space indent + trailing space
const imported = [
  'patch:',
  '   menu/page_size: 5',
  '   style/color_scheme: apathy_demo',
  '   "preset_color_schemes/apathy_demo": ',
  '      back_color: 0x2B2B2B',
  '      text_color: 0xE6E6E6',
  ''].join('\n');
const blocks = patchLeafBlocks(imported);
const byKey = new Map<string, string[]>(blocks.map((b: any) => [b.key, b.lines]));
assert.equal(byKey.get('menu/page_size')![0], '  menu/page_size: 5', '3-space menu/page_size flattens');
assert.equal(byKey.get('style/color_scheme')![0], '  style/color_scheme: apathy_demo');
assert.ok(byKey.get('preset_color_schemes/apathy_demo/back_color')![0].includes('0x2B2B2B'),
  'trailing space after the colon must not swallow the children');
assert.ok(byKey.get('preset_color_schemes/apathy_demo/text_color')![0].includes('0xE6E6E6'));

// ------------------------------------------------- merge over an existing file: imported values win, ours survive
put(P, [
  'patch:',
  '  menu/page_size: 9',
  '  hmrime/simplified: true',
  '  hmrime/deploy_seq: 0',
  '  style/color_scheme: light',
  ''].join('\n'));
assert.ok(patchKeysAt(P, blocks, MERGE_HEADER), 'merge writes the file');
let merged = get(P);
assert.ok(merged.includes('page_size: 5'), 'imported page_size wins');
assert.ok(!merged.includes('page_size: 9'), 'stale page_size is gone');
assert.ok(merged.includes('color_scheme: apathy_demo'), 'imported color scheme wins');
assert.ok(merged.includes('hmrime/simplified: true'), 'our keys are preserved');
assert.ok(merged.includes('hmrime/deploy_seq: 0'), 'our deploy seq is preserved');
assert.ok(merged.includes('preset_color_schemes/apathy_demo/back_color: 0x2B2B2B'),
  'preset color scheme lands as a patch key');

// ------------------------------------------------- same key twice: the newer import replaces the older value
put(P, 'patch:\n  menu/page_size: 5\n');
const again = patchLeafBlocks('patch:\n  menu/page_size: 7\n');
assert.ok(patchKeysAt(P, again, MERGE_HEADER));
assert.ok(get(P).includes('page_size: 7'), 'later import overrides earlier value');

// ------------------------------------------------- no `patch:` wrapper: the whole file is the patch
const flat = patchLeafBlocks('menu/page_size: 6\nstyle/color_scheme: mochi\n');
assert.equal(flat.length, 2);
assert.equal(flat[0].key, 'menu/page_size');

// ------------------------------------------------- classification: known shapes stay verbatim
assert.equal(isSkinConfigName('weasel.custom.yaml'), true);
assert.equal(isSkinConfigName('custom.hk.yaml'), false);
assert.equal(schemaPatchTarget(ctx, 'custom.hk.yaml'), '', 'unknown name is not a schema patch');
assert.equal(isSchemaBodyName('luna_pinyin.schema.yaml'), true);
assert.equal(isSchemaBodyName('custom.hk.yaml'), false);
put('/files/rime-user/luna_pinyin.schema.yaml', 'schema:\n  schema_id: luna_pinyin\n');
assert.equal(schemaPatchTarget(ctx, 'luna_pinyin.custom.yaml'), 'luna_pinyin',
  'a patch for an existing schema is still a schema patch');
assert.equal(schemaPatchTarget(ctx, 'weasel.custom.yaml'), '', 'skin files are never schema patches');

console.log('ALL IMPORT-CONFIG-MERGE TESTS PASSED');
'@

Set-Content -Path $tmp -Value ($stub + "`n" + $writerBody + "`n" + $schemeBody + "`n" + $tests) -Encoding UTF8
try {
  & node '--experimental-strip-types' '--no-warnings' $tmp
  if ($LASTEXITCODE -ne 0) { throw "tests failed (exit $LASTEXITCODE)" }
} finally {
  Remove-Item -Force $tmp -ErrorAction SilentlyContinue
}