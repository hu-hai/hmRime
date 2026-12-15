# repro-schema-not-applied.ps1 — 复现「自然码/辅码不生效」的初始状态（只造数据状态，不改业务代码）。
#
# 背景（docs\待办清单.md §4）：重装后干净数据恢复正常，根因未定位。本脚本按两个可证伪假设造现场：
#
#   -Scenario schema-list-missing （假设 A）
#     rime-user\default.custom.yaml 的 schema_list 只登记 luna_pinyin，但 patch 里
#     hmrime/schema 仍是 double_pinyin —— 部署集合由 schema_list 决定，于是 build/ 里
#     没有编译好的 double_pinyin.schema.yaml，applySavedModes 的 selectSchema 失败，
#     引擎停在 luna_pinyin（设置页却显示「自然码」）。
#
#   -Scenario stale-build （假设 B）
#     删掉 rime-shared\build\double_pinyin.schema.yaml（保留 .deployed 戳与其余 build 产物），
#     模拟「部署被杀 / 半成品 build 被戳认可」的现场。
#
# 两个场景都会：force-stop → 重新拉起输入法会话 → 注入 `bf` / `ni` 两串键 → 只回传判定所需的
# hilog 行与 build 目录指纹，最后打印 PASS=已复现 / FAIL=未复现，并给出判据。
#
# 用法:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\repro-schema-not-applied.ps1 -Scenario schema-list-missing
#   powershell ... -Scenario stale-build -SkipInstall
#   powershell ... -Restore            # 清 build + .deployed，强制下一次启动重新部署（恢复干净状态）
#   powershell ... -Scenario stale-build -DryRun   # 只打印将执行的命令，不连设备
#
# 注意：需要设备侧对 /data/app/el2/100/base/org.hmrime.ime/files 有写权限；脚本会先探测，
# 不可写就打印替代做法并退出（不静默失败）。
param(
    [ValidateSet('schema-list-missing', 'stale-build')]
    [string]$Scenario = 'schema-list-missing',
    [string]$Serial = '172.28.117.52:37579',
    [string]$Hap = 'entry\build\default\outputs\default\entry-default-signed.hap',
    [string]$Package = 'org.hmrime.ime',
    [switch]$SkipInstall,
    [switch]$Restore,
    [switch]$DryRun,
    [switch]$KeepLog
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
Set-Location $Root

function Resolve-Hdc {
    if ($env:HDC -and (Test-Path $env:HDC)) { return $env:HDC }
    foreach ($c in @(
        'D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe',
        'C:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe')) {
        if (Test-Path $c) { return $c }
    }
    $cmd = Get-Command hdc -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw 'hdc not found. Set $env:HDC to hdc.exe.'
}
$hdc = Resolve-Hdc

function Say([string]$m) { Write-Host "[repro] $m" }
function Show([string]$cmd) { if ($DryRun) { Write-Host "  (dry) $cmd" } }
function HdcShell([string]$cmd) {
    if ($DryRun) { Show "hdc shell $cmd"; return @() }
    return (& $hdc -t $Serial shell $cmd 2>&1)
}

# ---- 0. 设备与目录 -------------------------------------------------------------------
function Connect-Device {
    if ($DryRun) { Show "hdc tconn $Serial"; return }
    $targets = (& $hdc list targets 2>&1) -join "`n"
    if ($targets -notmatch [regex]::Escape($Serial)) {
        Say "connecting $Serial"
        & $hdc tconn $Serial 2>&1 | Out-Null
        Start-Sleep -Seconds 2
    }
    $targets = (& $hdc list targets 2>&1) -join "`n"
    if ($targets -notmatch [regex]::Escape($Serial)) { throw "device $Serial not reachable" }
}

# rimeFilesRoot 在扩展里可能是应用级 filesDir，也可能是模块级（RimeConfigWriter.rimeFilesRoot 的退路）
$candidates = @(
    "/data/app/el2/100/base/$Package/files",
    "/data/app/el2/100/base/$Package/haps/entry/files"
)

function Resolve-DataRoot {
    foreach ($c in $candidates) {
        $probe = HdcShell "ls -d '$c/rime-shared' 2>/dev/null"
        if ($DryRun -or (($probe -join '') -match 'rime-shared')) {
            Say "data root = $c"
            return $c
        }
    }
    throw "找不到 rime-shared：试过 $($candidates -join ', ')"
}

function Send-File([string]$local, [string]$remoteTmp) {
    if ($DryRun) { Show "hdc file send $local $remoteTmp"; return }
    & $hdc -t $Serial file send $local $remoteTmp | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "file send failed: $local" }
}

