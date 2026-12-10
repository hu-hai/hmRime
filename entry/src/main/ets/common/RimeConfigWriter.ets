/**
 * Rime 配置写入器 —— 全应用唯一改 `default.custom.yaml` 的地方。
 *
 * 为什么要有这个文件：`default.custom.yaml` 现在是**用户目录里的官方补丁文件**
 * （CustomizationGuide.md：「在用戶目錄建立文檔 default.custom.yaml」），
 * 它同时被三方读：librime 部署期读、设置页读我们的私有键、用户自己手改。
 * 之前设置页「整份重写」、`registerSchemas` 从 `patch:` 起「整段重写」、
 * `writePageSizePatch` 正则替换，三处各写各的，用户写在里面的注释/其它补丁会被冲掉，
 * 而且任何一次写到一半被杀就留下半截 yaml —— librime 会整份丢弃这个文件，
 * 于是「候选数、schema_list、模糊音」一起静默失效。
 *
 * 这里统一成：
 *  1. **合并式写入**：只替换命中键的段落，其余行（含 # 注释、别的补丁、schema_list）原样保留；
 *  2. **不重复 `patch:`**（wiki 明确警告：同一份文件里不可重复写 patch: 这一行）；
 *  3. **tmp → rename 原子替换**：要么旧内容、要么新内容，不会是半截。
 *
 * 解析只覆盖我们需要的子集：顶层 `patch:` + 两空格缩进的 `key:` 块（值可多级嵌套）。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/ConfigWriter';

/** 官方补丁文件名：librime 只认 `<被加载配置名>.custom.yaml` 这种命名 */
export const DEFAULT_CUSTOM = 'default.custom.yaml';

/** 用户目录（librime user_data_dir）：设置文件与用户补丁的落点 */
export function rimeUserDir(context: common.Context): string {
  return `${context.filesDir}/rime-user`;
}

/** 随包数据目录（librime shared_data_dir） */
export function rimeSharedDir(context: common.Context): string {
  return `${context.filesDir}/rime-shared`;
}

export function userDefaultCustomPath(context: common.Context): string {
  return `${rimeUserDir(context)}/${DEFAULT_CUSTOM}`;
}

export function sharedDefaultCustomPath(context: common.Context): string {
  return `${rimeSharedDir(context)}/${DEFAULT_CUSTOM}`;
}

export function ensureDir(path: string): void {
  if (path.length === 0) {
    return;
  }
  try {
    if (!fs.accessSync(path)) {
      fs.mkdirSync(path, true);
    }
  } catch (e) {
    try {
      fs.mkdirSync(path, true);
    } catch (e2) {
      // 已存在或创建失败（权限/并发）：交给后续写入报错
    }
  }
}

/**
 * 读文本文件，失败返回空串。
 *
 * 两条路径都要走：`fs.readTextSync` 只认本地文件路径，而文件选择器给的是
 * `file://docs/...` 这类 URI —— 对它 readTextSync 直接抛错，这就是"明明有内容却说
 * 文件是空的"的根因（2026-12-10 真机反馈）。URI 只能 open 后按 fd 分块读；
 * 且不能依赖 statSync 的 size（URI 的 stat 常返回 0），必须一直读到返回 0 为止。
 */
export function readTextOrEmpty(path: string): string {
  let text: string = '';
  try {
    text = fs.readTextSync(path);
  } catch (e) {
    text = '';
  }
  if (text.length === 0) {
    text = readByHandle(path);
  }
  // Windows 上拷来的 yaml 带 BOM 很常见；不剥掉的话首行 `patch:` 匹配不上，
  // 我们会在文件末尾再补一个 `patch:` —— 同一份文件两个 patch: 会被 librime 整份丢弃
  return text.length > 0 && text.charCodeAt(0) === 0xFEFF ? text.substring(1) : text;
}

const READ_CHUNK: number = 64 * 1024;

/** 按 fd 分块读到 EOF，兼容 picker 给的 URI（stat 大小不可信）。 */
function readByHandle(path: string): string {
  let opened: fs.File | undefined = undefined;
  try {
    opened = fs.openSync(path, fs.OpenMode.READ_ONLY);
    const chunks: Uint8Array[] = [];
    let total: number = 0;
    while (total < 16 * 1024 * 1024) {
      const buf: ArrayBuffer = new ArrayBuffer(READ_CHUNK);
      const n: number = fs.readSync(opened.fd, buf);
      if (n <= 0) {
        break;
      }
      chunks.push(new Uint8Array(buf.slice(0, n)));
      total += n;
    }
    if (chunks.length === 0) {
      return '';
    }
    const all: Uint8Array = new Uint8Array(total);
    let at: number = 0;
    for (const c of chunks) {
      all.set(c, at);
      at += c.length;
    }
    return util.TextDecoder.create('utf-8').decodeToString(all);
  } catch (e) {
    return '';
  } finally {
    if (opened !== undefined) {
      try {
        fs.closeSync(opened);
      } catch (e) {
        // 关闭失败不影响已读到的内容
      }
    }
  }
}

