# device-smoke.ps1 - one-command device smoke test for hmRime IME.
#
# What it does:
#   1. (optional) install the signed hap, select org.hmrime.ime
#   2. launch the carrier app of a case, tap the target editor
#   3. inject a key/tap sequence through `uitest uiInput`
#   4. pull ONLY filtered hilog lines and decide PASS/FAIL against expect/reject patterns
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\device-smoke.ps1 -Case settings-enter
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\device-smoke.ps1 -List
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\device-smoke.ps1 -Case mail-enter -SkipInstall
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\device-smoke.ps1 -Calibrate      # dump layout of top window
#
# Cases live in scripts\device-smoke.cases.json (see -List). Adding a carrier = editing JSON only.

param(
    [string]$Case = '',
    [string]$Serial = '172.28.117.52:37579',
    [string]$Hap = 'entry\build\default\outputs\default\entry-default-signed.hap',
    [switch]$SkipInstall,
    [switch]$List,
    [switch]$Calibrate,
    [switch]$KeepLog
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root
$casesPath = Join-Path $PSScriptRoot 'device-smoke.cases.json'

# ---- hdc resolution -----------------------------------------------------------------
function Resolve-Hdc {
    if ($env:HDC -and (Test-Path $env:HDC)) { return $env:HDC }
    $candidates = @(
        'D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe',
        'C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
    )
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    $cmd = Get-Command hdc -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw 'hdc not found. Set $env:HDC to the hdc.exe path.'
}
$hdc = Resolve-Hdc

function Invoke-Hdc {
    param([string]$Cmd, [switch]$Quiet)
    $out = & $hdc -t $Serial shell $Cmd 2>&1
    if (-not $Quiet) { return $out }
    return $null
}

function Connect-Device {
    $targets = (& $hdc list targets 2>&1) -join "`n"
    if ($targets -notmatch [regex]::Escape($Serial)) {
        Write-Host "[smoke] connecting $Serial"
        & $hdc tconn $Serial 2>&1 | Out-Null
        Start-Sleep -Seconds 2
        $targets = (& $hdc list targets 2>&1) -join "`n"
    }
    if ($targets -notmatch [regex]::Escape($Serial)) { throw "device $Serial not reachable (hdc list targets: $targets)" }
    $name = (Invoke-Hdc 'param get const.product.model' | Select-Object -First 1)
    Write-Host "[smoke] device: $Serial  model=$name"
}

# ---- cases --------------------------------------------------------------------------
function Get-Cases {
    if (-not (Test-Path $casesPath)) { throw "cases file missing: $casesPath" }
    return (Get-Content $casesPath -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Show-Cases($cases) {
    Write-Host ''
    Write-Host ('{0,-28} {1,-30} {2}' -f 'CASE', 'CARRIER', 'DESC')
    foreach ($c in $cases) {
        Write-Host ('{0,-28} {1,-30} {2}' -f $c.name, ($c.bundle + ' ' + $c.ability), $c.desc)
    }
    Write-Host ''
}

# ---- steps --------------------------------------------------------------------------
# ---- layout-driven taps（不依赖窗口绝对坐标）------------------------------------------
# 背景：设置页改版、以及窗口被窗口管理器挪动（2026-12-15 11:28 实测同尺寸窗口整体右移 439px、
# 下移 166px），都会让写死的 tap:x,y 全部失准（A3 那轮 4 次假 FAIL 就是这么来的）。
# 这里改成 dumpLayout：按 type/text 找节点，点其中心；节点本身不可点就点包住它的最小可点祖先。
# 语法：tapNode:文字            -> text 精确等于「文字」（找不到再退子串）
#       tapNode:Type=           -> 只按 type（TextArea / BackButton / Select / Option ...）
#       tapNode:Option=明月拼音 -> type + text 双匹配
#       tapNodeOwn:Web=          -> 只按 type，点节点自身中心（不做可点祖先替换）
$script:layoutNodes = $null
function Get-LayoutNodes {
    param([switch]$Force)
    if (-not $Force -and $script:layoutNodes) { return $script:layoutNodes }
    $json = Join-Path $Root '.tmp\smoke-layout-live.json'
    Invoke-Hdc 'uitest dumpLayout -p /data/local/tmp/smoke-layout.json' | Out-Null
    & $hdc -t $Serial file recv /data/local/tmp/smoke-layout.json $json 2>&1 | Out-Null
    if (-not (Test-Path $json)) { throw 'dumpLayout failed: file not received' }
    $root = Get-Content $json -Raw -Encoding UTF8 | ConvertFrom-Json
    $flat = New-Object System.Collections.ArrayList
    $stack = New-Object System.Collections.Stack
    $stack.Push($root)
    while ($stack.Count -gt 0) {
        $n = $stack.Pop()
        if ($null -eq $n) { continue }
        $a = $n.attributes
        if ($a) {
            $m = [regex]::Match([string]$a.bounds, '\[(\d+),(\d+)\]\[(\d+),(\d+)\]')
            if ($m.Success) {
                $x1 = [int]$m.Groups[1].Value; $y1 = [int]$m.Groups[2].Value
                $x2 = [int]$m.Groups[3].Value; $y2 = [int]$m.Groups[4].Value
                [void]$flat.Add([pscustomobject]@{
                    type = [string]$a.type; text = [string]$a.text
                    clickable = ([string]$a.clickable -eq 'true')
                    x1 = $x1; y1 = $y1; x2 = $x2; y2 = $y2
                    area = [int64](($x2 - $x1) * ($y2 - $y1))
                })
            }
        }
        if ($n.children) { foreach ($c in $n.children) { $stack.Push($c) } }
    }
    $script:layoutNodes = @($flat)
    return $script:layoutNodes
}

# ---- layout text assertions（dumpLayout 文本断言，用于「选中态画在谁身上」这类问题）------
# 用例写法：
#   "layoutExpect": [{ "text": "皮肤列表" }, { "text": "鸿蒙墨韵·浅", "mark": "✓" }]
#   "layoutReject": [{ "text": "素白", "mark": "✓" }]
# text：dumpLayout 里必须出现（先精确匹配，再子串）；带 mark 时该标记必须与 text **同一行**
# 且在其右侧——「默认皮肤是否被选中」只有看 ✓ 落在哪一行才判得出来，光看文本出现过会假 PASS。
function Resolve-LayoutNode {
    param($Nodes, [string]$Text)
    $hit = @($Nodes | Where-Object { $_.text -eq $Text -and $_.x2 -gt $_.x1 })
    if ($hit.Count -eq 0) { $hit = @($Nodes | Where-Object { $_.text.Contains($Text) -and $_.x2 -gt $_.x1 }) }
    return $hit
}
function Get-NodesByText {
    param($Nodes, [string]$Text)
    return @($Nodes | Where-Object { $_.text -eq $Text -and $_.x2 -gt $_.x1 })
}
# 同一行判定：纵向中心距 <= max(8, 较矮节点高度的一半)。字号/行高不同也能判，但不会跨行误判。
function Test-SameRow {
    param($A, $B)
    $ay = ($A.y1 + $A.y2) / 2
    $by = ($B.y1 + $B.y2) / 2
    $h = [Math]::Min($A.y2 - $A.y1, $B.y2 - $B.y1)
    $tol = [Math]::Max(8, $h / 2)
    return ([Math]::Abs($ay - $by) -le $tol)
}

function Tap-Node {
    param([string]$Query, [switch]$Own)
    $typeQ = ''
    $textQ = $Query
    $eq = $Query.IndexOf('=')
    if ($eq -ge 0) { $typeQ = $Query.Substring(0, $eq); $textQ = $Query.Substring($eq + 1) }
    $nodes = @()
    $cand = @()
    # 最多重试 5 次（每次 600ms）：刚切页/刚启动时 dump 到的是没画完的窗口。
    # 2026-12-15 20:07 真机：nav 切到方案页后 dump，nodes=486 里还没有「自定义短语」那一行，
    # 一次判空就把正常页面当成缺节点，用例直接抛错——跟「窗口几何会变」同类，都是拿一次采样当结论。
    for ($try = 0; $try -lt 5; $try++) {
        $nodes = Get-LayoutNodes -Force
        $cand = @($nodes | Where-Object {
            ($typeQ -eq '' -or $_.type -eq $typeQ) -and ($textQ -ne '') -and $_.text -eq $textQ -and $_.x2 -gt $_.x1
        })
        if ($cand.Count -eq 0 -and $textQ -ne '') {
            $cand = @($nodes | Where-Object {
                ($typeQ -eq '' -or $_.type -eq $typeQ) -and $_.text.Contains($textQ) -and $_.x2 -gt $_.x1
            })
        }
        if ($cand.Count -eq 0 -and $typeQ -ne '') {
            $cand = @($nodes | Where-Object { $_.type -eq $typeQ -and $_.x2 -gt $_.x1 })
        }
        if ($cand.Count -gt 0) { break }
        Start-Sleep -Milliseconds 600
    }
    if ($cand.Count -eq 0) { throw "tapNode: no node matched '$Query' (nodes=$($nodes.Count), 5 tries)" }
    $target = $cand[0]
    $cx = [int](($target.x1 + $target.x2) / 2)
    $cy = [int](($target.y1 + $target.y2) / 2)
    if (-not $Own -and -not $target.clickable) {
        $wrap = @($nodes | Where-Object {
            $_.clickable -and $_.x1 -le $cx -and $_.x2 -ge $cx -and $_.y1 -le $cy -and $_.y2 -ge $cy
        } | Sort-Object area)
        if ($wrap.Count -gt 0) {
            $target = $wrap[0]
            $cx = [int](($target.x1 + $target.x2) / 2)
            $cy = [int](($target.y1 + $target.y2) / 2)
        }
    }
    $desc = ($target.text -replace "`r?`n", ' ')
    if ($desc.Length -gt 24) { $desc = $desc.Substring(0, 24) + '...' }
    $label = if ($Own) { 'tapNodeOwn' } else { 'tapNode' }
    Write-Host ("[smoke] {0} '{1}' -> {2},{3} ({4} '{5}')" -f $label, $Query, $cx, $cy, $target.type, $desc)
    Invoke-Hdc "uitest uiInput click $cx $cy" | Out-Null
    $script:layoutNodes = $null
}
# nav：先回顶层页（侧栏可见），再点侧栏项。不依赖「App 上次停在哪一页」——
# aa start 会恢复上次页面（2026-12-15 19:50 真机：上次停在皮肤页，第一段就点进了皮肤 YAML 编辑框）。
# 找得到侧栏文字就直接点；找不到先按 BackButton 弹子页（最多 4 层），还找不到就等页面画完再重试。
# 为什么必须重试（2026-12-15 20:03 真机）：冷启动 aa start 后 800ms dump 拿到的是没画完的窗口，
# 一次 dump 就判 not found 等于把「还没画完」当成「没有」——用例连第一步都跑不完，还容易误判成产品 bug。
# 总预算 8 次尝试 ≈ 6 秒。
function Navigate-To {
    param([string]$Label)
    $pops = 0
    for ($i = 0; $i -lt 8; $i++) {
        $nodes = Get-LayoutNodes -Force
        $hit = @($nodes | Where-Object { $_.text -eq $Label -and $_.x2 -gt $_.x1 })
        if ($hit.Count -gt 0) {
            Tap-Node $Label
            Start-Sleep -Milliseconds 700
            return
        }
        $back = @($nodes | Where-Object { $_.type -eq 'BackButton' -and $_.x2 -gt $_.x1 })
        if ($back.Count -gt 0 -and $pops -lt 4) {
            Tap-Node 'BackButton='
            $pops++
            Start-Sleep -Milliseconds 800
            continue
        }
        Start-Sleep -Milliseconds 700
    }
    throw "nav: '$Label' not found after 8 tries (sidebar hidden, no BackButton to pop, page still loading?)"
}
# step syntax: "nav:方案与词库" | "tap:1500,430" | "tapNode:自定义短语" | "tapNode:TextArea=" | "tapNode:Option=明月拼音" | "tapNodeOwn:Web=" | "key:2017" | "wait:400" | "text:hello" | "launch" | "back"
function Invoke-Step {
    param([string]$Step)
    $parts = $Step.Split(':', 2)
    $kind = $parts[0]
    $arg = if ($parts.Length -gt 1) { $parts[1] } else { '' }
    switch ($kind) {
        'tapNode' {
            Tap-Node $arg
        }
        'tapNodeOwn' {
            # 点语义节点自身中心，不做「最小可点祖先」替换：Web 编辑区这类节点 clickable=false，
            # 但点它中心就是把光标点进正文，换成祖先中心会点偏甚至点空。
            Tap-Node $arg -Own
        }
        'tap' {
            $xy = $arg.Split(',')
            Invoke-Hdc "uitest uiInput click $($xy[0]) $($xy[1])" | Out-Null
        }
        'key' {
            Invoke-Hdc "uitest uiInput keyEvent $arg" | Out-Null
        }
        'text' {
            Invoke-Hdc "uitest uiInput inputText $arg" | Out-Null
        }
        'wait' {
            Start-Sleep -Milliseconds ([int]$arg)
        }
        'back' {
            Invoke-Hdc "uitest uiInput keyEvent 2072" | Out-Null
        }
        'shell' {
            # 任意 shell 命令：跨应用切前台、force-stop 之类脚本表达不了的步骤
            Invoke-Hdc $arg | Out-Null
        }
        'nav' {
            Navigate-To $arg
        }
        'launch' {
            throw 'launch step must be handled by caller'
        }
        default { throw "unknown step: $Step" }
    }
}

# ---- log ----------------------------------------------------------------------------
function Get-FilteredLog {
    param([string[]]$Patterns, [int]$Tail = 400)
    # hilog -x dumps the whole buffer; filter on device side already, then keep a small tail.
    # 用 -F（固定串）而不是 -E：expect 里带括号（如 `(engine now double_pinyin)`），
    # 交给 -E 会被当成正则分组，真实日志行反而被 grep 掉，用例假失败。
    $alts = @($Patterns | Where-Object { $_ })
    if ($alts.Count -eq 0) { $alts = @('Ext:') }
    $grepArgs = ($alts | ForEach-Object { "-e '" + ($_ -replace "'", "'\''") + "'" }) -join ' '
    $cmd = "hilog -x | grep -a -F $grepArgs | tail -n $Tail"
    $out = Invoke-Hdc $cmd
    return @($out | Where-Object { $_ -ne '' })
}

# ---- run ----------------------------------------------------------------------------
Connect-Device

if ($Calibrate) {
    $dst = Join-Path $Root '.tmp\smoke-layout.txt'
    Invoke-Hdc "uitest dumpLayout -p /data/local/tmp/smoke-layout.json" | Out-Null
    & $hdc -t $Serial file recv /data/local/tmp/smoke-layout.json $dst 2>&1 | Select-Object -Last 1
    Write-Host "[smoke] layout saved: $dst"
    exit 0
}

$cases = Get-Cases
if ($List -or -not $Case) { Show-Cases $cases; if (-not $Case) { Write-Host 'pass -Case <name> to run one'; }; exit 0 }

$one = $cases | Where-Object { $_.name -eq $Case }
if (-not $one) { throw "case not found: $Case (use -List)" }

# ---- 可选：设备状态不满足时 SKIP 而不是 FAIL --------------------------------------
# 只对声明了 skipIfDeviceFiles 的用例生效：文件存在说明该方案早就编译过，
# 「首装懒登记」这条路径根本不会被走到，此时 FAIL 只会误导。
$skipReason = ''
foreach ($f in @($one.skipIfDeviceFiles)) {
    if (-not $f) { continue }
    $hit = @(Invoke-Hdc "ls $f")
    $joined = $hit -join ' '
    if ($joined -and $joined -notmatch 'No such file|not found|Permission denied') {
        $skipReason = "设备上已有 $f（该方案早编译过，懒编译路径不会触发）"
        break
    }
}
if ($skipReason -ne '') {
    Write-Host ('=== {0} : SKIP ===' -f $one.name)
    Write-Host " - $skipReason"
    Write-Host '[smoke] 需清 App 数据（不要 bm uninstall，会连用户词/设置一起删）后重跑才能验证首装懒登记'
    exit 0
}

if (-not $SkipInstall) {
    if (-not (Test-Path $Hap)) { throw "hap not found: $Hap (build first)" }
    Write-Host "[smoke] installing $Hap"
    & $hdc -t $Serial file send $Hap /data/local/tmp/smoke.hap 2>&1 | Select-Object -Last 1 | Out-Null
    # 绝不 uninstall：它会连 App 数据目录一起删（设置、用户词、导入方案全丢，2026-12-14 踩过）。
    # bm install -p 是覆盖安装，签名一致即可原地替换。
    # 偶发空输出（设备忙/上一轮安装未收尾）→ 重试 3 次，别把它当用例失败。
    $inst = ''
    for ($i = 0; $i -lt 3; $i++) {
        $inst = (Invoke-Hdc 'bm install -p /data/local/tmp/smoke.hap') -join ' '
        if ($inst -match 'success') { break }
        Start-Sleep -Seconds 2
    }
    if ($inst -notmatch 'success') { throw "install failed: $inst" }
    Invoke-Hdc 'ime -s org.hmrime.ime' -Quiet
    Start-Sleep -Seconds 2
    $sel = (Invoke-Hdc 'ime -g') -join ' '
    if ($sel -notmatch 'org.hmrime.ime') { throw "ime not selected: $sel" }
    Write-Host '[smoke] installed and selected'
}

Invoke-Hdc 'hilog -r' -Quiet
if ($one.bundle) {
    Invoke-Hdc "aa force-stop $($one.bundle)" -Quiet
    $launch = "aa start -b $($one.bundle)"
    if ($one.ability) { $launch += " -a $($one.ability)" }
    Write-Host "[smoke] launch $launch"
    Invoke-Hdc $launch | Out-Null
    Start-Sleep -Milliseconds 1500
}

foreach ($step in $one.steps) {
    if ($step -eq 'launch') { continue }
    Invoke-Step $step
    Start-Sleep -Milliseconds 120
}

Start-Sleep -Milliseconds 800
$patterns = @($one.expect) + @($one.reject) + @($one.fetchPatterns)
$lines = Get-FilteredLog -Patterns $patterns
# Get-FilteredLog 只命中 1 行时，PowerShell 会把单元素数组 unroll 成 String，
# 后面 $lines[$i] 就变成取字符、.Contains 直接炸（2026-12-15 20:08 真机踩过：expectOrder 报
# "Method invocation failed because [System.Char] does not contain a method named 'Contains'"）。
# 这里统一成 string[]，并打印命中行数，省得再靠猜。
if ($lines -is [string]) { $lines = @($lines -split "`n" | Where-Object { $_ -ne '' }) } else { $lines = @($lines) }
Write-Host ('[smoke] filtered log lines={0}' -f $lines.Count)
$text = ($lines -join "`n")
# 只信本 App 的日志：hilog -x 里混着 foundation 等系统进程的行（如 `C01340/foundation/Ext: [ABCM584]empty`），
# reject 词一旦是 empty/fail 这种常见词就会被系统噪音误命中（2026-12-15 14:52 default-skin 假 FAIL 就是这么来的）。
# 所以 reject 只在含 `HmRime` 的行上判；expect 仍看全量（只做「出现过」的宽松断言）。
$hmLines = @($lines | Where-Object { $_ -match 'HmRime' })
$hmText = ($hmLines -join "`n")

$fails = @()
foreach ($p in @($one.expect)) {
    # @($null) 的 Count 是 1：没写 expect 的用例会在这里空转一条 label 为空的「missing:」，
    # 同理 reject 会打出 `unexpected: ` 空 label（2026-12-15 踩过），必须先滤空。
    if ($null -eq $p -or ([string]$p).Trim() -eq '') { continue }
    if ($text -notmatch [regex]::Escape([string]$p)) { $fails += "missing: $p" }
}
foreach ($p in @($one.reject)) {
    if ($null -eq $p -or ([string]$p).Trim() -eq '') { continue }
    if ($hmText -match [regex]::Escape([string]$p)) {
        # 失败项必须带命中行原文（≤3 行），只打一个模式串无法判断是系统噪音还是真回归。
        $hitLines = @($hmLines | Where-Object { $_ -match [regex]::Escape([string]$p) } | Select-Object -First 3 |
            ForEach-Object { ($_.Trim() -replace '\s+', ' ') })
        $detail = $hitLines -join ' || '
        if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) + '...' }
        $fails += "unexpected: $p <= $detail"
    }
}

# ---- 时序断言（通用）：then 行必须出现在 afterAny 任一行**之后** ---------------------
# 用例写法：expectOrder: [{ "afterAny": ["switch schema to double_pinyin => true (engine now double_pinyin)"],
#                          "then": "state preedit=\"bf\" cands=5" }]
# 为什么用 state 行：候选明细 publish 行的级别会随日志开关漂移；state 行是 Panel 的 info 级固定输出
# （`state preedit="bf" cands=5 hl=0 page=0 last=0`），既能判「有候选」也能判「是 bf 这一手」。
# 可证伪性来自顺序：只断言「出现过」的话，前面热身打字那批 state 行会把切换/恢复失败兜住。
foreach ($rule in @($one.expectOrder)) {
    if ($null -eq $rule) { continue }
    $thenLit = [string]$rule.then
    if ($thenLit.Trim() -eq '') { continue }
    $afterList = @(@(@($rule.afterAny) + @($rule.after)) | Where-Object { $_ -and ([string]$_).Trim() -ne '' } | ForEach-Object { [string]$_ })
    if ($afterList.Count -eq 0) { continue }
    $afterIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if (@($afterList | Where-Object { $lines[$i].Contains($_) }).Count -gt 0) { $afterIdx = $i }
    }
    if ($afterIdx -lt 0) {
        $fails += "order: 未出现前置行（$($afterList -join ' | ')）"
        continue
    }
    $thenIdx = -1
    for ($i = $afterIdx + 1; $i -lt $lines.Count; $i++) {
        if ($lines[$i].Contains($thenLit)) { $thenIdx = $i; break }
    }
    if ($thenIdx -lt 0) {
        $fails += "order: 前置行之后没有「$thenLit」"
    } else {
        Write-Host ('[smoke] order OK: 前置行(index {0}) 之后出现「{1}」(index {2})' -f $afterIdx, $thenLit, $thenIdx)
    }
}

