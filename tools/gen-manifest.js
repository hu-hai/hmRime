/**
 * 生成 rawfile/rime/MANIFEST.json。
 *
 * 这个文件是「随包数据的版本戳」：dataVersion 一变，app 就会重新拷贝数据、
 * 重新部署索引；所以任何改动 rawfile/rime 下数据之后都必须跑一次本脚本，
 * 否则设备上会一直用旧数据（之前 page_size 改了不生效就是漏了这一步）。
 *
 * 用法：node tools/gen-manifest.js
 */
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const root = path.resolve(__dirname, '..');
const rimeDir = path.join(root, 'entry/src/main/resources/rawfile/rime');
const prebuildDir = path.join(rimeDir, 'prebuild');
const manifestPath = path.join(rimeDir, 'MANIFEST.json');

const skipDirs = new Set(['prebuild', 'opencc']);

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

const files = listFiles(rimeDir, '');
const prebuild = fs.existsSync(prebuildDir)
  ? fs.readdirSync(prebuildDir).filter((n) => n.endsWith('.bin')).sort()
  : [];

const parts = [];
for (const rel of files) {
  parts.push(`${rel}:${fs.statSync(path.join(rimeDir, rel)).size}`);
}
const openccDir = path.join(rimeDir, 'opencc');
if (fs.existsSync(openccDir)) {
  for (const name of fs.readdirSync(openccDir).sort()) {
    parts.push(`opencc/${name}:${fs.statSync(path.join(openccDir, name)).size}`);
  }
}
for (const name of prebuild) {
  parts.push(`prebuild/${name}:${fs.statSync(path.join(prebuildDir, name)).size}`);
}

const dataVersion = crypto.createHash('sha256').update(parts.join('|')).digest('hex').slice(0, 12);
const manifest = {
  generated: new Date().toISOString().slice(0, 19),
  files,
  dataVersion,
  prebuild,
};
fs.writeFileSync(manifestPath, `${JSON.stringify(manifest, null, 2)}\n`, 'utf8');
console.log(`dataVersion=${dataVersion} files=${files.length} prebuild=${prebuild.length}`);