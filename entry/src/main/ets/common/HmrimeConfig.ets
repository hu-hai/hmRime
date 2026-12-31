/**
 * hmrime 自有配置（v2）：`<应用级 filesDir>/rime-user/hmrime.custom.yaml`
 *
 * 为什么单独一份文件：用户手写的 `default.custom.yaml` 是 librime 官方补丁，谁都可以从
 * 其它 Rime 平台整份拷过来替换。我们自己的开关（候选数、简繁、皮肤 id、部署请求序号…）
 * 塞在里面有两个老问题：① 用户整份覆盖就丢；② 我方向里写键会跟用户的写法打架。
 * 所以把「本应用私有的键」搬到一份**同样符合官方 custom.yaml 规范**的文件里：
 *
 *   - 名字是 `hmrime.custom.yaml` → librime 部署时把它当 `hmrime.yaml` 的补丁来应用；
 *   - 因此随包必须带一份 `rawfile/rime/hmrime.yaml`（内容 `hmrime: {}`，见文件内注释），
 *     否则部署会报 `invalid config`（找不到 base）；
 *   - 引擎不读这些键的语义，它们只由本应用解析（跨进程共享仍走这份文件 + 设置事件）。
 *
 * 键结构（v2，顶层只有 `patch:`，键名带斜杠，见 docs/配置键表.md）：
 *
 *   hmrime/version            2（v2 标记；缺失/更小 = 老格式，读到就迁移）
 *   hmrime/input/*            candidate_limit / layout / ascii / simplified / punct /
 *                             learn / fuzzy / fuzzy_groups / quick_input /
 *                             show_status_bar / comment / schema
 *   hmrime/look/*             font_point / dark_mode / skin_light / skin_dark
 *   hmrime/req/*              deploy_seq / reset_seq / clear_seq
 *
 * 读写约定：
 *   - 写只写这一份（`MIRROR_V1_KEYS` 期间另有镜像，见 Settings.ets）；
 *   - **首次只写空壳**：文件不存在/老格式时只落 `hmrime/version: 2`，不写叶子键；
 *     之后只写「用户真正改过（值变了）」或「缺键且值≠默认值」的键；
 *     缺键 = 用默认值、不落盘（读侧 Settings.ets 回落「老键 → DEFAULT_SETTINGS」）。
 *   - 写盘走 RimeConfigWriter.patchKeysAt()：文本级合并（保留用户手写键与注释）+
 *     「先写 .tmp 再 rename」的原子替换，绝不 TRUNC 目标文件；
 *   - **幂等**：值没变就不写盘（否则 mtime 一直变，引擎部署指纹跟着变，用户看到
 *     「改个候选数，部署失败两次」）；
 *   - 解析失败（结构不像 YAML 补丁）→ 备份 `<文件>.bak`、按「没有这份文件」处理，
 *     由调用方回退到老位置/defaults，绝不静默覆盖用户的坏文件。
 *
 * 已知假设（任务书未明说的语义，先按这里实现，改动要同步任务书）：
 *   1. 「空串 = 未声明」：写盘时若目标值为空、而文件里已有非空值，不回写（保留用户
 *      手写的声明，例如 `hmrime/look/skin_dark`）；
 *   2. `hmrime/look/skin_dark` 目前只存值不做语义（dark 皮肤由皮肤 id 配对推导），
 *      留着是为了键结构稳定；
 *   3. 老键（`hmrime/candidate_limit`、`style/hmrime_*` 等）保留在
 *      `default.custom.yaml` 里作**只读兜底** + 一个版本的镜像双写，不主动删除。
 */
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { PatchBlock, fileExists, patchKeysAt, readTextOrEmpty, rimeUserDir,
  stripComment, unquote } from './RimeConfigWriter';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/HmrimeConfig';

/** 文件名：`<name>.custom.yaml` 会被 librime 当 `<name>.yaml` 的补丁 */
export const HMRIME_CUSTOM_FILE = 'hmrime.custom.yaml';
/** 随包 base 名（rawfile/rime/hmrime.yaml → rime-shared/hmrime.yaml） */
export const HMRIME_BASE_FILE = 'hmrime.yaml';
/** v2 格式版本 */
export const HMRIME_VERSION = 2;

// ---------------------------------------------------------------- v2 键（唯一事实来源）

