# Offline regression test for candidate paging in RimeEngine.ets.
#
# Why: since the 2026-12-11 B plan there is no display-side window buffer anymore.
# The engine page IS the visible page (menu/page_size follows the user's
# hmrime/candidate_limit), so pageNext/pagePrev must ask the engine (page_next/page_prev)
# and selectFromDigit(n) must select slot n-1 of the CURRENT engine page. These rules are
# exactly what broke before (window slid while the engine stayed on page 1), so we slice
# the real methods out of the .ets source and run them against a fake RimeContext.
#
# Usage: powershell -ExecutionPolicy Bypass -File scripts\test-candidate-paging.ps1
$ErrorActionPreference = 'Stop'
chcp 65001 | Out-Null

$root = Split-Path -Parent $PSScriptRoot
$engineSrc = Join-Path $root 'entry\src\main\ets\common\RimeEngine.ets'
$tmpDir = Join-Path $root 'scripts\.tmp'
$tmp = Join-Path $tmpDir 'candidate-paging-test.ts'
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

$text = (Get-Content $engineSrc -Encoding UTF8) -join "`n"

$ifaceMatch = [regex]::Match($text, '(?ms)^export interface CandidatePage \{.*?^\}')
if (-not $ifaceMatch.Success) { throw 'CandidatePage interface not found' }
$iface = $ifaceMatch.Value

# limit/setCandidateLimit/view/viewOf/pageNext/pagePrev/selectFromDigit/selectAt/buildView
$start = $text.IndexOf('  limit(): number')
$end = $text.IndexOf('  ensureReady(', $start)
if ($start -lt 0 -or $end -lt 0) { throw 'paging method markers not found' }
$slice = $text.Substring($start, $end - $start)
foreach ($marker in @('pageNext', 'pagePrev', 'selectFromDigit', 'selectAt', 'buildView')) {
  if ($slice.IndexOf($marker) -lt 0) { throw "slice missing $marker (markers moved?)" }
}
# 缓冲层被删掉后不应再出现在这段代码里
foreach ($gone in @('windowOffset', 'pageTexts', 'firstIndex', 'syncBuffer', 'resetView')) {
  if ($slice.IndexOf($gone) -ge 0) { throw "stale buffer reference '$gone' came back into the paging slice" }
}

# selectFromPanel 在文件后半段（面板点击回调），单独切出来塞进 Fake，否则它永远没被测到
$panelStart = $text.IndexOf('  selectFromPanel(index: number): void {')
if ($panelStart -lt 0) { throw 'selectFromPanel not found' }
$panelEnd = $text.IndexOf("`n  }", $panelStart)
if ($panelEnd -lt 0) { throw 'selectFromPanel end not found' }
$panel = $text.Substring($panelStart, $panelEnd + 4 - $panelStart)

$stub = @'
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

// 引擎「当前页内序号」选词：native 侧 select_candidate_on_current_page 自己加 page_start。
// 这里同时记下换算后的全局序号 (panelled)，用来证明第 2 页按 1 选的是全局 10 号而不是 1 号。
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
'@

$tests = @'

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
  // paging/selection only happen inside a composition in real usage
  f.preedit = 'ni';
  if (limit !== undefined) { f.setCandidateLimit(limit); }
  return f;
}

// 1) engine page size = limit (5): no prev, page 2 exists so hasMore, page stays 0
const f = load([pageOf(5, 'c'), pageOf(4, 'd')]);
const v1 = f.view();
assert.deepEqual(v1.candidates, ['c1', 'c2', 'c3', 'c4', 'c5']);
assert.equal(v1.page, 0);
assert.equal(v1.hasPrev, false);
assert.equal(v1.hasMore, true);
assert.equal(v1.firstIndex, undefined, 'firstIndex must be gone from CandidatePage');
assert.equal(v1.knownTotal, undefined, 'knownTotal must be gone from CandidatePage');

// 2) pageNext asks the engine for the next page (0 -> 1), never slides a local window
const p2 = f.pageNext();
assert.equal(enginePage, 1, 'pageNext must move the engine page');
assert.equal(p2.page, 1);
assert.deepEqual(p2.candidates, ['d1', 'd2', 'd3', 'd4']);
assert.equal(p2.hasMore, false);
assert.equal(p2.hasPrev, true);
assert.equal(f.publishes, 1, 'pageNext must publish the new page once');
assert.equal(processKeys, 1);

// 3) at the end of the last page pageNext returns null without touching the engine
assert.equal(f.pageNext(), null);
assert.equal(enginePage, 1);
assert.equal(processKeys, 1, 'no page_down when already on the last page');

// 4) pagePrev moves the engine back
const p1 = f.pagePrev();
assert.equal(enginePage, 0);
assert.deepEqual(p1.candidates, ['c1', 'c2', 'c3', 'c4', 'c5']);
assert.equal(p1.hasPrev, false);
assert.equal(f.publishes, 2);

// 5) pagePrev on the first page is a no-op and returns null
assert.equal(f.pagePrev(), null);
assert.equal(enginePage, 0);

// 6) digit selection is engine-page-relative and bounded by the limit
selected = -1;
assert.equal(f.selectFromDigit(2), true);
assert.equal(selected, 1, 'digit 2 on the visible page selects slot 1');
selected = -1;
assert.equal(f.selectFromDigit(9), false, 'digit outside the limit is rejected');
assert.equal(selected, -1);
assert.equal(f.selectFromDigit(0), false);

// 7) on engine page 2, digit 1 selects that page's first slot (no global offset math)
enginePage = 1;
selected = -1;
assert.equal(f.selectFromDigit(1), true);
assert.equal(selected, 0, 'digit 1 on page 2 selects the first candidate of page 2');
selected = -1;
assert.equal(f.selectFromDigit(5), false, 'page 2 only has 4 candidates');

