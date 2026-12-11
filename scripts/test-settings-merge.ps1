# Offline regression test for the settings merge-write path (Settings.ets + RimeConfigWriter.ets).
#
# Guards the device bug: after importing `default.custom.yaml` with `menu/page_size: 5`, the
# settings page still had 9 in memory and one unrelated toggle rewrote page_size back to 9.
# The fix: parse nested YAML too, and writeSettings only patches the keys that actually changed.
#
# Usage: powershell -ExecutionPolicy Bypass -File scripts\test-settings-merge.ps1
$ErrorActionPreference = 'Stop'
chcp 65001 | Out-Null

$root = Split-Path -Parent $PSScriptRoot
$writerSrc = Join-Path $root 'entry\src\main\ets\common\RimeConfigWriter.ets'
$settingsSrc = Join-Path $root 'entry\src\main\ets\common\Settings.ets'
$tmpDir = Join-Path $root 'scripts\.tmp'
$tmp = Join-Path $tmpDir 'settings-merge-test.ts'
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

function Get-Body([string]$path) {
  $text = (Get-Content $path -Encoding UTF8) -join "`n"
  # imports may span several lines: `import {\n  a, b\n} from './x';`
  return ($text -replace '(?ms)^import\b.*?;', '')
}

# Settings.ets and RimeConfigWriter.ets would clash on these two logging constants.
$writerBody = Get-Body $writerSrc
$settingsBody = (Get-Body $settingsSrc) -replace '(?m)^const DOMAIN = .*$', '' -replace '(?m)^const TAG = .*$', ''
# Settings.ets keeps its own app-level variant of this helper; the writer's version is the one
# the merge path uses, and both in one module would be a duplicate declaration.
$settingsBody = $settingsBody -replace '(?ms)^function sharedDefaultCustomPath\(context: common\.Context\): string \{.*?\r?\n\}\r?\n', ''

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
const PATH = '/files/rime-user/default.custom.yaml';

// ---------------------------------------------------------------- parse: nested YAML
put(PATH, `patch:
  menu:
    page_size: 5
  style:
    color_scheme: apathy_demo
    hmrime_font_point: 19
`);
let s = parse(get(PATH));
assert.equal(s.candidateLimit, 5, 'nested menu: page_size: must be read');
assert.equal(s.skin, 'apathy_demo', 'nested style: color_scheme: must be read');
assert.equal(s.fontSize, 19, 'nested style: hmrime_font_point: must be read');

// flat form (what this app writes) must keep working
put(PATH, 'patch:\n  menu/page_size: 7\n  style/color_scheme: mochi\n');
s = parse(get(PATH));
assert.equal(s.candidateLimit, 7);
assert.equal(s.skin, 'mochi');

// ---------------------------------------------------------------- regression: imported page_size survives
put(PATH, `# imported from another platform
patch:
  menu:
    page_size: 5
  style:
    color_scheme: apathy_demo
  preset_color_schemes/apathy_demo:
    back_color: 0x2B2B2B
    text_color: 0xE6E6E6
`);
// what loadSettings(ctx, true) sees after the import
cache = parse(get(PATH));
assert.equal(cache.candidateLimit, 5);

// After an import the real flow is: loadSettings(ctx, true) then reload() on the page, which
// rewrites every @State field from the file. Write back what that page then holds (page_size 5)
// and only a changed font size: nothing but the edit may reach the file.
const reloaded: RimeSettings = parse(get(PATH));
writeSettings(ctx, { ...reloaded, fontSize: 20 } as RimeSettings, false);
let t = get(PATH);
assert.ok(t.includes('page_size: 5'), 'imported page_size must survive an unrelated edit');
assert.ok(!t.includes('page_size: 9'), 'stale page value must not be written back');
assert.ok(t.includes('hmrime_font_point: 20'), 'the edit itself is written');
assert.ok(t.includes('apathy_demo'), 'imported color scheme stays in the file');

