# 从干净 clone 一键构建 release HAP（可复现性验证用）
#
# 特点：不依赖源仓库的 .tmp/、local.properties、已存在的 build 缓存；
#       每次都在 -WorkDir 里 git clone --depth 1 一份全新的树再构建。
#       缺依赖（DevEco / SDK / librime 预编译库 / 签名材料）时给出明确中文提示并以非 0 退出。
#
# 用法:
#   powershell -ExecutionPolicy Bypass -File tools\clean-clone-build.ps1
#   powershell ... tools\clean-clone-build.ps1 -WorkDir D:\cc\hmrime -Keep
#   powershell ... tools\clean-clone-build.ps1 -Repo https://github.com/x/hmRime.git
#   powershell ... tools\clean-clone-build.ps1 -DevEco "C:\Program Files\Huawei\DevEco Studio"
#   powershell ... tools\clean-clone-build.ps1 -RimePrebuilt D:\cache\rime-prebuilt   # 指定预编译依赖缓存目录（含 arm64-v8a）
#
# 退出码: 0 成功 / 2 环境缺失(DevEco/SDK/git) / 3 依赖缺失(librime) / 4 构建失败 / 5 产物缺失
param(
    [string]$WorkDir = '',
    [string]$Repo = '',
    [ValidateSet('debug', 'release')][string]$Mode = 'release',
    [string]$DevEco = '',
    [string]$RimePrebuilt = '',
    [switch]$Keep
)

# 注意：这里必须是 Continue。git/hvigor 会往 stderr 打进度行，Stop 会把它们当异常抛。
# 所有原生命令都显式检查 $LASTEXITCODE。
$ErrorActionPreference = 'Continue'
$sw = [System.Diagnostics.Stopwatch]::StartNew()

function Say([string]$msg) { Write-Host "[clean-clone] $msg" }
function Die([int]$code, [string]$msg) {
    Write-Host "[clean-clone][失败] $msg" -ForegroundColor Red
    exit $code
}

# -------- 0. 源仓库 --------
if (-not $Repo) {
    $guess = Split-Path -Parent $PSScriptRoot
    if (-not (Test-Path (Join-Path $guess '.git'))) {
        Die 2 "未传 -Repo，且脚本所在目录的上级不是 git 仓库（$guess）。请在仓库内运行或显式传 -Repo。"
    }
    $Repo = $guess
}
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Die 2 "找不到 git.exe，请装 Git for Windows 并加入 PATH。" }

$isUrl = $Repo -match '^[a-zA-Z][a-zA-Z0-9+.-]*://' -or $Repo -match '^[^\\/]+@[^:]+:'
if (-not $isUrl) {
    $Repo = (Resolve-Path -LiteralPath $Repo).Path
    if (-not (Test-Path (Join-Path $Repo '.git'))) { Die 2 "源仓库不是 git 仓库：$Repo" }
    $cloneSource = 'file:///' + ($Repo -replace '\\', '/')
} else {
    $cloneSource = $Repo
}

# -------- 1. 工作目录 --------
if (-not $WorkDir) { $WorkDir = Join-Path $env:TEMP 'hmrime-clean' }
$WorkDir = [System.IO.Path]::GetFullPath($WorkDir)
if ($WorkDir.TrimEnd('\').Split('\').Count -lt 3) { Die 2 "拒绝把 -WorkDir 设成盘符根/浅目录：$WorkDir" }
if (Test-Path -LiteralPath $WorkDir) {
    Say "清理旧目录 $WorkDir"
    Remove-Item -LiteralPath $WorkDir -Recurse -Force
}
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null

# -------- 2. DevEco Studio --------
$candidates = @()
if ($DevEco) { $candidates += $DevEco }
if ($env:DEVECO_SDK_HOME) { $candidates += (Split-Path -Parent $env:DEVECO_SDK_HOME) }
$candidates += 'D:\Program Files\Huawei\DevEco Studio'
$candidates += 'C:\Program Files\Huawei\DevEco Studio'
$candidates += (Join-Path $env:ProgramFiles 'Huawei\DevEco Studio')
$candidates += (Join-Path ${env:ProgramFiles(x86)} 'Huawei\DevEco Studio')
$candidates += (Join-Path $env:LOCALAPPDATA 'Huawei\DevEco Studio')
foreach ($root in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, 'D:\Program Files')) {
    if (-not $root) { continue }
    $huawei = Join-Path $root 'Huawei'
    if (Test-Path -LiteralPath $huawei) {
        Get-ChildItem -LiteralPath $huawei -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'DevEco Studio*' } |
            ForEach-Object { $candidates += $_.FullName }
    }
}