// 8) digit is rejected when there is no composition (preedit empty)
const g = load([pageOf(5, 'c')]);
g.preedit = '';
selected = -1;
assert.equal(g.selectFromDigit(1), false);
assert.equal(selected, -1);

// 9) pageNext is a no-op when not composing: the key must go back to the host
const h = load([pageOf(5, 'c')]);
h.preedit = '';
assert.equal(h.pageNext(), null);
assert.equal(processKeys, 0, 'no page_down without a composition');
assert.equal(h.publishes, 0);

// 10) limit 9 = the whole engine page, single page, nothing to page
const k = load([pageOf(9, 'c')], 9);
const v9 = k.view();
assert.equal(v9.candidates.length, 9);
assert.equal(v9.hasMore, false);
assert.deepEqual(v9.comments, new Array(9).fill(''));

// 11) limit is clamped to 1..MAX_PAGE_SIZE
const m = load([pageOf(5, 'c')], 99);
assert.equal(m.limit(), 9, 'candidate limit clamps to MAX_PAGE_SIZE');
m.setCandidateLimit(0);
assert.equal(m.limit(), 1, 'candidate limit clamps to 1');

// 12) changing the limit republishes so the panel never shows stale candidates
const q = load([pageOf(3, 'c')]);
q.setCandidateLimit(3);
assert.equal(q.publishes, 1);
assert.equal(q.limit(), 3);

// 13) last page with fewer candidates: every page shows exactly its own candidates
const n = load([pageOf(5, 'c'), pageOf(4, 'd')]);
assert.equal(n.view().candidates.length, 5);
const n2 = n.pageNext();
assert.equal(n2.page, 1);
assert.deepEqual(n2.candidates, ['d1', 'd2', 'd3', 'd4']);
assert.equal(n2.hasMore, false);
selected = -1;
assert.equal(n.selectFromDigit(4), true);
assert.equal(selected, 3, 'digit 4 on the last page selects the 4th of that page');
assert.equal(n.pageNext(), null);
const n1 = n.pagePrev();
assert.equal(n1.page, 0);
assert.deepEqual(n1.candidates, ['c1', 'c2', 'c3', 'c4', 'c5']);

// 14) transient mismatch right after a limit change (engine still compiled at 9):
//     the view truncates to the visible limit, paging waits for the redeploy (~1-3s)
const t = load([pageOf(9, 'c')]);
assert.equal(t.view().candidates.length, 5);
assert.equal(t.view().hasMore, false, 'stale engine page reports no more pages');
assert.equal(t.pageNext(), null);

// 14b) same mismatch but the stale engine page really has a next page: pageNext must NOT
//      jump a whole 9-slot engine page (that would skip candidates 6-9 of the visible page)
const stale = load([pageOf(9, 'c'), pageOf(9, 'd')], 5);
assert.equal(stale.view().candidates.length, 5);
assert.equal(stale.view().hasMore, false, 'no paging while engine page (9) > limit (5)');
assert.equal(stale.view().hasPrev, false, 'hasPrev agrees with pagePrev during the deploy window');
assert.equal(stale.pageNext(), null);
assert.equal(enginePage, 0, 'no engine page flip during the deploy window');
assert.equal(processKeys, 0);
assert.equal(stale.pagePrev(), null, 'pagePrev waits for the deploy too');
assert.equal(stale.selectFromDigit(6), false, 'digit 6 is invisible while limit is 5');
assert.equal(stale.selectFromDigit(5), true, 'digit 5 still works on the visible page');
assert.equal(selected, 4);

// 14c) once the redeploy lands (engine page = limit) paging is live again
const synced = load([pageOf(5, 'c'), pageOf(5, 'd')], 5);
assert.equal(synced.view().hasMore, true);
assert.equal(synced.pageNext().page, 1);

// 14d) stale engine already sitting on page 1: hasPrev must be false, matching pagePrev (null)
const stalePrev = load([pageOf(9, 'c'), pageOf(9, 'd'), pageOf(9, 'e')], 5);
enginePage = 1;
assert.equal(stalePrev.view().page, 1);
assert.equal(stalePrev.view().hasPrev, false, 'hasPrev false while engine page (9) > limit (5)');
assert.equal(stalePrev.pagePrev(), null, 'pagePrev waits for the deploy from page 1 too');
assert.equal(enginePage, 1, 'no engine page flip backwards during the deploy window');
enginePage = 0;

// 16) panel clicks use the same engine-page-relative slot as the digit keys
const p = load([pageOf(5, 'c'), pageOf(5, 'd')]);
selected = -1;
p.selectFromPanel(2);
assert.equal(selected, 2, 'panel click 2 selects the third candidate of the page');
selected = -1;
p.selectFromPanel(5);
assert.equal(selected, -1, 'panel click past the limit is ignored');
p.selectFromPanel(-1);
assert.equal(selected, -1);

// 15) empty engine page (fresh session): nothing to show, nothing to page
const e = load([[]]);
const ve = e.view();
assert.deepEqual(ve.candidates, []);
assert.equal(ve.hasMore, false);
assert.equal(ve.hasPrev, false);
assert.equal(e.pageNext(), null);

