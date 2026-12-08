# 冒烟校验：构建 + 产物断言（+ 可选真机检查）
#
# 用法：
#   powershell -ExecutionPolicy Bypass -File scripts\verify.ps1
#   powershell -ExecutionPolicy Bypass -File scripts\verify.ps1 -DeviceSmoke
#   powershell -ExecutionPolicy Bypass -File scripts\verify.ps1 -SkipBuild      # 只校验已有产物
#
# 退出码：0 通过，1 失败（CI 可直接用）

param(
  [string]$Arch = 'arm64-v8a',
  [string]$Bundle = 'org.hmrime.ime',
  [switch]$SkipBuild,
  [switch]$DeviceSmoke
)

$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $PSScriptRoot
$HapPath = Join-Path $Root 'entry\build\default\outputs\default\entry-default-unsigned.hap'
$Hdc = 'D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
$MaxHapMB = 60

$failures = @()

function Fail([string]$msg) {
  $script:failures += $msg
  Write-Host ("[FAIL] " + $msg) -ForegroundColor Red
}

function Ok([string]$msg) {
  Write-Host ("[ OK ] " + $msg) -ForegroundColor Green
}

# ---------- 1. 构建 ----------
if (-not $SkipBuild) {
  Write-Host '=== build ===' -ForegroundColor Cyan
  & powershell -ExecutionPolicy Bypass -File (Join-Path $Root 'scripts\build-hap.ps1')
  if ($LASTEXITCODE -ne 0) {
    Fail "构建失败（exit=$LASTEXITCODE）"
  } else {
    Ok '构建成功'
  }
} else {
  Write-Host '=== build skipped ===' -ForegroundColor Yellow
}

if ($failures.Count -gt 0) {
  Write-Host '校验中止：构建未通过' -ForegroundColor Red
  exit 1
}

# ---------- 2. 产物断言 ----------
Write-Host '=== artifacts ===' -ForegroundColor Cyan

if (-not (Test-Path $HapPath)) {
  Fail "找不到 HAP：$HapPath"
} else {
  $hap = Get-Item $HapPath
  $mb = [math]::Round($hap.Length / 1MB, 2)
  if ($mb -gt $MaxHapMB) {
    Fail ("HAP " + $mb + "MB 超过 " + $MaxHapMB + "MB 预算")
  } else {
    Ok ("HAP " + $mb + "MB（预算 " + $MaxHapMB + "MB）")
  }

  # HAP 是 zip：确认 native 库真的被打进去了
  $entries = & tar -tf $hap.FullName 2>$null
  $want = "libs/" + $Arch + "/libhmrime.so"
  if ($entries -contains $want) {
    Ok ("包含 " + $want)
  } else {
    Fail ("HAP 内缺少 " + $want)
  }
  if ($entries -contains 'resources/rawfile/rime/luna_pinyin.schema.yaml') {
    Ok '方案数据已打包'
  } else {
    Fail 'HAP 内缺少 resources/rawfile/rime/luna_pinyin.schema.yaml'
  }
}

# ---------- 3. 真机冒烟（可选） ----------
if ($DeviceSmoke) {
  Write-Host '=== device ===' -ForegroundColor Cyan
  if (-not (Test-Path $Hdc)) {
    Fail "找不到 hdc：$Hdc"
  } else {
    $targets = & $Hdc list targets 2>&1 | Out-String
    if ($targets -match '\[Empty\]' -or [string]::IsNullOrWhiteSpace($targets)) {
      Fail '没有已连接设备（先 hdc tconn <ip:port> 或插线）'
    } else {
      Ok ("设备：" + $targets.Trim())

      $ime = & $Hdc shell "ime -l" 2>&1 | Out-String
      if ($ime -match [regex]::Escape($Bundle)) {
        Ok ($Bundle + ' 已注册为输入法')
        if ($ime -match 'FULL_EXPERIENCE_MODE') {
          Ok '当前为完整体验模式'
        } else {
          Write-Host ('[WARN] 未处于完整体验模式，可能被基础访问模式限制' + (($ime -split "`n" | Select-String $Bundle) -join ' ')) -ForegroundColor Yellow
        }
      } else {
        Fail ($Bundle + ' 未出现在 ime -l 输出中')
      }

      $ver = & $Hdc shell "bm dump -n $Bundle" 2>&1 | Out-String
      if ($ver -match 'versionName') {
        Ok '应用已安装'
      } else {
        Fail '应用未安装（先跑 scripts\install-hap.ps1）'
      }
    }
  }
}

# ---------- 3.5. 方案数据体检 ----------
# 这些错误在真机上只表现为「部署失败 / 只有拼音没有候选」，必须前置拦截
Write-Host '--- rime data check ---'
$py = Get-Command python -ErrorAction SilentlyContinue
if ($py) {
  & python (Join-Path $PSScriptRoot 'check-rime-data.py')
  if ($LASTEXITCODE -ne 0) { Fail '方案数据体检未通过（scripts\check-rime-data.py）' }
  else { Ok '方案数据体检通过' }
} else {
  Write-Host 'WARN: 未找到 python，跳过方案数据体检' -ForegroundColor Yellow
}
# ---------- 4. 汇总 ----------
Write-Host ''
if ($failures.Count -eq 0) {
  Write-Host '=== ALL CHECKS PASSED ===' -ForegroundColor Green
  exit 0
}
Write-Host ('=== ' + $failures.Count + ' CHECK(S) FAILED ===') -ForegroundColor Red
$failures | ForEach-Object { Write-Host (' - ' + $_) -ForegroundColor Red }
exit 1
