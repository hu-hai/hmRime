# 一键构建 → 安装 → 启用输入法扩展（需要先在 DevEco 里生成过签名配置）
param(
  [string]$Target = "",
  [string]$Bundle = "org.hmrime.ime"
)

$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

$Hdc = 'D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
$HapDir = Join-Path $Root 'entry\build\default\outputs\default'

function Find-Target {
  $list = & $Hdc list targets 2>&1 | Where-Object { $_ -and $_ -notmatch '\[Empty\]' }
  if (-not $list) { throw '没有已连接的设备：请确认无线调试已开启，或先执行 hdc tconn <ip>:<port>' }
  return @($list)[0].Trim()
}

if (-not $Target) { $Target = Find-Target }
Write-Host "设备: $Target"

Write-Host '== 1/3 构建（含签名，若已配置 signingConfigs）=='
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'build-hap.ps1')
if ($LASTEXITCODE -ne 0) { throw '构建失败' }

$hap = Get-ChildItem (Join-Path $HapDir '*-signed.hap') -ErrorAction SilentlyContinue |
  Sort-Object LastWriteTime -Descending | Select-Object -First 1
if (-not $hap) {
  $hap = Get-ChildItem (Join-Path $HapDir '*.hap') | Sort-Object LastWriteTime -Descending | Select-Object -First 1
}
if (-not $hap) { throw '找不到 HAP 产物' }
Write-Host "HAP: $($hap.Name) ($($hap.Length) B)"

Write-Host '== 2/3 安装 =='
& $Hdc -t $Target install -r $hap.FullName
if ($LASTEXITCODE -ne 0) { throw '安装失败（若提示 no signature file，请先在 DevEco 生成签名）' }

Write-Host '== 3/3 启用输入法扩展（完整体验模式）=='
& $Hdc -t $Target shell ime -e $Bundle -f
& $Hdc -t $Target shell ime -l

Write-Host ''
Write-Host "完成。用 hdc shell hilog -T HmRime 看日志；在系统设置里切到「$Bundle」可作为输入法使用。"