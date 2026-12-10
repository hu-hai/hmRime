# Offline self-test for RimeConfigWriter.ets: extract the pure text logic and run
# assertions against an in-memory fs stub. No device / no ArkTS runtime needed.
# Usage: powershell -ExecutionPolicy Bypass -File scripts\test-config-writer.ps1
$ErrorActionPreference = 'Stop'
chcp 65001 | Out-Null

$root = Split-Path -Parent $PSScriptRoot
$src = Join-Path $root 'entry\src\main\ets\common\RimeConfigWriter.ets'
$tmpDir = Join-Path $root 'scripts\.tmp'
$tmp = Join-Path $tmpDir 'config-writer-test.ts'
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

$lines = Get-Content $src -Encoding UTF8
$body = ($lines | Where-Object { $_ -notmatch '^import\s' }) -join "`n"

$stub = @'
import assert from 'node:assert/strict';
const store = new Map<string, string>();
const fs: any = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  readTextSync(p: string) { if (!store.has(p)) { throw new Error('ENOENT ' + p); } return store.get(p); },
  accessSync(p: string) { if (!store.has(p)) { throw new Error('ENOENT ' + p); } return true; },
  mkdirSync() {},
  statSync(p: string) { if (!store.has(p)) { throw new Error('ENOENT ' + p); } return {}; },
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
function countPatch(s: string): number { return (s.match(/^patch:\s*$/gm) || []).length; }
'@

$tests = @'
// case 1: wiki-style patch file (comments, quoted keys, same-indent list)
const P1 = '/u/default.custom.yaml';
const WIKI = `# user header, keep me
patch:
  schema_list:
  - {schema: double_pinyin}
  - {schema: luna_pinyin}
  "menu/page_size": 5  # candidate count
  style/color_scheme: "solarized_dark"
  # inline comment stays
  speller/algebra:
    - derive/^([zcs])h/$1/
`;
put(P1, WIKI);
assert.equal(patchKeysAt(P1, [{ key: 'menu/page_size', lines: ['  menu/page_size: 9'] }]), true);
let t = get(P1);
assert.equal(countPatch(t), 1, 'exactly one patch: line');
assert.ok(t.includes('# user header, keep me'), 'head comment kept');
assert.ok(t.includes('# inline comment stays'), 'inline comment kept');
assert.ok(t.includes('menu/page_size: 9'), 'value updated');
assert.ok(t.includes('"solarized_dark"'), 'untouched key kept');
assert.ok(t.includes('{schema: luna_pinyin}'), 'list items kept, not treated as blocks');
assert.ok(t.includes('derive/^([zcs])h/$1/'), 'nested list kept');
const keys1 = readPatchBlocks(P1).map((b) => b.key);
assert.deepEqual(keys1, ['schema_list', 'menu/page_size', 'style/color_scheme', 'speller/algebra']);

// case 2: writing the same key twice is idempotent
patchKeysAt(P1, [{ key: 'menu/page_size', lines: ['  menu/page_size: 9'] }]);
assert.equal(get(P1), t, 'second write is a no-op');

// case 3: file without patch: -> append patch:, keep top-level keys, add header
const P2 = '/u/legacy.custom.yaml';
put(P2, 'schema_list:\n  - schema: luna_pinyin\nmenu/page_size: 5\n');
patchKeysAt(P2, [{ key: 'menu/page_size', lines: ['  menu/page_size: 7'] }], ['# hmRime', '# edit this file']);
t = get(P2);
assert.equal(countPatch(t), 1);
assert.ok(t.startsWith('# hmRime'), 'header written on first create');
assert.ok(t.includes('schema_list:\n  - schema: luna_pinyin'), 'original top-level keys kept');
assert.ok(t.includes('menu/page_size: 7'));

// case 4: UTF-8 BOM at file start
const P3 = '/u/bom.custom.yaml';
put(P3, '\uFEFFpatch:\n  menu/page_size: 5\n');
patchKeysAt(P3, [{ key: 'style/hmrime_dark_mode', lines: ['  style/hmrime_dark_mode: auto'] }]);
t = get(P3);
assert.equal(countPatch(t), 1, 'BOM must not create a second patch: line');
assert.ok(t.includes('style/hmrime_dark_mode: auto'));

// case 5: mergeBlocks - over wins on same key, extra keys appended
const base = readPatchBlocks(P1);
const over = [{ key: 'menu/page_size', lines: ['  menu/page_size: 11'] }, { key: 'hmrime/fuzzy', lines: ['  hmrime/fuzzy: true'] }];
const merged = mergeBlocks(base, over);
assert.equal(merged.length, 5);
assert.ok(merged.some((b) => b.key === 'menu/page_size' && b.lines[0].includes('11')));
assert.ok(merged.some((b) => b.key === 'hmrime/fuzzy'));

// case 6: stripComment / unquote
assert.equal(stripComment('a: 1  # note').trim(), 'a: 1');
assert.equal(stripComment('name: "a#b"  # x').trim(), 'name: "a#b"');
assert.equal(unquote('"menu/page_size"'), 'menu/page_size');
assert.equal(unquote("'0x2B2B2B'"), '0x2B2B2B');

// case 7: top-level keys after the patch block go to the tail, still one patch:
const P4 = '/u/tail.custom.yaml';
put(P4, 'patch:\n  menu/page_size: 5\n\nsome_other_top: 1\n');
patchKeysAt(P4, [{ key: 'menu/page_size', lines: ['  menu/page_size: 6'] }]);
t = get(P4);
assert.equal(countPatch(t), 1);
assert.ok(t.includes('some_other_top: 1'), 'tail kept');

console.log('ALL CONFIG-WRITER TESTS PASSED');
'@

Set-Content -Path $tmp -Value ($stub + "`n" + $body + "`n" + $tests) -Encoding UTF8
try {
  & node '--experimental-strip-types' '--no-warnings' $tmp
  if ($LASTEXITCODE -ne 0) { throw "tests failed (exit $LASTEXITCODE)" }
} finally {
  Remove-Item -Force $tmp -ErrorAction SilentlyContinue
}