# 交叉编译 librime 及其依赖（Windows 宿主 → HarmonyOS arm64-v8a）
#
# 前置：D:\ohsdk 目录联接指向 DevEco SDK 的 native 目录（见 docs/交叉编译环境.md）
# 用法：powershell -ExecutionPolicy Bypass -File scripts\build-rime-deps.ps1
#
# 产物：third_party\rime-prebuilt\<arch>\{include,lib}
$ErrorActionPreference = 'Stop'

$Root      = Split-Path -Parent $PSScriptRoot
$Arch      = if ($env:OHOS_ARCH) { $env:OHOS_ARCH } else { 'arm64-v8a' }
$SDK       = if ($env:OHOS_SDK_LINK) { $env:OHOS_SDK_LINK } else { 'D:\ohsdk' }
$Src       = Join-Path $Root 'third_party\src'
$Work      = Join-Path $Root 'third_party\build'
$Prefix    = Join-Path $Root "third_party\rime-prebuilt\$Arch"
$LogDir    = Join-Path $Root '.tmp\build-logs'
$Toolchain = Join-Path $SDK 'build\cmake\ohos.toolchain.cmake'

$DevEco    = 'D:\Program Files\Huawei\DevEco Studio'
$CMake     = Join-Path $DevEco 'sdk\default\openharmony\native\build-tools\cmake\bin\cmake.exe'
$NinjaDir  = Split-Path $CMake
$env:PATH  = "$NinjaDir;$(Join-Path $SDK 'llvm\bin');$env:PATH"

New-Item -ItemType Directory -Force -Path $Work, $Prefix, $LogDir, (Join-Path $Prefix 'include'), (Join-Path $Prefix 'lib') | Out-Null

$CommonArgs = @(
    '-G', 'Ninja',
    "-DCMAKE_TOOLCHAIN_FILE=$Toolchain",
    "-DOHOS_ARCH=$Arch",
    '-DOHOS_STL=c++_static',
    '-DCMAKE_BUILD_TYPE=Release',
    '-DCMAKE_POSITION_INDEPENDENT_CODE=ON',
    '-DCMAKE_INSTALL_PREFIX=' + $Prefix,
    '-DBUILD_SHARED_LIBS=OFF',
    '-DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=BOTH',
    '-DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH'
)

function Step([string]$Name, [scriptblock]$Body) {
    Write-Host ""
    Write-Host "=== $Name ===" -ForegroundColor Cyan
    $sw = [Diagnostics.Stopwatch]::StartNew()
    & $Body
    if ($LASTEXITCODE -ne 0 -and $null -ne $LASTEXITCODE) {
        throw "step '$Name' failed with exit code $LASTEXITCODE"
    }
    $sw.Stop()
    Write-Host ("=== {0} done in {1:n0}s ===" -f $Name, $sw.Elapsed.TotalSeconds) -ForegroundColor Green
}

function Configure([string]$Name, [string]$SrcDir, [string[]]$Extra) {
    $build = Join-Path $Work "ohos-$Name"
    $log = Join-Path $LogDir "$Name-configure.log"
    & $CMake -S $SrcDir -B $build @CommonArgs @Extra 2>&1 | Tee-Object -FilePath $log | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "configure $Name failed, see $log" }
    return $build
}

function BuildAndLog([string]$Name, [string]$BuildDir, [string[]]$Targets) {
    $log = Join-Path $LogDir "$Name.log"
    $cmakeArgs = @('--build', (Join-Path $Work "ohos-$BuildDir"), '--parallel', '8')
    $cmakeArgs = @('--build', $BuildDir, '--parallel', '8')
    foreach ($t in $Targets) { $cmakeArgs += @('--target', $t) }
    & $CMake @cmakeArgs 2>&1 | Tee-Object -FilePath $log | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "build $Name failed, see $log" }
}

function FindArtifact([string]$BuildDir, [string]$Name) {
    $hits = Get-ChildItem -Path $BuildDir -Recurse -File -Include "$Name", "lib$Name.a", "$Name.lib" -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in '.a', '.lib' }
    return $hits | Select-Object -First 1
}

function Publish([string]$Artifact, [string[]]$IncludeDirs) {
    if (-not $Artifact) { throw "artifact not found" }
    Copy-Item $Artifact -Destination (Join-Path $Prefix 'lib') -Force
    foreach ($inc in $IncludeDirs) {
        if (Test-Path $inc) {
            Copy-Item (Join-Path $inc '*') -Destination (Join-Path $Prefix 'include') -Recurse -Force
        }
    }
    Write-Host ("published {0}" -f $Artifact.Name)
}

