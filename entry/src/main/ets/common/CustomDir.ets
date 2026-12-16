/**
 * 定制目录（`rime-user/custom/`）的 GUI 化接口：只读视图、示例生成、导出到系统下载目录、导出 zip。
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
import { fileIo as fs, fileUri, picker } from '@kit.CoreFileKit';
import { zlib } from '@kit.BasicServicesKit';
import environment from '@ohos.file.environment';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { ensureDir, fileExists, rimeFilesRoot, rimeUserDir } from './RimeConfigWriter';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/CustomDir';

/** 定制子目录名：librime 约定 `custom/` 下的 `<name>.custom.yaml` 作为 `<name>` 的补丁层 */
const CUSTOM_SUBDIR = 'custom';

/**
 * 允许出现在定制目录里的扩展名（导入导出白名单）。
 * `.yml` 和 `.yaml` 是同一格式的两种写法，拷给用户编辑时不应漏掉。
 */
const ALLOWED_SUFFIX: string[] = ['.yaml', '.yml', '.txt'];

/** readWholeFile 的分块读大小（yaml/txt 都很小，64KB 足够一次读完） */
const COPY_READ_CHUNK: number = 64 * 1024;

/** readWholeFile 单文件上限：超过就按读失败跳过（防止误拷大文件卡住 UI） */
const COPY_MAX_BYTES: number = 16 * 1024 * 1024;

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
 * 定制目录下现有文件名（只列 `.yaml/.yml/.txt`，按名称升序，稳定排序）。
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