export const KEY_VERSION = 'hmrime/version';
export const KEY_CANDIDATE_LIMIT = 'hmrime/input/candidate_limit';
export const KEY_LAYOUT = 'hmrime/input/layout';
export const KEY_ASCII = 'hmrime/input/ascii';
export const KEY_SIMPLIFIED = 'hmrime/input/simplified';
export const KEY_PUNCT = 'hmrime/input/punct';
/** 全角/半角（librime full_shape）；别名 `hmrime/input/full_shape` 读侧兼容 */
export const KEY_FULL_SHAPE = 'hmrime/full_shape';
export const KEY_LEARN = 'hmrime/input/learn';
export const KEY_FUZZY = 'hmrime/input/fuzzy';
/**
 * 模糊音分组（逗号分隔，取值 zh,ch,sh,an,en,in,nl,fh,rl）。
 *
 * 注意：1.1 起新键实际存放在**扁平名** `hmrime/fuzzy_groups`（任务书 §4.1 的口径），
 * 这里保留 `hmrime/input/fuzzy_groups` 作为同一语义的别名（读侧兼容两种写法）。
 * 老键 `hmrime/fuzzy: true` 仍表示「全部分组」，见 Settings.applySettingValue。
 */
export const KEY_FUZZY_GROUPS = 'hmrime/fuzzy_groups';
/** 快捷输入总开关（date/time/week/datetime/rmb），默认 true */
export const KEY_QUICK_INPUT = 'hmrime/quick_input';
/** 辅助码插件总开关；`hmrime/input/aux_code` 为读侧别名 */
export const KEY_AUX_CODE = 'hmrime/aux_code';
/** 辅助码码表名（rime-user/aux_code 或随包 aux_code 目录下，不含 .txt） */
export const KEY_AUX_DICT = 'hmrime/aux_code_dict';
/** 状态条显隐，默认 true */
export const KEY_SHOW_STATUS_BAR = 'hmrime/show_status_bar';
export const KEY_COMMENT = 'hmrime/input/comment';
export const KEY_SCHEMA = 'hmrime/input/schema';
export const KEY_FONT_POINT = 'hmrime/look/font_point';
export const KEY_DARK_MODE = 'hmrime/look/dark_mode';
export const KEY_SKIN_LIGHT = 'hmrime/look/skin_light';
export const KEY_SKIN_DARK = 'hmrime/look/skin_dark';
export const KEY_DEPLOY_SEQ = 'hmrime/req/deploy_seq';
export const KEY_RESET_SEQ = 'hmrime/req/reset_seq';
export const KEY_CLEAR_SEQ = 'hmrime/req/clear_seq';

/** 写盘顺序（= 示例文件里的顺序；version 单独放最前） */
export const V2_KEYS: string[] = [
  KEY_CANDIDATE_LIMIT,
  KEY_LAYOUT,
  KEY_ASCII,
  KEY_SIMPLIFIED,
  KEY_PUNCT,
  KEY_FULL_SHAPE,
  KEY_LEARN,
  KEY_FUZZY,
  KEY_FUZZY_GROUPS,
  KEY_QUICK_INPUT,
  KEY_AUX_CODE,
  KEY_AUX_DICT,
  KEY_SHOW_STATUS_BAR,
  KEY_COMMENT,
  KEY_SCHEMA,
  KEY_FONT_POINT,
  KEY_DARK_MODE,
  KEY_SKIN_LIGHT,
  KEY_SKIN_DARK,
  KEY_DEPLOY_SEQ,
  KEY_RESET_SEQ,
  KEY_CLEAR_SEQ
];

/**
 * 老键 → 新键（v1 → v2 迁移口径；任务书 §2 的映射表）。
 *
 * 只在**读**的时候用：老键仍在 `default.custom.yaml` 里被读出来当兜底，值本身按字段
 * 合并，新文件按 v2 整体落盘，所以这里不需要逐键搬运。这张表的意义是「口径写在一处」，
 * 测试 (`tests/hmrime-config.test.mjs`) 拿它逐条验证老键确实读进了对应的 v2 键。
 */
