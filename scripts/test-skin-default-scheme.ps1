# Offline regression test for colour-scheme adoption from rime-user/default.custom.yaml.
#
# Device bug: a package imported `style/color_scheme: apathy_demo` plus
# `preset_color_schemes/apathy_demo:` inside default.custom.yaml, but the panel stayed 「素白」
# because Skin.ets only looked at weasel/squirrel files. loadCustomSkins must now also read
# default.custom.yaml and adopt a declared scheme that resolves.
#
# Usage: powershell -ExecutionPolicy Bypass -File scripts\test-skin-default-scheme.ps1
$ErrorActionPreference = 'Stop'
chcp 65001 | Out-Null

$root = Split-Path -Parent $PSScriptRoot
$skinSrc = Join-Path $root 'entry\src\main\ets\common\Skin.ets'
$writerSrc = Join-Path $root 'entry\src\main\ets\common\RimeConfigWriter.ets'
$tmpDir = Join-Path $root 'scripts\.tmp'
$tmp = Join-Path $tmpDir 'skin-default-scheme-test.ts'
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

# Skin.ets borrows stripComment/unquote from the YAML writer module.
$writerBody = ((Get-Content $writerSrc -Encoding UTF8) -join "`n") -replace '(?ms)^import\b.*?;', ''
$body = ((Get-Content $skinSrc -Encoding UTF8) -join "`n") -replace '(?ms)^import\b.*?;', ''
$body = $body -replace '(?m)^const DOMAIN = .*$', '' -replace '(?m)^const TAG = .*$', ''
# Same helper exists in both modules; keep the writer's copy.
$body = $body -replace '(?ms)^function ensureDir\(dir: string\): void \{.*?\r?\n\}\r?\n', ''

$stub = @'
import assert from 'node:assert/strict';
const store = new Map<string, string>();
const modes = new Map<string, number>();
const fs: any = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  readTextSync(p: string) { if (!store.has(p)) { throw new Error('ENOENT ' + p); } return store.get(p); },
  accessSync(p: string) { if (!store.has(p)) { throw new Error('ENOENT ' + p); } return true; },
  mkdirSync() {},
  statSync(p: string) { if (!store.has(p)) { throw new Error('ENOENT ' + p); } return { mtime: 0, size: 0 }; },
  readdirSync() { return []; },
  listFileSync() { return []; },
  openSync(p: string) { if (!store.has(p)) { store.set(p, ''); } return { fd: p }; },
  writeSync(fd: string, text: string) { store.set(fd, text); },
  writeFileSync(p: string, d: any) { store.set(p, typeof d === 'string' ? d : d.data); },
  fsyncSync() {},
  closeSync() {},
  renameSync(a: string, b: string) { store.set(b, store.get(a) as string); store.delete(a); },
  unlinkSync(p: string) { store.delete(p); },
  copyFileSync(a: string, b: string) { store.set(b, store.get(a) as string); },
  createRandomAccessFileSync() { return { write() {}, close() {}, fsync() {} }; },
};
const hilog: any = { info() {}, warn() {}, error() {} };
const common: any = {};
function put(p: string, text: string) { store.set(p, text); }
function get(p: string): string { return store.get(p) as string; }
function has(p: string): boolean { return store.has(p); }
'@

$tests = @'
const ctx: any = { filesDir: '/files', getApplicationContext() { return undefined; } };
const USER_DEFAULT = '/files/rime-user/default.custom.yaml';
const SKIN_TXT = '/files/rime-user/skin.txt';

// A real-world import: nested style block + a colour scheme with Weasel-style 0xBBGGRR colours.
put(USER_DEFAULT, `patch:
  menu:
    page_size: 5
  style:
    color_scheme: apathy_demo
  preset_color_schemes/apathy_demo:
    name: Apathy
    author: demo
    back_color: 0x2B2B2B
    text_color: 0xE6E6E6
    hilited_candidate_back_color: 0x4A4A4A
`);
assert.equal(has(SKIN_TXT), false, 'no saved choice yet');

const n = loadCustomSkins(ctx);
const apathy = customSkins.filter((s: Skin) => s.id === 'apathy_demo')[0];
assert.ok(apathy !== undefined, 'apathy_demo must be collected from default.custom.yaml');
assert.equal(apathy.label, 'Apathy');
assert.equal(apathy.back, '#2B2B2B', '0x2B2B2B is already RGB-ish and must stay');
assert.equal(apathy.text, '#E6E6E6');
assert.equal(apathy.hilite, '#4A4A4A');
assert.equal(loadSkinId(ctx), 'apathy_demo', 'declared scheme must be adopted');
assert.equal(skinById('apathy_demo').id, 'apathy_demo', 'adopted id resolves');

// A patch that only carries style/* (no presets) must not invent a scheme.
store.delete(SKIN_TXT);
customSkins = [];
put(USER_DEFAULT, 'patch:\n  style/color_scheme: nope_missing\n');
loadCustomSkins(ctx);
assert.equal(customSkins.length, 0, 'no preset_color_schemes -> no skin collected');
assert.notEqual(loadSkinId(ctx), 'nope_missing', 'unknown declared id is not adopted');

// Existing weasel.custom.yaml keeps working the same way.
customSkins = [];
put('/files/rime-user/weasel.custom.yaml', `patch:
  style:
    color_scheme: weasel_demo
  preset_color_schemes/weasel_demo:
    back_color: 0x102030
    text_color: 0xFFFFFF
`);
loadCustomSkins(ctx);
assert.ok(customSkins.filter((s: Skin) => s.id === 'weasel_demo').length === 1, 'weasel file still parsed');

console.log('ALL SKIN DEFAULT-SCHEME TESTS PASSED');
'@

Set-Content -Path $tmp -Value ($stub + "`n" + $writerBody + "`n" + $body + "`n" + $tests) -Encoding UTF8
try {
  & node '--experimental-strip-types' '--no-warnings' $tmp
  if ($LASTEXITCODE -ne 0) { throw "tests failed (exit $LASTEXITCODE)" }
} finally {
  Remove-Item -Force $tmp -ErrorAction SilentlyContinue
}