function Put-File([string]$content, [string]$remotePath) {
    $tmp = Join-Path $env:TEMP ("repro-" + [guid]::NewGuid().ToString('N') + '.txt')
    [System.IO.File]::WriteAllText($tmp, $content, (New-Object System.Text.UTF8Encoding($false)))
    $remoteTmp = '/data/local/tmp/' + (Split-Path $tmp -Leaf)
    Send-File $tmp $remoteTmp
    HdcShell "cp '$remoteTmp' '$remotePath' && rm -f '$remoteTmp'" | Out-Null
    Remove-Item $tmp -ErrorAction SilentlyContinue
}

function Restart-Session {
    # 扩展进程随会话结束被杀；force-stop 整个包保证下次输入时重新 init -> 读设置 -> 部署
    HdcShell "aa force-stop $Package" | Out-Null
    Start-Sleep -Milliseconds 800
}

function Dump-Logs([string]$tag, [string[]]$patterns) {
    $regex = ($patterns | ForEach-Object { [regex]::Escape($_) }) -join '|'
    $out = HdcShell "hilog -x | grep -E '$regex' | tail -n 40"
    $file = Join-Path '.tmp' "repro-$tag.log"
    if (-not $DryRun) {
        New-Item -ItemType Directory -Path .tmp -Force | Out-Null
        ($out -join "`n") | Set-Content -Path $file -Encoding UTF8
        Say "日志片段 -> $file"
    }
    return ($out | Select-Object -Last 10)
}

# ---- 1. 造初始状态 -------------------------------------------------------------------
Connect-Device
$dataRoot = Resolve-DataRoot
$sharedDir = "$dataRoot/rime-shared"
$userDir = "$dataRoot/rime-user"

if ($Restore) {
    Say '恢复：删除 build 与 .deployed，让下一次启动重新部署'
    HdcShell "rm -rf '$sharedDir/build' '$userDir/build' '$userDir/.deployed' '$userDir/.deployed-fuzzy'" | Out-Null
    Say '完成（下次输入时会重新部署 1~3s）'
    exit 0
}

if (-not $SkipInstall) {
    if (-not (Test-Path $Hap)) { throw "HAP 不存在：$Hap（先跑 build-serialized.ps1 -Mode release）" }
    Say "安装 $Hap（bm install -p 覆盖安装，不 uninstall 以免清用户数据）"
    if (-not $DryRun) {
        & $hdc -t $Serial file send $Hap /data/local/tmp/a.hap | Out-Null
        HdcShell 'bm install -p /data/local/tmp/a.hap' | Out-Null
    } else { Show "hdc file send $Hap /data/local/tmp/a.hap; bm install -p /data/local/tmp/a.hap" }
}

# 写权限探测：没有就明确退出（否则后面 cp 会静默失败，读到的还是旧状态）
$probe = HdcShell "touch '$userDir/.repro-probe' && rm -f '$userDir/.repro-probe' && echo OK"
if (-not $DryRun -and (($probe -join '') -notmatch 'OK')) {
    Say "无写权限：$userDir"
    Write-Host @"
  hdc shell 默认不是 app uid，改不了 /data/app/el2/100/base/$Package。三个可行替代：
    1) 用 hdc shell 以 root（部分调试机支持 `hdc shell su 0 ...`）执行同样命令；
    2) 由 device 代理在设备上用文件管理器/调试桥实现「schema_list 只留 luna_pinyin」；
    3) 直接把本脚本的“判据清单”交给复现人手工造现场（见脚本头部假设说明）。
"@
    exit 3
}

$stampPath = "$userDir/.deployed"
$customPath = "$userDir/default.custom.yaml"
$before = HdcShell "ls -l '$sharedDir/build' 2>/dev/null | head -n 20; echo ---; cat '$stampPath' 2>/dev/null; cat '$customPath' 2>/dev/null | head -n 40"
Say '初始状态（build 目录 / .deployed / default.custom.yaml）：'
$before | Select-Object -First 20 | ForEach-Object { Write-Host "  $_" }