export const V1_TO_V2: string[][] = [
  ['hmrime/candidate_limit', KEY_CANDIDATE_LIMIT],
  ['hmrime/ascii', KEY_ASCII],
  ['hmrime/simplified', KEY_SIMPLIFIED],
  ['hmrime/punct', KEY_PUNCT],
  ['hmrime/learn', KEY_LEARN],
  ['hmrime/fuzzy', KEY_FUZZY],
  ['hmrime/comment', KEY_COMMENT],
  ['hmrime/schema', KEY_SCHEMA],
  ['hmrime/layout', KEY_LAYOUT],
  ['style/hmrime_layout', KEY_LAYOUT],
  ['hmrime/font', KEY_FONT_POINT],
  ['style/hmrime_font_point', KEY_FONT_POINT],
  ['hmrime/dark_mode', KEY_DARK_MODE],
  ['style/hmrime_dark_mode', KEY_DARK_MODE],
  ['hmrime/skin', KEY_SKIN_LIGHT],
  ['hmrime/deploy_seq', KEY_DEPLOY_SEQ],
  ['hmrime/reset_seq', KEY_RESET_SEQ],
  ['hmrime/clear_seq', KEY_CLEAR_SEQ]
];

/**
 * 新建文件时写在前面的说明（这是**我们的**文件，用户看得见，也能手改）。
 * 文案与 `docs/配置键表.md` §3 示例保持一致，别各自起一套。
 */
export const HMRIME_HEADER: string[] = [
  '# hmrime.custom.yaml —— hmRime 自有设置（本应用整文件重写，用户手写其它键会被保留）',
  '# 位置：<rimeFilesRoot>/rime-user/hmrime.custom.yaml',
  '# 机制：官方 <name>.custom.yaml 补 <name>.yaml；本文件补随包的 hmrime.yaml（内容 `hmrime: {}`）',
  '# 前缀 hmrime/ 只给本应用与面板读，librime 不解释这些键'
];

/** 一个「键 → YAML 标量原文」对 */
export interface HmrimeField {
  key: string;
  value: string;
}

/** 读取结果 */
export interface HmrimeRaw {
  /** 文件存在且可解析（坏文件已备份成 .bak 并当不存在） */
  exists: boolean;
  /** 文件存在但结构不像 YAML 补丁（已备份，调用方按「没有」处理） */
  broken: boolean;
  /** hmrime/version 的值（缺失 / 非数字 = 0） */
  version: number;
  /** 文件里出现的全部叶子键（含未识别的，供排查） */
  entries: HmrimeField[];
  /** 文件原文 */
  text: string;
}

export function hmrimeCustomPath(context: common.Context): string {
  return rimeUserDir(context) + '/' + HMRIME_CUSTOM_FILE;
}

/** 随包 base 在 shared 里的落点（部署后；只用于日志/诊断） */
export function hmrimeBasePath(context: common.Context): string {
  return rimeUserDir(context).replace(/\/rime-user$/, '') + '/rime-shared/' + HMRIME_BASE_FILE;
}

/** 一行开头的缩进宽度（tab 记 2；与 Settings/RimeConfigWriter 同口径） */
function indentWidth(line: string): number {
  let n: number = 0;
  while (n < line.length && (line.charAt(n) === ' ' || line.charAt(n) === '\t')) {
    n += line.charAt(n) === '\t' ? 2 : 1;
  }
  return n;
}

/**
 * 把 `patch:` 下的叶子键拍平成「键路径 → 值」（`patch/` 前缀剥掉）。
 *
 * 两种写法都认（与 Settings.parse 同一套语义）：
 *   patch:\n  hmrime/input/ascii: true          扁平写法（本应用写出来的）
 *   patch:\n  hmrime:\n    input:\n      ascii: true   嵌套写法（手写/从别处拷来）
 */
export function parseEntries(text: string): HmrimeField[] {
  const out: HmrimeField[] = [];
  const stack: string[] = [];
  const indents: number[] = [];
  for (const raw of text.split('\n')) {
    const line: string = stripComment(raw.replace(/\r$/, ''));
    const t: string = line.trim();
    if (t.length === 0 || t.startsWith('#')) {
      continue;
    }
    // 列表项（`- schema: x`）不是键：hmrime 配置里没有列表，跳过
    if (t.charAt(0) === '-') {
      continue;
    }
    const ind: number = indentWidth(line);
    while (indents.length > 0 && ind <= indents[indents.length - 1]) {
      indents.pop();
      stack.pop();
    }
    const colon: number = t.indexOf(':');
    if (colon <= 0) {
      continue;
    }
    const key: string = unquote(t.substring(0, colon));
    const value: string = unquote(t.substring(colon + 1));
    if (value.length === 0) {
      stack.push(key);
      indents.push(ind);
      continue;
    }
    let path: string = stack.length > 0 ? `${stack.join('/')}/${key}` : key;
    if (path.startsWith('patch/')) {
      path = path.substring(6);
    }
    out.push({ key: path, value: value } as HmrimeField);
  }
  return out;
}

