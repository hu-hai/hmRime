/**
 * 用户词典的跨进程导入/导出请求。
 *
 * 为什么要走"文件请求 + 文件结果"：
 *   - LevelDB（<dict>.userdb）只能在**扩展进程**里打开（librime 会话在那儿，且跨进程拿不到文件锁）；
 *   - 设置页和扩展是不同进程，官方 CommonEvent 有序事件在本 SDK 没开放给三方，
 *     设置文件 / 请求文件这种"两边沙箱共享的普通文件"才是可靠通道。
 *
 * 格式与官方 rime_dict_manager 一致：
 *   - 文本导出：`文字<Tab>编码<Tab>权重<Tab>提交次数`，桌面版（小狼毫/鼠须管/ibus-rime）可直接 `-i` 导入；
 *   - 反向亦然：把桌面版的 `*.userdb.txt` 贴进来即可合并到本机用户词典。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { rimeFilesRoot } from './RimeConfigWriter';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/UserDict';

export class UserDictRequest {
  seq: number = 0;
  /** export | import | backup */
  op: string = 'export';
  /** 词典名（userdb 名），中文输入一般是 luna_pinyin，笔画是 stroke */
  dict: string = 'luna_pinyin';
  /** import 时的源文本路径 */
  src: string = '';
}

export class UserDictResult {
  seq: number = 0;
  ok: boolean = false;
  /** export/import 的条目数 */
  count: number = 0;
  message: string = '';
  /** export 时的产物路径 */
  path: string = '';
}

// 请求/结果文件是**跨进程**协议（设置页写请求、扩展读并写结果），必须放共享根：
// 扩展与 App 的 context.filesDir 不是同一份（见 RimeConfigWriter.rimeFilesRoot）。
function requestPath(context: common.Context): string {
  return `${rimeFilesRoot(context)}/userdict-request.json`;
}

function resultPath(context: common.Context): string {
  return `${rimeFilesRoot(context)}/userdict-result.json`;
}

export function exportDir(context: common.Context): string {
  return `${rimeFilesRoot(context)}/export`;
}

export function importDir(context: common.Context): string {
  return `${rimeFilesRoot(context)}/import`;
}

function ensureDir(dir: string): void {
  try {
    fs.mkdirSync(dir, true);
  } catch (e) {
    // 已存在
  }
}

function writeText(path: string, text: string): void {
  const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(file.fd, text);
  } finally {
    fs.closeSync(file);
  }
}

/** 设置页写请求：seq 用时间戳，扩展只执行比自己记录过的更大的 seq */
export function writeRequest(context: common.Context, req: UserDictRequest): void {
  req.seq = Date.now();
  if (req.op === 'export' || req.op === 'backup') {
    ensureDir(exportDir(context));
  }
  try {
    writeText(requestPath(context), JSON.stringify(req));
    hilog.info(DOMAIN, TAG, 'request %{public}s %{public}s seq=%{public}d -> %{public}s',
      req.op, req.dict, req.seq, requestPath(context));
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'write request failed: %{public}s', (e as Error).message);
  }
}

export function readRequest(context: common.Context): UserDictRequest | null {
  try {
    const text: string = fs.readTextSync(requestPath(context));
    const obj = JSON.parse(text) as UserDictRequest;
    if (obj && typeof obj.seq === 'number' && typeof obj.op === 'string') {
      return obj;
    }
  } catch (e) {
    // 没有请求
  }
  return null;
}

export function writeResult(context: common.Context, res: UserDictResult): void {
  try {
    writeText(resultPath(context), JSON.stringify(res));
    hilog.info(DOMAIN, TAG, 'result seq=%{public}d ok=%{public}s count=%{public}d %{public}s',
      res.seq, String(res.ok), res.count, res.message);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'write result failed: %{public}s', (e as Error).message);
  }
}

export function readResult(context: common.Context): UserDictResult | null {
  try {
    const text: string = fs.readTextSync(resultPath(context));
    const obj = JSON.parse(text) as UserDictResult;
    if (obj && typeof obj.seq === 'number') {
      return obj;
    }
  } catch (e) {
    // 还没有结果
  }
  return null;
}

/** 导入前把用户粘贴的文本落到 import 目录，返回源路径 */
export function saveImportText(context: common.Context, text: string): string {
  const dir: string = importDir(context);
  ensureDir(dir);
  const file: string = `${dir}/import-${Date.now()}.userdb.txt`;
  writeText(file, text);
  return file;
}