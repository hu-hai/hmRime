# 干净 clone 构建：验证「新机器只有 git + DevEco」能否一条命令从 clone 出签好的 HAP。
#
# 用法:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-clean-clone.ps1
#   powershell ... scripts\build-clean-clone.ps1 -WorkDir D:\tmp\cc -Mode release -Keep
#
# 流程: git 浅克隆 -> 校验构建必需文件 -> 补 native 预编译库(仓库外输入) -> 校验签名材料
#       -> 调 clone 自己的 scripts\build-serialized.ps1(沿用构建锁) -> 输出 HAP 路径/大小/SHA256
#
# 退出码: 0 成功; 2 克隆失败; 3 缺构建必需文件; 4 缺签名材料; 其他 = hvigor 退出码
param(
    [string]$WorkDir = (Join-Path $env:TEMP 'hmrime-clean'),
    [string]$Mode = 'release',
    # 仓库外的 librime 预编译库来源（默认取当前 checkout 的 third_party\rime-prebuilt）
    [string]$RimePrebuilt = '',
    [switch]$Clean
)

$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
$CloneDir = Join-Path $WorkDir 'hmRime'
$HapOut = Join-Path $CloneDir 'entry\build\default\outputs\default'

function Step([string]$msg) { Write-Host "[clean-clone] $msg" }
function Fail([int]$code, [string]$msg) { Write-Host "[clean-clone] 失败: $msg"; exit $code }

# ---------- 0. 准备目标目录 ----------
if ($Clean -and (Test-Path $WorkDir)) {
    Step "清理旧目录 $WorkDir"
    Remove-Item -Recurse -Force $WorkDir
}
if (-not (Test-Path $WorkDir)) { New-Item -ItemType Directory -Path $WorkDir | Out-Null }
if (Test-Path $CloneDir) { Remove-Item -Recurse -Force $CloneDir }

# ---------- 1. 浅克隆 ----------
# 用 file:// URL 才能让 --depth 对本地仓库也生效（直接给本地路径时 git 会走 hardlink 全量复制）
$url = 'file:///' + ($Root -replace '\\', '/')
Step "git clone --depth 1 $url $CloneDir"
$swClone = [Diagnostics.Stopwatch]::StartNew()
& git clone --depth 1 --quiet $url $CloneDir
if ($LASTEXITCODE -ne 0) { Fail 2 "git clone 失败（exit $LASTEXITCODE）" }
$swClone.Stop()
Step ("克隆完成，用时 {0:N1}s" -f $swClone.Elapsed.TotalSeconds)

# ---------- 2. 校验构建必需文件 ----------
$required = @(
    'build-profile.json5',
    'oh-package.json5',
    'hvigorfile.ts',
    'hvigor\hvigor-config.json5',
    'AppScope\app.json5',
    'entry\build-profile.json5',
    'entry\oh-package.json5',
    'entry\src\main\module.json5',
    'entry\src\main\cpp\CMakeLists.txt',
    'scripts\build-serialized.ps1',
    'scripts\build-hap.ps1'
)
$missing = @()
foreach ($rel in $required) {
    if (-not (Test-Path (Join-Path $CloneDir $rel))) { $missing += $rel }
}
if ($missing.Count -gt 0) {
    Fail 3 ("clone 缺少构建必需文件: " + ($missing -join ', '))
}
Step "构建必需文件齐全（$($required.Count) 项）"

