/**
 * 定制目录（`rime-user/custom/`）的 GUI 化接口：只读视图、示例生成、导出 zip。
 *
 * 为什么单独一个文件：定制目录是 librime 的「用户补丁目录」——`custom/<x>.custom.yaml`
 * 会被 rime 当作 `<x>` 的补丁层加载。设置页需要一个稳定入口展示/导出它，而
 * **写盘根必须和扩展进程读的根一致**（2026-12-15 已把 App 与扩展统一到
 * `RimeConfigWriter.rimeFilesRoot`；历史上 App 写 haps/entry/files、扩展读 app 级
 * filesDir，导致「App 写进去的扩展读不到」，不再重犯）。
 *
 * 约束：
 *  - 只处理 `.yaml` / `.txt`；拒绝 `..`、路径分隔符与隐藏文件；
 *  - 示例文件**只创建不覆盖**（用户手改过的不能被冲掉）；
 *  - 导出空目录直接抛可判定错误 `custom dir empty`，绝不产出空包。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import environment from '@ohos.file.environment';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { ensureDir, fileExists, rimeFilesRoot, rimeUserDir } from './RimeConfigWriter';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/CustomDir';

/** 定制子目录名：librime 约定 `custom/` 下的 `<name>.custom.yaml` 作为 `<name>` 的补丁层 */
const CUSTOM_SUBDIR = 'custom';

/** 允许出现在定制目录里的扩展名（导入导出白名单） */
const ALLOWED_SUFFIX: string[] = ['.yaml', '.txt'];

/** 示例文件名（顺序即返回顺序） */
export const CUSTOM_SAMPLE_FILES: string[] = [
  'default.custom.yaml',
  'weasel.custom.yaml',
  'custom_phrase.txt',
];

/** 缓存 context：调用方（设置页）没有传参时用 getContext() 兜底 */
let cachedContext: common.Context | null = null;

/**
 * 显式注入 context（可选）。设置页 aboutToAppear 里调一次即可；
 * 不调也行——下面 dirContext() 会用 getContext() 兜底。
 */
export function initCustomDirContext(context: common.Context): void {
  cachedContext = context;
}

function dirContext(): common.Context {
  if (cachedContext !== null) {
    return cachedContext;
  }
  try {
    const ctx: common.Context = getContext() as common.Context;
    cachedContext = ctx;
    return ctx;
  } catch (e) {
    throw new Error('custom dir context unavailable');
  }
}

/** 文件名合法性：只允许 .yaml/.txt，且不含 `..`、路径分隔符、隐藏前缀 */
function isAllowedName(name: string): boolean {
  if (name.length === 0 || name.startsWith('.')) {
    return false;
  }
  if (name.indexOf('..') >= 0 || name.indexOf('/') >= 0 || name.indexOf('\\') >= 0) {
    return false;
  }
  const lower: string = name.toLowerCase();
  for (let i = 0; i < ALLOWED_SUFFIX.length; i++) {
    if (lower.endsWith(ALLOWED_SUFFIX[i])) {
      return true;
    }
  }
  return false;
}

/**
 * 扩展视角的定制目录绝对路径（= `rimeUserDir()/custom`）。目录不存在会顺手建出来。
 * 返回的就是将来真正写入/读出的绝对路径，UI 直接显示即可。
 */
export function customDirView(): string {
  const dir: string = `${rimeUserDir(dirContext())}/${CUSTOM_SUBDIR}`;
  ensureDir(dir);
  return dir;
}

/**
 * 定制目录下现有文件名（只列 `.yaml/.txt`，按名称升序，稳定排序）。
 * 目录不存在时返回空数组（不抛错），便于 UI 首屏展示「还没有定制文件」。
 */
export function listCustomFiles(): string[] {
  const dir: string = customDirView();
  const out: string[] = [];
  try {
    if (!fs.accessSync(dir)) {
      return out;
    }
    const names: string[] = fs.listFileSync(dir);
    for (let i = 0; i < names.length; i++) {
      const n: string = names[i];
      if (isAllowedName(n)) {
        out.push(n);
      }
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'list custom files failed: %{public}s', String(e));
    return out;
  }
  out.sort((a: string, b: string): number => a.localeCompare(b));
  return out;
}

function sampleText(name: string): string {
  if (name === 'default.custom.yaml') {
    return [
      '# hmRime 定制示例：default.custom.yaml',
      '#',
      '# 位置：用户目录/custom/default.custom.yaml —— 改这里等于改用户配置（librime 部署时生效）。',
      '# 规则：同一份文件里只能有一个 patch: 行；缩进两空格；键名带 / 时要加引号。',
      'patch:',
      '  # 每页候选数（1-9）：',
      '  # "menu/page_size": 5',
      '  # 方案列表（顺序即展示顺序；设置页改方案列表也会写这里，二选一维护）：',
      '  # "schema_list":',
      '  #   - schema: luna_pinyin',
      '  #   - schema: double_pinyin',
      '  # 模糊音示例（luna_pinyin 的 speller/algebra）：',
      '  # "speller/algebra":',
      '  #   - derive/^([zcs])h/$1/',
      '  #   - derive/^([zcs])/$1h/',
      '',
    ].join('\n');
  }
  if (name === 'weasel.custom.yaml') {
    return [
      '# hmRime 定制示例：weasel.custom.yaml',
      '#',
      '# 兼容 Weasel 的习惯写法；只放「引擎/外观共用」的补丁。',
      '# 皮肤请在 设置 - 外观/皮肤 里改，不要在这里手写色值（会被设置页覆盖）。',
      'patch:',
      '  # 候选数（与 default.custom.yaml 的 menu/page_size 同义，只写一处）：',
      '  # "menu/page_size": 5',
      '',
    ].join('\n');
  }
  return [
    '# 自定义短语：编码<TAB>文本（一行一条，# 开头为注释）',
    '# 生效前提：方案里挂了 table_translator@custom_phrase',
    'dz\t自定义短语示例',
    '',
  ].join('\n');
}

