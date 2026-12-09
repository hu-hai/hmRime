<#
.SYNOPSIS
  长跑内存采样（M4-T4.2）。

.DESCRIPTION
  两台机器上"内存有没有涨"只能靠真机长时间观测。这里做的是**机会式采样**：
  持续 30 分钟读 hilog，把扩展自己打的 `mem pss=` 行以及进程级 PSS 记下来，
  用于看趋势（而不是抓某一刻的绝对值）。

  注意：鸿蒙会在没有输入会话时回收输入法扩展进程，所以**空闲时段没有样本是正常的**。
  想拿到有意义的曲线，采样期间需要有正在编辑的输入框（手动敲字或让某个应用保持焦点）。

.EXAMPLE
  powershell -File .\scripts\mem-sample.ps1 -Minutes 30
#>
param(
  [int]$Minutes = 30,
  [string]$OutFile = ''
)

$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent $PSScriptRoot
$hdc = 'D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
if (-not (Test-Path $hdc)) { throw "hdc not found: $hdc" }

$target = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'find-hdc-port.ps1') 2>$null | Select-Object -Last 1
if (-not $target) { throw 'no device (see scripts/find-hdc-port.ps1)' }
if (-not $OutFile) { $OutFile = Join-Path $repo '.tmp/mem-longrun.log' }
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $OutFile) | Out-Null

$deadline = (Get-Date).AddMinutes($Minutes)
"# mem-sample start=$(Get-Date -Format 'HH:mm:ss') target=$target minutes=$Minutes" | Out-File -FilePath $OutFile -Encoding utf8

while ((Get-Date) -lt $deadline) {
  $line = & $hdc -t $target shell 'hilog -x 2>/dev/null | tail -n 400' 2>$null | Select-String -Pattern 'mem pss=' | Select-Object -Last 1
  $pss = ''
  $extPid = & $hdc -t $target shell 'pidof org.hmrime.ime:inputMethod' 2>$null
  if ($extPid) { $pss = (& $hdc -t $target shell "dumpsys meminfo $extPid 2>/dev/null | grep -m1 TOTAL" 2>$null) }
  $stamp = Get-Date -Format 'HH:mm:ss'
  if ($line) { "$stamp $($line.Line.Trim())" | Add-Content -Path $OutFile -Encoding utf8 }
  if ($pss) { "$stamp dumpsys $($pss.Trim())" | Add-Content -Path $OutFile -Encoding utf8 }
  if (-not $line -and -not $pss) { "$stamp (no session: extension recycled)" | Add-Content -Path $OutFile -Encoding utf8 }
  Start-Sleep -Seconds 60
}

"# mem-sample done=$(Get-Date -Format 'HH:mm:ss')" | Add-Content -Path $OutFile -Encoding utf8
Get-Content $OutFile | Select-Object -Last 5