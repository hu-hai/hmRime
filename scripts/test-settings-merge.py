#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# Offline regression test for the settings merge-write path (HarmonyOS/python port of
# test-settings-merge.ps1). Slices Settings.ets + RimeConfigWriter.ets.
# Usage: python3 scripts/test-settings-merge.py
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _ts_harness import read, run_ts  # noqa: E402

STUB = r"""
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
// Settings.ets references the skin default constant from Skin.ets (not sliced here).
const DEFAULT_SKIN_ID = 'harmony_ink_light';
// Skin helpers used by writeSettings; colours are not asserted in this test.
function skinPayload(id: string): string[] { return ['', '']; }
function pairedDarkIdOf(id: string): string { return ''; }
// Shared-sandbox resolver (SharedRoot.ets) is not sliced here: fall back to the private root.
function sharedHome(): string { return ''; }
function sharedReadHome(): string { return ''; }
function put(p: string, text: string) { store.set(p, text); }
function get(p: string): string { return store.get(p) as string; }
"""

TESTS = r"""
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
cache = parse(get(PATH));
assert.equal(cache.candidateLimit, 5);

const reloaded: RimeSettings = parse(get(PATH));
writeSettings(ctx, { ...reloaded, fontSize: 20 } as RimeSettings, false);
let t = get(PATH);
assert.ok(t.includes('page_size: 5'), 'imported page_size must survive an unrelated edit');
assert.ok(!t.includes('page_size: 9'), 'stale page value must not be written back');
assert.ok(t.includes('hmrime_font_point: 20'), 'the edit itself is written');
assert.ok(t.includes('apathy_demo'), 'imported color scheme stays in the file');

writeSettings(ctx, { ...parse(t), candidateLimit: 6 } as RimeSettings, false);
t = get(PATH);
assert.ok(t.includes('page_size: 6'), 'a genuine value change is written');
assert.ok(t.includes('hmrime_font_point: 20'), 'untouched keys stay as they are');
writeSettings(ctx, { ...parse(t), candidateLimit: 5 } as RimeSettings, false);
t = get(PATH);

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
store.delete(PATH);
cache = parse('');
writeSettings(ctx, { ...DEFAULT_SETTINGS } as RimeSettings, false);
t = get(PATH);
assert.ok(t.includes('menu/page_size: 5'), 'fresh file gets defaults (page_size mirrors candidate_limit)');
assert.ok(t.includes('style/color_scheme: harmony_ink_light'));
assert.ok(t.includes('hmrime/deploy_seq: 0'));

// ---------------------------------------------------------------- range guard
put(PATH, 'patch:\n  menu/page_size: 42\n  hmrime/simplified: false\n');
cache = parse(get(PATH));
assert.equal(cache.candidateLimit, 9, 'page_size out of 1..9 is clamped to MAX_PAGE_SIZE');
assert.equal(cache.simplified, false);

// ---------------------------------------------------------------- two page_size keys that disagree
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
"""


def strip_imports(text):
    return re.sub(r'(?ms)^import\b.*?;', '', text)


def main():
    writer = strip_imports(read('entry/src/main/ets/common/RimeConfigWriter.ets'))
    # Settings.ets uses the hmrime/input/* KEY_* constants from HmrimeConfig.ets.
    hmrime = strip_imports(read('entry/src/main/ets/common/HmrimeConfig.ets'))
    hmrime = re.sub(r'(?m)^const DOMAIN = .*$', '', hmrime)
    hmrime = re.sub(r'(?m)^const TAG = .*$', '', hmrime)
    settings = strip_imports(read('entry/src/main/ets/common/Settings.ets'))
    settings = re.sub(r'(?m)^const DOMAIN = .*$', '', settings)
    settings = re.sub(r'(?m)^const TAG = .*$', '', settings)
    settings = re.sub(
        r'(?ms)^function sharedDefaultCustomPath\(context: common\.Context\): string \{.*?\r?\n\}\r?\n',
        '', settings)
    run_ts('settings-merge-test.ts',
           STUB + '\n' + writer + '\n' + hmrime + '\n' + settings + '\n' + TESTS,
           'ALL SETTINGS-MERGE TESTS PASSED')


if __name__ == '__main__':
    main()
