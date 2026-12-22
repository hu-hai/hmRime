# 交叉编译 librime 及其依赖（Windows 宿主 → HarmonyOS arm64-v8a）
#
# 前置：D:\ohsdk 目录联接指向 DevEco SDK 的 native 目录（见 docs/交叉编译环境.md）
# 用法：powershell -ExecutionPolicy Bypass -File scripts\build-rime-deps.ps1
#
# 产物：third_party\rime-prebuilt\<arch>\{include,lib}
$ErrorActionPreference = 'Continue'

$Root      = Split-Path -Parent $PSScriptRoot
$Arch      = if ($env:OHOS_ARCH) { $env:OHOS_ARCH } else { 'arm64-v8a' }
$SDK       = if ($env:OHOS_SDK_LINK) { $env:OHOS_SDK_LINK } else { 'D:\ohsdk' }
$Src       = Join-Path $Root 'third_party\src'
$Work      = Join-Path $Root 'third_party\build'
$Prefix    = Join-Path $Root "third_party\rime-prebuilt\$Arch"
$LogDir    = Join-Path $Root '.tmp\build-logs'
$Toolchain = Join-Path $SDK 'build\cmake\ohos.toolchain.cmake'

$DevEco    = 'C:\Program Files\Huawei\DevEco Studio'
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
    '-DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=BOTH',
    '-DCMAKE_C_FLAGS=-Wno-error=unused-command-line-argument',
    '-DCMAKE_CXX_FLAGS=-Wno-error=unused-command-line-argument'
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
    if (-not (Test-Path (Join-Path $Prefix 'include\boost\version.hpp'))) { throw 'boost headers missing' }
    $rel = 'boost\core\detail\sp_thread_sleep.hpp'
    foreach ($base in @($boostDir, (Join-Path $Prefix 'include'))) {
        $f = Join-Path $base $rel
        if (Test-Path $f) {
            $c = [System.IO.File]::ReadAllText($f)
            $c2 = $c.Replace('#if defined(BOOST_HAS_PTHREADS) && !defined(__ANDROID__)', '#if defined(BOOST_HAS_PTHREADS) && !defined(__ANDROID__) && !defined(__OHOS__)')
            if ($c2 -ne $c) { [System.IO.File]::WriteAllText($f, $c2, (New-Object System.Text.UTF8Encoding($false))) }
        }
    }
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

# ---------------------------------------------------------------- 4. OpenCC
Step 'opencc' {
    $build = Configure 'opencc' (Join-Path $Src 'OpenCC-ver.1.1.9') @(
        '-DBUILD_TESTING=OFF',
        '-DBUILD_DOCUMENTATION=OFF',
        '-DENABLE_GTEST=OFF'
    )
    BuildAndLog 'opencc' $build @('libopencc')
    $art = FindArtifact $build 'opencc'
    if (-not $art) { throw 'opencc artifact not found' }
    Copy-Item $art -Destination (Join-Path $Prefix 'lib') -Force
    $ocInc = Join-Path $Prefix 'include\opencc'
    New-Item -ItemType Directory -Force -Path $ocInc | Out-Null
    Get-ChildItem (Join-Path $Src 'OpenCC-ver.1.1.9\src') -File |
        Where-Object { $_.Extension -in '.h', '.hpp' -and $_.Name -notlike '*Test*' } |
        ForEach-Object { Copy-Item $_.FullName -Destination $ocInc -Force }
    Write-Host ('published {0}' -f $art.Name)
}