/**
 * 生成 3 个示例文件（default.custom.yaml / weasel.custom.yaml / custom_phrase.txt）。
 * **已存在的一律跳过、绝不覆盖**；返回实际创建与跳过的名单，供 UI 提示。
 */
export function ensureCustomSamples(): CustomSampleResult {
  const dir: string = customDirView();
  const created: string[] = [];
  const skipped: string[] = [];
  for (let i = 0; i < CUSTOM_SAMPLE_FILES.length; i++) {
    const name: string = CUSTOM_SAMPLE_FILES[i];
    const path: string = `${dir}/${name}`;
    // 存在性判断：有就不动（用户可能已经手改过）
    if (fileExists(path)) {
      skipped.push(name);
      continue;
    }
    let ok: boolean = false;
    try {
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, sampleText(name));
        ok = fs.statSync(path).size > 0;
      } finally {
        fs.closeSync(file);
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'create sample %{public}s failed: %{public}s', name, String(e));
      ok = false;
    }
    if (ok) {
      created.push(name);
    } else {
      skipped.push(name);
    }
  }
  hilog.info(DOMAIN, TAG, 'custom samples created=%{public}d skipped=%{public}d dir=%{public}s',
    created.length, skipped.length, dir);
  return { created, skipped, dir };
}

/** 时间戳 `yyyyMMdd-HHmm`（本地时区） */
function stampNow(): string {
  const d: Date = new Date();
  const p = (n: number): string => (n < 10 ? `0${n}` : `${n}`);
  return `${d.getFullYear()}${p(d.getMonth() + 1)}${p(d.getDate())}-${p(d.getHours())}${p(d.getMinutes())}`;
}

/**
 * 把定制目录打成 zip。
 *
 * 输出优先放系统「下载」目录（`Environment.getUserDownloadDir()`，API 11+ 需要
 * `ohos.permission.READ_WRITE_DOWNLOAD_DIRECTORY`）；没有权限/能力不支持时退回
 * 应用沙箱 `filesDir/../exports`，**返回实际写成功的绝对路径**，由 UI 展示。
 * 目录为空抛 `custom dir empty`（可判定错误），不产出空包。
 *
 * 注意：zlib 只有异步 compressFile（无 sync 版），所以本函数是 `async`，
 * 调用方 `await exportCustomZip()`；抛错即失败，返回串即真实文件路径。
 */
export async function exportCustomZip(): Promise<string> {
  const ctx: common.Context = dirContext();
  const dir: string = `${rimeUserDir(ctx)}/${CUSTOM_SUBDIR}`;
  const files: string[] = listCustomFiles();
  if (files.length === 0) {
    hilog.warn(DOMAIN, TAG, 'export custom zip refused: custom dir empty dir=%{public}s', dir);
    throw new Error('custom dir empty');
  }
  const name: string = `hmRime-custom-${stampNow()}.zip`;
  const sandboxExports: string = `${rimeFilesRoot(ctx)}/exports`;
  ensureDir(sandboxExports);
  const sandboxZip: string = `${sandboxExports}/${name}`;

  // 1) 先压到沙箱（一定可写）
  let zipPath: string = '';
  try {
    await zlib.compressFile(dir, sandboxZip, {
      level: zlib.CompressLevel.COMPRESS_LEVEL_DEFAULT_COMPRESSION,
    });
    zipPath = sandboxZip;
    hilog.info(DOMAIN, TAG, 'custom zip written %{public}s size=%{public}d',
      sandboxZip, fs.statSync(sandboxZip).size);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'zip compress failed: %{public}s', String(e));
    throw new Error('custom zip failed');
  }

  // 2) 尽力复制到公共下载目录（无权限时保持沙箱路径）
  try {
    const download: string = environment.getUserDownloadDir();
    if (download.length > 0) {
      const target: string = `${download}/${name}`;
      const src = fs.openSync(sandboxZip, fs.OpenMode.READ_ONLY);
      try {
        const dst = fs.openSync(target, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
        try {
          fs.copyFileSync(src.fd, dst.fd);
        } finally {
          fs.closeSync(dst);
        }
      } finally {
        fs.closeSync(src);
      }
      if (fileExists(target) && fs.statSync(target).size > 0) {
        try {
          fs.unlinkSync(sandboxZip);
        } catch (e3) {
          // 删不掉就留着，不影响返回
        }
        hilog.info(DOMAIN, TAG, 'custom zip exported to download %{public}s', target);
        return target;
      }
    }
  } catch (e2) {
    const be = e2 as BusinessError;
    hilog.warn(DOMAIN, TAG, 'download dir unavailable code=%{public}d, keep sandbox zip', be.code ?? -1);
  }
  hilog.info(DOMAIN, TAG, 'custom zip returned sandbox path %{public}s', zipPath);
  return zipPath;
}

/** ensureCustomSamples 的返回结构 */
export interface CustomSampleResult {
  /** 本次实际创建的文件名 */
  created: string[];
  /** 已存在/写入失败而跳过的文件名 */
  skipped: string[];
  /** 定制目录的绝对路径（UI 可直接展示） */
  dir: string;
}