# ---------------------------------------------------------------- 0. Boost 头文件
Step 'boost (headers only)' {
    $boostTar = Join-Path $Src 'boost_1_86_0.tar.gz'
    $boostDir = Join-Path $Src 'boost_1_86_0'
    if (-not (Test-Path $boostDir)) {
        if (-not (Test-Path $boostTar)) { throw "missing $boostTar, download it first" }
        & tar.exe -xzf $boostTar -C $Src
        if ($LASTEXITCODE -ne 0) { throw 'extract boost failed' }
    }
    $dst = Join-Path $Prefix 'include\boost'
    if (-not (Test-Path $dst)) {
        Copy-Item (Join-Path $boostDir 'boost') -Destination (Join-Path $Prefix 'include') -Recurse -Force
    }
    # boost/config 等目录随 boost 一起复制，这里只校验
    if (-not (Test-Path (Join-Path $Prefix 'include\boost\version.hpp'))) { throw 'boost headers missing' }
}

# ---------------------------------------------------------------- 1. yaml-cpp
Step 'yaml-cpp' {
    $build = Configure 'yaml-cpp' (Join-Path $Src 'yaml-cpp-0.8.0') @(
        '-DYAML_CPP_BUILD_TESTS=OFF',
        '-DYAML_CPP_BUILD_TOOLS=OFF',
        '-DYAML_CPP_BUILD_CONTRIB=OFF',
        '-DYAML_CPP_INSTALL=OFF'
    )
    BuildAndLog 'yaml-cpp' $build @('yaml-cpp')
    Publish (FindArtifact $build 'yaml-cpp') @((Join-Path $Src 'yaml-cpp-0.8.0\include'))
}

# ---------------------------------------------------------------- 2. leveldb
Step 'leveldb' {
    $build = Configure 'leveldb' (Join-Path $Src 'leveldb-1.23') @(
        '-DLEVELDB_BUILD_TESTS=OFF',
        '-DLEVELDB_BUILD_BENCHMARKS=OFF',
        '-DINSTALL_HEADERS=ON'
    )
    BuildAndLog 'leveldb' $build @('leveldb')
    Publish (FindArtifact $build 'leveldb') @((Join-Path $Src 'leveldb-1.23\include'))
}

# ---------------------------------------------------------------- 3. marisa-trie
Step 'marisa-trie' {
    $build = Configure 'marisa' (Join-Path $Src 'marisa-trie-master') @('-DBUILD_TESTING=OFF')
    BuildAndLog 'marisa' $build @('marisa')
    Publish (FindArtifact $build 'marisa') @((Join-Path $Src 'marisa-trie-master\include'))
}

# ---------------------------------------------------------------- 4. OpenCC（只编库，不生成词典）
Step 'opencc' {
    $build = Configure 'opencc' (Join-Path $Src 'OpenCC-ver.1.1.9') @(
        '-DBUILD_TESTING=OFF',
        '-DBUILD_DOCUMENTATION=OFF',
        '-DENABLE_GTEST=OFF'
    )
    BuildAndLog 'opencc' $build @('libopencc')
    Publish (FindArtifact $build 'opencc') @((Join-Path $Src 'OpenCC-ver.1.1.9\src'))
}

# ---------------------------------------------------------------- 5. librime
Step 'librime' {
    $build = Configure 'librime' (Join-Path $Src 'librime-1.17.0') @(
        '-DBUILD_STATIC=ON',
        '-DBUILD_SHARED_LIBS=OFF',
        '-DBUILD_TEST=OFF',
        '-DBUILD_DATA=OFF',
        '-DBUILD_SAMPLE=OFF',
        '-DENABLE_LOGGING=OFF',
        '-DENABLE_THREADING=ON',
        '-DENABLE_TIMESTAMP=OFF',
        '-DBUILD_MERGED_PLUGINS=ON',
        "-DBOOST_ROOT=$(Join-Path $Prefix 'include')",
        "-DYamlCpp_INCLUDE_PATH=$(Join-Path $Prefix 'include')",
        "-DYamlCpp_LIBRARY=$(Join-Path $Prefix 'lib\libyaml-cpp.a')",
        "-DLevelDb_INCLUDE_PATH=$(Join-Path $Prefix 'include')",
        "-DLevelDb_LIBRARY=$(Join-Path $Prefix 'lib\libleveldb.a')",
        "-DMarisa_INCLUDE_PATH=$(Join-Path $Prefix 'include')",
        "-DMarisa_LIBRARY=$(Join-Path $Prefix 'lib\libmarisa.a')",
        "-DOpencc_INCLUDE_PATH=$(Join-Path $Prefix 'include')",
        "-DOpencc_LIBRARY=$(Join-Path $Prefix 'lib\libopencc.a')",
        "-DCMAKE_CXX_FLAGS=-isystem $(Join-Path $Prefix 'include')"
    )
    BuildAndLog 'librime' $build @('rime')
    $art = Get-ChildItem -Path $build -Recurse -File -Include 'librime*.a' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $art) {
        $art = Get-ChildItem -Path $build -Recurse -File -Include 'lib*.a' -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    Publish $art @((Join-Path $Src 'librime-1.17.0\src'), (Join-Path $Src 'librime-1.17.0\include'))
}

Write-Host ""
Write-Host "all done. prebuilt at $Prefix" -ForegroundColor Green
Get-ChildItem (Join-Path $Prefix 'lib') | Select-Object Name, Length | Format-Table -AutoSize