// The diff must still work the other way: a real value change is written.
writeSettings(ctx, { ...parse(t), candidateLimit: 6 } as RimeSettings, false);
t = get(PATH);
assert.ok(t.includes('page_size: 6'), 'a genuine value change is written');
assert.ok(t.includes('hmrime_font_point: 20'), 'untouched keys stay as they are');
writeSettings(ctx, { ...parse(t), candidateLimit: 5 } as RimeSettings, false);
t = get(PATH);

// Redeploy request on top of the imported file: bump deploy_seq only.
const afterReload: RimeSettings = parse(t);
writeSettings(ctx, { ...afterReload, deploySeq: (afterReload.deploySeq ?? 0) + 1 } as RimeSettings, false);
t = get(PATH);
assert.ok(t.includes('page_size: 5'), 'redeploy request keeps the imported page_size');
assert.ok(t.includes('hmrime/deploy_seq: 1'), 'deploy_seq bumped');
assert.ok(t.includes('hmrime_font_point: 20'), 'redeploy keeps the font size');

// ---------------------------------------------------------------- missing keys get filled, present ones kept
put(PATH, 'patch:\n  menu/page_size: 5\n');
cache = parse(get(PATH));
writeSettings(ctx, { ...cache, fontSize: 21 } as RimeSettings, false);
t = get(PATH);
assert.ok(t.includes('page_size: 5'), 'present key keeps the file value');
assert.ok(t.includes('hmrime/simplified: true'), 'our default keys are filled in when absent');
assert.ok(t.includes('hmrime_font_point: 21'));

// ---------------------------------------------------------------- first save creates every key
const P2 = '/files/rime-user/fresh.custom.yaml';
// writeSettings always targets default.custom.yaml; prove the full-write branch via a missing file
store.delete(PATH);
cache = parse('');
writeSettings(ctx, { ...DEFAULT_SETTINGS } as RimeSettings, false);
t = get(PATH);
assert.ok(t.includes('menu/page_size: 5'), 'fresh file gets defaults (page_size mirrors candidate_limit)');
assert.ok(t.includes('style/color_scheme: light'));
assert.ok(t.includes('hmrime/deploy_seq: 0'));

// ---------------------------------------------------------------- range guard
put(PATH, 'patch:\n  menu/page_size: 42\n  hmrime/simplified: false\n');
cache = parse(get(PATH));
assert.equal(cache.candidateLimit, 9, 'page_size out of 1..9 is clamped to MAX_PAGE_SIZE');
assert.equal(cache.simplified, false);

// ---------------------------------------------------------------- two page_size keys that disagree
// Real disk state can hold `menu/page_size: 7` next to `hmrime/candidate_limit: 5`. Reading is
// last-line-wins, so which one is effective depends on line order; a save must normalize both.
put(PATH, `patch:
  menu/page_size: 7
  style/color_scheme: light
  hmrime/candidate_limit: 5
`);
cache = parse(get(PATH));
assert.equal(cache.candidateLimit, 5, 'flat: the later key wins on read');
writeSettings(ctx, { ...cache } as RimeSettings, false);
t = get(PATH);
assert.ok(t.includes('menu/page_size: 5'), 'conflicting menu/page_size is rewritten');
assert.ok(t.includes('hmrime/candidate_limit: 5'), 'conflicting hmrime/candidate_limit stays 5');
assert.ok(!t.includes('page_size: 7'), 'the stale 7 is gone');

console.log('ALL SETTINGS-MERGE TESTS PASSED');
'@

Set-Content -Path $tmp -Value ($stub + "`n" + $writerBody + "`n" + $settingsBody + "`n" + $tests) -Encoding UTF8
try {
  & node '--experimental-strip-types' '--no-warnings' $tmp
  if ($LASTEXITCODE -ne 0) { throw "tests failed (exit $LASTEXITCODE)" }
} finally {
  Remove-Item -Force $tmp -ErrorAction SilentlyContinue
}