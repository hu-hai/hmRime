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
  // 双拼方案：default.custom.yaml 的 schema_list 引用了它们，
  // 少拷任何一个 librime 都会报 "missing input schema: xxx" 并中断整次部署
  'double_pinyin.schema.yaml',
  'double_pinyin_flypy.schema.yaml',
  'double_pinyin_mspy.schema.yaml',
  'double_pinyin_abc.schema.yaml',
  'double_pinyin_pyjj.schema.yaml',
  'double_pinyin_st.schema.yaml',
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
const DATA_VERSION = '22';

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

  // 铺盘结果必须回读确认：名单漏文件时 librime 只会报 missing input schema，很难定位
  try {
    const landed: string[] = fs.listFileSync(sharedDir);
    hilog.info(DOMAIN, TAG, 'shared files=%{public}s', landed.join(','));
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'list shared failed');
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
  return parts.join(',');
}