// 17) page-local index must be lifted to the engine's global slot by the native layer:
//     page 2 digit 1 => global 9 (0-based), i.e. the 10th candidate overall — the bug was
//     that select_candidate(0) on page 2 selected global 0 (page 1 slot 1, i.e. 你/逆).
const pageTwo = load([pageOf(5, 'c'), pageOf(5, 'd')]);
enginePage = 1;
panelled = -1;
assert.equal(pageTwo.selectFromDigit(1), true);
assert.equal(panelled, 9, 'page 2 digit 1 must map to global slot 9, not 0');
panelled = -1;
assert.equal(pageTwo.selectFromDigit(2), true);
assert.equal(panelled, 10, 'page 2 digit 2 must map to global slot 10');
enginePage = 0;

console.log('ALL CANDIDATE-PAGING TESTS PASSED');
'@

$content = $iface + "`n" + $stub + $panel + "`n" + $slice + "`n" + "}`n" + $tests
Set-Content -Path $tmp -Value $content -Encoding UTF8
try {
  & node '--experimental-strip-types' '--no-warnings' $tmp
  if ($LASTEXITCODE -ne 0) { throw "tests failed (exit $LASTEXITCODE)" }
} finally {
  Remove-Item -Force $tmp -ErrorAction SilentlyContinue
}
# 18) keyboard layers: symbol layer keeps a digit row on top, both layers are 5 rows,
#     and the extension switches layer by input pattern (数字/电话字段 -> 符号层).
$layoutSrc = (Get-Content (Join-Path $root 'entry\src\main\ets\common\KeyboardLayout.ets') -Encoding UTF8) -join "`n"
$symStart = $layoutSrc.IndexOf('export function buildSymbolRows')
$symEnd = $layoutSrc.IndexOf('export const KEY_HEIGHT_VP')
if ($symStart -lt 0 -or $symEnd -lt 0) { throw 'symbol layer markers not found' }
$symSlice = $layoutSrc.Substring($symStart, $symEnd - $symStart)
if ($symSlice.IndexOf("'1', '2', '3', '4', '5', '6', '7', '8', '9', '0'") -lt 0) {
  throw 'symbol layer must start with a digit row'
}
if (-not ($symSlice -match 'return \[r0, r1, r2, r3, r4\]')) { throw 'symbol layer must have 5 rows' }
$extSrc = (Get-Content (Join-Path $root 'entry\src\main\ets\inputmethod\InputMethodExtAbility.ets') -Encoding UTF8) -join "`n"
if ($extSrc.IndexOf('requestKeyboardLayer(!numeric)') -lt 0) {
  throw 'extension must switch keyboard layer by input pattern'
}
Write-Host 'ALL KEYBOARD LAYER TESTS PASSED'
# 19) layer push must be gated by field-type change (otherwise it overrides a manual 符 toggle),
#     and hiding the keyboard must restore the candidate panel size.
if ($extSrc.IndexOf('if (p !== this.lastPattern)') -lt 0) {
  throw 'layer push must be gated by input pattern change'
}
if ($extSrc.IndexOf('this.lastPattern = -1;') -lt 0) {
  throw 'inputStart must reset lastPattern'
}
if ($extSrc.IndexOf('if (wasKeyboard) {') -lt 0) {
  throw 'forceHidePanel must restore candidate panel size when keyboard was visible'
}
Write-Host 'ALL KEYBOARD LAYER GATING TESTS PASSED'
# 20) layer state must survive page (re)mount: the extension pushes at inputStart, before the
#     Keyboard page exists, so the bus keeps the wanted layer and replays it on register.
$busSrc = (Get-Content (Join-Path $root 'entry\src\main\ets\common\KeyboardBus.ets') -Encoding UTF8) -join "`n"
if ($busSrc.IndexOf('let wantedLetterLayer: boolean = true;') -lt 0) {
  throw 'keyboard bus must remember the wanted layer'
}
if ($busSrc.IndexOf('  h(wantedLetterLayer);') -lt 0) {
  throw 'registerKeyboardLayerHandler must replay the wanted layer'
}
if ($busSrc.IndexOf('  wantedLetterLayer = letterLayer;') -lt 0) {
  throw 'requestKeyboardLayer must store the wanted layer'
}
Write-Host 'ALL KEYBOARD LAYER REPLAY TESTS PASSED'
# 21) soft keyboard is disabled until it is redesigned: the flag must stay off until the
#     hide-residual bugs (candidate y offset, host input width) are fixed, and every entry
#     point must be guarded.
if ($layoutSrc.IndexOf('export const SOFT_KEYBOARD_ENABLED: boolean = false;') -lt 0) {
  throw 'soft keyboard must stay disabled until redesigned'
}
if ($extSrc.IndexOf('if (!SOFT_KEYBOARD_ENABLED) {') -lt 0) {
  throw 'extension entry points must be guarded by SOFT_KEYBOARD_ENABLED'
}
$statusSrc = (Get-Content (Join-Path $root 'entry\src\main\ets\inputmethod\pages\StatusBar.ets') -Encoding UTF8) -join "`n"
if ($statusSrc.IndexOf('if (SOFT_KEYBOARD_ENABLED) {') -lt 0) {
  throw 'status bar keyboard chip must be hidden while the flag is off'
}
Write-Host 'ALL SOFT KEYBOARD GATE TESTS PASSED'
# 22) 官方 Rime key_binder 语义由扩展自己实现，且 rime 侧不再重复绑定：
#     组合态 `,`/`.` 翻页走 pageNext/pagePrev（面板页号同步）；`;`/`'` 官方无绑定，保持标点上屏。
if ($extSrc.IndexOf('if ((sym === XK_COMMA || sym === XK_PERIOD) && RimeEngine.context().preedit.length > 0) {') -lt 0) {
  throw 'comma/period must page through the engine wrapper while composing'
}
if ($extSrc.IndexOf('XK_SEMICOLON') -ge 0) {
  throw 'semicolon must keep punctuator behaviour (no candidate binding in official rime)'
}
$rimeDefaults = (Get-Content (Join-Path $root 'entry\src\main\resources\rawfile\rime\default.yaml') -Encoding UTF8) -join "`n"
if ($rimeDefaults.IndexOf('paging_with_comma_period') -ge 0) {
  throw 'rime key_binder must not page on comma/period any more (single path)'
}
Write-Host 'ALL PUNCT KEYBIND TESTS PASSED'
# 23) unicodeChar 为 0 的按键（注入器、按物理键位转发的宿主）必须能用 keyCode 兜底，
#     否则 keyEvent 通道先拿到键却返回 -1、宿主那边什么都不打。
if ($extSrc.IndexOf('return this.keyCodeToSym(code);') -lt 0) {
  throw 'toKeysym must fall back to keyCodeToSym when unicodeChar is missing'
}
if ($extSrc -match "toKeysym[\s\S]{0,600}return -1;") {
  throw 'toKeysym must not return -1 before the keyCode fallback'
}
Write-Host 'ALL KEYCODE FALLBACK TESTS PASSED'
# 24) 皮肤页：左列表 + 右预览 + YAML 文本编辑（2026-12-14 改版）
$skinSrc = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/common/Skin.ets'
$previewSrc = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/pages/settings/SkinPreview.ets'
$settingsSrc = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/pages/Settings.ets'
if ($skinSrc.IndexOf('export function saveSkinText(') -lt 0) { throw 'Skin.ets: saveSkinText missing' }
if ($skinSrc.IndexOf('export function writeSkinRaw(') -lt 0) { throw 'Skin.ets: writeSkinRaw missing' }
if ($skinSrc.IndexOf('export function skinText(') -lt 0) { throw 'Skin.ets: skinText missing' }
if ($previewSrc.IndexOf('@Prop colors: SkinColors') -lt 0) { throw 'SkinPreview: colors prop missing' }
if ($previewSrc.IndexOf('colors.hilite') -lt 0) { throw 'SkinPreview: selected candidate must use hilite color' }
foreach ($needle in @('.width(fullWidth ? ''100%'' : 248)', 'SkinPreview({', 'writeSkinRaw(this.ctx', 'refreshSkinText()')) {
  if ($settingsSrc.IndexOf($needle) -lt 0) { throw "Settings.ets: missing $needle" }
}
# 反向断言：皮肤保存必须原样写盘（writeSkinRaw），出现 saveSkinText(this.ctx 说明又改回序列化
if ($settingsSrc.IndexOf('saveSkinText(this.ctx') -ge 0) { throw 'Settings.ets: skin save must write raw YAML, not saveSkinText(this.ctx' }
# 旧的内置皮肤 4 色输入框必须已经退场（改由 YAML 文本承担）
if ($settingsSrc.IndexOf('this.editBack') -ge 0) { throw 'Settings.ets: legacy color inputs still referenced' }