/** 去掉 uri 末尾的 `/`（picker 返回值带不带斜杠都见过），避免拼出 `//name` */
function trimTrailingSlash(uri: string): string {
  let s: string = uri.trim();
  while (s.length > 1 && s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/**
 * 把一个本地文件整份读成 ArrayBuffer。
 *
 * 为什么不用 `fs.readFileSync`：本 SDK（API 24）的 `@ohos.file.fs` 根本没有这个函数
 * （`readFileSync` 在 d.ts 里查无此名），只能用 `openSync` + `readSync` 分块读，
 * 与 RimeConfigWriter.readByHandle 同一套写法（也顺便兼容 stat 大小不可信的路径）。
 */
function readWholeFile(path: string): ArrayBuffer {
  const opened: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
  try {
    const chunks: ArrayBuffer[] = [];
    let total: number = 0;
    while (total < COPY_MAX_BYTES) {
      const buf: ArrayBuffer = new ArrayBuffer(COPY_READ_CHUNK);
      const n: number = fs.readSync(opened.fd, buf);
      if (n <= 0) {
        break;
      }
      chunks.push(n === COPY_READ_CHUNK ? buf : buf.slice(0, n));
      total += n;
    }
    if (chunks.length === 0) {
      return new ArrayBuffer(0);
    }
    if (chunks.length === 1) {
      return chunks[0];
    }
    const all: Uint8Array = new Uint8Array(total);
    let at: number = 0;
    for (let i = 0; i < chunks.length; i++) {
      const part: Uint8Array = new Uint8Array(chunks[i]);
      all.set(part, at);
      at += part.length;
    }
    return all.buffer;
  } finally {
    fs.closeSync(opened);
  }
}

// ---------------------------------------------------------------------------
// 导出到系统「下载」目录（`Download/<包名>/`）—— 2026-12-16 换路
//
// 旧路已证伪（真机三策略全灭）：picker 用 FOLDER 模式选中
// `file://docs/storage/Users/currentUser/Download` 后，对该 uri 下的子路径
// `openSync(uri, CREATE|...)` 一律 13900002（A=CREATE|WRITE_ONLY|TRUNC / B=CREATE|READ_WRITE /
// C=仅 READ_WRITE 打开已存在文件）。华为官方对该现象的答复是「URI 方式只能打开**已存在**的文件，
// 与 Picker 模式无关」：要在授权目录里**新建**文件，必须先把 uri 转成本地 path
// （`new fileUri.FileUri(uri).path`）再 `openSync(path, CREATE|...)`。
// 因此旧的 `copyCustomDirTo` + A/B/C 策略链已删，只留 @deprecated 薄壳给设置页过渡。
//
// 新路走官方 DOWNLOAD 模式（免权限，本项目零权限的前提）：
//   `@ohos.file.picker.d.ts:492`  `export enum DocumentPickerMode`（DEFAULT=0 :500, DOWNLOAD=1 :508）
//   `@ohos.file.picker.d.ts:815`  `pickerMode?: DocumentPickerMode;`（@since 12）
// 官方语义（save-user-file 指南 + 华为答复）：DOWNLOAD 模式**跳过选择界面**，在
// `Download/<包名>/` 下建好目录并返回**目录 uri**（已具备持久化权限），文件由应用在该目录下创建。
// 同文件 :807 也注明「pickerMode 为 DOWNLOAD 时 newFileNames / defaultFilePathUri /
// fileSuffixChoices 均不生效」——所以文件名是我们的责任，系统不会照着 newFileNames 建。
// 目录 uri 与文件 uri 两种返回形态都兼容（下面 `looksLikeFileUri` 分流），真机跑一轮看日志即知。
// ---------------------------------------------------------------------------

/**
 * 导出路径开关（改一行即可切换，两条路径的实现都保留）：
 *  true  = 主路径 `save-download-mode`：`pickerMode = DocumentPickerMode.DOWNLOAD`，不弹界面，
 *          在返回的 `Download/<包名>/` 目录里按原名建 3 个文件；
 *  false = 备用路径 `save-dialog`：默认模式 save + newFileNames 一次带全部文件名（弹一次保存框，
 *          系统已按名字预置好空文件，直接往返回的文件 uri 写）。
 *
 * 为什么备用不是 `select({ selectMode: DOWNLOAD })`：本 SDK 的 `DocumentSelectMode`
 * 只有 FILE/FOLDER/MIXED（`@ohos.file.picker.d.ts:432-483`），**没有 DOWNLOAD 成员**，
 * 写 `picker.DocumentSelectMode.DOWNLOAD` 直接编译不过；`DocumentSelectOptions`
 * 也没有 pickerMode 字段（:578-731 全字段已核），select 侧压根没有「下载模式」可选。
 */
export const EXPORT_VIA_SAVE_DOWNLOAD_MODE: boolean = true;

/** 日志里的路径名：save 的 DOWNLOAD 模式（跳过界面、落在 Download/<包名>/） */
const VIA_DOWNLOAD_MODE: string = 'save-download-mode';

/** 日志里的路径名：默认模式保存对话框（系统预置同名空文件） */
const VIA_SAVE_DIALOG: string = 'save-dialog';

/**
 * 调一次 `DocumentViewPicker.save()`。
 *
 * downloadMode=true 时设 `pickerMode = DOWNLOAD`（该模式下 newFileNames 不生效，仍顺手设上，
 * 只为将来 SDK 去掉这条限制时不用改代码）；否则按默认模式带 newFileNames 弹一次保存框。
 * 用户取消 / 能力不支持都表现为 save 抛 BusinessError，记 warn 返回空数组，由调用方退回另一条路径。
 */
async function callPickerSave(names: string[], downloadMode: boolean, via: string): Promise<string[]> {
  try {
    const view = new picker.DocumentViewPicker(dirContext());
    const opt = new picker.DocumentSaveOptions();
    if (downloadMode) {
      opt.pickerMode = picker.DocumentPickerMode.DOWNLOAD;
    }
    opt.newFileNames = names;
    const uris: string[] = await view.save(opt);
    if (!uris || uris.length === 0) {
      hilog.warn(DOMAIN, TAG, 'picker save returned no uri via=%{public}s', via);
      return [];
    }
    hilog.info(DOMAIN, TAG, 'picker save ok via=%{public}s uris=%{public}d first=%{public}s',
      via, uris.length, uris[0]);
    return uris;
  } catch (e) {
    const be = e as BusinessError;
    hilog.warn(DOMAIN, TAG, 'picker save failed via=%{public}s code=%{public}d msg=%{public}s',
      via, be.code ?? -1, String(e));
    return [];
  }
}

/**
 * 判断 picker 返回的是「文件 uri 数组」还是「目录 uri」。
 * DEFAULT 模式按 newFileNames 返回一串文件 uri（末段就是我们给的名字）；
 * DOWNLOAD 模式返回 1 个目录 uri（末段是包名，不带文件名）。
 */
function looksLikeFileUri(uri: string, names: string[]): boolean {
  const trimmed: string = trimTrailingSlash(uri);
  for (let i = 0; i < names.length; i++) {
    if (trimmed.endsWith(`/${names[i]}`)) {
      return true;
    }
  }
  return false;
}

/** 关句柄：即使 close 失败也不许打断导出（只记一条 warn） */
function closeQuiet(file: fs.File): void {
  try {
    fs.closeSync(file);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'close exported fd failed: %{public}s', String(e));
  }
}

/**
 * 往 picker 返回的**已存在文件 uri** 写内容（DEFAULT 模式：系统已按 newFileNames 建好空文件）。
 * 不带 CREATE —— uri 形式只能打开已存在文件，加 CREATE 会被文件服务拒（旧方案的 13900002 就是这么来的）。
 * 返回写入字节数；失败返回 -1 并记 warn（文件名原样进日志，真机 hilog 会脱敏成 `cu******.y**`，属正常）。
 */
function writeExistingFileUri(uri: string, name: string, content: ArrayBuffer): number {
  try {
    // 只用 READ_WRITE（0o2）。不要写 WRITE_ONLY|READ_WRITE：两者按位或得 0o3，
    // POSIX accmode 里是非法组合（@ohos.file.fs.d.ts:213 WRITE_ONLY=0o1、:238 READ_WRITE=0o2），open 会 EINVAL。
    const out: fs.File = fs.openSync(uri, fs.OpenMode.READ_WRITE);
    try {
      const bytes: number = fs.writeSync(out.fd, content);
      hilog.info(DOMAIN, TAG, 'export file ok name=%{public}s bytes=%{public}d dest=%{public}s',
        name, bytes, uri);
      return bytes;
    } finally {
      closeQuiet(out);
    }
  } catch (e) {
    const be = e as BusinessError;
    hilog.warn(DOMAIN, TAG, 'export file fail name=%{public}s code=%{public}d msg=%{public}s',
      name, be.code ?? -1, String(e));
    return -1;
  }
}

/**
 * 在授权目录 uri 下**新建**并写入一个文件（DOWNLOAD 模式：目录是我们的，文件得自己建）。
 *
 * 关键一步：uri 形式不能 CREATE，必须先 `new fileUri.FileUri(join(dirUri, name)).path` 换成
 * 本地路径再 open（华为对「目录 uri 下 openSync 失败」的官方答复就是这个）。转换失败时退回
 * uri 直连（真机若出现，日志里 `file uri to path failed` 那一行能看出来）。
 * 返回写入字节数；失败返回 -1。
 */
function writeNewFileUnder(dirUri: string, name: string, content: ArrayBuffer): number {
  const joined: string = `${trimTrailingSlash(dirUri)}/${name}`;
  let dest: string = joined;
  try {
    dest = new fileUri.FileUri(joined).path;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'file uri to path failed, fallback to uri name=%{public}s err=%{public}s',
      name, String(e));
  }
  try {
    const out: fs.File =
      fs.openSync(dest, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      const bytes: number = fs.writeSync(out.fd, content);
      hilog.info(DOMAIN, TAG, 'export file ok name=%{public}s bytes=%{public}d dest=%{public}s',
        name, bytes, dest);
      return bytes;
    } finally {
      closeQuiet(out);
    }
  } catch (e) {
    const be = e as BusinessError;
    hilog.warn(DOMAIN, TAG, 'export file fail name=%{public}s code=%{public}d msg=%{public}s',
      name, be.code ?? -1, String(e));
    return -1;
  }
}