# ---------- 3. 补 native 预编译库 ----------
# .gitignore 忽略了 third_party\rime-prebuilt/（164MB 预编译静态库+头文件）与 third_party\src/（librime 源码）。
# CMakeLists.txt 在缺 librime.a 时直接 FATAL_ERROR，所以"新机器只有 git+DevEco"这一步必须单独提供。
$prebuiltSrc = if ($RimePrebuilt -ne '') { $RimePrebuilt } else { Join-Path $Root 'third_party\rime-prebuilt' }
$prebuiltDst = Join-Path $CloneDir 'third_party\rime-prebuilt'
$rimeLib = Join-Path $prebuiltDst 'arm64-v8a\lib\librime.a'
if (-not (Test-Path $rimeLib)) {
    if (-not (Test-Path (Join-Path $prebuiltSrc 'arm64-v8a\lib\librime.a'))) {
        Fail 3 ("缺少 native 预编译库，且来源 $prebuiltSrc 也没有。" +
            " 新机器请先跑 scripts\build-rime-deps.ps1（需要 OHOS NDK + xmake），或用 -RimePrebuilt 指向已有 third_party\rime-prebuilt")
    }
    Step "复制 native 预编译库: $prebuiltSrc -> $prebuiltDst"
    $swCopy = [Diagnostics.Stopwatch]::StartNew()
    New-Item -ItemType Directory -Path $prebuiltDst -Force | Out-Null
    & robocopy $prebuiltSrc $prebuiltDst /E /NFL /NDL /NJH /NJS /MT:16 | Out-Null
    if ($LASTEXITCODE -ge 8) { Fail 3 "robocopy 复制预编译库失败（exit $LASTEXITCODE）" }
    $swCopy.Stop()
    Step ("预编译库就位，用时 {0:N1}s" -f $swCopy.Elapsed.TotalSeconds)
} else {
    Step "native 预编译库已在 clone 里"
}

# ---------- 4. 签名材料 ----------
# 签名配置在 build-profile.json5 里是绝对路径（开发机的 C:\Users\<user>\.ohos\config\*），
# 换机器必然缺失；这里提前判定，避免 hvigor 跑到 SignHap 才报一句看不懂的错。
$profile = Get-Content (Join-Path $CloneDir 'build-profile.json5') -Raw
$signPaths = @()
foreach ($m in [regex]::Matches($profile, '"(certpath|profile|storeFile)"\s*:\s*"([^"]+)"')) {
    $signPaths += ($m.Groups[2].Value -replace '\\\\', '\')
}
if ($signPaths.Count -gt 0) {
    $missSign = @($signPaths | Where-Object { -not (Test-Path $_) })
    if ($missSign.Count -gt 0) {
        Write-Host "[clean-clone] 签名材料缺失（新机器预期如此）："
        $missSign | ForEach-Object { Write-Host "  - $_" }
        Fail 4 ("请在 DevEco 打开 clone 目录 → File > Project Structure > Signing Configs " +
            "→ 勾选 Automatically generate signature（需登录华为账号）后重跑本脚本")
    }
    Step "签名材料齐全（$($signPaths.Count) 个文件）"
}

# ---------- 5. 构建（走 clone 自己的串行构建脚本，沿用 .tmp\build.lock） ----------
Step "开始构建: build-serialized.ps1 -Task assembleHap -Mode $Mode"
$swBuild = [Diagnostics.Stopwatch]::StartNew()
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $CloneDir 'scripts\build-serialized.ps1') -Task assembleHap -Mode $Mode
$buildCode = $LASTEXITCODE
$swBuild.Stop()
if ($buildCode -ne 0) { Fail $buildCode "构建失败（exit $buildCode）" }
Step ("构建完成，用时 {0:N1}s" -f $swBuild.Elapsed.TotalSeconds)

# ---------- 6. 产物与校验和 ----------
$hap = Get-ChildItem $HapOut -Filter '*-signed.hap' -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
if ($null -eq $hap) {
    $hap = Get-ChildItem (Join-Path $CloneDir 'entry\build') -Filter '*.hap' -Recurse -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
}
if ($null -eq $hap) { Fail 5 "构建成功但找不到 HAP 产物（$HapOut）" }

$sha = (Get-FileHash $hap.FullName -Algorithm SHA256).Hash
$size = [math]::Round($hap.Length / 1MB, 2)
$total = $swClone.Elapsed.TotalSeconds + $swBuild.Elapsed.TotalSeconds

Write-Host ''
Write-Host '[clean-clone] ===== 结果 ====='
Write-Host ("  clone 用时 : {0:N1}s" -f $swClone.Elapsed.TotalSeconds)
Write-Host ("  构建用时   : {0:N1}s" -f $swBuild.Elapsed.TotalSeconds)
Write-Host ("  HAP        : {0}" -f $hap.FullName)
Write-Host ("  HAP 大小   : {0} MB ({1} 字节)" -f $size, $hap.Length)
Write-Host ("  SHA256     : {0}" -f $sha)
Write-Host ("  产物目录   : {0}" -f $HapOut)
Write-Host ("  WorkDir    : {0}（-Clean 重跑时清空）" -f $WorkDir)
exit 0