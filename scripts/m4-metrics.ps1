param(
  [string]$Target = '',
  [int]$Seconds = 90,
  [switch]$SkipDoc
)

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
$candidates = @(
  (Join-Path $env:ProgramFiles 'Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'),
  ('D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'),
  (Join-Path ${env:ProgramFiles(x86)} 'Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe')
)
$hdc = ''
foreach ($c in $candidates) {
  if (-not [string]::IsNullOrEmpty($c) -and (Test-Path $c)) { $hdc = $c; break }
}
if ([string]::IsNullOrEmpty($hdc)) {
  Write-Host '[FAIL] hdc not found'
  exit 1
}
$tmp = Join-Path $root '.tmp'
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
$log = Join-Path $tmp ('m4-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

if ([string]::IsNullOrWhiteSpace($Target)) {
  $targets = & $hdc list targets 2>&1 | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+:\d+$' }
  if (-not $targets) {
    Write-Host '[FAIL] no device, run: hdc tconn <ip:port>'
    exit 1
  }
  $Target = ($targets | Select-Object -First 1).Trim()
}
Write-Host ('[INFO] target=' + $Target + ' seconds=' + $Seconds)

# 采集：PowerShell 侧逐行过滤并立即落盘（Add-Content 每条 flush），
# 这样 Stop-Job 也不会丢掉已写入的行；cmd 嵌套引号方式在中文路径/空格下会静默失败。
$job = Start-Job -ScriptBlock {
  param($h, $tg, $f)
  & $h -t $tg shell hilog 2>&1 | Select-String -Pattern 'HmRime' | ForEach-Object { Add-Content -Path $f -Value $_.Line -Encoding utf8 }
} -ArgumentList $hdc, $Target, $log
Write-Host ('[INFO] capture job=' + $job.Id)
Start-Sleep -Seconds $Seconds
Stop-Job $job -ErrorAction SilentlyContinue
Remove-Job $job -Force -ErrorAction SilentlyContinue

if (-not (Test-Path $log)) {
  Write-Host '[FAIL] no log captured'
  exit 1
}
$lines = @(Get-Content $log)
Write-Host ('[INFO] lines=' + $lines.Count)

function Collect([string]$pattern) {
  $out = New-Object System.Collections.ArrayList
  foreach ($l in $lines) {
    if ($l -match $pattern) { [void]$out.Add([int]$Matches[1]) }
  }
  return , $out
}

$p50 = Collect 'p50=(\d+)ms'
$p95 = Collect 'p95=(\d+)ms'
$pmax = Collect 'max=(\d+)ms'
$first = Collect 'first candidate after (\d+)ms'
$init = Collect 'initEngine=true (\d+)ms'
$pss = Collect 'mem pss=(\d+)KB'

function Show($arr, $name, $unit) {
  if ($arr.Count -eq 0) { Write-Host ('  ' + $name + ': no sample'); return $null }
  $avg = 0
  $mx = 0
  foreach ($x in $arr) { $avg = $avg + $x; if ($x -gt $mx) { $mx = $x } }
  $avg = [int]($avg / $arr.Count)
  Write-Host ('  ' + $name + ': n=' + $arr.Count + ' avg=' + $avg + $unit + ' max=' + $mx + $unit)
  $o = @{ count = $arr.Count; avg = $avg; max = $mx }
  return $o
}

Write-Host '=== M4 metrics ==='
$r50 = Show $p50 'keyP50' 'ms'
$r95 = Show $p95 'keyP95' 'ms'
$rmx = Show $pmax 'keyMax' 'ms'
$rft = Show $first 'firstCandidate' 'ms'
$rin = Show $init 'engineInit' 'ms'
$rps = Show $pss 'memPss' 'KB'

$dok = 0
$dfail = 0
foreach ($l in $lines) {
  if ($l -match 'deploy finished: \d+ success, 0 failure') { $dok = $dok + 1 }
  if ($l -match 'deploy finished: \d+ success, [1-9]\d* failure') { $dfail = $dfail + 1 }
}
Write-Host ('  deploy: success=' + $dok + ' failure=' + $dfail)

if ($r95 -and $r95.max -gt 30) { Write-Host '  [OVER] keyP95 > 30ms' }
if ($rft -and $rft.max -gt 100) { Write-Host '  [OVER] firstCandidate > 100ms' }
if ($rps -and $rps.max -gt 153600) { Write-Host '  [OVER] memory > 150MB' }
if ($dfail -gt 0) { Write-Host '  [OVER] deploy failure present' }

if (-not $SkipDoc) {
  $doc = Join-Path $root 'docs\性能基线.md'
  $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm'
  $c50 = '-'
  if ($r50) { $c50 = [string]$r50.avg + '/' + [string]$r50.max }
  $c95 = '-'
  if ($r95) { $c95 = [string]$r95.avg + '/' + [string]$r95.max }
  $cft = '-'
  if ($rft) { $cft = [string]$rft.avg + '/' + [string]$rft.max }
  $cin = '-'
  if ($rin) { $cin = [string]$rin.avg + '/' + [string]$rin.max }
  $cps = '-'
  if ($rps) { $cps = [string][int]($rps.max / 1024) + 'MB' }
  $row = '| ' + $stamp + ' | ' + $Target + ' | ' + $c50 + ' | ' + $c95 + ' | ' + $cft + ' | ' + $cin + ' | ' + $cps + ' | ' + $dok + '/' + $dfail + ' |'
  if (-not (Test-Path $doc)) {
    $head = @()
    $head += '# 性能基线（真机）'
    $head += ''
    $head += '> 由 scripts/m4-metrics.ps1 自动追加。数值格式 avg/max，单位 ms（内存为 MB）。'
    $head += ''
    $head += '| 时间 | 设备 | 按键 P50 | 按键 P95 | 首字 | 引擎初始化 | 内存峰值 | 部署成功/失败 |'
    $head += '|---|---|---|---|---|---|---|---|'
    Set-Content -Path $doc -Value $head -Encoding UTF8
  }
  Add-Content -Path $doc -Value $row -Encoding UTF8
  Write-Host '[INFO] appended to docs\性能基线.md'
}
Write-Host ('[INFO] raw log: ' + $log)