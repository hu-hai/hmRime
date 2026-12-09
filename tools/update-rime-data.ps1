# 用官方 rime-cli（plum 2.0）生产输入法数据，并同步进应用 rawfile。
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\tools\update-rime-data.ps1
#   powershell ... -File .\tools\update-rime-data.ps1 -SkipDownload
#
# 依赖：.tmp\rime-cli\rime.exe（首次运行会自动下载官方 release）
$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $PSScriptRoot
$Cli = Join-Path $Root '.tmp\rime-cli\rime.exe'
$Workspace = Join-Path $Root '.tmp\rimehome2'  # 已缓存配方包的官方工作区（首次会自动下载）
$Target = Join-Path $Root 'entry\src\main\resources\rawfile\rime'
$SkipDownload = $args -contains '-SkipDownload'

# 随包发布的方案：朙月拼音（全拼）+ 自然码双拼；双拼的 stroke 反查会被自动带上
$Recipes = @('luna-pinyin', 'double-pinyin')
$Schemata = @('double_pinyin', 'luna_pinyin')
$Files = @(
  'default.yaml', 'default.custom.yaml', 'key_bindings.yaml', 'symbols.yaml', 'punctuation.yaml', 'pinyin.yaml',
  'essay.txt',
  'luna_pinyin.schema.yaml', 'luna_pinyin.dict.yaml',
  'double_pinyin.schema.yaml',
  'stroke.schema.yaml', 'stroke.dict.yaml'
)

function Step([string]$name, [scriptblock]$body) {
  Write-Host "==> $name" -ForegroundColor Cyan
  & $body
  if ($LASTEXITCODE -ne 0) { throw "$name failed (exit $LASTEXITCODE)" }
}

if (-not (Test-Path $Cli)) {
  $zip = Join-Path $Root '.tmp\rime-cli.zip'
  New-Item -ItemType Directory -Force -Path (Split-Path $Cli) | Out-Null
  curl.exe -sL -o $zip 'https://github.com/lotem/rime-cli/releases/download/v0.1.1/rime-cli-Windows.zip'
  Expand-Archive $zip -DestinationPath (Split-Path $Cli) -Force
}

$env:RIME_WORKSPACE = $Workspace
New-Item -ItemType Directory -Force -Path $Target | Out-Null

if (-not $SkipDownload) {
  Step '安装配方（含依赖）' { & $Cli install @Recipes | Out-Null; $global:LASTEXITCODE = 0 }
}
Step '设定方案列表' { & $Cli add @Schemata | Out-Null; $global:LASTEXITCODE = 0 }
Step '编译固件（rime build）' { & $Cli build | Out-Null; $global:LASTEXITCODE = 0 }

$Src = Join-Path $Workspace 'src'
$copied = @()
foreach ($f in $Files) {
  $from = Join-Path $Src $f
  if (-not (Test-Path $from)) { Write-Warning "缺少 $f，跳过"; continue }
  Copy-Item $from (Join-Path $Target $f) -Force
  $copied += $f
}

# 词频权重：官方 dict.yaml 只有「词+码」两列，librime 会给缺权重的行按 essay
# 预设词表兜底、查不到就是 0（约 1/3 的冷僻字词统一沉底）。这里用
# tools/add-dict-weights.py 补第三列绝对权重（jieba MIT 词频为主，essay.txt 兜底）。
# 脚本幂等：已经带第三列的行一律不动，所以重复跑不会叠加。
$dict = Join-Path $Target 'luna_pinyin.dict.yaml'
if (Test-Path $dict) {
  $jieba = Join-Path $Root '.tmp\freq\jieba-dict.txt'
  $pyArgs = @((Join-Path $Root 'tools\add-dict-weights.py'))
  if (Test-Path $jieba) { $pyArgs += @('--jieba', $jieba) } else { Write-Warning '缺少 .tmp\freq\jieba-dict.txt：只用 essay.txt 兜底，覆盖率会掉到约 28%' }
  if (Get-Command python -ErrorAction SilentlyContinue) {
    Step '补词频权重' { & python @pyArgs | Out-Host; $global:LASTEXITCODE = 0 }
  } else { Write-Warning '没有 python：dict.yaml 不带词频权重，候选排序会退化成 essay/0 权重' }
}

# 方案补丁（custom patch）：官方 schema 会被本脚本覆盖，lua 挂载一律写在 *.custom.yaml 里
foreach ($extra in @('double_pinyin.custom.yaml', 'luna_pinyin.custom.yaml')) {
  $p = Join-Path $Target $extra
  if (Test-Path $p) { $copied += $extra } else { Write-Warning "缺少 $extra，lua 翻译器不会生效" }
}

# lua 脚本：随包分发的 librime-lua 示例（rawfile/rime/lua/ 下已 vendored）
$luaDir = Join-Path $Target 'lua'
if (Test-Path $luaDir) {
  foreach ($lf in (Get-ChildItem $luaDir -Filter '*.lua')) {
    $copied += 'lua/' + $lf.Name
  }
}

# opencc 数据（官方 prelude 不含，沿用仓库内已有的一套）
$opencc = Join-Path $Target 'opencc'
if (-not (Test-Path $opencc)) { Write-Warning '缺少 opencc 目录，简化字过滤会失效' }

# 生成清单，替代手写白名单；同时算出数据指纹（dataVersion）：
# 应用侧拿它做「要不要重新部署」的判断，改了数据而忘记改常量这类漏部署就不会再发生。
$pairs = @()
foreach ($f in $copied) { $pairs += "${f}:$((Get-Item (Join-Path $Target $f)).Length)" }
$openccDir = Join-Path $Target 'opencc'
if (Test-Path $openccDir) {
  foreach ($f in (Get-ChildItem $openccDir -File | Sort-Object Name)) { $pairs += "opencc/$($f.Name):$($f.Length)" }
}
$pairs = $pairs | Sort-Object
$joined = [string]::Join("`n", $pairs)
$sha = [System.Security.Cryptography.SHA256]::Create()
$bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($joined))
$dataVersion = -join ($bytes[0..5] | ForEach-Object { $_.ToString('x2') })
$manifest = @{ generated = (Get-Date).ToString('s'); dataVersion = $dataVersion; files = $copied }
$json = $manifest | ConvertTo-Json -Depth 4
$utf8 = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $Target 'MANIFEST.json'), $json, $utf8)

Write-Host "同步完成：$($copied.Count) 个文件 -> $Target（dataVersion=$dataVersion）" -ForegroundColor Green
$copied | ForEach-Object { "  $_" }