# 25) 皮肤页 C 档：删除 / 重命名 / 表单化编辑（2026-12-15）
foreach ($needle in @('export function deleteCustomSkin(', 'export function renameCustomSkin(', 'export function saveSkinForm(')) {
  if ($skinSrc.IndexOf($needle) -lt 0) { throw "Skin.ets: missing $needle" }
}
# 只删自己目录里的文件，内置皮肤不能被删；重命名只改 name、id 保持不变
if ($skinSrc.IndexOf('delete skin %{public}s: no own file') -lt 0) { throw 'Skin.ets: delete must refuse non-custom skins' }
# 重命名只改 label、id 不变：现实现走 reidentifySchemeText(own, id, id, name)，第 2/3 个参数都是 id → id 原样保留。
if ($skinSrc.IndexOf('reidentifySchemeText(own, id, id, name)') -lt 0) { throw 'Skin.ets: rename must only change label' }
if ($skinSrc.IndexOf('normalizeColor(c.back)') -lt 0) { throw 'Skin.ets: form save must validate colors' }
foreach ($needle in @('this.removeSkin()', 'this.finishRename()')) {
  if ($settingsSrc.IndexOf($needle) -lt 0) { throw "Settings.ets: missing $needle" }
}
# 逐项表单已整段删除（ui 2026-12-16，-256 行）：右栏只剩预览 / 浅深 / 四按钮同行 / 重命名 / YAML / 保存并应用。
foreach ($needle in @('Button(''保存并应用'')', 'private saveSkinYaml(', 'private removeSkinById(')) {
  if ($settingsSrc.IndexOf($needle) -lt 0) { throw "Settings.ets: missing $needle" }
}
if (-not ($settingsSrc -match '(?s)private saveSkinYaml\(.*?writeSkinRaw\(this\.ctx, targetId, raw\).*?this\.apply\(this\.curSkin\(id\)')) {
  throw 'Settings.ets: saveSkinYaml must write raw YAML then apply this.curSkin(id)'
}
# 反向断言：旧表单残留任何一处都说明删除没做干净
foreach ($gone in @('Text(''套用：'')', '保存表单', 'this.saveSkinForm()', 'this.fillForm(')) {
  if ($settingsSrc.IndexOf($gone) -ge 0) { throw "Settings.ets: legacy skin form still referenced: $gone" }
}
# 表单保存后必须是「刷新列表 + 应用 + 回填表单」，否则界面会停在旧值
if ($settingsSrc.IndexOf('this.apply(this.curSkin(id)') -lt 0) {
  throw 'Settings.ets: saveSkinForm must apply the saved skin'
}
# 26) 皮肤页 hover 态与定制目录入口（2026-12-15，ui 交付）
foreach ($needle in @('hoverSkinId', 'sys.color.interactive_hover', 'customDirView', 'exportCustomZip')) {
  if ($settingsSrc.IndexOf($needle) -lt 0) { throw "Settings.ets: missing $needle" }
}
$previewSrc = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/pages/settings/SkinPreview.ets'
foreach ($needle in @('hoveredIndex', '.onHover(')) {
  if ($previewSrc.IndexOf($needle) -lt 0) { throw "SkinPreview.ets: missing $needle" }
}
# 26b) 皮肤编辑区按钮行 + 定制目录卡片（2026-12-15 用户新要求，ui 交付）
# 四个动作同一行、同尺寸：导入 / 复制 / 重命名 / 删除（默认按钮样式，不自定义底色）
if ($settingsSrc.IndexOf('private removeSkinById(') -lt 0) { throw 'Settings.ets: removeSkinById missing' }
if (-not ($settingsSrc -match '(?s)private removeSkinById\(.*?AlertDialog\.show\(')) { throw 'Settings.ets: delete confirm must live in removeSkinById' }
if ($settingsSrc.IndexOf('已切回素白') -lt 0) { throw 'Settings.ets: deleting current skin must fall back to 素白' }
foreach ($btn in @("Button('导入')", "Button('复制')", "Button('重命名')", "Button('删除')")) {
  if ($settingsSrc.IndexOf($btn) -lt 0) { throw "Settings.ets: missing $btn" }
}
# 四个按钮都带 layoutWeight(1)（同宽），删除/重命名/导入/复制各接各的方法
if (-not ($settingsSrc -match '(?s)Button\(''导入''\).*?layoutWeight\(1\)')) { throw 'Settings.ets: import button must share row width' }
if (-not ($settingsSrc -match '(?s)Button\(''删除''\).*?this\.removeSkin\(\)')) { throw 'Settings.ets: delete button must call removeSkin()' }
if (-not ($settingsSrc -match '(?s)Button\(''重命名''\).*?this\.startRename\(\)')) { throw 'Settings.ets: rename button must call startRename()' }
# 列表行不再有「删」入口（用户要求去掉）
if ($settingsSrc.IndexOf("Text('删')") -ge 0) { throw 'Settings.ets: list row delete entry must be removed' }
# 定制目录卡片：路径来自 customDirView()（不硬编码 /data/storage），四个动作同行同尺寸
foreach ($needle in @('定制目录', 'private customDirView()', 'fontFamily(''monospace'')', '复制', '生成示例', '查看文件', '导入', '导出',
    '../common/CustomDir', 'customDirViewApi()', 'listCustomFilesApi()', 'ensureCustomSamplesApi()', 'exportCustomZipApi()',
    'DocumentSaveOptions', 'newFileNames', 'hmRime-custom.zip')) {
  if ($settingsSrc.IndexOf($needle) -lt 0) { throw "Settings.ets: missing custom dir card piece $needle" }
}
# 四个按钮同一行：生成示例后紧跟 查看文件/导入/导出，都带 layoutWeight(1)
if (-not ($settingsSrc -match '(?s)Button\(''生成示例''\).*?Button\(''查看文件''\).*?Button\(''导入''\).*?Button\(''导出''\)')) {
  throw 'Settings.ets: custom dir action row order/group wrong'
}
$cdRow = [regex]::Match($settingsSrc, '(?s)Button\(''生成示例''\).*?Button\(''导出''\)\s*\.fontSize[^}]*?\.layoutWeight\(1\)')
if (-not $cdRow.Success) { throw 'Settings.ets: custom dir buttons must share row width' }
if ($settingsSrc -match "= '/data/storage") { throw 'Settings.ets: must not hardcode /data/storage path' }
Write-Host 'ALL SKIN PANEL TESTS PASSED'