Write-Host ''
# ---- 候选字段断言：publish 行里 c0/c1/c2 任一必须**整字段**等于 expectCandidate ----------
# 为什么不用 expect 子串：`c1=本` 会被 `c1=本身` 命中，等于没断言。这里把 publish 行按字段拆开，
# 要求 c0/c1/c2 中有一项精确等于期望候选（真机 double_pinyin 打 bf → 本）。
# 另：expect 里放 `publish preedit=`，日志级别从 info 回退成 debug 时这条直接 FAIL，不会假 PASS。
$pubLines = @($lines | Where-Object { $_ -match 'publish preedit=' })
if ($one.expectCandidate) {
    $want = [string]$one.expectCandidate
    $hit = $false
    $lastSeen = 'none'
    foreach ($ln in $pubLines) {
        $m = [regex]::Match($ln, 'c0="?([^"\s]*)"?\s+c1="?([^"\s]*)"?\s+c2="?([^"\s]*)"?')
        if (-not $m.Success) { continue }
        $c = @($m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[3].Value)
        $lastSeen = ('c0={0} c1={1} c2={2}' -f $c[0], $c[1], $c[2])
        if ($c -contains $want) { $hit = $true; break }
    }
    if (-not $hit) {
        $fails += "no publish line whose c0/c1/c2 equals '$want' (publish lines=$($pubLines.Count), last=$lastSeen)"
    }
}

