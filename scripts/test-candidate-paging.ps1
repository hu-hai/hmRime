# Offline regression test for the candidate-window buffer in RimeEngine.ets.
#
# Why: after the 2026-12-10 change the engine page is fixed at 9 (ENGINE_PAGE_SIZE) and the
# user's "candidates per page" (1-9, hmrime/candidate_limit) is a display window that slides
# inside the engine page; pageNext/pagePrev only ask the engine for a new page when the window
# hits the edge. That sliding/selection arithmetic is easy to break (seen: the window did not
# move because publish() was skipped), so we slice the real methods out of the .ets source and
# run them against a fake RimeContext.
#
# Usage: powershell -ExecutionPolicy Bypass -File scripts\test-candidate-buffer.ps1
$ErrorActionPreference = 'Stop'
chcp 65001 | Out-Null

$root = Split-Path -Parent $PSScriptRoot
$engineSrc = Join-Path $root 'entry\src\main\ets\common\RimeEngine.ets'
$tmpDir = Join-Path $root 'scripts\.tmp'
$tmp = Join-Path $tmpDir 'candidate-buffer-test.ts'
New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

$text = (Get-Content $engineSrc -Encoding UTF8) -join "`n"

$ifaceMatch = [regex]::Match($text, '(?ms)^export interface CandidatePage \{.*?^\}')
if (-not $ifaceMatch.Success) { throw 'CandidatePage interface not found' }
$iface = $ifaceMatch.Value

# limit/setCandidateLimit/view/viewOf/resetView/pageNext/pagePrev/selectFromDigit/syncBuffer/buildView
$start = $text.IndexOf('  limit(): number')
$end = $text.IndexOf('  ensureReady(', $start)
if ($start -lt 0 -or $end -lt 0) { throw 'buffer method markers not found' }
$slice = $text.Substring($start, $end - $start)
foreach ($marker in @('pageNext', 'pagePrev', 'selectFromDigit', 'buildView', 'syncBuffer')) {
  if ($slice.IndexOf($marker) -lt 0) { throw "slice missing $marker (markers moved?)" }
}

# select(): maps a global index to the engine page slot (selectFromDigit depends on it)
$selStart = $text.IndexOf('  select(index: number): boolean {')
$selEnd = $text.IndexOf('  selectFromPanel(', $selStart)
if ($selStart -lt 0 -or $selEnd -lt 0) { throw 'select() markers not found' }
$selectBody = $text.Substring($selStart, $selEnd - $selStart)

$stub = @'
import assert from 'node:assert/strict';

// ---- module-level napi stubs (the extracted code calls these bare) ----
const ENGINE_PAGE_SIZE = 9;
let PAGES = [];
let enginePage = 1;
let selected = -1;

function currentPage() { return PAGES[enginePage - 1]; }

const processKey = (code, _mask) => {
  if (code === 0xFF56) {
    if (enginePage >= PAGES.length) { return false; }
    enginePage++;
    return true;
  }
  if (code === 0xFF55) {
    if (enginePage <= 1) { return false; }
    enginePage--;
    return true;
  }
  return false;
};

const selectCandidate = (k) => {
  if (k < 0 || k >= currentPage().length) { return false; }
  selected = k;
  return true;
};

class Fake {
  ready = true;
  candidateLimit = 5;
  pageTexts = [];
  pageComments = [];
  pageBase = 0;
  windowOffset = 0;
  bufferPreedit = '';
  bufferPage = 1;
  fakePreedit = '';
  publishes = 0;