# 27) 方案恢复/切换的逻辑口径（2026-12-15，engine-data 修复）
$engSrc = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/common/RimeEngine.ets'
if ($engSrc.IndexOf('await this.restoreSchema(s.schema)') -lt 0) { throw 'RimeEngine: restoreSchema must be awaited' }
if ($engSrc -notmatch '(?s)private async switchSchema\(.*?attempt < 2') { throw 'RimeEngine: schema switch needs 2 retries' }
if ($engSrc -notmatch '(?s)private async switchSchema\(.*?await this\.sleep\(200\)') { throw 'RimeEngine: schema switch needs 200ms gap' }
if ($engSrc -notmatch '(?s)private deployGuardSchemas\(.*?currentSettings\(\)\.schema') { throw 'RimeEngine: deploy guard must include wanted schema' }
if ($engSrc.IndexOf('this.deployGuardSchemas(userDir)') -lt 0) { throw 'RimeEngine: deployGuardSchemas not wired' }
if ($engSrc.IndexOf('private schemaSourcePresent(') -lt 0) { throw 'RimeEngine: schemaSourcePresent missing' }
if (([regex]::Matches($engSrc, 'this\.reportSchemaSwitchFailure\(')).Count -lt 2) { throw 'RimeEngine: schema switch failure must be reported from both paths' }
if ($engSrc.IndexOf('方案「') -lt 0) { throw 'RimeEngine: failure message must be user visible' }
if ($engSrc -match 'try \{\s*fs\.accessSync\(this\.sharedDir \+') { throw 'RimeEngine: accessSync return value must not be dropped' }
if (([regex]::Matches($engSrc, '= fs\.accessSync\(')).Count -lt 2) { throw 'RimeEngine: accessSync result must be captured' }
Write-Host 'ALL SCHEMA RESTORE TESTS PASSED'
# ---------------------------------------------------------------------------
# 28) 待懒编译方案的保留口径（2026-12-15 1ab985f：别再被自愈逻辑抹回默认方案）
# 这几条等价于 git grep -c：符号被搬走、调用点被删、判据被改写法，都会在这里先炸，
# 而不是等真机「选笔画 -> 重启 -> 回全拼」再来查。
# ---------------------------------------------------------------------------
$commonSettings = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/common/Settings.ets'
$persistCount = ([regex]::Matches($engSrc, 'persistWantedSchema')).Count
if ($persistCount -ne 3) {
  throw "RimeEngine.ets: persistWantedSchema 应出现 3 次（import + 2 处调用），实际 $persistCount"
}
$pendingCount = ([regex]::Matches($commonSettings, 'pendingLazySchema')).Count
if ($pendingCount -lt 2) {
  throw "Settings.ets: pendingLazySchema 应至少 2 次（定义 + loadSettings 调用），实际 $pendingCount"
}
$seenCount = ([regex]::Matches($commonSettings, 'seenContainerKeys')).Count
if ($seenCount -lt 4) {
  throw "Settings.ets: seenContainerKeys 应至少 4 次（声明/重置/记录/判空），实际 $seenCount"
}
# 判据表达式必须还在：随包探测 + 「有没有 32B 以上产物」。任一被改写法，这里提醒同步镜像测试。
foreach ($needle in @('getRawFileContentSync(`rime/${id}.schema.yaml`)', '/build/${id}.schema.yaml', '.size >= 32')) {
  if ($commonSettings.IndexOf($needle) -lt 0) {
    throw "Settings.ets: 待懒编译判据「$needle」被改或搬走"
  }
}
# 命中 pending 时必须跳过自愈写盘，并留一条 info 日志；两者缺一，真机复现路径就回来了。
if ($commonSettings.IndexOf('restore schema %{public}s pending lazy (rawfile has it, no build artifact), heal skipped') -lt 0) {
  throw 'Settings.ets: pending 分支必须记录 heal skipped 日志并跳过 persistSettings'
}
# pending 分支与自愈分支的先后：跳过自愈（heal skipped）必须在 persistSettings 之前，
# 两者之间还得是同一个 if/else（`} else {`）。写反或被合成一个分支，这里就 FAIL。
$skipIdx = $commonSettings.IndexOf('heal skipped')
$persistIdx = $commonSettings.IndexOf('persistSettings(context, cache);')
if ($skipIdx -lt 0 -or $persistIdx -lt 0 -or $skipIdx -gt $persistIdx) {
  throw "Settings.ets: heal skipped(位置 $skipIdx) 必须早于 persistSettings(位置 $persistIdx)，pending 分支应优先于自愈"
}
if ($commonSettings.Substring($skipIdx, $persistIdx - $skipIdx).IndexOf('} else {') -lt 0) {
  throw 'Settings.ets: heal skipped 与 persistSettings 之间缺少 `} else {`（pending 与自愈可能被并进同一分支）'
}
Write-Host 'ALL PENDING LAZY SCHEMA TESTS PASSED'
# ---------------------------------------------------------------------------
# 29) 懒登记口径（2026-12-15 dd5a06c）：自然码双拼·辅码首装不进 schema_list，首次选中才登记
# 成功路径的日志只有两句（各恰好 1 次），改措辞/加第三种写法都会在这里先炸；另外把
# 「随包 default.yaml / 随包 default.custom.yaml / Settings.ets 兜底 / RimeEngine.ets 兜底」
# 四处清单都锁成 luna+double、不含 fuzhu（防漏改一处）。
# ---------------------------------------------------------------------------
$engineSrc2 = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/common/RimeEngine.ets'
$engineDataSrc = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/common/EngineData.ets'
$commonSettings2 = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/common/Settings.ets'

