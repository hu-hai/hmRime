# scripts\verify-release-app.ps1 — 出 .app 上传华为 AGC 前自检，防「991 非法软件包」
#
# 为什么要有它（2026-12-17 踩坑，991 的两个来源）：
#   1) 内层 hap 丢了 HAP 签名块：用 DevEco 的 app_packing_tool.jar --mode app 重打会把
#      签名块剥掉（内层 hap 少 28633 字节），AGC 报 991「非法软件包」。
#   2) .app 本体没签：只签内层 hap 不够，还须对 .app 本体再跑一次 hap-sign-tool sign-app，
#      否则 AGC 报 991「软件包解析失败」。
#
# 合法 .app = 恰好三个条目的 zip，且本体带签名块：
#   entry-default.hap  （== hap-sign-tool 签名产物，逐字节一致）
#   pac.json
#   pack.info          （构建原始那份，不要格式化重写）
#
# 用法（在仓库根目录）：
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\verify-release-app.ps1 `
#       -AppPath dist\橙子输入法-1.0.1-release.app
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\verify-release-app.ps1 `
#       -AppPath dist\foo.app -SkipProfileCheck
#
# 输出约定：逐条 [PASS]/[FAIL]/[SKIP]，[HASH] 行可直接贴进 dist\SHA256.txt，
# 末行 RESULT: PASS|FAIL，FAIL 时退出码 1（可直接当上传前 gate）。
#
# 本文件必须 UTF-8 带 BOM 且首行以 "# " 开头：powershell.exe 5.1 按 ANSI 读无 BOM 脚本，
# 中文注释会被解成乱码并吞行、最后炸语法。脚本第一步就自检前 5 字节 EF BB BF 23 20。
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$AppPath,

    [string]$ToolchainsDir = 'C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains',

    [string]$Java = 'C:\Program Files\Huawei\DevEco Studio\jbr\bin\java.exe',

    [switch]$SkipProfileCheck
)

$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.IO.Compression.FileSystem | Out-Null

$script:failCount = 0

function Add-Check {
    param(
        [bool]$Ok,
        [string]$Item,
        [string[]]$Detail = @()
    )
    if ($Ok) {
        "[PASS] $Item"
    }
    else {
        "[FAIL] $Item"
        $script:failCount++
    }
    foreach ($d in @($Detail)) {
        if ($null -ne $d -and "$d" -ne '') { "       $d" }
    }
}

function Invoke-VerifyApp {
    # 对 hap 或 .app 跑 hap-sign-tool verify-app，合并 stdout/stderr。
    # 判定：出现 'Verify success' 且没有任何失败行 → Ok。
    param(
        [string]$InFile,
        [string]$WorkDir,
        [string]$Tag
    )
    $cerPath = Join-Path $WorkDir ("$Tag-out.cer")
    $p7bPath = Join-Path $WorkDir ("$Tag-out.p7b")
    $jargs = @('-jar', $hapSignJar, 'verify-app', '-inFile', $InFile, '-outCertChain', $cerPath, '-outProfile', $p7bPath)
    $raw = @(& $Java @jargs 2>&1 | ForEach-Object { "$_" })
    $exitCode = $LASTEXITCODE
    $text = $raw -join "`n"
    $failLines = @($raw | Where-Object { $_ -match 'No Hap Signing Block|signature not found|failed' })
    $p7b = $null
    if (Test-Path -LiteralPath $p7bPath -PathType Leaf) { $p7b = $p7bPath }
    return [pscustomobject]@{
        ExitCode  = $exitCode
        Lines     = $raw
        Ok        = (($text -match 'Verify success') -and ($failLines.Count -eq 0))
        FailLines = $failLines
        P7bPath   = $p7b
    }
}