# ---- 时序断言：候选必须出现在「切换/恢复成功」那行**之后** ---------------------------
# 为什么需要：这类用例前面还有一次热身打字，那时引擎本来就是 double_pinyin，那批 publish 行
# 里就有「本」。只断言「日志里出现过 本」的话，后面的方案切换即使失败也照样 PASS（热身行兜底，
# 断言不可证伪）。这里要求命中候选的 publish 行下标大于最后一次 expectCandidateAfter 标记行。
if ($one.expectCandidateAfter) {
    $marker = [string]$one.expectCandidateAfter
    $wantC = [string]$one.expectCandidate
    $markerIdx = -1
    $hitIdx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i].Contains($marker)) { $markerIdx = $i }
        if ($wantC -and $lines[$i].Contains('publish preedit=')) {
            $m2 = [regex]::Match($lines[$i], 'c0="?([^"\s]*)"?\s+c1="?([^"\s]*)"?\s+c2="?([^"\s]*)"?')
            if ($m2.Success) {
                $c2 = @($m2.Groups[1].Value, $m2.Groups[2].Value, $m2.Groups[3].Value)
                if ($c2 -contains $wantC) { $hitIdx = $i }
            }
        }
    }
    if ($markerIdx -lt 0) {
        $fails += "switch/restore marker line not found: $marker"
    } elseif ($hitIdx -lt 0) {
        $fails += "no publish line with c0/c1/c2 == '$wantC'"
    } elseif ($hitIdx -lt $markerIdx) {
        $fails += "candidate '$wantC' only appears BEFORE switch/restore marker (hit line $hitIdx < marker line $markerIdx)"
    }
}