export function fileExists(path: string): boolean {
  try {
    fs.statSync(path);
    return true;
  } catch (e) {
    return false;
  }
}

/**
 * 去行尾注释：`page_size: 9  # 候选数` → `page_size: 9  `。
 * 引号里的 `#` 不算注释（`name: "a#b"`），单双引号各自跟踪。
 */
export function stripComment(line: string): string {
  let inS: boolean = false;
  let inD: boolean = false;
  for (let i = 0; i < line.length; i++) {
    const c: string = line.charAt(i);
    if (c === "'" && !inD) {
      inS = !inS;
    } else if (c === '"' && !inS) {
      inD = !inD;
    } else if (c === '#' && !inS && !inD) {
      return line.substring(0, i);
    }
  }
  return line;
}

/** 剥掉键/值两端的引号：`"menu/page_size"` → `menu/page_size` */
export function unquote(s: string): string {
  const t: string = s.trim();
  if (t.length >= 2) {
    const a: string = t.charAt(0);
    const b: string = t.charAt(t.length - 1);
    if ((a === '"' && b === '"') || (a === "'" && b === "'")) {
      return t.substring(1, t.length - 1);
    }
  }
  return t;
}

function indentOf(line: string): number {
  let n: number = 0;
  while (n < line.length && (line.charAt(n) === ' ' || line.charAt(n) === '\t')) {
    n += line.charAt(n) === '\t' ? 2 : 1;
  }
  return n;
}

/** patch: 下面的一组键（首行是键行，后续行是它的值/子键） */
export interface PatchBlock {
  key: string;
  lines: string[];
}

interface Sections {
  head: string[];
  body: string[];
  tail: string[];
  hasPatch: boolean;
}

/** 把文件切成「patch: 之前」「patch 内容」「patch 之后（顶层其它键）」三段 */
function splitSections(text: string): Sections {
  const lines: string[] = text.length > 0 ? text.split('\n') : [];
  let patchIdx: number = -1;
  for (let i = 0; i < lines.length; i++) {
    if (new RegExp('^patch:\\s*(#.*)?$').test(lines[i])) {
      patchIdx = i;
      break;
    }
  }
  if (patchIdx < 0) {
    // 没有 patch: —— 整份文件都当前缀，写的时候补一个 patch:
    const head: string[] = [];
    for (const l of lines) {
      if (l.trim().length > 0 || head.length > 0) {
        head.push(l);
      }
    }
    while (head.length > 0 && head[head.length - 1].trim().length === 0) {
      head.pop();
    }
    return { head: head, body: [], tail: [], hasPatch: false } as Sections;
  }
  const head: string[] = lines.slice(0, patchIdx);
  const body: string[] = [];
  let tail: string[] = [];
  for (let i = patchIdx + 1; i < lines.length; i++) {
    const line: string = lines[i];
    const trimmed: string = line.trim();
    // patch 段里再出现「顶格的非注释行」= 用户又写了顶层键：之后的内容原样保留在尾段
    if (trimmed.length > 0 && !trimmed.startsWith('#') && indentOf(line) === 0) {
      tail = lines.slice(i);
      break;
    }
    body.push(line);
  }
  return { head: head, body: body, tail: tail, hasPatch: true } as Sections;
}

/** 把 patch 内容按「两空格缩进的键」切块；缩进更深的行归上一块 */
function parseBlocks(body: string[]): PatchBlock[] {
  const blocks: PatchBlock[] = [];
  let childIndent: number = -1;
  for (const line of body) {
    const trimmed: string = line.trim();
    if (trimmed.length === 0 || trimmed.startsWith('#')) {
      if (blocks.length > 0) {
        blocks[blocks.length - 1].lines.push(line);
      }
      continue;
    }
    const ind: number = indentOf(line);
    if (childIndent < 0) {
      childIndent = ind;
    }
    // `- {schema: x}` 这类列表项不是新块（YAML 允许它与父键同缩进），必须归上一块
    const isListItem: boolean = trimmed.startsWith('-');
    const colon: number = trimmed.indexOf(':');
    const startsBlock: boolean = !isListItem && ind <= childIndent && colon > 0;
    if (startsBlock) {
      blocks.push({ key: unquote(trimmed.substring(0, colon)), lines: [line] } as PatchBlock);
      continue;
    }
    if (blocks.length === 0) {
      blocks.push({ key: '', lines: [line] } as PatchBlock);
    } else {
      blocks[blocks.length - 1].lines.push(line);
    }
  }
  return blocks;
}