function Get-ProfileObject {
    # verify-app -outProfile 产出的是 PKCS#7(.p7b) DER，profile JSON 原文作为一个 OCTET STRING
    # 藏在里面。这里按字节找 '{"version-name"' 再按花括号配对截出 JSON，不依赖 openssl。
    param([string]$Path7b)
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path7b)
        $enc = [System.Text.Encoding]::GetEncoding(28591)   # ISO-8859-1：字节 <-> char 一一映射
        $s = $enc.GetString($bytes)
        $start = $s.IndexOf('{"version-name"')
        if ($start -lt 0) { return $null }
        $depth = 0
        $inStr = $false
        $esc = $false
        $json = $null
        for ($i = $start; $i -lt $s.Length; $i++) {
            $c = $s[$i]
            if ($inStr) {
                if ($esc) { $esc = $false }
                elseif ($c -eq '\') { $esc = $true }
                elseif ($c -eq '"') { $inStr = $false }
            }
            else {
                if ($c -eq '"') { $inStr = $true }
                elseif ($c -eq '{') { $depth++ }
                elseif ($c -eq '}') {
                    $depth--
                    if ($depth -eq 0) { $json = $s.Substring($start, $i - $start + 1); break }
                }
            }
        }
        if (-not $json) { return $null }
        return ($json | ConvertFrom-Json)
    }
    catch { return $null }
}

# ---------- 1. 脚本自身编码自检 ----------
$selfPath = $PSCommandPath
if (-not $selfPath) { $selfPath = $MyInvocation.MyCommand.Path }
$selfBytes = @()
try { $selfBytes = [System.IO.File]::ReadAllBytes($selfPath) } catch { }
$head5 = ''
$bomOk = $false
if ($selfBytes.Length -ge 5) {
    $h = @($selfBytes[0], $selfBytes[1], $selfBytes[2], $selfBytes[3], $selfBytes[4])
    $head5 = ($h | ForEach-Object { "$_" }) -join ' '
    $bomOk = ($h[0] -eq 239 -and $h[1] -eq 187 -and $h[2] -eq 191 -and $h[3] -eq 35 -and $h[4] -eq 32)
}
Add-Check $bomOk "脚本编码自检（UTF-8 BOM + 首行 '# '）：前 5 字节 = $head5" @()
if (-not $bomOk) { '       期望 239 187 191 35 32（EF BB BF 23 20），请把脚本另存为 UTF-8 带 BOM' }

# ---------- 2. .app 存在且是合法 zip ----------
$appFull = $null
try { $appFull = (Resolve-Path -LiteralPath $AppPath -ErrorAction Stop).ProviderPath } catch { }
$appExists = $false
if ($appFull) { $appExists = Test-Path -LiteralPath $appFull -PathType Leaf }
Add-Check $appExists '.app 文件存在' @("AppPath: $AppPath")
if (-not $appExists) { 'RESULT: FAIL'; exit 1 }

$appSize = (Get-Item -LiteralPath $appFull).Length

$zip = $null
$zipErr = ''
try { $zip = [System.IO.Compression.ZipFile]::OpenRead($appFull) } catch { $zipErr = $_.Exception.Message }
$zipDet = @()
if ($zipErr) { $zipDet += "打开失败: $zipErr" }
Add-Check ($null -ne $zip) '.app 是合法 zip' $zipDet
if (-not $zip) { 'RESULT: FAIL'; exit 1 }

$tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ('verify-release-app-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null

$hzip = $null
$hapPath = $null
$hapEntry = $null
try {
    # ---------- 3. .app 条目集合 ----------
    $expected = @('entry-default.hap', 'pac.json', 'pack.info')
    $actual = @($zip.Entries | ForEach-Object { $_.FullName })
    $setOk = ((@($actual | Sort-Object) -join '|') -eq (@($expected | Sort-Object) -join '|'))
    $setDet = @()
    if (-not $setOk) {
        $setDet += ('期望条目: ' + ($expected -join ', '))
        $setDet += ('实际条目: ' + ($actual -join ', '))
    }
    Add-Check $setOk '.app 条目集合恰好为 entry-default.hap + pac.json + pack.info' $setDet

    # ---------- 4. 签名工具链 ----------
    $hapSignJar = Join-Path $ToolchainsDir 'lib\hap-sign-tool.jar'
    $toolJava = Test-Path -LiteralPath $Java -PathType Leaf
    $toolJar = Test-Path -LiteralPath $hapSignJar -PathType Leaf
    $toolOk = ($toolJava -and $toolJar)
    $toolDet = @()
    if (-not $toolJava) { $toolDet += "java 不存在: $Java" }
    if (-not $toolJar) { $toolDet += "hap-sign-tool.jar 不存在: $hapSignJar" }
    Add-Check $toolOk '签名工具链可用（java + hap-sign-tool.jar）' $toolDet

    # ---------- 5. .app 本体签名块（991「软件包解析失败」就是漏了这层） ----------
    $appVerify = $null
    if ($toolOk) { $appVerify = Invoke-VerifyApp -InFile $appFull -WorkDir $tmpDir -Tag 'app' }
    if (-not $toolOk) {
        Add-Check $false '.app 本体未签名或签名无效' @('签名工具链缺失，无法校验 .app 本体')
    }
    elseif ($appVerify.Ok) {
        Add-Check $true '.app 本体含有效签名块' @()
    }
    else {
        $appDet = @('需对 .app 本体执行 hap-sign-tool sign-app（只签内层 hap 不够，AGC 会报 991「软件包解析失败」）')
        foreach ($fl in $appVerify.FailLines) { $appDet += ('命中异常行: ' + $fl.Trim()) }
        $appDet += "verify-app 退出码: $($appVerify.ExitCode)"
        Add-Check $false '.app 本体未签名或签名无效' $appDet
    }

    # ---------- 6. 抽内层 hap 到临时文件 ----------
    $hapEntries = @($zip.Entries | Where-Object { $_.FullName -match '(?i)\.hap$' })
    if ($hapEntries.Count -ne 1) {
        $hapDet = @("内层 .hap 条目数 = $($hapEntries.Count)（应为 1）")
        if ($hapEntries.Count -gt 0) { $hapDet += ('实际: ' + (($hapEntries | ForEach-Object { $_.FullName }) -join ', ')) }
        Add-Check $false '内层 hap 抽取' $hapDet
    }
    else {
        $hapEntry = $hapEntries[0]
        $hapPath = Join-Path $tmpDir 'inner.hap'
        try {
            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($hapEntry, $hapPath, $true)
            $hapSize = (Get-Item -LiteralPath $hapPath).Length
            Add-Check $true "内层 hap 抽取（$($hapEntry.FullName)，$hapSize 字节）" @()
        }
        catch {
            $hapPath = $null
            $hapEntry = $null
            Add-Check $false '内层 hap 抽取' @("解压失败: $($_.Exception.Message)")
        }
    }

    # ---------- 7. 内层 hap 签名块（hap-sign-tool verify-app） ----------
    $hapVerify = $null
    $p7bPath = $null
    if (-not $toolOk) {
        Add-Check $false 'hap-sign-tool verify-app：内层 hap 含有效 HAP 签名块' @('签名工具链缺失，无法校验内层 hap')
    }
    elseif ($hapPath) {
        $hapVerify = Invoke-VerifyApp -InFile $hapPath -WorkDir $tmpDir -Tag 'hap'
        $p7bPath = $hapVerify.P7bPath
        $verifyDet = @()
        foreach ($fl in $hapVerify.FailLines) { $verifyDet += ('命中异常行: ' + $fl.Trim()) }
        if (-not $hapVerify.Ok) {
            $verifyDet += "verify-app 退出码: $($hapVerify.ExitCode)"
            $tail = @($hapVerify.Lines | Select-Object -Last 5)
            if ($tail.Count -gt 0) { $verifyDet += '输出末 5 行:'; $verifyDet += $tail }
        }
        Add-Check $hapVerify.Ok 'hap-sign-tool verify-app：内层 hap 含有效 HAP 签名块' $verifyDet
    }

    # ---------- 8. profile 解析（内层 hap 导出的 p7b） ----------
    $profile = $null
    if ($p7bPath -and (Test-Path -LiteralPath $p7bPath -PathType Leaf)) { $profile = Get-ProfileObject $p7bPath }

    $profileType = $null
    if ($profile -and $profile.PSObject.Properties['type']) { $profileType = [string]$profile.type }
    $typeDet = @()
    if ($null -eq $profile) { $typeDet += 'verify-app 未产出 profile，或 p7b 内找不到 profile JSON' }
    $typeDet += "实际 type: $profileType"
    Add-Check ($profileType -eq 'release') 'release profile 的 type = release' $typeDet

    if ($SkipProfileCheck) {
        '[SKIP] release profile 的 data-group-ids 检查（已指定 -SkipProfileCheck）'
    }
    else {
        $dgIds = @()
        if ($profile) {
            $bi = $null
            if ($profile.PSObject.Properties['bundle-info']) { $bi = $profile.'bundle-info' }
            if ($bi -and $bi.PSObject.Properties['data-group-ids']) { $dgIds = @($bi.'data-group-ids' | Where-Object { $_ }) }
        }
        $dgDet = @()
        if ($dgIds.Count -gt 0) { $dgDet += ('data-group-ids = ' + ($dgIds -join ', ')) }
        else { $dgDet += 'release profile 缺 data-group-ids，共享沙箱会失效' }
        Add-Check ($dgIds.Count -gt 0) 'release profile 含 data-group-ids' $dgDet
    }

    # ---------- 9. 内层 module.json 与 pack.info 版本一致 ----------
    $modCode = $null; $modName = $null; $packCode = $null; $packName = $null
    $vErr = @()
    if ($hapPath) {
        try {
            $hzip = [System.IO.Compression.ZipFile]::OpenRead($hapPath)
            $modEntry = $hzip.Entries | Where-Object { $_.FullName -eq 'module.json' } | Select-Object -First 1
            if ($modEntry) {
                $sr = New-Object System.IO.StreamReader($modEntry.Open())
                $modText = $sr.ReadToEnd(); $sr.Close()
                $mod = $modText | ConvertFrom-Json
                $modCode = [string]$mod.app.versionCode
                $modName = [string]$mod.app.versionName
            }
            else { $vErr += '内层 hap 里没有 module.json' }
        }
        catch { $vErr += "读 module.json 失败: $($_.Exception.Message)" }
    }
    else { $vErr += '内层 hap 未抽出，无法比对版本' }

    $packEntry = $zip.Entries | Where-Object { $_.FullName -eq 'pack.info' } | Select-Object -First 1
    if ($packEntry) {
        try {
            $sr2 = New-Object System.IO.StreamReader($packEntry.Open())
            $packText = $sr2.ReadToEnd(); $sr2.Close()
            $pack = $packText | ConvertFrom-Json
            $packCode = [string]$pack.summary.app.version.code
            $packName = [string]$pack.summary.app.version.name
        }
        catch { $vErr += "读 pack.info 失败: $($_.Exception.Message)" }
    }
    else { $vErr += '.app 里没有 pack.info' }

    $vOk = ($null -ne $modCode -and $null -ne $packCode -and $modCode -eq $packCode -and $modName -eq $packName)
    $vDet = @()
    $vDet += "module.json: versionCode=$modCode, versionName=$modName"
    $vDet += "pack.info:   versionCode=$packCode, versionName=$packName"
    if ($vErr.Count -gt 0) { $vDet += $vErr }
    if ($vOk) {
        Add-Check $true "内层 module.json 与 pack.info 版本一致（versionCode=$modCode，versionName=$modName）" @()
    }
    else {
        Add-Check $false '内层 module.json 与 pack.info 的 versionCode/versionName 一致' $vDet
    }

    # ---------- 10. SHA256 / 字节数（可直接贴 dist\SHA256.txt） ----------
    $appHash = (Get-FileHash -LiteralPath $appFull -Algorithm SHA256).Hash
    "[HASH] .app | bytes=$appSize | SHA256=$appHash"
    if ($hapPath) {
        $hapSizeNow = (Get-Item -LiteralPath $hapPath).Length
        $hapHash = (Get-FileHash -LiteralPath $hapPath -Algorithm SHA256).Hash
        "[HASH] inner-hap ($($hapEntry.FullName)) | bytes=$hapSizeNow | SHA256=$hapHash"
    }
}
finally {
    if ($hzip) { $hzip.Dispose() }
    if ($zip) { $zip.Dispose() }
    if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($script:failCount -gt 0) { 'RESULT: FAIL'; exit 1 }
'RESULT: PASS'
exit 0