$deveco = $null
foreach ($c in $candidates) {
    if (-not $c) { continue }
    $nodeExe = Join-Path $c 'tools\node\node.exe'
    $hvigorJs = Join-Path $c 'tools\hvigor\bin\hvigorw.js'
    if ((Test-Path -LiteralPath $nodeExe) -and (Test-Path -LiteralPath $hvigorJs)) { $deveco = $c; break }
}
if (-not $deveco) {
    Die 2 "找不到 DevEco Studio（需要 tools\node\node.exe 与 tools\hvigor\bin\hvigorw.js）。请用 -DevEco <安装目录> 指定，例如 -DevEco 'D:\Program Files\Huawei\DevEco Studio'。"
}
$nodeExe = Join-Path $deveco 'tools\node\node.exe'
$hvigorJs = Join-Path $deveco 'tools\hvigor\bin\hvigorw.js'
$sdkDir = Join-Path $deveco 'sdk'
if (-not (Test-Path -LiteralPath $sdkDir)) {
    if ($env:DEVECO_SDK_HOME -and (Test-Path -LiteralPath $env:DEVECO_SDK_HOME)) {
        $sdkDir = $env:DEVECO_SDK_HOME
    } else {
        Die 2 "DevEco 目录下没有 sdk\，也没有设置 DEVECO_SDK_HOME。请在 DevEco 里装好 HarmonyOS SDK 后重试。"
    }
}
Say "DevEco = $deveco"
Say "SDK    = $sdkDir"

# -------- 3. 干净 clone --------
Say "clone $cloneSource -> $WorkDir"
$cloneOut = & git clone --depth 1 $cloneSource $WorkDir 2>&1
if ($LASTEXITCODE -ne 0) {
    Die 2 ("git clone 失败：" + ($cloneOut | Select-Object -Last 5 | Out-String))
}
$commit = (& git -C $WorkDir rev-parse --short HEAD) -join ''
$subject = (& git -C $WorkDir log -1 --pretty=%s) -join ''
Say "commit = $commit ($subject)"
if (Test-Path (Join-Path $WorkDir '.tmp')) { Remove-Item -LiteralPath (Join-Path $WorkDir '.tmp') -Recurse -Force -ErrorAction SilentlyContinue }
if (Test-Path (Join-Path $WorkDir 'local.properties')) {
    Say "注意：clone 里带了 local.properties，本次构建仍以 DevEco 探测结果为准（不依赖它）"
}

