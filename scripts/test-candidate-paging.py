#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
HarmonyOS-side port of scripts/test-candidate-paging.ps1.

Why: the old regression gate is PowerShell (Windows only). This port runs on the
HarmonyOS PC / any host with python3 + node (node needs --experimental-strip-types,
v22+). It keeps the core behavioural test (slice the real paging methods out of
RimeEngine.ets and exercise them against a fake RimeContext with node) and the
active static invariants, and adds the 2026-12-25 schema-registry invariants.

Usage:  python3 scripts/test-candidate-paging.py
Exit:   0 = all PASS, 1 = failures printed.
"""
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FAILS = []


def read(rel):
    with open(os.path.join(ROOT, rel), encoding='utf-8') as f:
        return f.read()


def check(cond, msg):
    if not cond:
        FAILS.append(msg)


def has(text, needle, msg):
    check(needle in text, msg)


def hasnot(text, needle, msg):
    check(needle not in text, msg)


def section(name):
    print('--- ' + name)


def func_body(text, name):
    """Return a top-level `function name(...) {...}` body (ends at first `\\n}`)."""
    start = text.find('function ' + name + '(')
    if start < 0:
        return ''
    end = text.find('\n}', start)
    return text[start:end + 2] if end >= 0 else text[start:]


# ---------------------------------------------------------------- core paging test (node)
def run_node_paging():
    section('candidate paging (node, sliced from RimeEngine.ets)')
    engine = read('entry/src/main/ets/common/RimeEngine.ets')

    m = re.search(r'(?ms)^export interface CandidatePage \{.*?^\}', engine)
    if not m:
        FAILS.append('CandidatePage interface not found')
        return
    iface = m.group(0)

    start = engine.find('  limit(): number')
    end = engine.find('  ensureReady(', start)
    if start < 0 or end < 0:
        FAILS.append('paging method markers not found')
        return
    body = engine[start:end]
    for marker in ('pageNext', 'pagePrev', 'selectFromDigit', 'selectAt', 'buildView'):
        if marker not in body:
            FAILS.append('paging slice missing ' + marker)
    for gone in ('windowOffset', 'pageTexts', 'firstIndex', 'syncBuffer', 'resetView'):
        if gone in body:
            FAILS.append("stale buffer reference '%s' came back" % gone)

    ps = engine.find('  selectFromPanel(index: number): void {')
    if ps < 0:
        FAILS.append('selectFromPanel not found')
        return
    pe = engine.find('\n  }', ps)
    if pe < 0:
        FAILS.append('selectFromPanel end not found')
        return
    panel = engine[ps:pe + 4]

    stub = STUB
    tests = TESTS
    content = iface + '\n' + stub + panel + '\n' + body + '\n}\n' + tests

    tmpdir = os.path.join(ROOT, 'scripts', '.tmp')
    os.makedirs(tmpdir, exist_ok=True)
    tmp = os.path.join(tmpdir, 'candidate-paging-test.ts')
    with open(tmp, 'w', encoding='utf-8') as f:
        f.write(content)
    try:
        r = subprocess.run(
            ['node', '--experimental-strip-types', '--no-warnings', tmp],
            cwd=ROOT, capture_output=True, text=True)
        out = (r.stdout or '') + (r.stderr or '')
        if r.returncode != 0 or 'ALL CANDIDATE-PAGING TESTS PASSED' not in out:
            FAILS.append('node paging test failed (exit %d):\n%s' % (r.returncode, out.strip()[:2000]))
        else:
            print(out.strip().splitlines()[-1])
    finally:
        try:
            os.remove(tmp)
        except OSError:
            pass


# ---------------------------------------------------------------- static invariants
def run_static():
    engine = read('entry/src/main/ets/common/RimeEngine.ets')
    ext = read('entry/src/main/ets/inputmethod/InputMethodExtAbility.ets')
    layout = read('entry/src/main/ets/common/KeyboardLayout.ets')
    bus = read('entry/src/main/ets/common/KeyboardBus.ets')
    status = read('entry/src/main/ets/inputmethod/pages/StatusBar.ets')
    skin = read('entry/src/main/ets/common/Skin.ets')
    settings = read('entry/src/main/ets/pages/Settings.ets')
    schemes = read('entry/src/main/ets/common/SchemeImport.ets')
    registry = read('entry/src/main/ets/common/SchemaRegistry.ets')

    section('paging guards (2026-12-25: Ctrl+` menu can page)')
    has(engine, '(cur.preedit.length === 0 && cur.candidates.length === 0)', 'pageNext/pagePrev must allow candidates without preedit')
    has(ext, '(sym === XK_COMMA || sym === XK_PERIOD) && RimeEngine.context().candidates.length > 0',
        'comma/period paging must be gated by candidates, not preedit')
    hasnot(ext, 'XK_SEMICOLON', 'semicolon must keep punctuator behaviour')
    hasnot(read('entry/src/main/resources/rawfile/rime/default.yaml'), 'paging_with_comma_period',
            'rime key_binder must not page on comma/period')

    section('schema registry / consistency (2026-12-25)')
    has(registry, 'export function reconcileSchemas(', 'SchemaRegistry: reconcileSchemas missing')
    has(registry, 'export function currentEffectiveSchema(', 'SchemaRegistry: currentEffectiveSchema missing')
    has(registry, 'function rawfileSchemaText(', 'SchemaRegistry: rawfileSchemaText missing')
    has(registry, 'previously_selected_schema', 'SchemaRegistry must read user.yaml previously_selected_schema')
    has(schemes, 'function schemaRecords(', 'SchemeImport: schemaRecords helper missing')
    has(schemes, 'export function allSchemaEntries(', 'SchemeImport: allSchemaEntries missing')
    has(schemes, 'export function scanSchemas(', 'SchemeImport: scanSchemas missing')
    has(settings, 'allSchemaEntries(this.ctx)', 'settings page must use allSchemaEntries')
    has(engine, 'setActiveSchema(', 'RimeEngine must set registry active on switch')
    has(engine, 'private async applySavedModes', 'RimeEngine: applySavedModes missing')

    section('candidate preedit / host preview')
    has(ext, 'private previewOk: boolean = false;', 'host preview must stay disabled (panel-only preedit)')

    section('keyboard layers')
    sym_start = layout.find('export function buildSymbolRows')
    sym_end = layout.find('export const KEY_HEIGHT_VP')
    check(sym_start >= 0 and sym_end >= 0, 'symbol layer markers not found')
    if sym_start >= 0 and sym_end >= 0:
        sym = layout[sym_start:sym_end]
        has(sym, "'1', '2', '3', '4', '5', '6', '7', '8', '9', '0'", 'symbol layer must start with a digit row')
        has(sym, 'return [r0, r1, r2, r3, r4]', 'symbol layer must have 5 rows')
    has(ext, 'requestKeyboardLayer(!numeric)', 'extension must switch keyboard layer by input pattern')
    has(ext, 'if (p !== this.lastPattern)', 'layer push must be gated by input pattern change')
    has(ext, 'this.lastPattern = -1;', 'inputStart must reset lastPattern')
    has(ext, 'if (wasKeyboard) {', 'forceHidePanel must restore candidate panel size')
    has(bus, 'let wantedLetterLayer: boolean = true;', 'keyboard bus must remember wanted layer')
    has(bus, '  h(wantedLetterLayer);', 'registerKeyboardLayerHandler must replay wanted layer')
    has(bus, '  wantedLetterLayer = letterLayer;', 'requestKeyboardLayer must store wanted layer')

    section('soft keyboard gate')
    has(layout, 'export const SOFT_KEYBOARD_ENABLED: boolean = false;', 'soft keyboard must stay disabled')
    has(ext, 'if (!SOFT_KEYBOARD_ENABLED) {', 'extension entry points must be guarded')
    has(status, 'if (SOFT_KEYBOARD_ENABLED) {', 'status bar keyboard chip must be gated')

    section('keycode fallback')
    has(ext, 'return this.keyCodeToSym(code);', 'toKeysym must fall back to keyCodeToSym')

    section('schema restore / switch')
    has(engine, 'await this.restoreSchema(s.schema)', 'restoreSchema must be awaited')
    check(re.search(r'(?s)private async switchSchema\(.*?attempt < 2', engine) is not None, 'schema switch needs 2 retries')
    check(re.search(r'(?s)private async switchSchema\(.*?await this\.sleep\(200\)', engine) is not None, 'schema switch needs 200ms gap')
    check(re.search(r'(?s)private deployGuardSchemas\(.*?currentSettings\(\)\.schema', engine) is not None, 'deploy guard must include wanted schema')
    has(engine, 'this.deployGuardSchemas(userDir)', 'deployGuardSchemas not wired')
    has(engine, 'private schemaSourcePresent(', 'schemaSourcePresent missing')
    check(len(re.findall(r'this\.reportSchemaSwitchFailure\(', engine)) >= 2, 'schema switch failure must be reported from both paths')
    has(engine, '方案「', 'failure message must be user visible')

    section('skin panel')
    has(skin, 'export function saveSkinText(', 'Skin.ets: saveSkinText missing')
    has(skin, 'export function writeSkinRaw(', 'Skin.ets: writeSkinRaw missing')
    has(skin, 'export function skinText(', 'Skin.ets: skinText missing')
    has(skin, 'export const DEFAULT_SKIN_ID: string = \'harmony_ink_light\';', 'Skin.ets: DEFAULT_SKIN_ID missing')
    has(settings, 'writeSkinRaw(this.ctx', 'Settings.ets: skin save must write raw YAML')
    hasnot(settings, 'saveSkinText(this.ctx', 'Settings.ets: skin save must not re-serialize')

    section('builtin / fuzhu packaging')
    bm = re.search(r'export const BUILTIN_SCHEMAS: SchemaEntry\[\] = \[(.*?)\];', schemes, re.S)
    check(bm is not None, 'BUILTIN_SCHEMAS array not found')
    if bm:
        ids = re.findall(r"id:\s*'([A-Za-z0-9_]+)'", bm.group(1))
        check(len(ids) == 2, 'BUILTIN_SCHEMAS should have 2 items, got %s' % ','.join(ids))
        for need in ('luna_pinyin', 'double_pinyin'):
            check(need in ids, 'BUILTIN_SCHEMAS missing ' + need)
        check('double_pinyin_fuzhu' not in ids, 'BUILTIN_SCHEMAS must not contain fuzhu')
    raw_dir = os.path.join(ROOT, 'entry/src/main/resources/rawfile/rime')
    fuzhu = [n for n in os.listdir(raw_dir) if 'fuzhu' in n]
    check(len(fuzhu) == 0, 'rawfile/rime still has fuzhu files: %s' % ','.join(fuzhu))

    section('MANIFEST consistency')
    import json
    man = json.loads(read('entry/src/main/resources/rawfile/rime/MANIFEST.json'))
    files = man.get('files', [])
    check(len(files) > 0, 'MANIFEST.files empty')
    check(not any('fuzhu' in f for f in files), 'MANIFEST.files still lists fuzhu')
    missing = [f for f in files if not os.path.exists(os.path.join(raw_dir, f))]
    check(not missing, 'MANIFEST.files lists missing files: %s' % ','.join(missing))
    disk = []
    for dirpath, _, names in os.walk(raw_dir):
        for n in names:
            if n.endswith('.yaml') or n.endswith('.lua') or n.endswith('.txt'):
                rel = os.path.relpath(os.path.join(dirpath, n), raw_dir).replace('\\', '/')
                disk.append(rel)
    unlisted = [f for f in disk if f not in files]
    check(not unlisted, 'rawfile/rime has files not in MANIFEST.files: %s' % ','.join(unlisted))
    dh = man.get('dataHash', '')
    check(re.fullmatch(r'[0-9a-f]{64}', dh) is not None, 'MANIFEST.dataHash must be 64 lowercase hex')
    if re.fullmatch(r'[0-9a-f]{64}', dh):
        expect = 'd' + dh[:12]
        check(man.get('dataVersion') == expect, 'MANIFEST.dataVersion should be %s, got %s' % (expect, man.get('dataVersion')))


# ---------------------------------------------------------------- 1.1 typing-experience pack
def run_experience_11():
    section('1.1 typing experience pack')
    common_settings = read('entry/src/main/ets/common/Settings.ets')
    schemes = read('entry/src/main/ets/common/SchemeImport.ets')
    symbols_user = read('entry/src/main/ets/common/SymbolsUser.ets')
    raw_dir = os.path.join(ROOT, 'entry/src/main/resources/rawfile/rime')

    ids_m = re.search(r'export const FUZZY_GROUP_IDS: string\[\] = \[(.*?)\];', common_settings)
    check(ids_m is not None, 'Settings.ets: FUZZY_GROUP_IDS not found')
    settings_ids = re.findall(r"'([a-z]+)'", ids_m.group(1)) if ids_m else []
    check(len(settings_ids) == 9, 'FUZZY_GROUP_IDS should have 9 ids, got %d' % len(settings_ids))

    rules_m = re.search(r'const FUZZY_GROUP_RULES:\s*FuzzyGroupRule\[\] = \[(.*?)\];', schemes, re.S)
    check(rules_m is not None, 'SchemeImport.ets: FUZZY_GROUP_RULES not found')
    rule_ids = re.findall(r"id:\s*'([a-z]+)'", rules_m.group(1)) if rules_m else []
    check(len(rule_ids) == 9, 'FUZZY_GROUP_RULES should have 9 ids, got %d' % len(rule_ids))
    check(set(settings_ids) == set(rule_ids),
          'FUZZY_GROUP_IDS %s != FUZZY_GROUP_RULES %s' % (settings_ids, rule_ids))
    check(len(set(settings_ids)) == 9, 'FUZZY_GROUP_IDS has duplicate ids')

    fb = re.search(r"FUZZY_BEGIN\s*=\s*'([^']*)'", schemes)
    fe = re.search(r"FUZZY_END\s*=\s*'([^']*)'", schemes)
    qb = re.search(r"QUICK_BEGIN\s*=\s*'([^']*)'", schemes)
    qe = re.search(r"QUICK_END\s*=\s*'([^']*)'", schemes)
    check(all(x is not None for x in (fb, fe, qb, qe)), 'fuzzy/quick injection markers not found')
    if all(x is not None for x in (fb, fe, qb, qe)):
        check(fb.group(1) != qb.group(1), 'fuzzy and quick BEGIN markers must differ')
        check(fe.group(1) != qe.group(1), 'fuzzy and quick END markers must differ')
        check('hmrime fuzzy' in fb.group(1), 'FUZZY_BEGIN must carry hmrime fuzzy tag')
        check('hmrime quick' in qb.group(1), 'QUICK_BEGIN must carry hmrime quick tag')
    check(func_body(schemes, 'stripFuzzyBlock') != '', 'SchemeImport.ets: stripFuzzyBlock missing')
    check(func_body(schemes, 'stripQuickBlock') != '', 'SchemeImport.ets: stripQuickBlock missing')

    quick_path = os.path.join(raw_dir, 'lua', 'quick.lua')
    check(os.path.exists(quick_path), 'lua/quick.lua missing')
    if os.path.exists(quick_path):
        quick_text = read('entry/src/main/resources/rawfile/rime/lua/quick.lua')
        check('return translator' in quick_text, 'quick.lua must return translator')
    import json
    man = json.loads(read('entry/src/main/resources/rawfile/rime/MANIFEST.json'))
    files = man.get('files', [])
    check('lua/quick.lua' in files, 'MANIFEST.files must include lua/quick.lua')
    dh = man.get('dataHash', '')
    if re.fullmatch(r'[0-9a-f]{64}', dh):
        check(man.get('dataVersion') == 'd' + dh[:12],
              'MANIFEST.dataVersion should be d+hash[:12], got %s' % man.get('dataVersion'))

    for name, val in (('MAX_RECENT', 30), ('MAX_CUSTOM_CATEGORIES', 20), ('MAX_CUSTOM_ITEMS', 100)):
        mm = re.search(r'export const %s\s*=\s*(\d+)' % name, symbols_user)
        check(mm is not None and int(mm.group(1)) == val,
              'SymbolsUser.ets: %s should be %d, got %s' % (name, val, mm.group(1) if mm else 'missing'))
    wd = re.search(r'(?:const|export const)\s+WRITE_DELAY_MS\s*=\s*(\d+)', symbols_user)
    check(wd is not None and int(wd.group(1)) >= 500,
          'SymbolsUser.ets: write delay must be >=500, got %s' % (wd.group(1) if wd else 'missing'))

    fields_body = func_body(common_settings, 'hmrimeFieldsOf')
    for key in ('KEY_FUZZY_GROUPS', 'KEY_QUICK_INPUT', 'KEY_SHOW_STATUS_BAR'):
        has(fields_body, key, 'hmrimeFieldsOf must emit ' + key)
    apply_body = func_body(common_settings, 'applyHmrimeEntries')
    has(apply_body, 'applySettingValue', 'applyHmrimeEntries must dispatch keys via applySettingValue')
    setter_body = func_body(common_settings, 'applySettingValue')
    for key in ('KEY_FUZZY_GROUPS', 'KEY_QUICK_INPUT', 'KEY_SHOW_STATUS_BAR'):
        has(setter_body, key, 'applySettingValue must parse ' + key)


# ---------------------------------------------------------------- dict import enhancement
def run_dict_import():
    section('词库导入 (2026-12-30)')
    schemes = read('entry/src/main/ets/common/SchemeImport.ets')
    dict_apply = read('entry/src/main/ets/common/DictApply.ets')
    settings = read('entry/src/main/ets/pages/Settings.ets')

    # 1. ImportReport / parseDictText / dicts.push
    has(schemes, 'dicts: ImportedDict[];', 'SchemeImport: ImportReport must declare dicts: ImportedDict[]')
    has(schemes, 'export function parseDictText(', 'SchemeImport: parseDictText missing')
    has(schemes, 'report.dicts.push(', 'SchemeImport: report.dicts.push missing')

    # 2. pureDict excludes auto-deploy
    has(schemes, 'const pureDict: boolean', 'SchemeImport: pureDict variable missing')
    check(re.search(r'const needDeploy[^\n]*!pureDict', schemes) is not None,
          'SchemeImport: needDeploy must include !pureDict (pure dict import must not deploy)')

    # 3. DictApply exported APIs + constants + paired markers
    apis = ('listImportedDicts', 'currentDictApply', 'applyImportedDict',
            'restoreSchemaDict', 'dictStatusLabel')
    for api in apis:
        has(dict_apply, 'export function %s(' % api, 'DictApply: export %s missing' % api)
    check(len(re.findall(r'export function \w+\(', dict_apply)) == 5,
          'DictApply should export exactly 5 APIs, got %d' % len(re.findall(r'export function \w+\(', dict_apply)))
    has(dict_apply, "MERGED_PREFIX = 'hmrime_merged_'", 'DictApply: MERGED_PREFIX must be hmrime_merged_')
    has(dict_apply, "META_FILE = 'hmrime-dict-apply.json'", 'DictApply: META_FILE must be hmrime-dict-apply.json')
    check(dict_apply.count('hmrime dict (auto)') >= 2, 'DictApply: paired hmrime dict (auto) markers missing')

    # 4. wrapper dict header
    merged = func_body(dict_apply, 'buildMergedDict')
    has(merged, 'name: ${MERGED_PREFIX}${schemaId}', 'DictApply: wrapper name must be ${MERGED_PREFIX}${schemaId}')
    has(merged, 'import_tables:', 'DictApply: wrapper must declare import_tables')
    has(merged, 'use_preset_vocabulary: true', 'DictApply: wrapper must set use_preset_vocabulary: true')

    # 5. restore does all three things
    restore = func_body(dict_apply, 'restoreSchemaDict')
    has(restore, 'stripDictBlock(', 'DictApply: restoreSchemaDict must strip dict block')
    has(restore, 'unlinkSync(', 'DictApply: restoreSchemaDict must delete wrapper dict')
    has(restore, 'writeMeta(context, nextMeta)', 'DictApply: restoreSchemaDict must delete metadata entry')

    # 6. Settings wiring
    has(settings, "name === 'wordbank'", "Settings: wordbank page registration missing")
    has(settings, "label: '基础词库'", 'Settings: 基础词库 entry missing')
    has(settings, 'applyImportedDict(', 'Settings: applyImportedDict call missing')
    has(settings, 'restoreSchemaDict(', 'Settings: restoreSchemaDict call missing')

    # 7. user dict safety
    has(dict_apply, 'function hasUserDictKey(', 'DictApply: hasUserDictKey missing')
    apply_body = func_body(dict_apply, 'applyImportedDict')
    has(apply_body, 'hasUserDictKey(stripped)', 'DictApply: applyImportedDict must detect user dict key')
    has(apply_body, "return fail('当前方案已有自定义词库", 'DictApply: applyImportedDict must fail when user dict detected')


# ---------------------------------------------------------------- embedded TS (verbatim from .ps1)
STUB = r"""
import assert from 'node:assert/strict';

