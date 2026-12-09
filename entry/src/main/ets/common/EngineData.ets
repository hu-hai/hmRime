/**
 * Rime 数据准备：把 rawfile 里的方案数据铺到应用沙箱，供 librime 直接读文件路径。
 *
 * librime 只认真实文件路径（RimeTraits.shared_data_dir / user_data_dir），
 * 而 rawfile 不能直接当目录用，所以首次启动时做一次拷贝。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/EngineData';

/** opencc 简化字数据（官方 prelude 不含，随仓库自带） */
const OPENCC_FILES: string[] = [
  'opencc/t2s.json',
  'opencc/s2t.json',
  'opencc/CJK_Compatibility_Ideographs.ocd2',
  'opencc/TSPhrases.ocd2',
  'opencc/TSCharactersExt.ocd2',
  'opencc/TSCharacters.ocd2'
];

/** rawfile/rime/MANIFEST.json 的结构（由 tools/update-rime-data.ps1 生成） */
interface RimeManifest {
  files: string[];
  dataVersion?: string;
}

/**
 * 打包数据的版本号，由 tools/update-rime-data.ps1 写进 MANIFEST.json。
 * 用内容指纹而不是手改常量：只要 rawfile 里的方案数据变了，版本号必然变，
 * 「改了数据但忘记 +1」这类漏部署就不会再发生。
 */
export function packagedDataVersion(context: common.Context): string {
  try {
    const raw = context.resourceManager.getRawFileContentSync('rime/MANIFEST.json');
    const text = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(raw.buffer));
    const manifest = JSON.parse(text) as RimeManifest;
    const v: string | undefined = manifest.dataVersion;
    if (v !== undefined && v.length > 0) {
      return v;
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read dataVersion failed: %{public}s', (e as BusinessError).message);
  }
  return DATA_VERSION;
}

/**
 * 要铺到沙箱的 yaml/词典清单。
 *
 * 数据由官方工具生产（`tools/update-rime-data.ps1` 调 rime-cli），清单落在
 * `rawfile/rime/MANIFEST.json`；这里读清单而不是手写数组，避免"数据更新了、名单没更新"
 * 导致 librime 报 `missing input schema: xxx` 并中断整次部署（踩过两次）。
 */
function rimeFiles(context: common.Context): string[] {
  const files: string[] = [];
  try {
    const raw = context.resourceManager.getRawFileContentSync('rime/MANIFEST.json');
    const text = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(raw.buffer));
    const manifest = JSON.parse(text) as RimeManifest;
    for (const name of manifest.files) {
      files.push(name);
    }
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'read MANIFEST.json failed: %{public}s', (e as BusinessError).message);
    throw new Error('rime MANIFEST.json missing: 先跑 tools/update-rime-data.ps1');
  }
  for (const name of OPENCC_FILES) {
    files.push(name);
  }
  return files;
}

/** 数据版本；方案数据更新后 +1 可触发重新铺盘 */
const DATA_VERSION = '37';


/** 递归删除目录/文件（fileIo 的 rmdirSync 只删空目录，旧实现删不掉，导致旧数据一直残留） */
function removeTree(path: string): void {
  let st: fs.Stat | null = null;
  try {
    st = fs.statSync(path);
  } catch (e) {
    return;
  }
  if (!st.isDirectory()) {
    try {
      fs.unlinkSync(path);
    } catch (e) {
      // 忽略
    }
    return;
  }
  let names: string[] = [];
  try {
    names = fs.listFileSync(path);
  } catch (e) {
    names = [];
  }
  for (const name of names) {
    removeTree(`${path}/${name}`);
  }
  try {
    fs.rmdirSync(path);
  } catch (e) {
    // 忽略
  }
}

/** 递归删除目录/文件（fileIo 的 rmdirSync 只删空目录） */
function ensureDir(path: string): void {
  try {
    if (!fs.accessSync(path)) {
      fs.mkdirSync(path);
    }
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'mkdir %{public}s failed: %{public}s', path, (e as BusinessError).message);
  }
}

/**
 * 返回 sharedDataDir；重复调用时仅在缺失文件或版本变化时重新拷贝。
 */
/**
 * 随包预编译的索引文件名（由 tools/update-rime-data.ps1 从 rime build 的 build/ 目录拷入）。
 *
 * 为什么随包带索引：首次使用现场编译要读 14MB 词库 + 5.9MB 词频再建表，真机实测 40~300 秒；
 * 而输入法扩展进程会随输入会话结束被销毁，编译到一半被杀就留下半成品 build
 * （表现就是"只有拼音没有候选"）。带官方 rime-cli 编好的索引，首次使用只做一次文件拷贝。
 *
 * 注意：.table.bin 里存的是词条与权重的快照。改了 dict.yaml（比如补词频权重）或方案 yaml
 * 之后必须重新生成这些索引（用 rime-cli build 再拷回 rawfile/rime/prebuild/），
 * 否则设备会直接加载旧表、新数据等于没生效。
 */