switch ($Scenario) {
    'schema-list-missing' {
        # 只把 patch 里的 schema_list 改成 luna_pinyin 一条，其余 patch（含 hmrime/schema）原样保留
        $text = (HdcShell "cat '$customPath' 2>/dev/null") -join "`n"
        if ($DryRun -or $text.Trim().Length -eq 0) {
            Say '（dry/空文件）将写入最小 patch：schema_list 只留 luna_pinyin + hmrime/schema: double_pinyin'
            $new = @"
# hmRime repro: 制造「schema_list 缺 double_pinyin，设置期望 double_pinyin」的现场
patch:
  schema_list:
    - schema: luna_pinyin
  hmrime/schema: double_pinyin
"@
        } else {
            $new = [regex]::Replace($text, '(?ms)^(\s*)schema_list:.*?(?=^\s*\S|^\s*#|^\s*hmrime/|\z)',
                "`$1schema_list:`n`$1  - schema: luna_pinyin`n")
            if ($new -notmatch 'schema_list') {
                $new = "patch:`n  schema_list:`n    - schema: luna_pinyin`n" + $text
            }
            if ($new -notmatch 'hmrime/schema') {
                $new = $new.TrimEnd() + "`n  hmrime/schema: double_pinyin`n"
            }
            Say '已把 schema_list 改成只登记 luna_pinyin（hmrime/schema 保持 double_pinyin）'
        }
        Put-File $new $customPath
        # 让守卫必须重新评估：删掉 .deployed 会直接触发重部署，为了复现「不部署」的现场这里**保留**戳
    }
    'stale-build' {
        Say '删除 build/double_pinyin.schema.yaml 与 build/double_pinyin_fuzhu.schema.yaml（保留 .deployed 戳）'
        HdcShell "rm -f '$sharedDir/build/double_pinyin.schema.yaml' '$sharedDir/build/double_pinyin_fuzhu.schema.yaml' '$userDir/build/double_pinyin.schema.yaml' '$userDir/build/double_pinyin_fuzhu.schema.yaml'" | Out-Null
    }
}

# ---- 2. 重启会话并注入按键 ------------------------------------------------------------
Restart-Session
Say '拉起设置页（触发 UIAbility init/部署）'
HdcShell "aa start -a EntryAbility -b $Package" | Out-Null
Start-Sleep -Seconds 3

# MMI 键码：A=2017 起顺推，b=2018 f=2022 n=2030 i=2025
Say '注入 bf（双拼「本/锛」；全拼「bf」无候选）与 ni'
foreach ($code in @(2018, 2022)) { HdcShell "uitest uiInput keyEvent $code" | Out-Null }
Start-Sleep -Milliseconds 300
$bfLog = Dump-Logs 'bf' @('restore schema', 'select schema', 'switch schema to', 'deploy skipped',
    'stamp ok but build incomplete', 'missing, fallback to luna_pinyin', 'deployEngine=', 'selftest n consumed',
    'preedit=')

# ---- 3. 判定 -------------------------------------------------------------------------
$joined = ($bfLog -join "`n")
$after = HdcShell "ls -l '$sharedDir/build' 2>/dev/null | head -n 20; echo ---; cat '$stampPath' 2>/dev/null"
Say '复现后状态：'
$after | Select-Object -First 16 | ForEach-Object { Write-Host "  $_" }

Write-Host ''
Write-Host '[repro] ===== 判定 ====='
$repro = $false
if ($joined -match 'restore schema double_pinyin => false') { $repro = $true; Write-Host '  命中: restore schema double_pinyin => false  （selectSchema 失败，H-A/H-B 成立）' }
if ($joined -match 'switch schema to double_pinyin => false') { $repro = $true; Write-Host '  命中: switch schema to double_pinyin => false（applyLiveSettings 切换失败）' }
if ($joined -match 'deploy skipped \(fingerprint unchanged\)') { Write-Host '  命中: deploy skipped —— 戳认可但产物可能不齐（对照上面 build 目录里有没有 double_pinyin.schema.yaml）' }
if ($joined -match 'stamp ok but build incomplete') { Write-Host '  命中: stamp ok but build incomplete —— 守卫已触发重部署，看重部署后是否仍失败' }
if ($joined -match 'missing, fallback to luna_pinyin') {
    Write-Host '  命中: fallback to luna_pinyin —— 设置被改成 luna（待办里怀疑的旧路径），需记录这条（2167 行 accessSync 返回值被丢弃）'
}
if ($joined -match 'restore schema double_pinyin => true') { Write-Host '  反证: restore schema => true（引擎接受了方案，症状不在这一段）' }
Write-Host $(if ($repro) { '  PASS（已复现）' } else { '  FAIL（本次未复现，请把 .tmp\repro-*.log 与上面两段状态回传）' })

if (-not $KeepLog -and -not $DryRun) {
    Say '（如需保留设备侧日志：hilog -x > /data/local/tmp/hilog.txt 后 hdc file recv）'
}
exit $(if ($repro) { 0 } else { 1 })