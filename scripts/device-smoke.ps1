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
# step syntax: "tap:1500,430" | "key:2017" | "wait:400" | "text:hello" | "launch" | "back"
function Invoke-Step {
    param([string]$Step)
    $parts = $Step.Split(':', 2)
    $kind = $parts[0]
    $arg = if ($parts.Length -gt 1) { $parts[1] } else { '' }
    switch ($kind) {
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
$patterns = @($one.expect) + @($one.reject)
$lines = Get-FilteredLog -Patterns $patterns
$text = ($lines -join "`n")

$fails = @()
foreach ($p in @($one.expect)) {
    if ($text -notmatch [regex]::Escape($p)) { $fails += "missing: $p" }
}
foreach ($p in @($one.reject)) {
    if ($text -match [regex]::Escape($p)) { $fails += "unexpected: $p" }
}

Write-Host ''
Write-Host ('=== {0} : {1} ===' -f $one.name, $(if ($fails.Count -eq 0) { 'PASS' } else { 'FAIL' }))
if ($fails.Count -gt 0) { $fails | ForEach-Object { Write-Host " - $_" } }
Write-Host '--- evidence (max 8 lines) ---'
$lines | Select-Object -Last 8 | ForEach-Object { Write-Host "  $_" }

if (-not $KeepLog) {
    $logFile = Join-Path $Root ('.tmp\smoke-' + $one.name + '.txt')
    $lines | Set-Content $logFile -Encoding utf8
    Write-Host "[smoke] full filtered log: $logFile"
}

if ($fails.Count -gt 0) { exit 1 }
exit 0