export const PREBUILD_FILES: string[] = [
  // 2026-12-09：luna/double_pinyin 的表撤掉预编译。旧 .bin 是「词典在场、essay 词表不在场」
  // 时编出来的，预设词表没进表 → 打什么都是单字（"词库覆盖弱"的真因）。
  // 由首次部署在设备上重建（建表时 essay.txt 已在 shared 目录），只保留笔画这种冷门表的预编译。
  'stroke.table.bin',
  'stroke.prism.bin',
  'stroke.reverse.bin',
  // luna/double_pinyin 的表也随包预编译：真机首建 13MB 表要 40~60 秒，
  // 期间扩展进程一被杀就永远建不完（表现为「打字没候选」）。
  'luna_pinyin.table.bin',
  'luna_pinyin.prism.bin',
  'luna_pinyin.reverse.bin',
  'double_pinyin.prism.bin'
];

/** 把随包的预编译索引铺进用户 build 目录；数据版本变了就整目录重铺 */
export function seedPrebuild(context: common.Context, userDir: string, version: string): number {
  const buildDir = `${userDir}/build`;
  const stamp = `${buildDir}/.prebuild`;
  let current = '';
  try {
    if (fs.accessSync(stamp)) {
      current = fs.readTextSync(stamp);
    }
  } catch (e) {
    current = '';
  }
  if (current !== version) {
    try {
      fs.rmdirSync(buildDir);
      hilog.info(DOMAIN, TAG, 'reset build dir for prebuild %{public}s', version);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'reset build dir failed: %{public}s', (e as BusinessError).message);
    }
    // 索引刚被重铺，build 里的配置产物已经没了，必须让下一轮重新部署：
    // 否则会命中旧的 .deployed 戳而跳过部署，会话拿不到方案（schemaId 退化成 .default）。
    try {
      if (fs.accessSync(`${userDir}/.deployed`)) {
        fs.unlinkSync(`${userDir}/.deployed`);
        hilog.info(DOMAIN, TAG, 'invalidated deploy stamp (prebuild changed)');
      }
    } catch (e) {
      // 没有戳就不用删
    }
  }
  ensureDir(buildDir);
  // 只要 build 里没有编译出来的 default.yaml，就说明配置还没就位，
  // 这种情况必须重新部署（预编译索引只解决词典表，不解决配置）。
  let hasConfig = false;
  try {
    hasConfig = fs.statSync(`${buildDir}/default.yaml`).size > 0;
  } catch (e) {
    hasConfig = false;
  }
  if (!hasConfig) {
    try {
      if (fs.accessSync(`${userDir}/.deployed`)) {
        fs.unlinkSync(`${userDir}/.deployed`);
        hilog.info(DOMAIN, TAG, 'invalidated deploy stamp (no compiled config in build)');
      }
    } catch (e) {
      // 没有戳就不用删
    }
  }
  let copied = 0;
  for (const name of PREBUILD_FILES) {
    const target = `${buildDir}/${name}`;
    try {
      if (current === version && fs.statSync(target).size > 1024) {
        continue;
      }
    } catch (e) {
      // 不存在，继续拷
    }
    try {
      const content = context.resourceManager.getRawFileContentSync(`rime/prebuild/${name}`);
      const file = fs.openSync(target, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, content.buffer);
      fs.closeSync(file);
      copied++;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'seed %{public}s failed: %{public}s', name, (e as BusinessError).message);
    }
  }
  try {
    const f = fs.openSync(stamp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(f.fd, version);
    fs.closeSync(f);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'write prebuild stamp failed');
  }
  hilog.info(DOMAIN, TAG, 'prebuild seeded %{public}d file(s) version=%{public}s', copied, version);
  return copied;
}

let seedErrors: string[] = [];

/** 最近一次铺盘的缺文件列表（空=干净）；给扩展侧显示到面板/日志用 */
export function lastSeedErrors(): string[] {
  return seedErrors;
}

