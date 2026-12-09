//
// 把设备上"部署正确"的编译产物抓回来，当作随包预编译索引（包③：冷启动加速）。
//
// 为什么不在构建机上生成：
//   我们手上的 rime-cli 是 plum 的包管理器，不是 deployer；M5 里能编译 OHOS 版 librime 但没有
//   Windows 版。设备上是唯一"装了 essay.txt 且真跑 librime 部署"的环境 —— 所以以设备为准，
//   把那次建好的表抓回来。前提：设备上的表是在 essay.txt 就位时建的（否则表里没有预设词表，
//   就是包②里那个"只有单字"的坑）。
//
// 用法：
//   powershell -File tools\capture-prebuild.ps1 -Device 172.28.117.52:37579
// 之后记得重新 build + install，并把 DATA_VERSION 再加一（脚本会打印提示）。
//
[CmdletBinding()]
param(
  [string]$Device = '172.28.117.52:37579',
  [string]$Package = 'org.hmrime.ime',
  [string]$Hdc = 'D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe',
  # 要抓的表：这些是"按字典编出来的"，抓回来能省掉首次部署的建表时间
  [string[]]$Files = @('luna_pinyin.table.bin', 'luna_pinyin.prism.bin', 'luna_pinyin.reverse.bin', 'double_pinyin.prism.bin')
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$remote = "/data/app/el2/100/base/$Package/haps/entry/files/rime-user/build"
$prebuildDir = Join-Path $root 'entry\src\main\resources\rawfile\rime\prebuild'
$manifestPath = Join-Path $root 'entry\src\main\resources\rawfile\rime\MANIFEST.json'

New-Item -ItemType Directory -Force -Path $prebuildDir | Out-Null

foreach ($f in $Files) {
  $dst = Join-Path $prebuildDir $f
  & $Hdc -t $Device file recv "$remote/$f" $dst 2>&1 | Out-Null
  if (-not (Test-Path $dst) -or (Get-Item $dst).Length -lt 1024) {
    throw "$f 没抓到（设备上可能还没部署完）"
  }
  '抓取 {0} {1} KB' -f $f, [math]::Round((Get-Item $dst).Length / 1KB)
}

# MANIFEST.json 由 gen-manifest.js 重新生成（含每个 bin 的 size+sha256、dataHash、rimeVersion），
# 不要在这里手改字段：清单里的 sha256 是 seedPrebuild 在设备上逐文件校验的依据，手改必然对不上。
& node (Join-Path $root 'tools\gen-manifest.js') --bump | Out-Host
& python (Join-Path $root 'tools\verify-prebuild.py') | Out-Host
if ($LASTEXITCODE -ne 0) {
  throw '预编译数据校验失败：先修数据，再打包'
}

# EngineData.PREBUILD_FILES 同步
$engine = Join-Path $root 'entry\src\main\ets\common\EngineData.ets'
$text = Get-Content $engine -Raw -Encoding UTF8
$block = "export const PREBUILD_FILES: string[] = [`r`n" + (($Files | Sort-Object | ForEach-Object { "  '$_'," }) -join "`r`n") + "`r`n];"
$text = [regex]::Replace($text, 'export const PREBUILD_FILES: string\[\] = \[[\s\S]*?\];', $block, 1)
Set-Content $engine -Value $text -Encoding UTF8 -NoNewline

''
'已更新：rawfile/rime/prebuild、MANIFEST.prebuild/dataVersion、EngineData.PREBUILD_FILES'
'下一步：把 EngineData 里的 DATA_VERSION 加一（让设备重铺并复用这些表），然后 build + install。'