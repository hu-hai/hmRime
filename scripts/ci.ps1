# 一条命令跑完离线检查（M4-T4.6）
#
#   单测 → 方案数据体检 → 构建 + 包体/内容断言 →（可选）设备冒烟
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\ci.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\ci.ps1 -Device
#
param(
  [switch]$Device
)

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
$failed = @()

function Step([string]$name, [scriptblock]$body) {
  Write-Host ''
  Write-Host ('=== ' + $name + ' ===')
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $ok = $true
  try {
    & $body
    if ($LASTEXITCODE -ne 0 -and $null -ne $LASTEXITCODE) { $ok = $false }
  } catch {
    Write-Host ('[ERROR] ' + $_.Exception.Message)
    $ok = $false
  }
  $sw.Stop()
  $sec = [int]($sw.Elapsed.TotalSeconds)
  if ($ok) {
    Write-Host ('[PASS] ' + $name + ' (' + $sec + 's)')
  } else {
    Write-Host ('[FAIL] ' + $name + ' (' + $sec + 's)')
    $script:failed += $name
  }
}

Step '0. PowerShell 脚本 BOM 检查' {
  $bom = 0
  $bad = @()
  foreach ($f in (Get-ChildItem -Path (Join-Path $root 'scripts') -Filter *.ps1) + (Get-ChildItem -Path (Join-Path $root 'tools') -Filter *.ps1 -ErrorAction SilentlyContinue)) {
    $b = [System.IO.File]::ReadAllBytes($f.FullName)
    if ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) {
      $bom = $bom + 1
    } else {
      $bad += $f.Name
    }
  }
  if ($bad.Count -gt 0) {
    Write-Host ('[ERROR] 缺 UTF-8 BOM（powershell 5.1 会按 ANSI 解析导致语法错误）：' + ($bad -join ', '))
    throw 'missing BOM'
  }
  Write-Host ('[INFO] ' + $bom + ' 个脚本均有 BOM')
}

Step '1. 纯逻辑单测 (node --test)' {
  node --test tests
}

Step '2. 方案数据体检 (check-rime-data.py)' {
  python scripts\check-rime-data.py
}

Step '3. 构建与包体断言 (verify.ps1)' {
  if ($Device) {
    powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\verify.ps1 -DeviceSmoke
  } else {
    powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\verify.ps1
  }
}

Write-Host ''
if ($failed.Count -eq 0) {
  Write-Host '=== CI RESULT: PASS ==='
  Pop-Location
  exit 0
} else {
  Write-Host ('=== CI RESULT: FAIL -> ' + ($failed -join ', ') + ' ===')
  Pop-Location
  exit 1
}