# ---- 耗时预算断言：命中行必须能在 limit 毫秒内完成 -------------------------------
# 用例写法：maxMs: [{ "pattern": "lazy schema double_pinyin_fuzhu ready ms=", "limit": 16000 }]
foreach ($budget in @($one.maxMs)) {
    if (-not $budget) { continue }
    $pat = [string]$budget.pattern
    $limit = [int]$budget.limit
    $hits = @($lines | Where-Object { $_.Contains($pat) })
    if ($hits.Count -eq 0) {
        $fails += "maxMs: 日志里没有包含 '$pat' 的行"
        continue
    }
    $ms = -1
    foreach ($h in $hits) {
        $mm = [regex]::Match($h, 'ms=(\d+)')
        if ($mm.Success) { $ms = [int]$mm.Groups[1].Value }
    }
    if ($ms -lt 0) {
        $fails += "maxMs: '$pat' 命中行里没有 ms= 数字"
    } elseif ($ms -gt $limit) {
        $fails += "maxMs: '$pat' 用了 ${ms}ms，超出预算 ${limit}ms"
    } else {
        Write-Host ('[smoke] maxMs OK: {0} {1}ms <= {2}ms' -f $pat, $ms, $limit)
    }
}

# ---- 布局文本断言：dumpLayout + 同标记判定（选中态在谁身上） ----------------------
if (@($one.layoutExpect).Count -gt 0 -or @($one.layoutReject).Count -gt 0) {
    $nodes = Get-LayoutNodes -Force
    Write-Host ('[smoke] layout nodes={0} (dump: .tmp\smoke-layout-live.json)' -f $nodes.Count)
    foreach ($exp in @($one.layoutExpect)) {
        if (-not $exp) { continue }
        $t = [string]$exp.text
        $hits = @(Resolve-LayoutNode -Nodes $nodes -Text $t)
        if ($hits.Count -eq 0) { $fails += "layout: 找不到文本「$t」"; continue }
        if ([string]$exp.mark -ne '') {
            $mark = [string]$exp.mark
            $okMark = $false
            $marks = @(Get-NodesByText -Nodes $nodes -Text $mark)
            foreach ($mn in $marks) {
                foreach ($tn in $hits) {
                    if ((Test-SameRow -A $tn -B $mn) -and ($mn.x1 -ge $tn.x1)) { $okMark = $true }
                }
            }
            if ($okMark) { Write-Host ('[smoke] layout OK: 「{0}」行内有「{1}」' -f $t, $mark) }
            else { $fails += "layout: 「$t」同一行没有选中标记「$mark」（marks=$($marks.Count)）" }
        } else {
            Write-Host ('[smoke] layout OK: 找到「{0}」' -f $t)
        }
    }
    foreach ($rej in @($one.layoutReject)) {
        if (-not $rej) { continue }
        $t = [string]$rej.text
        $hits = @(Resolve-LayoutNode -Nodes $nodes -Text $t)
        if ($hits.Count -eq 0) { continue }
        if ([string]$rej.mark -ne '') {
            $mark = [string]$rej.mark
            $bad = $false
            $marks = @(Get-NodesByText -Nodes $nodes -Text $mark)
            foreach ($mn in $marks) {
                foreach ($tn in $hits) {
                    if ((Test-SameRow -A $tn -B $mn) -and ($mn.x1 -ge $tn.x1)) { $bad = $true }
                }
            }
            if ($bad) { $fails += "layout: 「$t」不该带选中标记「$mark」" }
            else { Write-Host ('[smoke] layout OK: 「{0}」没有「{1}」' -f $t, $mark) }
        } else {
            $fails += "layout: 不该出现的文本「$t」出现了"
        }
    }
}