/** 取某个键的原文（没出现返回 null） */
export function lookupField(entries: HmrimeField[], key: string): string | null {
  for (const e of entries) {
    if (e.key === key) {
      return e.value;
    }
  }
  return null;
}

/**
 * 结构自检：像不像一份 YAML 补丁。
 *
 * 判据（宁严勿松，坏文件要能被识别出来备份，而不是读成"全是默认值"再被覆盖）：
 *   - 制表符缩进 → 坏（YAML 明确禁止 tab 缩进）；
 *   - 非注释、非列表项的实义行里没有 `:` → 坏。
 * 空文件/只有注释不算坏（等价于"没有配置"）。
 */
export function looksLikePatch(text: string): boolean {
  let significant: number = 0;
  for (const raw of text.split('\n')) {
    const line: string = raw.replace(/\r$/, '');
    if (line.indexOf('\t') >= 0) {
      return false;
    }
    const t: string = stripComment(line).trim();
    if (t.length === 0) {
      continue;
    }
    significant++;
    if (t.charAt(0) === '-' || t.endsWith(':')) {
      continue;
    }
    if (t.indexOf(':') < 0) {
      return false;
    }
  }
  return significant >= 0;
}

/** 坏文件留档名（不删：用户的文件可能是手误，别直接抹掉） */
function backupPath(path: string): string {
  return path + '.bak';
}

/**
 * 读这份配置。坏文件会先改名成 `.bak`（覆盖上一次的 .bak），然后按「不存在」返回。
 */
export function readHmrimeRaw(context: common.Context): HmrimeRaw {
  const path: string = hmrimeCustomPath(context);
  if (!fileExists(path)) {
    return { exists: false, broken: false, version: 0, entries: [], text: '' } as HmrimeRaw;
  }
  const text: string = readTextOrEmpty(path);
  if (!looksLikePatch(text)) {
    hilog.warn(DOMAIN, TAG, 'broken %{public}s (not a yaml patch), backing up and using fallback', path);
    try {
      fs.renameSync(path, backupPath(path));
      hilog.warn(DOMAIN, TAG, 'broken file moved to %{public}s', backupPath(path));
    } catch (e) {
      // 改名失败也不能崩：读回退是 defaults，写盘会另起 .tmp→rename（原子），
      // 最坏结果只是这份坏文件被替换（仍有 .bak 惯例之外的兜底日志可查）
      hilog.warn(DOMAIN, TAG, 'backup broken file failed: %{public}s', String(e));
    }
    return { exists: false, broken: true, version: 0, entries: [], text: text } as HmrimeRaw;
  }
  const entries: HmrimeField[] = parseEntries(text);
  const rawVersion: string | null = lookupField(entries, KEY_VERSION);
  const version: number = rawVersion === null ? 0 : (Number(rawVersion) || 0);
  return { exists: true, broken: false, version: version, entries: entries, text: text } as HmrimeRaw;
}

/** 值渲染：空串写成显式 `''`（librime 与我们的解析器都当空串；也避免行尾多余空格） */
function renderScalar(value: string): string {
  return value.length > 0 ? value : "''";
}

/** 一个键 → 一个 patch 块（两空格缩进，与 default.custom.yaml 同风格） */
function fieldBlock(field: HmrimeField): PatchBlock {
  return { key: field.key, lines: ['  ' + field.key + ': ' + renderScalar(field.value)] } as PatchBlock;
}

/**
 * 纯函数：算出这次该写哪些 patch 块（**不碰文件系统**，便于离线单测）。
 *
 * 写盘策略三态（`docs/配置键表.md` §4.1/§6.2/§6.5 的旧口径「首次全量」已作废）：
 *   ① `full`（文件不存在 / `hmrime/version` 缺失或小于 2 的老格式）→ **只写空壳**：
 *      仅 `hmrime/version: 2` 一块（文件头注释由 patchKeysAt 的 HMRIME_HEADER 带），
 *      **不写任何 wanted 叶子键**。
 *      空壳能成立的前提是读侧兜底：缺失的键读到「老键 → DEFAULT_SETTINGS」
 *      （见 `Settings.ets` 的 readHmrimeRaw / applyHmrimeEntries 处的注释
 *      「读顺序：新文件 → 老键 → DEFAULT_SETTINGS」），所以**缺键 = 用默认值，不落盘**。
 *      首启就写全量默认键等于把默认值冻结成用户配置，之后改默认值对老用户不生效。
 *   ② 否则 → 逐键 diff：只写「值真的变了」，或「缺键且值≠默认值」；
 *      缺键且值=默认值不回写（否则每次读盘都产生 diff）。
 *   ③ 空串 = 未声明：目标值为空串而文件里已有非空值时不回写（保留用户手写声明）。
 *
 * @param exists   hmrime.custom.yaml 是否存在（且可解析）
 * @param entries  文件里现有的叶子键（exists=false 时传空数组）
 * @param wanted   目标键值（顺序 = 写盘顺序）
 * @param defaults 同一批键的默认值（判「缺键 + 默认值」用）
 * @param full     是否走①空壳路径（= !exists || 磁盘 version < HMRIME_VERSION）
 */