/** 逐个写 picker 返回的已存在文件 uri，返回写成功的个数 */
function writeExistingFileUris(uris: string[], names: string[], payloads: ArrayBuffer[]): number {
  let written: number = 0;
  const n: number = Math.min(uris.length, payloads.length);
  for (let i = 0; i < n; i++) {
    if (writeExistingFileUri(uris[i], names[i], payloads[i]) >= 0) {
      written++;
    }
  }
  return written;
}

/** 从文件 uri 推出所在目录 uri（去掉最后一段）；不是 `file://` 路径形态就返回 '' */
function dirUriOf(fileUriStr: string): string {
  const trimmed: string = trimTrailingSlash(fileUriStr);
  const cut: number = trimmed.lastIndexOf('/');
  if (cut <= 0) {
    return '';
  }
  const dir: string = trimmed.substring(0, cut);
  if (!dir.startsWith('file://')) {
    return '';
  }
  return dir;
}

/**
 * 主路径：DOWNLOAD 模式导出，返回目录 uri（失败 ''）。
 * 系统返回目录 uri 时在该目录下按原名新建 3 个文件；万一系统返回的是同名文件 uri，就按文件写。
 */
async function exportViaDownloadMode(names: string[], payloads: ArrayBuffer[]): Promise<string> {
  const uris: string[] = await callPickerSave(names, true, VIA_DOWNLOAD_MODE);
  if (uris.length === 0) {
    return '';
  }
  if (uris.length > 1 || looksLikeFileUri(uris[0], names)) {
    // 非预期形态（系统直接给了文件 uri）：按「已存在文件」写，目录由第一个文件推
    const written: number = writeExistingFileUris(uris, names, payloads);
    const dirUri: string = dirUriOf(uris[0]);
    if (written === 0 || dirUri.length === 0) {
      hilog.warn(DOMAIN, TAG, 'export download-mode file-uri form failed written=%{public}d dir=%{public}s',
        written, dirUri);
      return '';
    }
    hilog.info(DOMAIN, TAG, 'export to download via=%{public}s uris=%{public}d dir=%{public}s',
      VIA_DOWNLOAD_MODE, uris.length, dirUri);
    return dirUri;
  }
  const dirUri: string = trimTrailingSlash(uris[0]);
  if (!dirUri.startsWith('file://')) {
    hilog.warn(DOMAIN, TAG, 'export dir uri not path-shaped via=%{public}s uri=%{public}s',
      VIA_DOWNLOAD_MODE, uris[0]);
    return '';
  }
  let written: number = 0;
  for (let i = 0; i < names.length; i++) {
    if (writeNewFileUnder(dirUri, names[i], payloads[i]) >= 0) {
      written++;
    }
  }
  if (written === 0) {
    hilog.warn(DOMAIN, TAG, 'export to download wrote nothing dir=%{public}s', dirUri);
    return '';
  }
  hilog.info(DOMAIN, TAG, 'export to download via=%{public}s uris=%{public}d dir=%{public}s files=%{public}d',
    VIA_DOWNLOAD_MODE, uris.length, dirUri, written);
  return dirUri;
}

