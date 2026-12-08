<#
.SYNOPSIS
  交互式延迟基线采集：开始采集 -> 你敲字 -> 回车结束 -> 立刻出统计。

.DESCRIPTION
  为什么是「交互式」：之前用固定窗口采集，出现过「窗口开完人才开始敲」的错位，
  白等十几分钟。这个脚本把结束点交给用户（敲完按回车），避免时间错位。

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\m4-latency.ps1
#>

param(
  [string]$Target = '',
  [string]$Hdc = '',
  [string]$Doc = 'docs\性能基线.md',
  [switch]$SkipDoc
)

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot

if ([string]::IsNullOrWhiteSpace($Hdc)) {
  $candidates = @(
    "$env:ProgramFiles\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe",
    'D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
  )
  foreach ($c in $candidates) {
    if (Test-Path $c) { $Hdc = $c; break }
  }
}
if ([string]::IsNullOrWhiteSpace($Hdc) -or -not (Test-Path $Hdc)) {
  Write-Host '[FAIL] 找不到 hdc，用 -Hdc 指定'
  exit 1
}

if ([string]::IsNullOrWhiteSpace($Target)) {
  $targets = & $Hdc list targets 2>&1 | Out-String
  if ($targets -match '\[Empty\]' -or [string]::IsNullOrWhiteSpace(($targets -replace '\[Empty\]','').Trim())) {
    Write-Host '[FAIL] no device, run: hdc tconn <ip:port>'
    exit 1
  }
  $Target = (($targets -split "`n") | Where-Object { $_.Trim() -ne '' } | Select-Object -First 1).Trim()
}

$log = Join-Path $root ('.tmp\latency-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')
if (-not (Test-Path (Join-Path $root '.tmp'))) { New-Item -ItemType Directory -Path (Join-Path $root '.tmp') | Out-Null }

Write-Host ('[INFO] target=' + $Target)
Write-Host '[INFO] 采集即将开始。请在任意输入框里连续敲 20–30 个词（中英混敲、退格几次、翻两页）。'
Write-Host ''
Write-Host '      敲完回到这个窗口按回车，我立刻出统计。' -ForegroundColor Yellow
Read-Host '      准备好后按回车开始采集'

$job = Start-Job -ScriptBlock {
  param($h, $tg, $f)
  & $h -t $tg shell hilog 2>&1 | Select-String -Pattern 'HmRime' | ForEach-Object { Add-Content -Path $f -Value $_.Line -Encoding utf8 }
} -ArgumentList $Hdc, $Target, $log
Write-Host ('[INFO] capture job=' + $job.Id + ' start=' + (Get-Date -Format 'HH:mm:ss'))
Write-Host '      现在开始敲，敲完按回车结束...'

Read-Host

Stop-Job $job -ErrorAction SilentlyContinue
Remove-Job $job -Force -ErrorAction SilentlyContinue

$lines = @()
if (Test-Path $log) { $lines = Get-Content $log }
Write-Host ('[INFO] lines=' + $lines.Count + ' log=' + $log)

function Stats([int[]]$values) {
  if ($values.Count -eq 0) { return $null }
  $sorted = $values | Sort-Object
  $n = $sorted.Count
  $p = { param($q) $sorted[[Math]::Min($n - 1, [Math]::Floor($q * ($n - 1)))] }
  return [pscustomobject]@{
    Count = $n
    P50   = & $p 0.50
    P95   = & $p 0.95
    Max   = ($sorted | Measure-Object -Maximum).Maximum
  }
}

$keys = @()
$firsts = @()
$inits = @()
$pss = @()
$deployOk = 0
$deployFail = 0
foreach ($line in $lines) {
  if ($line -match 'key latency n=(\d+) p50=(\d+)ms p95=(\d+)ms max=(\d+)ms') {
    $keys += [int]$matches[3]
  }
  if ($line -match 'first candidate after (\d+)ms') { $firsts += [int]$matches[1] }
  if ($line -match 'initEngine=true (\d+)ms') { $inits += [int]$matches[1] }
  if ($line -match 'mem pss=(\d+)KB') { $pss += [int]$matches[1] }
  if ($line -match 'deploy finished: (\d+) success, (\d+) failure') {
    $deployOk += [int]$matches[1]
    $deployFail += [int]$matches[2]
  }
}

$keyStats = Stats $keys
$firstStats = Stats $firsts
$initStats = Stats $inits

Write-Host ''
Write-Host '=== 延迟基线 ==='
function Show([string]$name, $s, [string]$unit, [int]$budget) {
  if ($null -eq $s) {
    Write-Host ('  ' + $name + ': no sample')
  } elseif ($budget -gt 0) {
    $over = if ($s.P95 -gt $budget) { ' [OVER 预算 ' + $budget + $unit + ']' } else { ' (预算 ' + $budget + $unit + ')' }
    Write-Host ('  ' + $name + ': n=' + $s.Count + ' p50=' + $s.P50 + $unit + ' p95=' + $s.P95 + $unit + ' max=' + $s.Max + $unit + $over)
  } else {
    Write-Host ('  ' + $name + ': n=' + $s.Count + ' p50=' + $s.P50 + $unit + ' p95=' + $s.P95 + $unit + ' max=' + $s.Max + $unit)
  }
}
Show '按键延迟' $keyStats 'ms' 30
Show '首字候选' $firstStats 'ms' 100
Show '引擎初始化' $initStats 'ms' 1500
if ($pss.Count -gt 0) {
  Write-Host ('  扩展内存: n=' + $pss.Count + ' first=' + $pss[0] + 'KB last=' + $pss[-1] + 'KB max=' + ($pss | Measure-Object -Maximum).Maximum + 'KB (预算 150MB)')
}
Write-Host ('  部署: success=' + $deployOk + ' failure=' + $deployFail)

if (-not $SkipDoc -and $null -ne $keyStats) {
  $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm'
  $row = '| ' + $stamp + ' | ' + $Target + ' | ' + $keyStats.P50 + ' | ' + $keyStats.P95 + ' | ' + $keyStats.Max + ' | ' + $(if ($null -ne $firstStats) { $firstStats.P95 } else { '-' }) + ' | ' + $(if ($inits.Count -gt 0) { $inits[0] } else { '-' }) + ' |'
  $docPath = Join-Path $root $Doc
  if (Test-Path $docPath) {
    Add-Content -Path $docPath -Value $row -Encoding UTF8
    Write-Host ('[INFO] 已追加到 ' + $Doc)
  }
}