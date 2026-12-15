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
#     删掉 rime-user\build\double_pinyin.schema.yaml（保留 .deployed 戳与其余 build 产物），
#     模拟「部署被杀 / 半成品 build 被戳认可」的现场。
#
#   -Scenario corrupt-build （默认，最稳；2026-12-15 真机取证后新增）
#     只把 rime-user\build\double_pinyin.schema.yaml 写成非法内容：不动指纹、不动用户数据，
#     .deployed 仍命中 → 部署被跳过；产物 >32B 骗过大小判据，直到 selectSchema 加载失败才暴露。
#     这是「设置显示自然码、实际打 luna」的最短路径，恢复只需 -Restore。
#
# 数据根判据（2026-12-15 修正）：不再假设「rime-shared 一定存在」。真实设备出现过
# /data/app/el2/100/base/org.hmrime.ime/files 只有 rime-user、没有 rime-shared 的状态
# （进程仍在用已删除的旧目录），脚本现在会打证据并退出 4，而不是抛错。
#
# 两个场景都会：force-stop → 重新拉起输入法会话（可选 -Carrier 让扩展真正 init）→ 注入
# `bf` 两串键 → 只回传判定所需的 hilog 行与 build 目录指纹，最后打印 PASS=已复现 / FAIL=未复现。
#
# 用法:
#   powershell -NoProfile -ExecutionPolicy Bypass -File scripts\repro-schema-not-applied.ps1
#   powershell ... -Scenario schema-list-missing -Carrier com.example.notepad
#   powershell ... -Scenario stale-build -SkipInstall
#   powershell ... -Restore            # 清 build + .deployed，强制下一次启动重新部署（恢复干净状态）
#   powershell ... -DryRun             # 只打印将执行的命令，不连设备
#   powershell ... -DataRoot /data/app/el2/100/base/org.hmrime.ime/haps/entry/files
#
# 注意：需要设备侧对 /data/app/el2/100/base/org.hmrime.ime/files 有写权限；脚本会先探测，
# 不可写就打印替代做法并退出（不静默失败）。
param(
    [ValidateSet('schema-list-missing', 'stale-build', 'corrupt-build')]
    [string]$Scenario = 'corrupt-build',
    [string]$Serial = '172.28.117.52:37579',
    [string]$Hap = 'entry\build\default\outputs\default\entry-default-signed.hap',
    [string]$Package = 'org.hmrime.ime',
    # 数据根（${rimeFilesRoot}）默认自动探测；探测不到或想手工指定时传这个
    [string]$DataRoot = '',
    # 载体应用（提供输入框的那个 app 的 bundle name）；空则只启动设置页，按键注入可能没有焦点
    [string]$Carrier = '',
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

# rimeFilesRoot 在扩展里可能是应用级 filesDir，也可能是模块级（RimeConfigWriter.rimeFilesRoot 的退路）。
# 判据不能只看「某个固定子目录在不在」：2026-12-15 真机出现过两处都没有 rime-shared 的状态
# （进程还在用已删除的旧目录），这种情况要打证据并退出，不是抛一句「找不到」就完事。
$candidates = @(
    "/data/app/el2/100/base/$Package/files",
    "/data/app/el2/100/base/$Package/haps/entry/files"
)

function Test-HasRime($dir) {
    if ($DryRun) { return $true }
    $probe = HdcShell "ls -d '$dir/rime-shared' '$dir/rime-user' 2>/dev/null"
    return (($probe -join '') -match 'rime-(shared|user)')
}

function Find-RimeRoot {
    if ($DataRoot.Length -gt 0) {
        Say "data root = $DataRoot（-DataRoot 指定）"
        return $DataRoot
    }
    foreach ($c in $candidates) {
        if (Test-HasRime $c) { Say "data root = $c"; return $c }
    }
    # 兜底：/data/app 下按目录名找（只读），容忍 hdc 里 uid/沙箱编号与预期不同
    $found = @(HdcShell "find /data/app -maxdepth 7 -type d \( -name rime-shared -o -name rime-user \) 2>/dev/null | head -n 20")
    $root = @($found | Where-Object { $_ -match '/(rime-shared|rime-user)\s*$' } |
        ForEach-Object { ($_ -replace '/(rime-shared|rime-user)\s*$', '').Trim() } | Select-Object -Unique)
    if ($root.Count -eq 1) { Say "data root = $($root[0])（find 兜底）"; return $root[0] }
    if ($root.Count -gt 1) { Say "候选根不唯一，请用 -DataRoot 指定：$($root -join ', ')" }
    else { Say '两处已知位置与 /data/app 兜底都没找到 rime-shared / rime-user' }
    exit 4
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
$dataRoot = Find-RimeRoot
$sharedDir = "$dataRoot/rime-shared"
$userDir = "$dataRoot/rime-user"

# 数据根完整性：没有 rime-shared 说明该沙箱没跑过 prepareRimeData（EngineData.ets:635-643），
# 或者有进程还在用「已删除」的旧目录 —— 这两种情况都造不出现场，先打证据再退出。
if (-not $DryRun) {
    $lsRoot = @(HdcShell "ls -a '$dataRoot' 2>/dev/null")
    if (($lsRoot -join ' ') -notmatch 'rime-shared') {
        Say "数据根不完整：$dataRoot 下没有 rime-shared。现场证据："
        $lsRoot | Select-Object -First 12 | ForEach-Object { Write-Host "  $_" }
        Say '常见原因：① 该进程从未跑过 doInit（扩展未启动/被系统回收）；② bm install 覆盖后进程没重启，仍在用已删除的旧目录'
        Say "建议：hdc shell aa force-stop $Package，重启载体让它重新 init，再跑本脚本；或 -DataRoot 显式指定"
        exit 4
    }
}

if ($Restore) {
    Say '恢复：删除 build 与 .deployed，让下一次启动重新部署'
    HdcShell "rm -rf '$userDir/build' '$sharedDir/build' '$userDir/.deployed' '$userDir/.deployed-fuzzy'" | Out-Null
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
$before = HdcShell "ls -l '$userDir/build' 2>/dev/null | head -n 20; echo ---; cat '$stampPath' 2>/dev/null; cat '$customPath' 2>/dev/null | head -n 40"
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
        HdcShell "rm -f '$userDir/build/double_pinyin.schema.yaml' '$userDir/build/double_pinyin_fuzhu.schema.yaml' '$sharedDir/build/double_pinyin.schema.yaml' '$sharedDir/build/double_pinyin_fuzhu.schema.yaml'" | Out-Null
    }
    'corrupt-build' {
        # 最稳的「假成功」现场：**不动指纹、不动用户数据**，只把编译产物写成垃圾。
        # 指纹（RimeEngine.fingerprint:783）只看 shared 的 *.schema.yaml/*.dict.yaml 与 userPatchStamp，
        # 不看 build/，所以 .deployed 仍然命中 → 新老代码都会跳过部署；
        # 而产物 >32B 也能骗过 compiledSchemasPresent（只查大小）与 restoreSchema 的存在性检查，
        # 直到 selectSchema 真正加载失败才暴露 —— 正是「设置显示自然码、实际打 luna」的形态。
        Say '把 build/double_pinyin.schema.yaml 写成非法内容（保留 .deployed 戳与用户数据）'
        $garbage = "# hmRime repro: intentionally invalid compiled schema (selectSchema should fail)`n"
        HdcShell "mkdir -p '$userDir/build'" | Out-Null
        Put-File $garbage "$userDir/build/double_pinyin.schema.yaml"
    }
}

# ---- 2. 重启会话并注入按键 ------------------------------------------------------------
Restart-Session
Say '拉起设置页（触发 UIAbility init/部署）'
HdcShell "aa start -a EntryAbility -b $Package" | Out-Null
Start-Sleep -Seconds 2
# 扩展进程（真正跑 librime 的那份）只有输入框获得焦点才启动；没有载体就没有 doInit 日志。
# 真机上「日志里一条部署行都没有」多半就是这步缺了：进程根本没起来/没重启。
if ($Carrier.Length -gt 0) {
    Say "拉起载体 $Carrier（需要它带一个输入框，且键盘已设为 $Package）"
    HdcShell "aa start -b $Carrier" | Out-Null
    Start-Sleep -Seconds 4
} else {
    Say '未指定 -Carrier：只启动了设置页。扩展进程要等某个输入框获得焦点才会 init，'
    Say '  若要在真机上验证方案切换，请手动把焦点放进一个文本框，或加 -Carrier <bundle>。'
}
Start-Sleep -Seconds 1

# MMI 键码：A=2017 起顺推，b=2018 f=2022 n=2030 i=2025
Say '注入 bf（双拼「本/锛」；全拼「bf」无候选）与 ni'
foreach ($code in @(2018, 2022)) { HdcShell "uitest uiInput keyEvent $code" | Out-Null }
Start-Sleep -Milliseconds 300
$bfLog = Dump-Logs 'bf' @('dirs filesDir=', 'dirs userList=', 'dirs menu/page_size=',
    'initEngine=', 'deployEngine=', 'deploy skipped', 'stamp ok but build incomplete',
    'restore modes', 'restore schema', 'schema switch failed',
    'missing, fallback to luna_pinyin', 'stage=yaml-copy', 'shared files=',
    'prebuild stamp changed', 'selftest n consumed', 'preedit=')

# ---- 3. 判定 -------------------------------------------------------------------------
$joined = ($bfLog -join "`n")
$after = HdcShell "ls -l '$userDir/build' 2>/dev/null | head -n 20; echo ---; cat '$stampPath' 2>/dev/null"
Say '复现后状态：'
$after | Select-Object -First 16 | ForEach-Object { Write-Host "  $_" }

Write-Host ''
Write-Host '[repro] ===== 判定 ====='
$repro = $false
if ($joined -match 'restore schema double_pinyin => false') { $repro = $true; Write-Host '  命中: restore schema double_pinyin => false（selectSchema 失败，H-A/H-B 成立）' }
if ($joined -match 'schema switch failed: want=double_pinyin') { $repro = $true; Write-Host '  命中: schema switch failed: want=double_pinyin —— 已上报（修2 生效）' }
if ($joined -match 'restore schema double_pinyin not switched yet') { Write-Host '  命中: not switched yet —— 走了重试（修2 生效），看后面是否 => true' }
if ($joined -match 'deploy skipped \(fingerprint unchanged\)') { Write-Host '  命中: deploy skipped —— 戳认可但产物可能不齐（对照 build 目录里 double_pinyin.schema.yaml 是否可用）' }
if ($joined -match 'stamp ok but build incomplete') { Write-Host '  命中: stamp ok but build incomplete —— 守卫已触发重部署（修1 的判据生效），看重部署后是否仍失败' }
if ($joined -match 'compiled schema missing|compiled schema too small') { Write-Host '  命中: compiled schema missing/too small —— 新判据按 build/<id>.schema.yaml 判活（修1 生效）' }
if ($joined -match 'missing, fallback to luna_pinyin') {
    Write-Host '  命中: fallback to luna_pinyin —— 源方案确实不在沙箱，设置被降级（现仅在「源缺失」分支可达）'
}
if ($joined -match 'restore schema double_pinyin => true') { Write-Host '  反证: restore schema => true（引擎接受了方案，症状不在这一段）' }
if ($joined -match 'dirs filesDir=') { Write-Host '  证据: 上面 dirs 行给出 filesDir/appFiles/进程名与 user 目录，跨进程沙箱差异看这行' }
Write-Host $(if ($repro) { '  PASS（已复现）' } else { '  FAIL（本次未复现，请把 .tmp\repro-*.log 与上面两段状态回传）' })

if (-not $KeepLog -and -not $DryRun) {
    Say '（如需保留设备侧日志：hilog -x > /data/local/tmp/hilog.txt 后 hdc file recv）'
}
exit $(if ($repro) { 0 } else { 1 })