/** 把三段 + 块列表拼回文本 */
function rebuild(sec: Sections, blocks: PatchBlock[]): string {
  const out: string[] = [];
  for (const l of sec.head) {
    out.push(l);
  }
  out.push('patch:');
  for (const b of blocks) {
    for (const l of b.lines) {
      out.push(l);
    }
  }
  let joined: string = out.join('\n').replace(/\n{3,}/g, '\n\n');
  joined = joined.replace(/\n+$/, '');
  if (sec.tail.length > 0) {
    joined = joined + '\n\n' + sec.tail.join('\n').replace(/\n+$/, '');
  }
  return joined + '\n';
}

/** 原子写：先写 .tmp 再 rename；失败时退回直接写（不打补丁的文件也不能丢） */
export function atomicWriteText(path: string, text: string): boolean {
  const slash: number = path.lastIndexOf('/');
  if (slash > 0) {
    ensureDir(path.substring(0, slash));
  }
  const tmp: string = `${path}.tmp`;
  try {
    const f = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
      // fsync 在个别实现/老设备上会抛（13900020 之类），不能因此让整次写入失败：
      // 内容已 write 完，掉电最坏是回到旧文件，原子性仍由 tmp→rename 保证
      try {
        fs.fsyncSync(f.fd);
      } catch (e3) {
        hilog.warn(DOMAIN, TAG, 'fsync skipped: %{public}s', String(e3));
      }
    } finally {
      fs.closeSync(f);
    }
    try {
      fs.renameSync(tmp, path);
    } catch (e) {
      // 个别实现不允许 rename 覆盖：先删目标再改名（窗口极小，且 tmp 内容完整）
      try {
        fs.unlinkSync(path);
      } catch (e2) {
        // 目标本来就不存在
      }
      fs.renameSync(tmp, path);
    }
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'atomic write %{public}s failed: %{public}s', path, String(e));
    try {
      fs.unlinkSync(tmp);
    } catch (e2) {
      // 没有 tmp 就算了
    }
    return false;
  }
}

/** 读一份 default.custom.yaml 的 patch 块（迁移用；文件不存在返回空表） */
export function readPatchBlocks(path: string): PatchBlock[] {
  const sec: Sections = splitSections(readTextOrEmpty(path));
  return parseBlocks(sec.body);
}

/** 合并：base 在前，over 里的同名键替换 base 的块，over 独有的追加在后 */
export function mergeBlocks(base: PatchBlock[], over: PatchBlock[]): PatchBlock[] {
  const out: PatchBlock[] = [];
  for (const b of base) {
    out.push({ key: b.key, lines: b.lines.slice() } as PatchBlock);
  }
  for (const o of over) {
    const i: number = out.findIndex((b: PatchBlock) => b.key === o.key);
    if (i >= 0) {
      out[i] = { key: o.key, lines: o.lines.slice() } as PatchBlock;
    } else {
      out.push({ key: o.key, lines: o.lines.slice() } as PatchBlock);
    }
  }
  return out;
}

/**
 * 把若干块写进指定文件的 `patch:` 下（同键替换、不同键追加），保留其余内容。
 *
 * @param header 文件不存在时写在最前面的注释行（可空）
 */
export function patchKeysAt(path: string, items: PatchBlock[], header?: string[]): boolean {
  const text: string = readTextOrEmpty(path);
  const sec: Sections = splitSections(text);
  const blocks: PatchBlock[] = parseBlocks(sec.body);
  for (const it of items) {
    const i: number = blocks.findIndex((b: PatchBlock) => b.key === it.key);
    if (i >= 0) {
      blocks[i] = { key: it.key, lines: it.lines.slice() } as PatchBlock;
    } else {
      blocks.push({ key: it.key, lines: it.lines.slice() } as PatchBlock);
    }
  }
  if (!sec.hasPatch && header !== undefined && header.length > 0) {
    sec.head = header.concat(sec.head);
  }
  const ok: boolean = atomicWriteText(path, rebuild(sec, blocks));
  if (ok) {
    hilog.info(DOMAIN, TAG, 'patched %{public}d key(s) -> %{public}s', items.length, path);
  }
  return ok;
}

/** 删掉某个键的块（模糊音撤回这类场景用） */
export function removeKeyAt(path: string, key: string): boolean {
  const text: string = readTextOrEmpty(path);
  if (text.length === 0) {
    return false;
  }
  const sec: Sections = splitSections(text);
  const blocks: PatchBlock[] = parseBlocks(sec.body).filter((b: PatchBlock) => b.key !== key);
  return atomicWriteText(path, rebuild(sec, blocks));
}

/** 改用户目录里的 default.custom.yaml（设置页/引擎的常规入口） */
export function patchUserDefault(context: common.Context, items: PatchBlock[], header?: string[]): boolean {
  return patchKeysAt(userDefaultCustomPath(context), items, header);
}