# -------- 4. 依赖检查：third_party/rime-prebuilt（被 .gitignore 排除，必须整目录补齐）--------
$preRel = 'third_party\rime-prebuilt'
$preInClone = Join-Path $WorkDir $preRel
$requiredLibs = @('librime.a', 'liblua.a', 'libglog.a', 'libopencc.a', 'libmarisa.a')
function Test-PrebuiltComplete([string]$dir) {
    foreach ($lib in $requiredLibs) {
        if (-not (Test-Path -LiteralPath (Join-Path $dir ("arm64-v8a\lib\" + $lib)))) { return $false }
    }
    return $true
}
if (-not (Test-PrebuiltComplete $preInClone)) {
    Say "clone 缺预编译依赖（third_party/rime-prebuilt 被 .gitignore 排除），尝试整目录补齐……"
    $sources = @()
    if ($RimePrebuilt) { $sources += $RimePrebuilt }
    if (-not $isUrl) { $sources += (Join-Path $Repo $preRel) }
    $got = $false
    foreach ($s in $sources) {
        if ($s -and (Test-PrebuiltComplete $s)) {
            New-Item -ItemType Directory -Path $preInClone -Force | Out-Null
            $rc = (Start-Process robocopy -ArgumentList @("`"$s`"", "`"$preInClone`"", '/E', '/NFL', '/NDL', '/NJH', '/NJS', '/NP') -Wait -PassThru).ExitCode
            if ($rc -lt 8) {
                Say "已从 $s 整目录复制 rime-prebuilt（robocopy rc=$rc）"
                $got = $true
                break
            }
        }
    }
    if (-not $got) {
        Die 3 "缺预编译依赖：$preRel\arm64-v8a\lib（需要 $($requiredLibs -join ', ')）。请先在源仓库跑 scripts\build-rime-deps.ps1，或用 -RimePrebuilt <含 arm64-v8a\lib 的 rime-prebuilt 目录> 指定缓存。"
    }
}
if (-not (Test-PrebuiltComplete $preInClone)) {
    Die 3 "补齐后仍不完整：$preInClone（检查 $($requiredLibs -join ', ')）"
}
$preSize = (Get-ChildItem -LiteralPath $preInClone -Recurse -File | Measure-Object -Property Length -Sum).Sum
Say "rime-prebuilt = $([math]::Round($preSize / 1MB, 1)) MB"

$profilePath = Join-Path $WorkDir 'build-profile.json5'
if (-not (Test-Path -LiteralPath $profilePath)) { Die 3 "clone 里缺 build-profile.json5，仓库不完整。" }
$profile = Get-Content -LiteralPath $profilePath -Raw
$certPath = ''
if ($profile -match '"certpath"\s*:\s*"([^"]+)"') { $certPath = $Matches[1] }
if ($certPath -and -not (Test-Path -LiteralPath $certPath)) {
    Write-Host "[clean-clone][警告] 签名证书不存在：$certPath" -ForegroundColor Yellow
    Write-Host "[clean-clone][警告] 构建会在 SignHap 阶段失败；请在 DevEco 的 Signing Configs 重新自动签名后重试。" -ForegroundColor Yellow
}

# -------- 5. 构建 release HAP --------
$jbr = Join-Path $deveco 'jbr'
$toolchains = Join-Path $sdkDir 'default\openharmony\toolchains'
$ohpm = Join-Path $deveco 'tools\ohpm\bin'
$env:DEVECO_SDK_HOME = $sdkDir
$env:JAVA_HOME = $jbr
$env:PATH = "$jbr;$jbr\bin;$deveco\tools\node;$toolchains;$ohpm;$env:PATH"
Say "构建 assembleHap --mode module -p product=default -p buildMode=$Mode"
Push-Location $WorkDir
try {
    # 先收到变量里再打印：hvigor 往 stderr 打进度，直接管到屏幕会被 PowerShell 折成 NativeCommandError 噪音
    $buildLog = & $nodeExe $hvigorJs assembleHap --mode module -p product=default -p buildMode=$Mode --no-daemon 2>&1
    $buildCode = $LASTEXITCODE
} finally {
    Pop-Location
}
$buildLog | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { Write-Host $_.ToString() } else { Write-Host $_ } }
if ($buildCode -ne 0) {
    Write-Host "[clean-clone][失败] 构建退出码 $buildCode，日志尾部：" -ForegroundColor Red
    ($buildLog | Select-Object -Last 20) | ForEach-Object { Write-Host "  $_" }
    Die 4 "构建失败（不在干净 clone 上重试，先修源仓库）"
}
$okLine = $buildLog | Where-Object { "$_" -match 'BUILD SUCCESSFUL' } | Select-Object -Last 1
if ($okLine) { Say ("hvigor : " + ("$okLine" -replace "`e\[[0-9;]*m", '').Trim()) }

# -------- 6. 产物 --------
$outDir = Join-Path $WorkDir 'entry\build\default\outputs\default'
$hap = Get-ChildItem -LiteralPath $outDir -Filter '*-signed.hap' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $hap) { $hap = Get-ChildItem -LiteralPath $outDir -Filter '*.hap' -ErrorAction SilentlyContinue | Select-Object -First 1 }
if (-not $hap) { Die 5 "构建成功但找不到 HAP：$outDir" }

$hash = (Get-FileHash -LiteralPath $hap.FullName -Algorithm SHA256).Hash
$sw.Stop()
Say "HAP   = $($hap.FullName)"
Say "bytes = $($hap.Length)"
Say "sha256= $hash"
Say "commit= $commit"
Say "耗时  = $([math]::Round($sw.Elapsed.TotalSeconds, 1)) s"

if (-not $Keep) {
    Say "清理 $WorkDir（-Keep 可保留）"
    Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue
}
exit 0