export function prepareRimeData(context: common.Context): string {
  const sharedDir = `${context.filesDir}/rime-shared`;
  const stamp = `${sharedDir}/.data-version`;
  // 版本取自 MANIFEST.json 的数据指纹：数据一变就重建沙箱数据目录，不用手改常量
  const version: string = packagedDataVersion(context);
  ensureDir(sharedDir);

  let current = '';
  try {
    if (fs.accessSync(stamp)) {
      current = fs.readTextSync(stamp);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read stamp failed: %{public}s', (e as BusinessError).message);
  }
  if (current === version) {
    return sharedDir;
  }

  // 版本变化时整目录重建：否则上一版遗留的方案文件会留在沙箱里，
  // 被 librime 当成"要部署的方案"计入进度，甚至干扰部署。
  try {
    removeTree(sharedDir);
    hilog.info(DOMAIN, TAG, 'rebuilt shared dir for data version %{public}s', version);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'clean shared dir failed: %{public}s', (e as BusinessError).message);
  }
  ensureDir(sharedDir);

  const rm = context.resourceManager;
  for (const name of rimeFiles(context)) {
    const target = `${sharedDir}/${name}`;
    const slash = name.lastIndexOf('/');
    if (slash > 0) {
      ensureDir(`${sharedDir}/${name.substring(0, slash)}`);
    }
    try {
      const content = rm.getRawFileContentSync(`rime/${name}`);
      const file = fs.openSync(target, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, content.buffer);
      fs.closeSync(file);
      hilog.info(DOMAIN, TAG, 'copied %{public}s (%{public}d bytes)', name, content.byteLength);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'copy %{public}s failed: %{public}s', name, (e as BusinessError).message);
    }
  }

  // 铺盘结果必须逐条确认：任何一个清单文件没落地，librime 都会报 missing input schema 并中断整次部署
  const missing: string[] = [];
  for (const name of rimeFiles(context)) {
    try {
      if (fs.statSync(`${sharedDir}/${name}`).size <= 0) {
        missing.push(name);
      }
    } catch (e) {
      missing.push(name);
    }
  }
  try {
    hilog.info(DOMAIN, TAG, 'shared files=%{public}d missing=%{public}d',
      fs.listFileSync(sharedDir).length, missing.length);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'list shared failed');
  }
  seedErrors = missing;
  if (missing.length > 0) {
    // 老版本这里是抛错，结果一次拷贝失败就把引擎彻底挡在门外（表现为打字没有任何候选）。
    // 现在改成"记下来继续跑"：librime 缺方案会自己报 missing input schema，比静默失败好查。
    hilog.error(DOMAIN, TAG, 'seed incomplete, missing %{public}d: %{public}s',
      missing.length, missing.join(','));
  }

  const file = fs.openSync(stamp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  fs.writeSync(file.fd, version);
  fs.closeSync(file);

  // 方案数据变了就必须作废已编译产物，否则 librime 会继续用旧 table/prism（候选顺序、简繁都还是旧的）。
  const userBuild = `${context.filesDir}/rime-user/build`;
  try {
    if (fs.accessSync(userBuild)) {
      removeTree(userBuild);
      hilog.info(DOMAIN, TAG, 'invalidated build dir %{public}s', userBuild);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'invalidate build dir failed: %{public}s', (e as BusinessError).message);
  }

  return sharedDir;
}
/** 用户数据目录（可写）：librime 放 user dict、编译产物与日志 */
export function prepareUserData(context: common.Context): string {
  const userDir = `${context.filesDir}/rime-user`;
  ensureDir(userDir);
  return userDir;
}

/**
 * 定制入口：把用户放在 <filesDir>/custom/ 下的 yaml 覆盖到 rime-shared。
 *
 * 用户在设备上通过 hdc 推文件即可定制：
 *   hdc file send my.custom.yaml /data/app/el2/100/base/org.hmrime.ime/haps/entry/files/custom/default.custom.yaml
 * 覆盖规则与 Rime 一致（`xxx.custom.yaml` 里的 `patch:` 会叠加到 `xxx.yaml`），
 * 因为 librime 的部署本来就会读 shared 目录里的 .custom.yaml。
 *
 * 返回「定制文件的指纹」（名字+大小+时间），调用方把它并进部署指纹，
 * 只要用户改了定制文件，就会自动重新部署一次（复用 Rime 自己的部署逻辑）。
 */
export function prepareCustomData(context: common.Context): string {
  const customDir = `${context.filesDir}/custom`;
  ensureDir(customDir);
  const sharedDir = `${context.filesDir}/rime-shared`;
  let names: string[] = [];
  try {
    names = fs.listFileSync(customDir);
  } catch (e) {
    return '';
  }
  const parts: string[] = [];
  for (const name of names) {
    if (!name.endsWith('.yaml')) {
      continue;
    }
    const src = `${customDir}/${name}`;
    const dst = `${sharedDir}/${name}`;
    try {
      const st = fs.statSync(src);
      fs.copyFileSync(src, dst);
      parts.push(`${name}:${st.size}:${st.mtime}`);
      hilog.info(DOMAIN, TAG, 'custom override %{public}s (%{public}d bytes)', name, st.size);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'custom %{public}s failed: %{public}s', name, (e as BusinessError).message);
    }
  }
  // lua 脚本：custom/lua/*.lua -> rime-shared/lua/*.lua（方案里 lua_filter@*name 要用）
  const luaSrc = `${customDir}/lua`;
  const luaDst = `${sharedDir}/lua`;
  try {
    if (fs.accessSync(luaSrc)) {
      ensureDir(luaDst);
      for (const name of fs.listFileSync(luaSrc)) {
        if (!name.endsWith('.lua')) {
          continue;
        }
        try {
          const st = fs.statSync(`${luaSrc}/${name}`);
          fs.copyFileSync(`${luaSrc}/${name}`, `${luaDst}/${name}`);
          parts.push(`lua/${name}:${st.size}:${st.mtime}`);
          hilog.info(DOMAIN, TAG, 'custom lua %{public}s', name);
        } catch (e) {
          hilog.error(DOMAIN, TAG, 'custom lua %{public}s failed: %{public}s', name,
            (e as BusinessError).message);
        }
      }
    }
  } catch (e) {
    // 没有 custom/lua 目录是正常情况
  }
  return parts.join(',');
}