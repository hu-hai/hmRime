# 串行构建：拿 .tmp/build.lock 后调用 build-hap.ps1
# 目的：多个子代理并行工作时，entry/build 是共享目录，必须互斥构建。
# 用法: powershell -ExecutionPolicy Bypass -File scripts\build-serialized.ps1 [-Task assembleHap] [-TimeoutSec 900]
param(
    [string]$Task = 'assembleHap',
    [int]$TimeoutSec = 900
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

$lockDir = Join-Path $Root '.tmp'
if (-not (Test-Path $lockDir)) { New-Item -ItemType Directory -Path $lockDir | Out-Null }
$lock = Join-Path $lockDir 'build.lock'

$sw = [Diagnostics.Stopwatch]::StartNew()
$waited = $false
while ($true) {
    try {
        $fs = [System.IO.File]::Open($lock, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $info = "$PID $([DateTime]::Now.ToString('HH:mm:ss')) $Task`n"
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($info)
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Close()
        break
    } catch {
        $waited = $true
        if ($sw.Elapsed.TotalSeconds -gt $TimeoutSec) {
            Write-Host "[build-serialized] 等锁超时（$TimeoutSec s），仍被占用："
            if (Test-Path $lock) { Get-Content $lock }
            exit 2
        }
        Start-Sleep -Milliseconds 800
    }
}

try {
    if ($waited) { Write-Host "[build-serialized] 已等到构建锁（等了 $([int]$sw.Elapsed.TotalSeconds)s）" }
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'build-hap.ps1') -Task $Task
    $code = $LASTEXITCODE
} finally {
    Remove-Item $lock -ErrorAction SilentlyContinue
}

exit $code