$lazyLogs = @(
  'lazy schema %{public}s: registered into schema_list, compiling once (build artifact missing)',
  'lazy schema %{public}s ready ms=%{public}d engine=%{public}s'
)
foreach ($log in $lazyLogs) {
  $n = ([regex]::Matches($engineSrc2, [regex]::Escape($log))).Count
  if ($n -ne 1) { throw "RimeEngine.ets: 懒登记成功日志「$log」应恰好 1 次，实际 $n（措辞被改/多次打印都会在这里炸）" }
}
# 成功路径不允许第三种措辞：这两个片段只能各出现在上面那一句里
foreach ($word in @('compiling once', 'ready ms=')) {
  $n = ([regex]::Matches($engineSrc2, [regex]::Escape($word))).Count
  if ($n -ne 1) { throw "RimeEngine.ets: 懒登记成功路径关键词「$word」应只出现 1 次，实际 $n" }
}
# 备份跳过索引产物的计数日志（77508c2 同批）：没有这行说明 guard backup 又回头拷 100MB
if ($engineDataSrc.IndexOf('guard backup skipped artifacts count=%{public}d') -lt 0) {
  throw 'EngineData.ets: 缺 guard backup skipped artifacts count= 日志（备份不再跳过索引产物？）'
}

# 四处兜底都不含 fuzhu。注意**不能**整文件 grep：这几个文件在注释里合法提到 fuzhu，
# 所以按「非注释行的 schema 列表项」与「兜底字面量」分别断言。
function Get-SchemaListIds {
  param([string]$Text)
  $ids = @()
  foreach ($raw in ($Text -split "`n")) {
    $line = $raw
    $hash = $line.IndexOf('#')
    if ($hash -ge 0) { $line = $line.Substring(0, $hash) }
    $mm = [regex]::Match($line, '^\s*-\s*\{?\s*schema\s*:\s*([A-Za-z0-9_./-]+)')
    if ($mm.Success) { $ids += $mm.Groups[1].Value }
  }
  return $ids
}
$yamlFiles = @(
  @{ Name = 'default.yaml'; Text = (Get-Content -Raw -Encoding UTF8 'entry/src/main/resources/rawfile/rime/default.yaml') },
  @{ Name = 'default.custom.yaml'; Text = (Get-Content -Raw -Encoding UTF8 'entry/src/main/resources/rawfile/rime/default.custom.yaml') }
)
foreach ($pair in $yamlFiles) {
  $ids = Get-SchemaListIds -Text $pair.Text
  if ($ids -contains 'double_pinyin_fuzhu') { throw "$($pair.Name): schema_list 含 fuzhu（首次选中才该懒登记）" }
  foreach ($need in @('luna_pinyin', 'double_pinyin')) {
    if ($ids -notcontains $need) { throw "$($pair.Name): schema_list 缺 $need" }
  }
}
# Settings.ets：默认 patch 的兜底清单
$patchFallback = "lines: ['  schema_list:', '    - schema: luna_pinyin', '    - schema: double_pinyin']"
if ($commonSettings2.IndexOf($patchFallback) -lt 0) { throw 'Settings.ets: patch 兜底清单被改（应仍为 luna+double）' }
# RimeEngine.ets：listText 兜底清单同样只含 luna+double
$engineFallback = "listText = '  schema_list:\n    - schema: luna_pinyin\n    - schema: double_pinyin';"
if ($engineSrc2.IndexOf($engineFallback) -lt 0) { throw 'RimeEngine.ets: 兜底 schema_list 被改（应仍为 luna+double）' }
# RimeEngine.ets：方案缺失时降级目标是 luna_pinyin（绝不能是 fuzhu），且日志口径还在
if (([regex]::Matches($engineSrc2, "schema: 'luna_pinyin',")).Count -ne 1) {
  throw "RimeEngine.ets: 降级兜底应恰好一处 schema: 'luna_pinyin',"
}
if ($engineSrc2.IndexOf('fallback to luna_pinyin') -lt 0) {
  throw 'RimeEngine.ets: 缺 schema missing fallback to luna_pinyin 日志'
}
# 2026-12-15 B 方案（辅码改为单独导入包，数据已落地）：源表/词库移出随包，改由 dist/hmRime-aux-fuzhu.zip 导入。
# 锁三处硬事实：①SchemeImport.BUILTIN_SCHEMAS 只剩 明月拼音+自然码双拼；②rawfile/rime 下无 fuzhu 源；
# ③MANIFEST.files 不再列 fuzhu。任一处被「顺手拷回来」这里先炸，别等真机点出点不动的方案。
$schemesSrc = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/common/SchemeImport.ets'
$builtinMatch = [regex]::Match($schemesSrc, 'export const BUILTIN_SCHEMAS: SchemaEntry\[\] = \[(.*?)\];', [System.Text.RegularExpressions.RegexOptions]::Singleline)
if (-not $builtinMatch.Success) { throw 'SchemeImport.ets: 找不到 BUILTIN_SCHEMAS 数组字面量' }
$builtinIds = @([regex]::Matches($builtinMatch.Groups[1].Value, "id:\s*'([A-Za-z0-9_]+)'") | ForEach-Object { $_.Groups[1].Value })
if ($builtinIds.Count -ne 2) { throw "SchemeImport.ets: BUILTIN_SCHEMAS 应恰 2 项（明月拼音/自然码双拼），实际 $($builtinIds -join ',')" }
foreach ($need in @('luna_pinyin', 'double_pinyin')) {
  if ($builtinIds -notcontains $need) { throw "SchemeImport.ets: BUILTIN_SCHEMAS 缺 $need" }
}
if ($builtinIds -contains 'double_pinyin_fuzhu') { throw 'SchemeImport.ets: BUILTIN_SCHEMAS 仍含 fuzhu（已移出随包，留着会列出点不动的方案）' }
$rawFuzhu = @(Get-ChildItem 'entry/src/main/resources/rawfile/rime' -Filter '*fuzhu*' -ErrorAction SilentlyContinue)
if ($rawFuzhu.Count -gt 0) { throw "rawfile/rime 仍有 fuzhu 源：$($rawFuzhu.Name -join ',')" }
# MANIFEST 只锁结构自洽，不锁数量（2026-12-18 随包新增 18 个方案后 files 会继续变）：
# ① files 每项在 rawfile/rime 下真实存在；② 反向：dir 下所有 .yaml/.lua/.txt 都被 files 登记；
# ③ dataVersion = 'd' + dataHash 前 12 位，且 dataHash 为 64 位小写十六进制。
$rimeDir = Join-Path $root 'entry\src\main\resources\rawfile\rime'
$man = Get-Content -Raw -Encoding UTF8 (Join-Path $rimeDir 'MANIFEST.json') | ConvertFrom-Json
$manFiles = @($man.files)
if ($manFiles.Count -eq 0) { throw 'MANIFEST.files 为空（随包数据没登记，装包后会缺方案/词库）' }
if (@($manFiles | Where-Object { $_ -match 'fuzhu' }).Count -gt 0) { throw 'MANIFEST.files 仍列 fuzhu（生成器把删掉的文件又拷回来了）' }
$manMissing = @($manFiles | Where-Object { -not (Test-Path -LiteralPath (Join-Path $rimeDir ($_ -replace '/', '\'))) })
if ($manMissing.Count -gt 0) { throw "MANIFEST.files 列了 rawfile/rime 下不存在的文件：$($manMissing -join ', ')" }
$diskRime = @(Get-ChildItem -LiteralPath $rimeDir -Recurse -File |
  Where-Object { $_.Extension -eq '.yaml' -or $_.Extension -eq '.lua' -or $_.Extension -eq '.txt' } |
  ForEach-Object { $_.FullName.Substring($rimeDir.Length + 1) -replace '\\', '/' })
$manUnlisted = @($diskRime | Where-Object { $manFiles -notcontains $_ })
if ($manUnlisted.Count -gt 0) { throw "rawfile/rime 下有文件未登记进 MANIFEST.files（装包后会被漏掉）：$($manUnlisted -join ', ')" }
if ($man.dataHash -notmatch '^[0-9a-f]{64}$') { throw "MANIFEST.dataHash 应为 64 位小写十六进制，实际：$($man.dataHash)" }
$expectVer = 'd' + $man.dataHash.Substring(0, 12)
if ($man.dataVersion -ne $expectVer) { throw "MANIFEST.dataVersion 应为 d+dataHash 前 12 位（$expectVer），实际 $($man.dataVersion)" }
Write-Host 'ALL LAZY FUZHU REGISTRATION TESTS PASSED'
# ---------------------------------------------------------------------------
# 30) 默认成对皮肤口径（2026-12-15 882ff9d）：鸿蒙墨韵·浅是默认方案，深色方案只作配对
# 锁三处：weasel.json 的两个方案 + 配对行；Skin.ets 的 DEFAULT_SKIN_ID / pairedDarkIdOf
# 入口（各恰好 1 处，措辞锁定）；随包 default.custom.yaml 两行方案与 Settings 默认值一致。
# 不锁皮肤列表顺序与 UI 文案——那是真机 smoke 的活（default-skin 用例看 dumpLayout 文本）。
# ---------------------------------------------------------------------------
$skinSrcP = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/common/Skin.ets'

$defaultSkinId = 'harmony_ink_light'
$n = ([regex]::Matches($skinSrcP, [regex]::Escape("export const DEFAULT_SKIN_ID: string = '$defaultSkinId';"))).Count
if ($n -ne 1) { throw "Skin.ets: 「export const DEFAULT_SKIN_ID: string = '$defaultSkinId';」应恰好 1 次，实际 $n" }
$n = ([regex]::Matches($skinSrcP, [regex]::Escape('export function pairedDarkIdOf(id: string): string'))).Count
if ($n -ne 1) { throw "Skin.ets: pairedDarkIdOf 导出签名应恰好 1 次，实际 $n（措辞/签名被改）" }
# 配对表里必须注册「默认皮肤 -> 深色方案」，否则设置页写盘会把 harmony_ink_light 单独存成无配对
$pairReg = "skinDarkIds.set(DEFAULT_SKIN_ID, 'harmony_ink_dark');"
if ($skinSrcP.IndexOf($pairReg) -lt 0) { throw "Skin.ets: 缺默认皮肤深色配对注册「$pairReg」" }

# weasel.json：两个方案都在；配对写在 patch 级两行，条目内部只有 dark 布尔
$weaselP = Get-Content -Raw -Encoding UTF8 'entry/src/main/resources/rawfile/skin/weasel.json' | ConvertFrom-Json
if ($weaselP.patch.'style/color_scheme' -ne $defaultSkinId) { throw "weasel.json: style/color_scheme 应为 $defaultSkinId" }
if ($weaselP.patch.'style/color_scheme_dark' -ne 'harmony_ink_dark') { throw 'weasel.json: style/color_scheme_dark 应为 harmony_ink_dark' }
$skinLight = $weaselP.patch.preset_color_schemes.harmony_ink_light
$skinDark = $weaselP.patch.preset_color_schemes.harmony_ink_dark
if ($null -eq $skinLight -or $null -eq $skinDark) { throw 'weasel.json: 缺 harmony_ink_light / harmony_ink_dark 方案条目' }
if ($skinLight.dark -ne $false) { throw 'weasel.json: harmony_ink_light 不能标 dark（浅色方案被标成暗色会导致对比度翻转）' }
if ($skinDark.dark -ne $true) { throw 'weasel.json: harmony_ink_dark 必须 dark:true（否则系统切暗色时不会自动换）' }
if ($skinLight.name -notmatch '鸿蒙墨韵·浅') { throw "weasel.json: 浅色方案名被改：$($skinLight.name)" }
if ($skinDark.name -notmatch '鸿蒙墨韵·深') { throw "weasel.json: 深色方案名被改：$($skinDark.name)" }

# Settings.ets 默认值必须引用常量而不是再写一遍字面量（否则两处漂移没有编译器拦）
$settingsCommon3 = Get-Content -Raw -Encoding UTF8 'entry/src/main/ets/common/Settings.ets'
if ($settingsCommon3.IndexOf('skin: DEFAULT_SKIN_ID,') -lt 0) { throw 'Settings.ets: DEFAULT_SETTINGS.skin 应引用 DEFAULT_SKIN_ID' }

# 随包 default.custom.yaml 两行方案与默认值一致
$customP = Get-Content -Raw -Encoding UTF8 'entry/src/main/resources/rawfile/rime/default.custom.yaml'
if ($customP.IndexOf("  style/color_scheme: $defaultSkinId") -lt 0) { throw "default.custom.yaml: 缺「style/color_scheme: $defaultSkinId」" }
if ($customP.IndexOf('  style/color_scheme_dark: harmony_ink_dark') -lt 0) { throw 'default.custom.yaml: 缺「style/color_scheme_dark: harmony_ink_dark」' }
Write-Host 'ALL DEFAULT SKIN TESTS PASSED'