# ---------------------------------------------------------------- 4b. glog
Step 'glog' {
    $glog = Join-Path $Src 'glog-0.7.1'
    if (-not (Test-Path $glog)) {
        $zip = Join-Path (Join-Path $Root '.tmp') 'glog.tar.gz'
        curl.exe -L --retry 3 -o $zip 'https://codeload.github.com/google/glog/tar.gz/refs/tags/v0.7.1'
        & 'C:\Windows\System32\tar.exe' xf $zip -C $Src
    }
    $build = Configure 'glog' $glog @(
        '-DBUILD_SHARED_LIBS=OFF',
        '-DWITH_GFLAGS=OFF',
        '-DWITH_GTEST=OFF',
        '-DBUILD_TESTING=OFF',
        '-DWITH_SYMBOLIZE=OFF',
        '-DWITH_UNWIND=OFF'
    )
    BuildAndLog 'glog' $build @()
    $inc = Join-Path $Prefix 'include\glog'
    New-Item -ItemType Directory -Force $inc | Out-Null
    Copy-Item (Join-Path $glog 'src\glog\*.h') $inc -Force
    Copy-Item (Join-Path $build 'glog\export.h') $inc -Force
    Publish (FindArtifact $build 'glog')
}

# ---------------------------------------------------------------- 4c. lua 5.4
Step 'lua' {
    $luaSrc = Join-Path $Src 'lua-5.4.7'
    if (-not (Test-Path $luaSrc)) {
        $tar = Join-Path (Join-Path $Root '.tmp') 'lua-5.4.7.tar.gz'
        curl.exe -L --retry 3 -o $tar 'https://www.lua.org/ftp/lua-5.4.7.tar.gz'
        & 'C:\Windows\System32\tar.exe' xzf $tar -C $Src
    }
    $build = Configure 'lua' (Join-Path $Root 'third_party\cmake\lua') @()
    BuildAndLog 'lua' $build @('lua')
    $art = Join-Path $build 'liblua.a'
    if (-not (Test-Path $art)) { throw 'liblua.a not found' }
    Copy-Item $art -Destination (Join-Path $Prefix 'lib') -Force
    $luaInc = Join-Path $Prefix 'include\lua'
    New-Item -ItemType Directory -Force -Path $luaInc | Out-Null
    Copy-Item (Join-Path $luaSrc 'src\*.h') -Destination $luaInc -Force
    Copy-Item (Join-Path $luaSrc 'src\*.hpp') -Destination $luaInc -Force -ErrorAction SilentlyContinue
    Write-Host 'published liblua.a'
}

# ---------------------------------------------------------------- 4d. librime-lua plugin
Step 'lua-plugin' {
    $pluginSrc = Join-Path $Src 'librime-lua-master'
    if (-not (Test-Path $pluginSrc)) {
        $tar = Join-Path (Join-Path $Root '.tmp') 'librime-lua.tar.gz'
        curl.exe -L --retry 3 -o $tar 'https://codeload.github.com/hchunhui/librime-lua/tar.gz/refs/heads/master'
        & 'C:\Windows\System32\tar.exe' xzf $tar -C $Src
    }
    $dst = Join-Path $Src 'librime-1.18.0\plugins\lua'
    if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    Copy-Item (Join-Path $pluginSrc 'src\*') -Destination $dst -Recurse -Force
    Copy-Item (Join-Path $Root 'third_party\cmake\lua-plugin\CMakeLists.txt') -Destination $dst -Force
    Write-Host ('prepared plugin at {0}' -f $dst)
}