export function hmrimeBlocks(exists: boolean, entries: HmrimeField[], wanted: HmrimeField[],
  defaults: HmrimeField[], full: boolean): PatchBlock[] {
  const blocks: PatchBlock[] = [];
  if (full) {
    // 空壳：只落版本号。叶子键缺失由读侧回落到 DEFAULT_SETTINGS，不算丢配置。
    blocks.push(fieldBlock({ key: KEY_VERSION, value: String(HMRIME_VERSION) } as HmrimeField));
    return blocks;
  }
  for (const w of wanted) {
    const disk: string | null = exists ? lookupField(entries, w.key) : null;
    // 「空串 = 未声明/按约定推导」：不拿空值盖掉用户手写的非空声明
    // （例如用户手写的 `hmrime/look/skin_dark: <id>`）。
    if (disk !== null && w.value.length === 0 && disk.length > 0) {
      continue;
    }
    if (disk === w.value) {
      continue;
    }
    if (disk === null) {
      // 缺键：值是默认值就不回写（读到默认值不等于用户改过）
      const def: string | null = lookupField(defaults, w.key);
      if (def !== null && def === w.value) {
        continue;
      }
    }
    blocks.push(fieldBlock(w));
  }
  return blocks;
}

/**
 * 把一份目标配置写进文件（原子 + 幂等 + 保留用户手写的其它键与注释）。
 *
 * 写盘策略见 hmrimeBlocks 的三态说明（首次只写空壳 `hmrime/version: 2`，
 * 之后逐键 diff；空串语义保留）。本函数只负责文件 I/O：
 *   - `hmrime/version` 大于 2（新版写过的文件）→ 按 2 尽力读，**不降级、不动 version**，
 *     未知键由 patchKeysAt 的文本级合并原样保留；
 *   - 没有任何块要写时**不碰文件**（幂等：否则 mtime 一直变，部署指纹跟着变）。
 *
 * @param wanted   目标键值（顺序 = 写盘顺序；`hmrime/version` 由 hmrimeBlocks 自己补在最前）
 * @param defaults 同一批键的默认值（判「缺键 + 默认值」用；由调用方从 DEFAULT_SETTINGS 生成）
 * @return 是否成功（无 diff 也算成功，且**不会碰文件**——幂等的关键）
 */
export function writeHmrime(context: common.Context, wanted: HmrimeField[], defaults: HmrimeField[]): boolean {
  const path: string = hmrimeCustomPath(context);
  const exists: boolean = fileExists(path);
  const text: string = exists ? readTextOrEmpty(path) : '';
  const entries: HmrimeField[] = exists ? parseEntries(text) : [];
  const rawVersion: string | null = exists ? lookupField(entries, KEY_VERSION) : null;
  const onDiskVersion: number = rawVersion === null ? 0 : (Number(rawVersion) || 0);
  // 只有「文件不存在」或「老格式（version 缺失/更小）」才写空壳（只 version）；
  // version 更大的（未来版本写的）不降级，靠逐键 diff 增量维护
  const full: boolean = !exists || onDiskVersion < HMRIME_VERSION;
  const blocks: PatchBlock[] = hmrimeBlocks(exists, entries, wanted, defaults, full);
  if (blocks.length === 0) {
    return true;
  }
  const ok: boolean = patchKeysAt(path, blocks, HMRIME_HEADER);
  if (!ok) {
    hilog.error(DOMAIN, TAG, 'write %{public}s failed (keys=%{public}d)', path, blocks.length);
  } else {
    hilog.info(DOMAIN, TAG, 'wrote %{public}s keys=%{public}d full=%{public}s', path, blocks.length,
      String(full));
  }
  return ok;
}