// ---- napi / hilog stubs (the extracted code calls these bare) ----
const MAX_PAGE_SIZE = 9;
const hilog = { info: () => {}, warn: () => {}, error: () => {}, debug: () => {} };

let enginePages = [];
let enginePage = 0;
let selected = -1;
let processKeys = 0;
let panelled = -1;

function cur() { return enginePages[enginePage] ?? []; }

const processKey = (code, _mask) => {
  processKeys++;
  if (code === 0xFF56) {
    if (enginePage >= enginePages.length - 1) { return false; }
    enginePage++;
    return true;
  }
  if (code === 0xFF55) {
    if (enginePage <= 0) { return false; }
    enginePage--;
    return true;
  }
  return false;
};

const PAGE = 9;

const selectCandidateOnCurrentPage = (k) => {
  if (k < 0 || k >= cur().length) { return false; }
  selected = k;
  panelled = enginePage * PAGE + k;
  return true;
};

class Fake {
  ready = true;
  candidateLimit = 5;
  publishes = 0;
  preedit = '';
  lastErrorText = '';

  context() {
    return {
      preedit: this.preedit,
      page: enginePage,
      isLastPage: enginePage >= enginePages.length - 1,
      candidates: cur().map((c) => ({ text: c.text, comment: c.comment }))
    };
  }
  publish() { this.publishes++; }
  flushCommit() { }
"""

TESTS = r"""

function pageOf(n, prefix) {
  const out = [];
  for (let i = 1; i <= n; i++) { out.push({ text: prefix + i }); }
  return out;
}

function load(pages, limit) {
  enginePages = pages;
  enginePage = 0;
  selected = -1;
  processKeys = 0;
  const f = new Fake();
  f.preedit = 'ni';
  if (limit !== undefined) { f.setCandidateLimit(limit); }
  return f;
}

const f = load([pageOf(5, 'c'), pageOf(4, 'd')]);
const v1 = f.view();
assert.deepEqual(v1.candidates, ['c1', 'c2', 'c3', 'c4', 'c5']);
assert.equal(v1.page, 0);
assert.equal(v1.hasPrev, false);
assert.equal(v1.hasMore, true);

const p2 = f.pageNext();
assert.equal(enginePage, 1, 'pageNext must move the engine page');
assert.equal(p2.page, 1);
assert.deepEqual(p2.candidates, ['d1', 'd2', 'd3', 'd4']);
assert.equal(p2.hasMore, false);
assert.equal(p2.hasPrev, true);
assert.equal(f.publishes, 1, 'pageNext must publish the new page once');
assert.equal(processKeys, 1);

assert.equal(f.pageNext(), null);
assert.equal(enginePage, 1);

const p1 = f.pagePrev();
assert.equal(enginePage, 0);
assert.deepEqual(p1.candidates, ['c1', 'c2', 'c3', 'c4', 'c5']);
assert.equal(f.publishes, 2);

assert.equal(f.pagePrev(), null);
assert.equal(enginePage, 0);

selected = -1;
assert.equal(f.selectFromDigit(2), true);
assert.equal(selected, 1);
selected = -1;
assert.equal(f.selectFromDigit(9), false);
assert.equal(f.selectFromDigit(0), false);

enginePage = 1;
selected = -1;
assert.equal(f.selectFromDigit(1), true);
assert.equal(selected, 0);
selected = -1;
assert.equal(f.selectFromDigit(5), false);

const g = load([pageOf(5, 'c')]);
g.preedit = '';
selected = -1;
assert.equal(g.selectFromDigit(1), false);

const h = load([pageOf(5, 'c')]);
h.preedit = '';
assert.equal(h.pageNext(), null);
assert.equal(processKeys, 0);

const k = load([pageOf(9, 'c')], 9);
const v9 = k.view();
assert.equal(v9.candidates.length, 9);
assert.equal(v9.hasMore, false);

const m = load([pageOf(5, 'c')], 99);
assert.equal(m.limit(), 9);
m.setCandidateLimit(0);
assert.equal(m.limit(), 1);

const q = load([pageOf(3, 'c')]);
q.setCandidateLimit(3);
assert.equal(q.publishes, 1);

const n = load([pageOf(5, 'c'), pageOf(4, 'd')]);
const n2 = n.pageNext();
assert.deepEqual(n2.candidates, ['d1', 'd2', 'd3', 'd4']);
selected = -1;
assert.equal(n.selectFromDigit(4), true);
assert.equal(selected, 3);

const stale = load([pageOf(9, 'c'), pageOf(9, 'd')], 5);
assert.equal(stale.view().candidates.length, 5);
assert.equal(stale.pageNext(), null);
assert.equal(enginePage, 0);
assert.equal(stale.pagePrev(), null);
assert.equal(stale.selectFromDigit(6), false);
assert.equal(stale.selectFromDigit(5), true);

const synced = load([pageOf(5, 'c'), pageOf(5, 'd')], 5);
assert.equal(synced.pageNext().page, 1);

const p = load([pageOf(5, 'c'), pageOf(5, 'd')]);
selected = -1;
p.selectFromPanel(2);
assert.equal(selected, 2);
selected = -1;
p.selectFromPanel(5);
assert.equal(selected, -1);

const pageTwo = load([pageOf(5, 'c'), pageOf(5, 'd')]);
enginePage = 1;
panelled = -1;
assert.equal(pageTwo.selectFromDigit(1), true);
assert.equal(panelled, 9);

console.log('ALL CANDIDATE-PAGING TESTS PASSED');
"""


def builder_body(text, name):
    """Return a `@Builder name(...) {...}` block, ending at the next @Builder."""
    marker = '@Builder ' + name + '('
    start = text.find(marker)
    if start < 0:
        return ''
    nxt = text.find('\n  @Builder ', start + len(marker))
    return text[start:nxt] if nxt >= 0 else text[start:]


# ---------------------------------------------------------------- settings P0 rename
def run_settings_p0():
    section('设置页 P0 重命名 (2026-12-31)')
    settings = read('entry/src/main/ets/pages/Settings.ets')

    cat_plan = builder_body(settings, 'catPlan')
    for lbl in ('输入方案', '用户词', '基础词库', '自定义短语'):
        has(cat_plan, "label: '%s'" % lbl, 'Settings P0: catPlan missing label ' + lbl)

    cat_input = builder_body(settings, 'catInput')
    check(cat_input.count("label: '辅助码'") == 1,
          'Settings P0: catInput must have exactly one 辅助码 link, got %d'
          % cat_input.count("label: '辅助码'"))
    hasnot(cat_input, "label: '辅助码筛选'", 'Settings P0: catInput must not keep 辅助码筛选 row')
    hasnot(cat_input, "label: '辅助码表'", 'Settings P0: catInput must not keep 辅助码表 row')

    cat_data = builder_body(settings, 'catData')
    has(cat_data, "label: '高级配置'", 'Settings P0: catData missing 高级配置 link')
    hasnot(cat_data, '导出整库目录', 'Settings P0: catData must not keep 导出整库目录 block')
    hasnot(cat_data, '定制目录', 'Settings P0: catData must not keep 定制目录 block')

    page_map = builder_body(settings, 'pageMap')
    check(re.search(r"name === 'help'", page_map) is not None,
          "Settings P0: pageMap missing name === 'help'")
    hasnot(page_map, "name === 'guide'", "Settings P0: pageMap must not keep name === 'guide'")

    side_nav = builder_body(settings, 'sideNav')
    has(side_nav, '橙子输入法', 'Settings P0: sideNav missing 橙子输入法 brand')
    has(side_nav, '输入设置', 'Settings P0: sideNav missing 输入设置 group')
    has(side_nav, '系统', 'Settings P0: sideNav missing 系统 group')

    cat_about = builder_body(settings, 'catAbout')
    has(cat_about, 'app_icon_opaque', 'Settings P0: catAbout missing app_icon_opaque')
    has(cat_about, 'openGuide(', 'Settings P0: catAbout missing help entry')
    has(settings, "openSub('help')", "Settings P0: help entry must open 'help' subpage")


def main():
    run_node_paging()
    run_static()
    run_experience_11()
    run_dict_import()
    run_settings_p0()
    if FAILS:
        print('\nFAILED:')
        for f in FAILS:
            print('  - ' + f)
        sys.exit(1)
    print('\nALL HARMONY CANDIDATE-PAGING TESTS PASSED')


if __name__ == '__main__':
    main()