# ---- 未走懒编译 → SKIP（未清数据的设备上这个用例本来就验证不到） -------------------
if ($one.skipUnless -and $fails.Count -gt 0) {
    $su = $one.skipUnless
    $need = [string]$su.pattern
    $when = [string]$su.whenPresent
    if ($need -ne '' -and $text.IndexOf($need) -lt 0 -and $when -ne '' -and $text.IndexOf($when) -ge 0) {
        Write-Host ('=== {0} : SKIP ===' -f $one.name)
        Write-Host (' - {0}' -f [string]$su.reason)
        Write-Host '--- evidence (max 8 lines) ---'
        $lines | Select-Object -Last 8 | ForEach-Object { Write-Host "  $_" }
        exit 0
    }
}
$unexpectedCount = @($fails | Where-Object { $_ -like 'unexpected:*' }).Count
Write-Host ('[smoke] log lines: all={0}, HmRime={1}; fails={2} (unexpected={3})' -f $lines.Count, $hmLines.Count, $fails.Count, $unexpectedCount)
Write-Host ('=== {0} : {1} ===' -f $one.name, $(if ($fails.Count -eq 0) { 'PASS' } else { 'FAIL' }))
# FAIL 的判定证据硬上限 10 行（硬规则 2「取证瘦身」）：失败项最多 4 条 + 原始日志补齐到 10 行。
if ($fails.Count -gt 0) {
    $shown = @($fails | Select-Object -First 4)
    $shown | ForEach-Object { Write-Host " - $_" }
    $hidden = $fails.Count - $shown.Count
    if ($hidden -gt 0) { Write-Host (" - ...另 {0} 条失败未显示" -f $hidden) }
    $budget = 10 - $shown.Count - $(if ($hidden -gt 0) { 1 } else { 0 })
    if ($budget -gt 0) {
        $ev = @($lines | Select-Object -Last $budget)
        Write-Host ('--- evidence (last {0} raw lines; 判定证据合计 ≤10 行) ---' -f $ev.Count)
        $ev | ForEach-Object { Write-Host "  $_" }
    }
}

if (-not $KeepLog) {
    $logFile = Join-Path $Root ('.tmp\smoke-' + $one.name + '.txt')
    # 零行也要落一个空文件：空管道不会执行 Set-Content，旧日志会残留成「假证据」（2026-12-15 踩过：
    # 本用例 0 行，.tmp 里却留着上一轮的 switch 行，差点当成本轮 PASS 依据）。
    [IO.File]::WriteAllLines($logFile, [string[]]@($lines), (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "[smoke] full filtered log: $logFile"
}

if ($fails.Count -gt 0) { exit 1 }
exit 0