  context() {
    return {
      preedit: this.fakePreedit,
      page: enginePage,
      isLastPage: enginePage >= PAGES.length,
      candidates: currentPage().map((c) => ({ text: c.text, comment: c.comment }))
    };
  }
  publish() { this.publishes++; }
  flushCommit() { }
'@

$tests = @'

// ---- tests ----
function ninePage() {
  const out = [];
  for (let i = 1; i <= 9; i++) { out.push({ text: 'c' + i }); }
  return out;
}
function partialPage(n) {
  const out = [];
  for (let i = 0; i < n; i++) { out.push({ text: 'd' + i }); }
  return out;
}

// 1) window inside a full page: 5 of 9, no prev, has more
PAGES = [ninePage()];
enginePage = 1;
const f = new Fake();
const v1 = f.view();
assert.deepEqual(v1.candidates, ['c1', 'c2', 'c3', 'c4', 'c5']);
assert.equal(v1.firstIndex, 0);
assert.equal(v1.page, 1);
assert.equal(v1.hasPrev, false);
assert.equal(v1.hasMore, true);
assert.equal(v1.knownTotal, -1);

// 2) pageNext slides the window inside the page and publishes
const p1 = f.pageNext();
assert.deepEqual(p1.candidates, ['c6', 'c7', 'c8', 'c9']);
assert.equal(p1.firstIndex, 5);
assert.equal(p1.hasMore, false);
assert.equal(p1.knownTotal, 9);
assert.equal(p1.hasPrev, true);
assert.ok(f.publishes >= 1, 'sliding window must publish (panel would otherwise stay on the old window)');

// 3) at the end of the last page pageNext returns null (caller swallows the key)
assert.equal(f.pageNext(), null);

// 4) pagePrev slides back and publishes
const p2 = f.pagePrev();
assert.deepEqual(p2.candidates, ['c1', 'c2', 'c3', 'c4', 'c5']);
assert.equal(p2.firstIndex, 0);
assert.equal(p2.hasPrev, false);

// 5) digit selection is window-relative, mapped to a global index
selected = -1;
assert.equal(f.selectFromDigit(2), true);
assert.equal(selected, 1, 'window digit 2 on page 1 selects candidate #2');
selected = -1;
assert.equal(f.selectFromDigit(9), false, 'digit outside the window is rejected');
assert.equal(selected, -1);

// 6) multiple engine pages: page 2 with a partial last page
PAGES = [ninePage(), partialPage(4)];
enginePage = 1;
const g = new Fake();
g.view();
const g2 = g.pageNext();
assert.deepEqual(g2.candidates, ['c6', 'c7', 'c8', 'c9']);
const g3 = g.pageNext();
assert.deepEqual(g3.candidates, ['d0', 'd1', 'd2', 'd3']);
assert.equal(g3.firstIndex, 9, 'engine page 2 starts at global index 9');
assert.equal(g3.page, 2);
assert.equal(g3.hasMore, false);
assert.equal(g3.knownTotal, 13);
selected = -1;
assert.equal(g.selectFromDigit(3), true);
assert.equal(selected, 2, 'page 2 digit 3 selects the third of that page');

// 7) pagePrev from page 2 goes back to engine page 1 and recounts base
const g4 = g.pagePrev();
assert.deepEqual(g4.candidates, ['c1', 'c2', 'c3', 'c4', 'c5']);
assert.equal(g4.firstIndex, 0);
assert.equal(g4.page, 1);

// 8) limit can be the full engine page (9) -> one window, no more
PAGES = [ninePage()];
enginePage = 1;
const h = new Fake();
h.setCandidateLimit(9);
const v9 = h.view();
assert.equal(v9.candidates.length, 9);
assert.equal(v9.hasMore, false);
assert.equal(h.pageNext(), null);

// 9) a new preedit resets the window to the first page
PAGES = [ninePage(), partialPage(4)];
enginePage = 1;
const j = new Fake();
j.fakePreedit = 'ni';
j.view();
j.pageNext();
const j2 = j.view();
assert.equal(j2.firstIndex, 5);
j.fakePreedit = 'nihao';
const j3 = j.view();
assert.equal(j3.firstIndex, 0, 'new preedit starts from the first window');

console.log('ALL CANDIDATE-BUFFER TESTS PASSED');
'@

$content = $iface + "`n" + $stub + "`n" + $slice + "`n" + $selectBody + "`n" + "}`n" + $tests
Set-Content -Path $tmp -Value $content -Encoding UTF8
try {
  & node '--experimental-strip-types' '--no-warnings' $tmp
  if ($LASTEXITCODE -ne 0) { throw "tests failed (exit $LASTEXITCODE)" }
} finally {
  Remove-Item -Force $tmp -ErrorAction SilentlyContinue
}