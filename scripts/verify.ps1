<#
.SYNOPSIS
    不需要真机的验证流水线：数据完整性 + 代码一致性 + 编译。

.DESCRIPTION
    真机验证（装机、按键、目视）不在本脚本范围内。这里只做「机器能自己判对错」的检查，
    适合在没有设备时（下班后、CI）跑，把回归挡在提交前。

    检查项：
      1. 方案数据完整性（check-rime-data.py）
      2. MANIFEST 文件清单完整性（清单里列的文件必须真的在 rawfile/rime 下）
         注意：MANIFEST.dataVersion 是内容指纹（tools/update-rime-data.ps1 生成），
         与 EngineData.DATA_VERSION（代码侧版本，决定设备是否重铺）不是一回事，不能直接比。
      3. 布局数据自检（屏幕键盘的分号键、空格权重）
      4. assembleHap 编译

.EXAMPLE
    powershell -File scripts\verify.ps1
    powershell -File scripts\verify.ps1 -SkipBuild
#>
param(
    [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

$fail = 0
function Step($name) { Write-Host "`n== $name ==" -ForegroundColor Cyan }
function Fail($msg) { Write-Host "  FAIL: $msg" -ForegroundColor Red; $script:fail++ }
function Ok($msg) { Write-Host "  OK: $msg" -ForegroundColor Green }

# ---------------------------------------------------------------- 1. 数据完整性
Step '方案数据完整性'
if (Test-Path 'scripts/check-rime-data.py') {
    $out = & python scripts/check-rime-data.py 2>&1
    $out | ForEach-Object { "  $_" }
    if ($LASTEXITCODE -ne 0) { Fail 'check-rime-data.py 未通过' } else { Ok '数据文件齐全' }
} else {
    Write-Host '  SKIP: 没有 check-rime-data.py'
}

# ---------------------------------------------------------------- 2. MANIFEST 清单
Step 'MANIFEST 文件清单完整性'
$manifest = 'entry/src/main/resources/rawfile/rime/MANIFEST.json'
$rimeDir = 'entry/src/main/resources/rawfile/rime'
if (Test-Path $manifest) {
    $m = Get-Content $manifest -Raw -Encoding UTF8 | ConvertFrom-Json
    $missing = @()
    foreach ($f in $m.files) {
        if (-not (Test-Path (Join-Path $rimeDir $f))) { $missing += $f }
    }
    if ($missing.Count -eq 0) {
        Ok "清单内 $($m.files.Count) 个文件都在"
    } else {
        Fail "清单里有文件缺失：$($missing -join ', ')"
    }
    if ($m.dataVersion -and $m.dataHash) {
        Ok "dataVersion=$($m.dataVersion) dataHash=$($m.dataHash.Substring(0,8))..."
    } else {
        Fail 'MANIFEST 缺 dataVersion / dataHash（tools/update-rime-data.ps1 没跑过）'
    }
} else {
    Fail "缺少 $manifest"
}

# ---------------------------------------------------------------- 3. 布局自检
Step '屏幕键盘布局自检'
$layout = 'entry/src/main/ets/common/KeyboardLayout.ets'
if (Test-Path $layout) {
    $text = Get-Content $layout -Raw -Encoding UTF8
    if ($text -match "K\(';'") { Ok '分号键存在（辅助码需要）' } else { Fail '布局里没有分号键' }
    if ($text -match "F\('空格', 'space', ([0-9.]+)") {
        $w = [double]$Matches[1]
        if ($w -ge 4) { Ok "空格权重 $w" } else { Fail "空格权重过小：$w" }
    } else {
        Fail '找不到空格键定义'
    }
    $rows = ([regex]::Matches($text, 'export function build\w+Rows')).Count
    if ($rows -ge 2) { Ok "布局层数 $rows（字母+符号）" } else { Fail '布局层数不足' }
} else {
    Fail "缺少 $layout"
}

# ---------------------------------------------------------------- 4. 编译
if (-not $SkipBuild) {
    Step 'assembleHap 编译'
    $buildOut = & powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-serialized.ps1 -Task assembleHap 2>&1
    $buildCode = $LASTEXITCODE
    $buildOut | Select-String -Pattern 'BUILD SUCCESSFUL|Error Message' | ForEach-Object { "  $($_.Line)" }
    if ($buildCode -eq 0) { Ok '编译通过' } else { Fail '编译失败' }
} else {
    Write-Host "`n  SKIP: -SkipBuild" -ForegroundColor Yellow
}

Write-Host ''
if ($fail -eq 0) {
    Write-Host 'ALL CHECKS PASSED' -ForegroundColor Green
    exit 0
} else {
    Write-Host "$fail CHECK(S) FAILED" -ForegroundColor Red
    exit 1
}