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

const DOMAIN = 0x0A21;
const TAG = 'HmRime/EngineData';

/** rawfile/rime 下需要铺到沙箱的文件（顺序无关） */
const RIME_FILES: string[] = [
  'default.yaml',
  'default.custom.yaml',
  'key_bindings.yaml',
  'punctuation.yaml',
  'symbols.yaml',
  'luna_pinyin.schema.yaml',
  'luna_pinyin.dict.yaml',
  'pinyin.yaml',
  'essay.txt',
  'opencc/t2s.json',
  'opencc/s2t.json',
  'opencc/CJK_Compatibility_Ideographs.ocd2',
  'opencc/TSPhrases.ocd2',
  'opencc/TSCharactersExt.ocd2',
  'opencc/TSCharacters.ocd2'
];

/** 数据版本；方案数据更新后 +1 可触发重新铺盘 */
const DATA_VERSION = '8';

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
export function prepareRimeData(context: common.Context): string {
  const sharedDir = `${context.filesDir}/rime-shared`;
  const stamp = `${sharedDir}/.data-version`;
  ensureDir(sharedDir);

  let current = '';
  try {
    if (fs.accessSync(stamp)) {
      current = fs.readTextSync(stamp);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read stamp failed: %{public}s', (e as BusinessError).message);
  }
  if (current === DATA_VERSION) {
    return sharedDir;
  }

  const rm = context.resourceManager;
  for (const name of RIME_FILES) {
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
      throw new Error(`copy ${name} failed: ${(e as BusinessError).message}`);
    }
  }

  const file = fs.openSync(stamp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  fs.writeSync(file.fd, DATA_VERSION);
  fs.closeSync(file);

  // 方案数据变了就必须作废已编译产物，否则 librime 会继续用旧 table/prism（候选顺序、简繁都还是旧的）。
  const userBuild = `${context.filesDir}/rime-user/build`;
  try {
    if (fs.accessSync(userBuild)) {
      fs.rmdirSync(userBuild);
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