/**
 * 备用路径：默认模式 save（弹一次保存框，newFileNames 一次带 3 个名字），系统预置空文件后按 uri 写。
 * 返回目录 uri（失败 ''）。
 */
async function exportViaSaveDialog(names: string[], payloads: ArrayBuffer[]): Promise<string> {
  const uris: string[] = await callPickerSave(names, false, VIA_SAVE_DIALOG);
  if (uris.length === 0) {
    return '';
  }
  if (uris.length !== names.length) {
    hilog.warn(DOMAIN, TAG, 'save-dialog uri count mismatch expected=%{public}d actual=%{public}d',
      names.length, uris.length);
  }
  const written: number = writeExistingFileUris(uris, names, payloads);
  const dirUri: string = dirUriOf(uris[0]);
  if (written === 0 || dirUri.length === 0) {
    hilog.warn(DOMAIN, TAG, 'export save-dialog failed written=%{public}d dir=%{public}s', written, dirUri);
    return '';
  }
  hilog.info(DOMAIN, TAG, 'export to download via=%{public}s uris=%{public}d dir=%{public}s',
    VIA_SAVE_DIALOG, uris.length, dirUri);
  return dirUri;
}

/**
 * 把定制目录里的 yaml/txt 导出到系统下载目录的「包名」子目录，返回目录 uri；失败返回 ''。
 *
 * 调用方（设置页「打开」按钮）不再弹目录选择器：一条调用完成导出 + 拿到
 * `Download/<包名>` 目录 uri，随后 `startAbility(filemanager, uri)` 定位即可。
 *
 * 流程：读全量内容进内存 → 按 `EXPORT_VIA_SAVE_DOWNLOAD_MODE` 的顺序试两条路径
 * （主路径 DOWNLOAD 模式，失败/写 0 个就退到保存框）→ 逐文件写入 → 返回目录 uri。
 * 一个文件都写不成功返回 ''（不返半成品目录）。
 */
