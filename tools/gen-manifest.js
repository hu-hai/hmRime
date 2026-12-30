/**
 * 生成 rawfile/rime/MANIFEST.json。
 *
 * 这个文件是「随包数据的版本戳 + 可信清单」，应用侧读它决定铺哪些文件、
 * 要不要重新部署、预编译索引可不可信。任何改动 rawfile/rime 下数据的操作之后
 * 都必须跑一次本脚本，否则设备会继续用旧数据（之前 page_size 改了不生效就是漏了这步）。
 *
 * 字段：
 *   dataVersion  手写/继承的版本串（.data-version 戳用它判断要不要重铺沙箱数据目录）
 *   dataHash     内容指纹（文件清单 + 各文件字节数 + prebuild sha256），用来发现
 *                「数据变了但 dataVersion 没改」；verify-prebuild.py 会拿它做硬校验
 *   rimeVersion  生成这些索引的 librime 版本，取自 third_party 的 CMakeLists；
 *                引擎换版本时 .table.bin 的 format 可能不兼容（table.cc 会 Load 失败），
 *                所以它必须参与 seedPrebuild 的戳，换版本就重铺
 *   files        要铺到 rime-shared 的 yaml/词典（prebuild、opencc 另算）
 *   prebuild     随包索引：名字 + 字节数 + sha256（seedPrebuild 逐文件校验）
 *
 * 用法：
 *   node tools/gen-manifest.js              # 保留现有 dataVersion，数据变了只警告
 *   node tools/gen-manifest.js --bump       # 数据变了就把 dataVersion 改成 d<内容哈希>，
 *                                           # 由 tools/update-rime-data.ps1 使用
 */
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const root = path.resolve(__dirname, '..');
const rimeDir = path.join(root, 'entry/src/main/resources/rawfile/rime');
const prebuildDir = path.join(rimeDir, 'prebuild');
const manifestPath = path.join(rimeDir, 'MANIFEST.json');
const librimeCMake = path.join(root, 'third_party/src/librime-1.18.0/CMakeLists.txt');

const bump = process.argv.indexOf('--bump') >= 0;
const skipDirs = new Set(['prebuild', 'opencc']);

function sha256(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

function listFiles(dir, base) {
  const out = [];
  for (const name of fs.readdirSync(dir).sort()) {
    const full = path.join(dir, name);
    const rel = base ? `${base}/${name}` : name;
    const st = fs.statSync(full);
    if (st.isDirectory()) {
      if (!base && skipDirs.has(name)) {
        continue;
      }
      out.push(...listFiles(full, rel));
    } else if (rel !== 'MANIFEST.json') {
      out.push(rel);
    }
  }
  return out;
}

function readRimeVersion() {
  // 有些检出（如本机精简工作区）只带 prebuilt、没有 librime 源码树：
  // 这时沿用现有 MANIFEST.json 里的 rimeVersion，避免只为生成清单而误报失败。
  if (!fs.existsSync(librimeCMake)) {
    try {
      const prev = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
      if (prev.rimeVersion) {
        return prev.rimeVersion;
      }
    } catch (e) {
      // 落到下面统一报错
    }
    throw new Error(`librime source missing (${librimeCMake}) and MANIFEST.rimeVersion unavailable`);
  }
  const cmake = fs.readFileSync(librimeCMake, 'utf8');
  const m = /set\(rime_version\s+([0-9][0-9A-Za-z.\-]*)\)/.exec(cmake);
  if (!m) {
    throw new Error(`cannot find rime_version in ${librimeCMake}`);
  }
  return m[1];
}

const files = listFiles(rimeDir, '');
const prebuildNames = fs.existsSync(prebuildDir)
  ? fs.readdirSync(prebuildDir).filter((n) => n.endsWith('.bin')).sort()
  : [];

const prebuild = prebuildNames.map((name) => {
  const full = path.join(prebuildDir, name);
  return { name, size: fs.statSync(full).size, sha256: sha256(full) };
});

// 内容指纹：每个文件「名字 + sha256」（yaml/opencc 全量哈希，prebuild 另加 size）。
// 为什么不是「名字+字节数」：改繁体→简体、改 page_size 这类等长编辑不会改变字节数，
// 只按大小算指纹会漏掉，设备永远不重铺（本次「方案名全面简体化」就撞上了）。
const parts = [];
for (const rel of files) {
  parts.push(`${rel}:${sha256(path.join(rimeDir, rel))}`);
}
const openccDir = path.join(rimeDir, 'opencc');
if (fs.existsSync(openccDir)) {
  for (const name of fs.readdirSync(openccDir).sort()) {
    const full = path.join(openccDir, name);
    if (fs.statSync(full).isFile()) {
      parts.push(`opencc/${name}:${sha256(full)}`);
    }
  }
}
for (const p of prebuild) {
  parts.push(`prebuild/${p.name}:${p.size}:${p.sha256}`);
}
parts.sort();
const dataHash = crypto.createHash('sha256').update(parts.join('|')).digest('hex');

let previous = {};
try {
  previous = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
} catch (e) {
  previous = {};
}

if (previous.dataHash && previous.dataHash !== dataHash && !bump) {
  console.warn('WARN: rawfile 数据内容已变化，但 dataVersion 未更新，设备不会重铺。');
  console.warn('      手动改 dataVersion，或跑 `node tools/gen-manifest.js --bump`。');
}

let dataVersion = previous.dataVersion;
if (bump && (!dataVersion || previous.dataHash !== dataHash)) {
  dataVersion = `d${dataHash.slice(0, 12)}`;
}
if (!dataVersion) {
  dataVersion = `d${dataHash.slice(0, 12)}`;
}

const manifest = {
  generated: new Date().toISOString().slice(0, 19),
  dataVersion,
  dataHash,
  rimeVersion: readRimeVersion(),
  files,
  // opencc 不进 files：opencc 目录要整份铺到 rime-shared/opencc，但它的
  // 内容是第三方数据（随 librime 上游、OpenCC 1.4.x 的 darts 词典），不适合混在
  // 「我们写的 yaml」清单里，这里单列一份带哈希的清单，供审计/同步核对。
  opencc: fs.existsSync(openccDir)
    ? fs.readdirSync(openccDir).filter((n) => fs.statSync(path.join(openccDir, n)).isFile())
      .sort().map((name) => {
        const full = path.join(openccDir, name);
        return { name, size: fs.statSync(full).size, sha256: sha256(full) };
      })
    : [],
  openccSource: 'OpenCC 1.4.2 (darts ocd2, OPENCC_ENABLE_DARTS); s2t/t2s 随 librime，' +
    't2tw/t2hk 与其 Variants* 词典取自 python-opencc 1.4.2 wheel 的 share/opencc（同源同 build）。' +
    'opencc 仅包含当前随包方案（luna_pinyin 等）实际引用的转换链：s2t.json 缺 ST* 三份（≈1MB）' +
    '是因为没有方案引用它，不是缺失',
  prebuild,
};
fs.writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`, 'utf8');
console.log(`dataVersion=${dataVersion} files=${files.length} prebuild=${prebuild.length} ` +
  `rimeVersion=${manifest.rimeVersion} dataHash=${dataHash.slice(0, 12)}`);