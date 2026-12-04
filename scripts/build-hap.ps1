# 构建 HAP（Windows / DevEco 自带工具链）
# 用法: powershell -ExecutionPolicy Bypass -File scripts\build-hap.ps1 [-Task assembleHap]
param(
    [string]$Task = 'assembleHap',
    [string]$DevEco = 'D:\Program Files\Huawei\DevEco Studio'
)

$ErrorActionPreference = 'Stop'

$node = Join-Path $DevEco 'tools\node\node.exe'
$hvigor = Join-Path $DevEco 'tools\hvigor\bin\hvigorw.js'
$jbr = Join-Path $DevEco 'jbr'
$toolchains = Join-Path $DevEco 'sdk\default\openharmony\toolchains'
$ohpm = Join-Path $DevEco 'tools\ohpm\bin'

$env:DEVECO_SDK_HOME = Join-Path $DevEco 'sdk'
$env:JAVA_HOME = $jbr
$env:PATH = "$jbr;$jbr\bin;$DevEco\tools\node;$toolchains;$ohpm;$env:PATH"

Write-Host "[hmRime] DevEco = $DevEco"
Write-Host "[hmRime] Task   = $Task"

& $node $hvigor $Task --mode module -p product=default --no-daemon
exit $LASTEXITCODE