export async function exportCustomDirToDownload(): Promise<string> {
  const dir: string = customDirView();
  const names: string[] = listCustomFiles();
  if (names.length === 0) {
    hilog.warn(DOMAIN, TAG, 'export to download refused: custom dir empty dir=%{public}s', dir);
    return '';
  }

  // 先把内容读进内存：picker 返回后只剩 uri，再回头读源文件会踩「用户半路改了文件」
  const pickedNames: string[] = [];
  const payloads: ArrayBuffer[] = [];
  for (let i = 0; i < names.length; i++) {
    try {
      const buf: ArrayBuffer = readWholeFile(`${dir}/${names[i]}`);
      pickedNames.push(names[i]);
      payloads.push(buf);
    } catch (e) {
      const be = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'read custom file %{public}s failed code=%{public}d msg=%{public}s',
        names[i], be.code ?? -1, String(e));
    }
  }
  if (pickedNames.length === 0) {
    hilog.warn(DOMAIN, TAG, 'export to download aborted: every source read failed dir=%{public}s', dir);
    return '';
  }

  const order: string[] = EXPORT_VIA_SAVE_DOWNLOAD_MODE
    ? [VIA_DOWNLOAD_MODE, VIA_SAVE_DIALOG]
    : [VIA_SAVE_DIALOG, VIA_DOWNLOAD_MODE];

  for (let k = 0; k < order.length; k++) {
    const via: string = order[k];
    const dirUri: string = via === VIA_DOWNLOAD_MODE
      ? await exportViaDownloadMode(pickedNames, payloads)
      : await exportViaSaveDialog(pickedNames, payloads);
    if (dirUri.length > 0) {
      return dirUri;
    }
    hilog.warn(DOMAIN, TAG, 'export path failed, trying next via=%{public}s', via);
  }

  hilog.warn(DOMAIN, TAG, 'export to download failed: every path failed files=%{public}d dir=%{public}s',
    pickedNames.length, dir);
  return '';
}

/**
 * @deprecated 2026-12-16 起作废：FOLDER 授权后对该 uri 下子路径 `openSync` 稳定报 13900002
 * （A/B/C 三策略 + 默认关的 D 在真机全灭），已由 `exportCustomDirToDownload()` 取代。
 * 保留这个薄壳**只为设置页还没改完的调用点能编译**，恒返回 0 并打 warn；设置页切到新函数后删除。
 */
export async function copyCustomDirTo(folderUri: string): Promise<number> {
  hilog.warn(DOMAIN, TAG,
    'copyCustomDirTo is deprecated and disabled, use exportCustomDirToDownload() instead folderUri=%{public}s',
    folderUri);
  return 0;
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