# ---------------------------------------------------------------- 4e. librime-octagram plugin
Step 'octagram-plugin' {
    $pluginSrc = Join-Path $Src 'librime-octagram-master'
    if (-not (Test-Path $pluginSrc)) {
        $tar = Join-Path (Join-Path $Root '.tmp') 'librime-octagram.tar.gz'
        curl.exe -L --retry 3 -o $tar 'https://codeload.github.com/lotem/librime-octagram/tar.gz/refs/heads/master'
        & 'C:\Windows\System32\tar.exe' xzf $tar -C $Src
    }
    $dst = Join-Path $Src 'librime-1.18.0\plugins\octagram'
    if (Test-Path $dst) { Remove-Item $dst -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    Copy-Item (Join-Path $pluginSrc 'src\*') -Destination $dst -Recurse -Force
    Copy-Item (Join-Path $Root 'third_party\cmake\octagram-plugin\CMakeLists.txt') -Destination $dst -Force
    Write-Host ('prepared plugin at {0}' -f $dst)
}

# ---------------------------------------------------------------- 5. librime
Step 'librime' {
    $build = Configure 'librime' (Join-Path $Src 'librime-1.18.0') @(
        '-DBUILD_STATIC=ON',
        '-DBUILD_SHARED_LIBS=OFF',
        '-DBUILD_TEST=OFF',
        '-DBUILD_DATA=OFF',
        '-DBUILD_SAMPLE=OFF',
        '-DENABLE_LOGGING=ON',
        '-DENABLE_THREADING=ON',
        '-DENABLE_TIMESTAMP=OFF',
        '-DBUILD_MERGED_PLUGINS=ON',
        "-DBOOST_ROOT=$(Join-Path $Prefix 'include')",
        "-DBoost_INCLUDE_DIR=$(Join-Path $Prefix 'include')",
        '-DGlog_STATIC=ON',
        "-DGlog_INCLUDE_PATH=$(Join-Path $Prefix 'include')",
        "-DGlog_LIBRARY=$(Join-Path $Prefix 'lib\libglog.a')",
        "-DYamlCpp_NEW_API=$(Join-Path $Prefix 'include')",
        "-DYamlCpp_INCLUDE_PATH=$(Join-Path $Prefix 'include')",
        "-DYamlCpp_LIBRARY=$(Join-Path $Prefix 'lib\libyaml-cpp.a')",
        "-DLevelDb_INCLUDE_PATH=$(Join-Path $Prefix 'include')",
        "-DLevelDb_LIBRARY=$(Join-Path $Prefix 'lib\libleveldb.a')",
        "-DMarisa_INCLUDE_PATH=$(Join-Path $Prefix 'include')",
        "-DMarisa_LIBRARY=$(Join-Path $Prefix 'lib\libmarisa.a')",
        "-DOpencc_INCLUDE_PATH=$(Join-Path $Prefix 'include')",
        "-DOpencc_LIBRARY=$(Join-Path $Prefix 'lib\libopencc.a')",
        "-DLUA_INCLUDE_DIR=$(Join-Path $Prefix 'include\lua')",
        "-DLUA_LIBRARY=$(Join-Path $Prefix 'lib\liblua.a')",
        "-DCMAKE_CXX_FLAGS=-Wno-error=unused-command-line-argument -isystem $(Join-Path $Prefix 'include')"
    )
    BuildAndLog 'librime' $build @('librime.a')
    $art = Get-ChildItem -Path $build -Recurse -File -Include 'librime*.a' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $art) {
        $art = Get-ChildItem -Path $build -Recurse -File -Include 'lib*.a' -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if (-not $art) { throw 'librime artifact not found' }
    Copy-Item $art -Destination (Join-Path $Prefix 'lib') -Force
    $librimeSrc = Join-Path $Src 'librime-1.18.0'
    Copy-Item (Join-Path $librimeSrc 'include\*') -Destination (Join-Path $Prefix 'include') -Recurse -Force
    Get-ChildItem (Join-Path $librimeSrc 'src') -Recurse -File -Filter '*.h' |
        ForEach-Object {
            $rel = $_.FullName.Substring((Join-Path $librimeSrc 'src').Length + 1)
            $dest = [System.IO.Path]::Combine($Prefix, 'include', $rel)
            $destDir = Split-Path $dest -Parent
            if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Force -Path $destDir | Out-Null }
            Copy-Item $_.FullName -Destination $dest -Force
        }
    $spdlogLib = Get-ChildItem -Path $build -Recurse -File -Filter 'libspdlog.a' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($spdlogLib) {
        Copy-Item $spdlogLib.FullName -Destination (Join-Path $Prefix 'lib') -Force
        Write-Host 'published libspdlog.a'
    }
    Write-Host ('published {0}' -f $art.Name)
}

Write-Host ""
Write-Host "all done. prebuilt at $Prefix" -ForegroundColor Green
Get-ChildItem (Join-Path $Prefix 'lib') | Select-Object Name, Length | Format-Table -AutoSize