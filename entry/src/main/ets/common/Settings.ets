/**
 * 用户设置（候选数 / 字号 / 深浅色 / 注释 / 方案 / 皮肤 id / 维护请求序号）。
 *
 * 存储分两份，职责不混（契约见 `docs/配置键表.md`）：
 *
 *  1. `<应用级 filesDir>/rime-user/hmrime.custom.yaml` —— **本文件**，我们自有的键
 *     （`hmrime/input/*`、`hmrime/look/*`、`hmrime/req/*`，见 `HmrimeConfig.ets`）。
 *     名字符合官方 `<name>.custom.yaml` 规范（补随包的 `hmrime.yaml`），所以既是
 *     「我们唯一的一份设置」也是 librime 眼里合法但不解释的补丁。
 *  2. `<应用级 filesDir>/rime-user/default.custom.yaml` —— librime 官方补丁，用户手写。
 *     我们只写**引擎键**：`menu/page_size`、`schema_list`、`style/color_scheme(_dark)`；
 *     另有一版镜像（`MIRROR_V1_KEYS`）把老位置的 `hmrime/*` / `style/hmrime_*` 继续
 *     写着，供降级/老扩展进程读。所有写盘都走 RimeConfigWriter 的合并式原子写，
 *     不会冲掉用户自己的补丁与注释。
 *
 * 读顺序：新文件 → 老键兜底（`default.custom.yaml` 里残留的 `hmrime/*`）→ DEFAULT_SETTINGS。
 *
 * 为什么不用 preferences：鸿蒙的 preferences 是按进程缓存的，设置页（UIAbility 进程）
 * 写进去的值，输入法扩展进程（另一个进程）读不到——真机实测扩展侧一直读到默认值
 * （hilog 里反复出现 loaded limit=5，而设置页已经存了 3）。所以用普通文件 +
 * 内容比对做变更检测；**目录必须取 RimeConfigWriter.rimeFilesRoot（应用级 filesDir）**：
 * 两个进程的 `context.filesDir` 在真机上并不相同（扩展是 .../haps/entry/files，
 * 应用级是 .../base/files），直接用它就是两份账。
 *
 * 兼容：更老的版本把设置写在 `<filesDir>/hmrime.custom.yaml`（自造文件名、没有同名 base），
 * 首次读取时做一次迁移：合并 shared 版 patch 与旧文件 patch（旧值优先）写进
 * `default.custom.yaml`，旧文件改名 `.migrated` 留档（不删，便于回滚）。
 *
 * 生效（2026-12-15 之后**不再轮询**，别再引入）：扩展进程 `loadSettings()` 读一次 +
 * `requestSettings()` 冷启动兜底；此后只由公共事件 `SETTINGS_EVENT` 触发 apply
 * （`InputMethodExtAbility.startSettingsPolling` 名字没改，但内部只读一次）。
 * 面板每次 tick 读内存缓存 + `settingsVersion()` 版本号，文件一变版本号就 +1，随即重绘。
 * 轮询会把设置页刚推过来的值又覆盖回文件里的旧值（真机踩过），不要为任何新文件恢复轮询。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { commonEventManager } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BUILTIN_SCHEMA_IDS, DEFAULT_CUSTOM, PatchBlock, atomicWriteText, ensureDir, fileExists, mergeBlocks,
  patchUserDefault, readPatchBlocks, rimeFilesRoot, stripComment, unquote, userDefaultCustomPath,
  rimeUserDir, rimeSharedDir, readTextOrEmpty } from './RimeConfigWriter';
import { DEFAULT_SKIN_ID, pairedDarkIdOf, skinPayload } from './Skin';
import { HMRIME_VERSION, HmrimeField, HmrimeRaw, KEY_ASCII, KEY_CANDIDATE_LIMIT, KEY_CLEAR_SEQ, KEY_COMMENT,
  KEY_AUX_CODE, KEY_AUX_DICT, KEY_DARK_MODE, KEY_DEPLOY_SEQ, KEY_FONT_POINT, KEY_FUZZY, KEY_FUZZY_GROUPS,
  KEY_FULL_SHAPE, KEY_LAYOUT, KEY_LEARN,
  KEY_PUNCT, KEY_QUICK_INPUT, KEY_RESET_SEQ, KEY_SCHEMA, KEY_SHOW_STATUS_BAR, KEY_SIMPLIFIED, KEY_SKIN_DARK,
  KEY_SKIN_LIGHT, hmrimeCustomPath, readHmrimeRaw, writeHmrime } from './HmrimeConfig';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Settings';
/** 官方补丁文件名（librime 只认 `<加载的配置名>.custom.yaml`） */
const FILE_NAME = DEFAULT_CUSTOM;
/** 老版本的自造文件名，只用于迁移 */
const LEGACY_FILE_NAME = 'hmrime.custom.yaml';

/**
 * 镜像双写开关（`docs/配置键表.md` §6.7）：true 期间除新文件外，还把等价的老键写回
 * `default.custom.yaml`（`menu/page_size`、`style/color_scheme(_dark)`、`style/hmrime_*`、
 * `hmrime/*`），保证「回退到旧版本 HAP」或「老扩展进程还没升级」时设置不丢。
 *
 * 什么时候可以改成 false：新版本发出去一个发布周期（用户覆盖面过了），且
 * `docs/配置键表.md` 里老键小节删掉之后。改成 false 后**只读**老键，绝不删用户文件里的老键。
 */
export const MIRROR_V1_KEYS: boolean = true;

/** 新建设置文件时写在最前面的说明注释（用户看得见，也说明这是官方补丁文件） */
const HEADER_LINES: string[] = [
  '# 鸿蒙 Rime 用户设置（官方 default.custom.yaml：可直接编辑，也可从 Rime 其它平台整份拷过来）',
  '# 改完在设置页点「重新部署」或重开设置窗口生效',
  '# hmrime/candidate_limit 每页候选数（1-9；部署期 menu/page_size 跟随它，翻页走引擎）',
  '# style/color_scheme  配色方案 id（默认 harmony_ink_light，或自定义方案 id）',
  '# style/color_scheme_dark  配对方案的深色 id（有配对时自动写入）',
  '# hmrime/*            本输入法专用项（含 hmrime/ 前缀），librime 不读，只给面板用'
];

export const SETTINGS_EVENT = 'org.hmrime.settings.changed';
// 扩展进程首次启动时自己的沙箱里没有设置文件，这份靠「问应用进程要」补上
export const SETTINGS_REQUEST = 'org.hmrime.settings.request';
/** 扩展 -> 设置页：扩展侧当前真正生效的设置 */
export const SETTINGS_SNAPSHOT = 'org.hmrime.settings.snapshot';

export const DARK_AUTO = 'auto';
export const DARK_LIGHT = 'light';
export const DARK_DARK = 'dark';

/** 排布：横排（一行候选）与竖排（一列候选，rime 默认观感） */
export const LAYOUT_HORIZONTAL = 'horizontal';
export const LAYOUT_VERTICAL = 'vertical';

/**
 * 模糊音分组 id（顺序固定，也是写盘/展示的规范顺序）。
 *
 * 语义与 SchemeImport 的规则表一一对应：
 *  - zh / ch / sh：平翘舌（z↔zh、c↔ch、s↔sh）
 *  - an / en / in：前后鼻（an↔ang、en↔eng、in↔ing）
 *  - nl / fh / rl：n↔l、f↔h、r↔l
 *
 * 任务书 §4.1 的取值列表就是这 9 个；老键 `hmrime/fuzzy: true` 等价于全部 9 组。
 */
export const FUZZY_GROUP_IDS: string[] = ['zh', 'ch', 'sh', 'an', 'en', 'in', 'nl', 'fh', 'rl'];
/** 「全部」分组（= 老键 fuzzy=true 的展开结果） */
export const ALL_FUZZY_GROUPS: string = FUZZY_GROUP_IDS.join(',');

/**
 * 把逗号分隔的分组串规范成「合法 id、去重、按 FUZZY_GROUP_IDS 顺序」的串。
 *
 * 空串/缺失/全是非法值 → 空串（= 关闭模糊音）。用户手写的 `zh, zh ,ch` 也会被收敛成
 * `zh,ch`，保证同一份设置写盘字节稳定（否则部署指纹会无意义地变）。
 */
export function parseFuzzyGroups(raw: string): string {
  if (raw.length === 0) {
    return '';
  }
  const picked: string[] = [];
  for (const part of raw.split(',')) {
    const id: string = part.trim().toLowerCase();
    if (id.length > 0 && FUZZY_GROUP_IDS.indexOf(id) >= 0 && picked.indexOf(id) < 0) {
      picked.push(id);
    }
  }
  const ordered: string[] = [];
  for (const id of FUZZY_GROUP_IDS) {
    if (picked.indexOf(id) >= 0) {
      ordered.push(id);
    }
  }
  return ordered.join(',');
}

/** 设置里当前生效的模糊音分组（已规范；空串 = 关闭） */
export function fuzzyGroupsOf(s: RimeSettings): string {
  return parseFuzzyGroups(s.fuzzyGroups ?? '');
}

export interface RimeSettings {
  candidateLimit: number;
  fontSize: number;
  darkMode: string;
  showComment: boolean;
  /** 英文模式（librime ascii_mode） */
  ascii: boolean;
  /** 简体输出（方案 simplifier 的 zh_hans 选项） */
  simplified: boolean;
  /** 中文标点（librime ascii_punct 取反） */
  punct: boolean;
  /** 全角/半角（librime full_shape），默认半角 false */
  fullShape?: boolean;
  /**
   * 用户词学习（librime 的 user_dict 选项）。
   *
   * 关掉后不再把新词写进用户词典：打字时的"选过一次就被记住、以后老排在前面"
   * 可以靠这个开关停掉，不用每次去清空学习记录。
   */
  learn: boolean;
  /**
   * 模糊音 / 拼写容错（zh↔z、ch↔c、sh↔s、n↔l、in↔ing、an↔ang）。
   *
   * 默认关：开启后每个启用方案会多出若干「发音近似」的拼写变体，命中时按 librime
   * 的 kFuzzySpellingPenalty（-log2 ≈ -0.693）扣可信度，所以模糊音的候选会略靠后。
   *
   * 实现方式不是改方案 yaml，而是在部署前由 SchemeImport.syncFuzzyPatches() 往
   * rime-shared/<方案>.custom.yaml 写 `speller/algebra/@before 0` 补丁（见那里的注释）。
   * 这是一个「部署期配置」，切换后必须重新部署才生效。
   *
   * 标成可选（?:）是为了不改各调用方构造 RimeSettings 字面量的地方：旧调用方不带这个
   * 字段时，writeSettings 会沿用缓存里的现值，不会把它悄悄重置成 false。
   */
  fuzzy?: boolean;
  /**
   * 模糊音分组（逗号分隔，规范顺序见 FUZZY_GROUP_IDS；空串 = 关闭）。
   *
   * 1.1 起的权威开关；老 `fuzzy` 仍读写（`fuzzy=true` 等价全部分组），
   * 回退到旧版本时旧版本只认 `fuzzy`，所以两组字段必须一起维护。
   */
  fuzzyGroups?: string;
  /** 快捷输入（date/time/week/datetime/rmb）总开关，默认 true */
  quickInput?: boolean;
  /** 辅助码插件（rime-lua-aux-code）总开关，默认 false */
  auxCode?: boolean;
  /** 辅助码码表名（不含 .txt），默认随包自然码表 */
  auxDict?: string;
  /** 状态条显隐，默认 true */
  showStatusBar?: boolean;
  /** 输入方案 id（取 RimeEngine.SCHEMAS 里的 id：luna_pinyin / double_pinyin / double_pinyin_fuzhu） */
  schema: string;
  /** 外观皮肤 id（light / dark / sepia / ink） */
  skin: string;
  /**
   * 皮肤配色快照（`Skin.encodeColors` 的 base64 串，浅色/深色各一份）。
   *
   * 为什么放在设置里：设置页与输入法扩展是两个沙箱（文件互相看不到），跨进程唯一的
   * 实时通道就是这个设置事件；自定义皮肤的 yaml 扩展扫不到，只能把解析好的颜色随
   * 设置一起送过去，面板拿到后直接渲染。
   */
  skinLight?: string;
  skinDark?: string;
  /** 候选排布：horizontal（横排）/ vertical（竖排） */
  layout: string;
  /**
   * 部署请求序号：设置窗口点「重新部署」时 +1。
   * 部署必须在扩展进程执行（方案数据、librime 会话都在那边），
   * 所以设置窗口只递增序号，扩展看到变化就自己跑一次完整部署。
   */
  deploySeq?: number;
  /** 重置并重装数据的请求序号（设置窗口 +1，扩展执行） */
  resetSeq?: number;
  /** 清空学习记录的请求序号（设置窗口 +1，扩展执行） */
  clearSeq?: number;
}

export const DEFAULT_SETTINGS: RimeSettings = {
  candidateLimit: 5,
  fontSize: 17,
  darkMode: DARK_AUTO,
  showComment: false,
  ascii: false,
  simplified: true,
  punct: true,
  fullShape: false,
  learn: true,
  fuzzy: false,
  fuzzyGroups: '',
  quickInput: true,
  auxCode: false,
  auxDict: 'ZRM_Aux-code_4.3',
  showStatusBar: true,
  schema: 'luna_pinyin',
  skin: DEFAULT_SKIN_ID,
  skinLight: '',
  skinDark: '',
  layout: LAYOUT_HORIZONTAL,
  deploySeq: 0
};

let cache: RimeSettings = {
  candidateLimit: DEFAULT_SETTINGS.candidateLimit,
  fontSize: DEFAULT_SETTINGS.fontSize,
  darkMode: DEFAULT_SETTINGS.darkMode,
  showComment: DEFAULT_SETTINGS.showComment,
  ascii: DEFAULT_SETTINGS.ascii,
  simplified: DEFAULT_SETTINGS.simplified,
  punct: DEFAULT_SETTINGS.punct,
  fullShape: DEFAULT_SETTINGS.fullShape,
  learn: DEFAULT_SETTINGS.learn,
  fuzzy: DEFAULT_SETTINGS.fuzzy,
  fuzzyGroups: DEFAULT_SETTINGS.fuzzyGroups,
  quickInput: DEFAULT_SETTINGS.quickInput,
  auxCode: DEFAULT_SETTINGS.auxCode,
  auxDict: DEFAULT_SETTINGS.auxDict,
  showStatusBar: DEFAULT_SETTINGS.showStatusBar,
  schema: DEFAULT_SETTINGS.schema,
  skin: DEFAULT_SETTINGS.skin,
  skinLight: DEFAULT_SETTINGS.skinLight,
  skinDark: DEFAULT_SETTINGS.skinDark,
  layout: DEFAULT_SETTINGS.layout,
  deploySeq: DEFAULT_SETTINGS.deploySeq
};
let version: number = 0;
/** 最近一次 parse 里出现过的叶子键（写回时区分「文件里没有」与「值相同」） */
let seenKeys: string[] = [];
/**
 * 最近一次 parse 里出现过的**容器键**（`schema_list:` 这类）。
 *
 * 为什么不并进 seenKeys：writeSettings 用 `present.indexOf('schema_list') < 0` 决定
 * 「每次保存都补一遍 schema_list 块」（`:727`），那条既有行为不能动；这里单独一份，
 * 只给 loadSettings 的自愈分支判断「文件里到底有没有 schema_list」。
 */
let seenContainerKeys: string[] = [];
/** 上次读到的文件戳（mtime*1e3 + size），用来判断要不要重新解析 */
let stamp: number = -1;
let lastText: string = '';
/** 本进程是否已经尝试过补写 schema_list（见 loadSettings 里的自愈分支） */
let healTried: boolean = false;
/** 本进程是否已经做过一次 schema_list 残留清理（迁移只做一次，避免反复改写用户补丁） */
let reconcileTried: boolean = false;

/** 当前生效的设置（内存缓存，读不到存储时的兜底也是它） */
export function currentSettings(): RimeSettings {
  return cache;
}

/** 设置版本号：文件每变一次 +1，面板据此判断要不要重绘 */
export function settingsVersion(): number {
  return version;
}

function appLevelFilesDir(context: common.Context): string {
  // 应用级目录（/data/storage/el2/base/files）：同应用的所有进程映射到同一个物理目录。
  // 真机 2026-12-10 实测扩展的 context.filesDir 是 .../haps/entry/files，与它差一层，
  // 所以「哪个目录是共享的」这件事只能在 RimeConfigWriter.rimeFilesRoot 里定义一次，
  // 这里和 rimeUserDir/rimeSharedDir 复用同一个结果。
  return rimeFilesRoot(context);
}

function settingsPath(context: common.Context): string {
  // 设置文件必须和 librime 的 user_data_dir **同一个目录**，否则会出现"两本账"：
  // 这里和 rimeUserDir() 都走 rimeFilesRoot（应用级 filesDir），扩展部署与设置页
  // 读写才是同一份文件。2026-12-10 真机：扩展与 UIAbility 的 context.filesDir
  // 差一层 haps/entry，导致「设置 7/8/9 实际永远只出 6 个候选」。
  return rimeUserDir(context) + '/' + FILE_NAME;
}

/**
 * 老版本设置文件的两个可能位置（按历史顺序）：
 *  1. `<模块级 filesDir>/hmrime.custom.yaml` —— 最早的位置；
 *  2. `<应用级 filesDir>/hmrime.custom.yaml` —— 改成应用级共享后的位置。
 * 迁移时先看应用级（较新），再看模块级。
 */
function legacySettingsPaths(context: common.Context): string[] {
  const app: string = appLevelFilesDir(context);
  const module: string = context.filesDir;
  const paths: string[] = [];
  if (app !== module) {
    paths.push(app + '/' + LEGACY_FILE_NAME);
  }
  paths.push(module + '/' + LEGACY_FILE_NAME);
  return paths;
}

/** 随包 shared 数据里的同名补丁（schema_list 与 menu/page_size 在这里被登记） */
function sharedDefaultCustomPath(context: common.Context): string {
  return rimeSharedDir(context) + '/' + FILE_NAME;
}

/**
 * 从 shared 版 default.custom.yaml 里抠出 `schema_list:` 段，作为用户文件缺失时的兜底。
 * 取不到（shared 被删/被改坏）就退回内置三方案：宁可少一个方案，也不能让部署整体失败。
 */
function schemaListBlock(context: common.Context): PatchBlock | null {
  const text: string = readTextOrEmpty(sharedDefaultCustomPath(context));
  if (text.length > 0) {
    const lines: string[] = text.split('\n');
    let start: number = -1;
    for (let i = 0; i < lines.length; i++) {
      if (lines[i].replace(/\s+$/, '') === '  schema_list:') {
        start = i;
        break;
      }
    }
    if (start >= 0) {
      const block: string[] = [lines[start]];
      for (let j = start + 1; j < lines.length; j++) {
        const line: string = lines[j];
        if (line.trim().length === 0) {
          continue;
        }
        // 只收属于本段的子行（4 空格缩进的列表项/属性）
        if (!line.startsWith('    ')) {
          break;
        }
        block.push(line.replace(/\s+$/, ''));
      }
      if (block.length > 1) {
        return { key: 'schema_list', lines: block } as PatchBlock;
      }
    }
  }
  return {
    key: 'schema_list',
    // 兜底清单与随包 default.yaml 保持一致：fuzhu 走懒登记，不在默认清单里
    lines: ['  schema_list:', '    - schema: luna_pinyin', '    - schema: double_pinyin']
  } as PatchBlock;
}

/** 迁移后旧文件的留档名（不删，便于用户回滚/对照） */
function migratedPath(path: string): string {
  return path + '.migrated';
}

/**
 * 一次性迁移：老 `hmrime.custom.yaml` → 官方 `rime-user/default.custom.yaml`。
 *
 * 规则（见 docs/配置兼容性审计.md §4 M1）：
 *  - 新文件已存在 → 不动（用户可能已经自己放了官方补丁，合并在写入时再做）；
 *  - 新文件不存在、旧文件存在 → 合并「shared 版 patch」与「旧文件 patch」，旧值优先，
 *    写进新文件，旧文件改名 `.migrated`；
 *  - 都没有 → 返回 false，由调用方写一份默认值。
 *
 * 为什么要把 shared 版也并进来：shared 那份里有 `schema_list`（内置方案登记），
 * 用户目录的新文件一旦存在就会**整体遮蔽** shared 版（FallbackResourceResolver 用户优先），
 * 只搬 hmrime/* 键会把方案列表一起搬丢。
 */
function migrateLegacySettings(context: common.Context): boolean {
  const target: string = settingsPath(context);
  if (fileExists(target)) {
    return true;
  }
  for (const legacy of legacySettingsPaths(context)) {
    if (!fileExists(legacy)) {
      continue;
    }
    try {
      const base: PatchBlock[] = readPatchBlocks(sharedDefaultCustomPath(context));
      const over: PatchBlock[] = readPatchBlocks(legacy);
      const merged: PatchBlock[] = mergeBlocks(base, over);
      if (!patchUserDefault(context, merged, HEADER_LINES)) {
        hilog.warn(DOMAIN, TAG, 'migration write failed, keep legacy file');
        return false;
      }
      try {
        fs.renameSync(legacy, migratedPath(legacy));
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'rename legacy failed: %{public}s', String(e));
      }
      hilog.info(DOMAIN, TAG, 'settings migrated: %{public}s (%{public}d blocks)', legacy, merged.length);
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'migration from %{public}s failed: %{public}s', legacy, String(e));
    }
  }
  return false;
}


function clampInt(value: number, min: number, max: number, fallback: number): number {
  if (typeof value !== 'number' || isNaN(value)) {
    return fallback;
  }
  return Math.max(min, Math.min(max, Math.round(value)));
}

function normalize(mode: string): string {
  if (mode === DARK_LIGHT || mode === DARK_DARK) {
    return mode;
  }
  return DARK_AUTO;
}

function fileStamp(path: string): number {
  try {
    const st = fs.statSync(path);
    return st.mtime * 1000 + st.size;
  } catch (e) {
    return -1;
  }
}

/** 一行开头的缩进宽度（tab 记 2；嵌套解析用） */
function indentOfLine(line: string): number {
  let n: number = 0;
  while (n < line.length && (line.charAt(n) === ' ' || line.charAt(n) === '\t')) {
    n += line.charAt(n) === '\t' ? 2 : 1;
  }
  return n;
}

/**
 * 把一个键值写进设置；key 已去掉 `patch/` 前缀（如 `menu/page_size`）。
 *
 * 同时认三种口径（保证「新文件 → 老键兜底」这条读链只需要一个解析器）：
 *  - v2 键：`hmrime/input/*`、`hmrime/look/*`、`hmrime/req/*`（见 HmrimeConfig.ets）；
 *  - 当前代码在写的 key（`hmrime/*`、`style/hmrime_*`、`menu/page_size`、`style/color_scheme`）；
 *  - 更老的历史键名（`hmrime/font`、`hmrime/skin`、`hmrime/dark_mode`），不读用户就丢设置。
 */
function applySettingValue(out: RimeSettings, key: string, value: string): void {
  if (key === KEY_CANDIDATE_LIMIT || key === 'hmrime/candidate_limit' || key === 'menu/page_size') {
    // 三个写法是同一个值：显示页 = 引擎页（翻页走引擎 page_next/page_prev）。
    // 老配置只有 menu/page_size 也能读进来；1–9 与官方取值范围一致。
    out.candidateLimit = clampInt(Number(value), 1, 9, DEFAULT_SETTINGS.candidateLimit);
  } else if (key === KEY_FONT_POINT || key === 'style/hmrime_font_point' || key === 'hmrime/font') {
    out.fontSize = clampInt(Number(value), 12, 24, DEFAULT_SETTINGS.fontSize);
  } else if (key === KEY_DARK_MODE || key === 'style/hmrime_dark_mode' || key === 'hmrime/dark_mode') {
    out.darkMode = normalize(value);
  } else if (key === KEY_LAYOUT || key === 'style/hmrime_layout' || key === 'hmrime/layout') {
    out.layout = value === LAYOUT_VERTICAL ? LAYOUT_VERTICAL : LAYOUT_HORIZONTAL;
  } else if (key === KEY_SKIN_LIGHT || key === 'hmrime/skin') {
    // 皮肤**只存 id**，方案本体在皮肤库（Skin.customCandidates）。
    // 注意：老键 `hmrime/skin_light` / `hmrime/skin_dark` 存的是 base64 调色板快照，
    // 不是 id，不映射到这两个键（见下一条分支）。
    if (value.length > 0) {
      out.skin = value;
    }
  } else if (key === KEY_SKIN_DARK) {
    // 配对深色皮肤 id：**空串/缺失 = 按命名约定自动推导**（pairedDarkIdOf(skin_light)），
    // 非空 = 用户显式指定的独立深色皮肤。本轮没有对应的设置项：面板配色仍按 skin 推导，
    // 写盘时空串不覆盖用户手写的非空值（HmrimeConfig 里那条规则），所以这里读到只做兼容忽略。
  } else if (key === 'style/color_scheme') {
    // 「用户声明」：仅当新键 hmrime/look/skin_light 缺失时才生效——解析顺序是
    // 老文件先、新文件后覆盖，所以这里照读、新键出现时自然被覆盖掉。
    if (value.length > 0) {
      out.skin = value;
    }
  } else if (key === 'hmrime/simplified' || key === KEY_SIMPLIFIED) {
    out.simplified = value === 'true';
  } else if (key === 'hmrime/punct' || key === KEY_PUNCT) {
    out.punct = value === 'true';
  } else if (key === KEY_FULL_SHAPE || key === 'hmrime/input/full_shape') {
    out.fullShape = value === 'true';
  } else if (key === 'hmrime/ascii' || key === KEY_ASCII) {
    out.ascii = value === 'true';
  } else if (key === 'hmrime/comment' || key === KEY_COMMENT) {
    out.showComment = value === 'true';
  } else if (key === 'hmrime/learn' || key === KEY_LEARN) {
    out.learn = value === 'true';
  } else if (key === 'hmrime/fuzzy' || key === KEY_FUZZY) {
    // 老键：true = 全部分组，false/缺失 = 关闭。新键 fuzzy_groups 出现时以它为准
    // （applyHmrimeEntries 会在遍历完后按「新文件里有没有分组键」做最终收敛）。
    out.fuzzy = value === 'true';
    out.fuzzyGroups = out.fuzzy ? ALL_FUZZY_GROUPS : '';
  } else if (key === KEY_FUZZY_GROUPS || key === 'hmrime/input/fuzzy_groups') {
    out.fuzzyGroups = parseFuzzyGroups(value);
    out.fuzzy = out.fuzzyGroups.length > 0;
  } else if (key === KEY_QUICK_INPUT || key === 'hmrime/input/quick_input') {
    out.quickInput = value === 'true';
  } else if (key === KEY_AUX_CODE || key === 'hmrime/input/aux_code') {
    out.auxCode = value === 'true';
  } else if (key === KEY_AUX_DICT || key === 'hmrime/input/aux_code_dict') {
    const v: string = value.trim();
    if (v.length > 0) {
      out.auxDict = v;
    }
  } else if (key === KEY_SHOW_STATUS_BAR || key === 'hmrime/input/show_status_bar') {
    out.showStatusBar = value === 'true';
  } else if (key === 'hmrime/schema' || key === KEY_SCHEMA) {
    if (value.length > 0) {
      out.schema = value;
    }
  } else if (key === 'hmrime/skin_light') {
    // 老方案的 base64 调色板（跨进程通道）。不是 id，**不迁移到 hmrime/look/skin_light**；
    // 读到仍按旧语义收下（老文件里的面板配色还要能还原），但本轮不再写它。
    out.skinLight = value;
  } else if (key === 'hmrime/skin_dark') {
    out.skinDark = value;
  } else if (key === 'hmrime/deploy_seq' || key === KEY_DEPLOY_SEQ) {
    out.deploySeq = Number(value) || 0;
  } else if (key === 'hmrime/reset_seq' || key === KEY_RESET_SEQ) {
    out.resetSeq = Number(value) || 0;
  } else if (key === 'hmrime/clear_seq' || key === KEY_CLEAR_SEQ) {
    out.clearSeq = Number(value) || 0;
  }
}

/** 一次解析的完整结果（设置 + 本次出现的叶子键 + 容器键） */
interface ParsedPatch {
  settings: RimeSettings;
  /** 本次解析到过的叶子键（`patch/` 已剥），写回时判断「文件里有没有这个键」 */
  keys: string[];
  /** 本次解析到过的容器键（`schema_list:` 这类），自愈分支用它判断文件里到底有没有 */
  containers: string[];
}

/**
 * 解析一份补丁文本（`default.custom.yaml` 与新文件 `hmrime.custom.yaml` 共用）。
 *
 * 格式固定成 rime 的 patch 风格，只支持本项目用到的子集，目的是让「设置窗口」和
 * 「配置文件」是同一份真相：用户手改这个文件，下次打开设置窗口 / 下次重新部署都按文件走。
 *
 * 两种常见写法都要认（用户从其它平台拷来的文件两种都有），v2 的键还能是嵌套写法：
 *
 *   # 扁平写法（本应用自己写出来的）
 *   patch:
 *     menu/page_size: 7
 *     hmrime/input/layout: vertical
 *
 *   # 嵌套写法（Rime 官方示例/手动编辑常见）
 *   patch:
 *     menu:
 *       page_size: 7
 *     hmrime:
 *       input:
 *         layout: vertical
 *
 * 返回的 keys/containers 不再是模块级变量，避免「解析 A 文件把 B 文件的 seenKeys 冲掉」
 * （双文件后这个坑必须堵上：writeSettings 要同时知道两份文件各自有哪些键）。
 */
function parseDetailed(text: string): ParsedPatch {
  const keys: string[] = [];
  const containers: string[] = [];
  const out: RimeSettings = {
    candidateLimit: DEFAULT_SETTINGS.candidateLimit,
    fontSize: DEFAULT_SETTINGS.fontSize,
    darkMode: DEFAULT_SETTINGS.darkMode,
    showComment: DEFAULT_SETTINGS.showComment,
    ascii: DEFAULT_SETTINGS.ascii,
    simplified: DEFAULT_SETTINGS.simplified,
    punct: DEFAULT_SETTINGS.punct,
    fullShape: DEFAULT_SETTINGS.fullShape,
    learn: DEFAULT_SETTINGS.learn,
    fuzzy: DEFAULT_SETTINGS.fuzzy,
    fuzzyGroups: DEFAULT_SETTINGS.fuzzyGroups,
    quickInput: DEFAULT_SETTINGS.quickInput,
    auxCode: DEFAULT_SETTINGS.auxCode,
    auxDict: DEFAULT_SETTINGS.auxDict,
    showStatusBar: DEFAULT_SETTINGS.showStatusBar,
    schema: DEFAULT_SETTINGS.schema,
    skin: DEFAULT_SETTINGS.skin,
    layout: DEFAULT_SETTINGS.layout
  };
  const lines: string[] = text.split('\n');
  const stack: string[] = [];
  const indents: number[] = [];
  for (const raw of lines) {
    // 先剥注释、再剥引号，这样 wiki 风格的 `"menu/page_size": 9  # 每页候选数` 也能读对
    const line: string = stripComment(raw.replace(/\r$/, ''));
    const t: string = line.trim();
    if (t.length === 0 || t.startsWith('#')) {
      continue;
    }
    // 列表项（`- {schema: x}`）不是键：schema_list 这类我们也不关心，直接跳过
    if (t.charAt(0) === '-') {
      continue;
    }
    const ind: number = indentOfLine(line);
    // 回到同级或更浅：把更深的容器键弹出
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
      // 容器键（patch: / menu: / style: / schema_list:）：压栈，子键拼成 menu/page_size
      stack.push(key);
      indents.push(ind);
      // schema_list 的子项全是 `- schema: x` 列表项，循环里被当「不是键」跳过，
      // 所以叶子键里永远看不到 schema_list。单独记一份容器键：
      // 否则「列表写法、内容完全正常」的补丁会被 loadSettings 当成缺 schema_list，
      // 每次冷启动都用内存默认值重写一遍（2026-12-15 真机：选笔画→重启→回全拼）。
      if (containers.indexOf(key) < 0) {
        containers.push(key);
      }
      continue;
    }
    let path: string = stack.length > 0 ? `${stack.join('/')}/${key}` : key;
    // patch: 是透明层：patch/menu/page_size → menu/page_size
    if (path.startsWith('patch/')) {
      path = path.substring(6);
    }
    keys.push(path);
    applySettingValue(out, path, value);
  }
  return { settings: out, keys: keys, containers: containers } as ParsedPatch;
}

/** 解析并把「本次出现过的键」记到模块状态里（loadSettings 的自愈/写回要用） */
function parse(text: string): RimeSettings {
  const parsed: ParsedPatch = parseDetailed(text);
  seenKeys = parsed.keys;
  seenContainerKeys = parsed.containers;
  return parsed.settings;
}



/**
 * 从共享文件读一次（文件没变就直接用缓存），写进缓存并返回。
 *
 * @param force 忽略「内容未变」缓存直接重读。用于用户从设置页导入 `default.custom.yaml`：
 *              导入的是**同一份文件的另一种内容**，可能只差一个字符却必须生效。
 */
export function loadSettings(context: common.Context, force: boolean = false): RimeSettings {
  const path: string = settingsPath(context);
  let text: string = '';
  if (force) {
    lastText = '';
  }
  try {
    text = fs.readTextSync(path);
  } catch (e) {
    // 新位置还没有：先尝试从旧版 `hmrime.custom.yaml` 迁移（合并 shared 版 patch）
    if (migrateLegacySettings(context)) {
      try {
        text = fs.readTextSync(path);
      } catch (e2) {
        text = '';
      }
    }
    if (text.length === 0) {
      // 新旧都没有：落一份默认值，避免每个进程反复 stat 不存在的路径（原生层会刷错误日志）
      hilog.info(DOMAIN, TAG, 'settings missing, write default: %{public}s', path);
      saveSettings(context, cache);
      return cache;
    }
  }
  // 自有配置（v2）：另一份文件，读不到/读坏了都不影响这里继续兜底
  const raw: HmrimeRaw = readHmrimeRaw(context);
  // 用「文件内容」而不是 mtime/size 判断变化：文件只有百来字节，
  // 而 mtime 只到秒、size 又常常相同，连续改动会被判成“没变”而读到旧缓存。
  // 两份文件都要盖住：只比 default.custom.yaml 的话，hmrime.custom.yaml 里的改动
  // （另一进程写的、或用户手改的）会被当成「没变」而一直读旧缓存。
  const combined: string = text + '\u0000' + raw.text;
  if (combined === lastText) {
    return cache;
  }
  try {
    lastText = combined;
    const parsed: ParsedPatch = parseDetailed(text);
    seenKeys = parsed.keys;
    seenContainerKeys = parsed.containers;
    cache = parsed.settings;
    // 读顺序（Q4「保留一个兜底版本」）：新文件 → 老键（default.custom.yaml）→ DEFAULT_SETTINGS。
    // 老键已经由上面的 parse 填进 cache，这里只用新文件里**真的写着**的键覆盖，
    // 所以新文件缺失的键自动回落到老键，老键也没有就保持默认值。
    applyHmrimeEntries(cache, raw.entries);
    stamp = fileStamp(path);
    version++;
    hilog.info(DOMAIN, TAG,
      'loaded limit=%{public}d size=%{public}d dark=%{public}s comment=%{public}s schema=%{public}s hmrime=%{public}s',
      cache.candidateLimit, cache.fontSize, cache.darkMode, String(cache.showComment), cache.schema,
      raw.exists ? ('v' + raw.version) : 'missing');
    // 自愈：用户目录的 default.custom.yaml 遮蔽了 shared 版，一旦它没有 schema_list，
    // librime 就回落到上游 default.yaml（bopomofo/cangjie5/…）→ `missing input schema`。
    // 只落盘不广播（persistSettings），避免「写盘→广播→再进来」的自我循环。
    if (seenContainerKeys.indexOf('schema_list') < 0 && !healTried) {
      // 只补一次：真机 2026-12-14 日志里这个分支每 5 秒刷一遍，连带把用户补丁反复重写
      // （mtime 一直变）。写不进去就停下来，把文件里实际的键打出来供定位——无休止重写
      // 只会让部署指纹一直变，用户看到的是「改个候选数，部署失败两次」。
      healTried = true;
      // 「随包但未部署」≠「配置坏了」：用户刚在设置页选了随包方案（如 stroke），它按设计
      // 就不在 schema_list 里，等引擎首次懒编译。此时若按自愈逻辑用内存值重写，会把
      // hmrime/schema 一并抹成默认 double_pinyin（2026-12-15 真机：选笔画→重启→回全拼）。
      const pending: string = pendingLazySchema(context, text + '\n' + raw.text);
      if (pending.length > 0) {
        hilog.info(DOMAIN, TAG,
          'restore schema %{public}s pending lazy (rawfile has it, no build artifact), heal skipped (keys=%{public}s)',
          pending, seenKeys.join(','));
      } else {
        hilog.warn(DOMAIN, TAG, 'schema_list missing in user patch, restoring (keys=%{public}s)',
          seenKeys.join(','));
        persistSettings(context, cache);
        let healed: boolean = false;
        try {
          healed = fs.readTextSync(path).indexOf('schema_list') >= 0;
        } catch (e) {
          healed = false;
        }
        if (!healed) {
          hilog.error(DOMAIN, TAG, 'schema_list restore FAILED, patch=%{public}s', path);
        }
      }
    }
    // 一次性迁移：清掉 schema_list 里「既不是登记项、也不是用户导入、也不是当前选中」的残留
    // （2026-12-15：新包把 double_pinyin_fuzhu 改成懒登记，老用户补丁残留会让部署永远失败）。
    // 只在文件里确实有 schema_list 时做——上面缺失分支刚补过的是干净清单。
    if (!reconcileTried && seenContainerKeys.indexOf('schema_list') >= 0) {
      reconcileTried = true;
      if (reconcileSchemaList(context, cache, text)) {
        // 补丁被改写过：本次 cache 已是最新，下次读盘重新解析即可
        lastText = '';
        stamp = fileStamp(path);
      }
    }
    // v2 迁移：首次读到老格式（新文件缺失或 version<2）时，把内存里的设置落一份 v2 到
    // hmrime.custom.yaml（并镜像老键）。每进程最多一次；写规则本身幂等（写第二次不产生
    // diff、不碰文件），所以不会退回「每 5 秒重写导致部署指纹变化」的老 bug。
    migrateHmrimeOnce(context, raw);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read failed: %{public}s', String(e));
  }
  return cache;
}

/** 把 v2 文件里出现的键值套到设置上（只套**出现过的**键，缺失的保留老位置的值） */
function applyHmrimeEntries(out: RimeSettings, entries: HmrimeField[]): void {
  let sawGroups: boolean = false;
  let groups: string = '';
  for (const e of entries) {
    // 分组键最先收下、最后统一生效：同一份文件里 `hmrime/fuzzy` 与 `hmrime/fuzzy_groups`
    // 的书写顺序不该改变结果（老键只做兜底）。
    if (e.key === KEY_FUZZY_GROUPS || e.key === 'hmrime/input/fuzzy_groups') {
      sawGroups = true;
      groups = parseFuzzyGroups(e.value);
      continue;
    }
    applySettingValue(out, e.key, e.value);
  }
  if (sawGroups) {
    out.fuzzyGroups = groups;
    out.fuzzy = groups.length > 0;
  } else {
    // 新文件没有分组键：以（可能来自老键/事件的）fuzzy 布尔为准
    out.fuzzyGroups = out.fuzzy === true ? ALL_FUZZY_GROUPS : '';
  }
}

/**
 * 本进程是否已经做过 v2 迁移（只做一次：真机教训——重复写盘会让部署指纹一直变）。
 */
let hmrimeMigrated: boolean = false;

/**
 * v1 → v2 迁移：把当前内存里的设置按 v2 键结构落盘（新文件 + 老键镜像）。
 *
 * 幂等性由两层保证：① 每进程只跑一次；② `writeHmrime` 只写值有变化的键（full 走全量，
 * 但第二次读到的已经是 version 2，不会进 full）。所以第二次启动不会再动文件。
 */
function migrateHmrimeOnce(context: common.Context, raw: HmrimeRaw): void {
  if (hmrimeMigrated) {
    return;
  }
  hmrimeMigrated = true;
  if (raw.exists && raw.version >= HMRIME_VERSION && !raw.broken) {
    return;
  }
  if (raw.broken) {
    // 坏文件已经在 readHmrimeRaw 里改名 `.bak` 并 warn 过：这里只把新值写回去，
    // 让设置页能接着用（用户原文件在 .bak 里，没有静默丢弃）。
    hilog.warn(DOMAIN, TAG, 'hmrime custom broken, backup kept, rewriting with defaults+legacy keys');
  }
  const ok: boolean = persistSettings(context, cache);
  hilog.info(DOMAIN, TAG, 'hmrime custom migrated to v%{public}d (ok=%{public}s existed=%{public}s old_v=%{public}d)',
    HMRIME_VERSION, String(ok), String(raw.exists), raw.version);
}

/**
 * 从补丁文本里取「用户想要的方案 id」。
 *
 * 顺序按真机证据定：`hmrime/schema:` 是设置页每次保存都会写的私有键（2026-12-15 日志
 * `keys=hmrime/schema,schema_list`），它才是「用户刚点的那个」；取不到才回落到
 * schema_list 的最后一项（手写补丁/从别的平台拷过来的配置通常只有列表）。
 * 两者都没有返回空串。
 */
export function wantedSchemaFromText(text: string): string {
  let liked: string = '';
  let lastListed: string = '';
  for (const raw of text.split('\n')) {
    const line: string = stripComment(raw.replace(/\r$/, '')).trim();
    if (line.length === 0) {
      continue;
    }
    const listed: RegExpMatchArray | null = line.match(/^-\s*\{?\s*schema\s*:\s*([A-Za-z0-9_./-]+)/);
    if (listed !== null) {
      lastListed = listed[1];
      continue;
    }
    const own: RegExpMatchArray | null = line.match(/^(?:hmrime\/)?schema\s*:\s*([A-Za-z0-9_./-]+)\s*$/);
    if (own !== null) {
      liked = own[1];
    }
  }
  return liked.length > 0 ? liked : lastListed;
}

/**
 * 「随包、但还没部署」的方案 id（没有则返回空串）。
 *
 * 判据只有两条：rawfile/rime 里有 `<id>.schema.yaml`，而用户目录 build/ 下没有
 * 对应的编译产物。命中说明这是**首次使用该方案的待懒编译**，调用方绝不能把
 * schema 回退成默认值（那等于把用户的选择静默抹掉）。
 *
 * text 允许由调用方传入（loadSettings 里已经有文件内容，避免二次读盘）。
 */
export function pendingLazySchema(context: common.Context, text: string = ''): string {
  let content: string = text;
  if (content.length === 0) {
    try {
      content = fs.readTextSync(settingsPath(context));
    } catch (e) {
      return '';
    }
  }
  const id: string = wantedSchemaFromText(content);
  if (id.length === 0) {
    return '';
  }
  let bundled: boolean = false;
  try {
    // 同步探测：能读到就说明这个 *.schema.yaml 确实随包自带（读不到抛 9001005）。
    // 不用 getRawFileList，它是 Promise，而这里必须在 loadSettings 的同步路径上判定。
    const probe: Uint8Array = context.resourceManager.getRawFileContentSync(`rime/${id}.schema.yaml`);
    bundled = probe.length > 0;
  } catch (e) {
    bundled = false;
  }
  if (!bundled) {
    return '';
  }
  try {
    if (fs.statSync(`${rimeUserDir(context)}/build/${id}.schema.yaml`).size >= 32) {
      return '';
    }
  } catch (e) {
    // 没有产物 = 还没部署过，正是待懒编译
  }
  return id;
}

/** 用户目录里是否有该方案的源文件（= 用户自己导入/放进去的方案） */
function userSchemaSourceAt(context: common.Context, id: string): boolean {
  try {
    return fs.statSync(`${rimeUserDir(context)}/${id}.schema.yaml`).size >= 32;
  } catch (e) {
    return false;
  }
}

/**
 * 从用户补丁的 `schema_list:` 段里按行序抠方案 id（`- schema: x` 与 `- {schema: x}` 两种写法）。
 *
 * 只看这一段而不是整份文件：补丁里还有 style/、hmrime/ 等段，整份扫会误伤。
 */
export function schemaIdsInUserPatch(text: string): string[] {
  const ids: string[] = [];
  const lines: string[] = text.split('\n');
  let start: number = -1;
  for (let i = 0; i < lines.length; i++) {
    if (lines[i].replace(/\s+$/, '') === '  schema_list:') {
      start = i;
      break;
    }
  }
  if (start < 0) {
    return ids;
  }
  const re: RegExp = new RegExp('-\\s*(?:\\{\\s*)?schema:\\s*([A-Za-z0-9_]+)', 'g');
  for (let j = start + 1; j < lines.length; j++) {
    const line: string = lines[j];
    if (line.trim().length === 0) {
      continue;
    }
    // 4 空格缩进以内 = 段结束了
    if (!line.startsWith('    ')) {
      break;
    }
    // 注意：re 带 g 标志，exec 会跨行保留 lastIndex —— 不重置会把下一行整行跳过，
    // 表现为 schema_list 解析「丢中间项」（真机 2026-12-15：3 项只解析出 2 项）。
    re.lastIndex = 0;
    const m: RegExpExecArray | null = re.exec(line);
    if (m !== null && ids.indexOf(m[1]) < 0) {
      ids.push(m[1]);
    }
  }
  return ids;
}

/**
 * 一次性迁移：删掉用户补丁 schema_list 里「既不是登记项、也不是用户导入、也不是当前选中」
 * 的残留方案。只在真的删了条目时写回一次（本进程只尝试一次）。
 *
 * 现场（2026-12-15）：新包装上后老用户补丁里还留着 double_pinyin_fuzhu，而这版把它改成
 * 懒登记（不在 BUILTIN_SCHEMA_IDS）。librime 不编它 → 部署判定 `未编译方案` 失败 →
 * 每次启动重试、永远失败，用户看到的是「部署失败、候选退回原生拼音」。
 *
 * 保留集合：
 *  - id ∈ BUILTIN_SCHEMA_IDS（登记项，即使暂时没产物也保留，stroke 这类反查依赖不能删）；
 *  - userDir/<id>.schema.yaml 存在（用户导入的方案，删了就是动用户资产）；
 *  - id === 当前选中方案（懒待编译也保留：下次打字会触发它自己的编译）。
 */
function reconcileSchemaList(context: common.Context, s: RimeSettings, text: string): boolean {
  const ids: string[] = schemaIdsInUserPatch(text);
  if (ids.length === 0) {
    return false;
  }
  const keep: string[] = [];
  const dropped: string[] = [];
  for (const id of ids) {
    const registered: boolean = BUILTIN_SCHEMA_IDS.indexOf(id) >= 0;
    if (registered || id === s.schema || userSchemaSourceAt(context, id)) {
      keep.push(id);
    } else {
      dropped.push(id);
    }
  }
  if (dropped.length === 0) {
    return false;
  }
  if (keep.length === 0) {
    // 全都被判残留：保留现状（宁可让它按懒待编译跳过判定，也不要把 schema_list 清空）
    hilog.warn(DOMAIN, TAG, 'schema_list: all ids look stale (%{public}s), keep as is', dropped.join(','));
    return false;
  }
  const lines: string[] = ['  schema_list:'];
  for (const id of keep) {
    lines.push('    - {schema: ' + id + '}');
  }
  const ok: boolean = patchUserDefault(context, [{ key: 'schema_list', lines: lines } as PatchBlock], HEADER_LINES);
  hilog.warn(DOMAIN, TAG,
    'schema_list: drop stale %{public}s (not registered, source in rawfile only) keep=%{public}s ok=%{public}s',
    dropped.join(','), keep.join(','), String(ok));
  return ok;
}

/** 保存到共享文件并广播事件（设置窗口用）；返回是否落盘成功 */
export function saveSettings(context: common.Context, next: RimeSettings): boolean {
  return writeSettings(context, next, true);
}

/** 只落盘、不广播（扩展收到事件后持久化用，避免「存盘→广播→再收到」的自我循环） */
export function persistSettings(context: common.Context, next: RimeSettings): boolean {
  return writeSettings(context, next, false);
}

/** YAML plain scalar 不能以这些字符开头（`%` 是 2026-12-17 真机崩点，`-?:` 只有带空格才是指示符，
 *  这里一律按「不安全」处理：多包一层引号不会坏，少包一层会整份文件解析失败） */
const YAML_INDICATORS: string = '-?:,[]{}#&*!|>\'"%@`';

function hasControlChar(s: string): boolean {
  for (let i = 0; i < s.length; i++) {
    const code: number = s.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) {
      return true;
    }
  }
  return false;
}

/** 双引号 + 转义（YAML 支持的 `\\ \" \n \r \t \xNN`）——无损，用于含控制字符的值 */
function doubleQuotedYaml(s: string): string {
  let out: string = '"';
  for (let i = 0; i < s.length; i++) {
    const c: string = s.charAt(i);
    const code: number = s.charCodeAt(i);
    if (c === '\\') {
      out += '\\\\';
    } else if (c === '"') {
      out += '\\"';
    } else if (c === '\n') {
      out += '\\n';
    } else if (c === '\r') {
      out += '\\r';
    } else if (c === '\t') {
      out += '\\t';
    } else if (code < 0x20 || code === 0x7f) {
      const hex: string = code.toString(16).toUpperCase();
      out += '\\x' + (hex.length < 2 ? '0' + hex : hex);
    } else {
      out += c;
    }
  }
  return out + '"';
}

/** 值能不能裸写（plain scalar）：不满足任一条就返回 false，交给 yamlScalar 加引号 */
function plainSafeYaml(s: string): boolean {
  if (s.length === 0) {
    return false;
  }
  const first: string = s.charAt(0);
  if (YAML_INDICATORS.indexOf(first) >= 0 || first === ' ' || first === '\t') {
    return false;
  }
  const last: string = s.charAt(s.length - 1);
  if (last === ' ' || last === '\t' || last === ':') {
    // 以 `:` 结尾会被读成映射的键（`abc:` 是 key，不是值）
    return false;
  }
  for (let i = 0; i < s.length; i++) {
    const c: string = s.charAt(i);
    const code: number = s.charCodeAt(i);
    if (code < 0x20 || code === 0x7f) {
      return false;
    }
    if (c === ':' && s.charAt(i + 1) === ' ') {
      return false;
    }
    if (c === '#' && (i === 0 || s.charAt(i - 1) === ' ')) {
      return false;
    }
  }
  // 会被解析成 bool/null/数字的值必须加引号，否则读回来不是字符串（schema id 叫 `123` 就退化成整数）
  const lower: string = s.toLowerCase();
  if (lower === 'true' || lower === 'false' || lower === 'null' || lower === 'yes' || lower === 'no' ||
    lower === 'on' || lower === 'off' || lower === '~' || lower === '.inf' || lower === '.nan' ||
    lower === '-.inf' || lower === '+.inf') {
    return false;
  }
  if (!isNaN(Number(s))) {
    return false;
  }
  return true;
}

/**
 * 把任意字符串渲染成**一定能被 YAML 正确解析**的标量。
 *
 * 为什么要这个函数（2026-12-17 真机 P0）：`hmrime/skin_light` 的值是 base64/百分号编码的
 * 调色板快照，以 `%` 开头。YAML 的 plain scalar 不能以 `%` 开头（`%` 是指示符），librime 的
 * yaml-cpp 直接报 `error at line 21, column 22: unknown token` → **整份** `default.custom.yaml`
 * 解析失败 → 里面的 `patch: schema_list:` 全部失效 → 目标方案永远不被编译 → 部署失败，
 * 候选窗显示「重试」且点重试同样失败。
 *
 * 规则：
 *  - 空串 → `''`（两个单引号，显式空字符串，比留空更明确）；
 *  - 安全 plain scalar（非空、不以指示符/空白开头、不含 `: ` / ` #` / 控制字符、末尾不是 `:`、
 *    不会被读成 bool/null/数字）→ 原样返回，保持 `default.custom.yaml` 可读、
 *    也不破坏既有「`style/color_scheme: harmony_ink_light`」这类字面断言；
 *  - 含控制字符（换行/回车/制表/其它 C0+DEL）→ 双引号 + 转义（无损；**不选「拒绝」**：
 *    拒绝等于静默丢用户设置，而双引号是 YAML 里唯一能无损表达换行的标量写法）；
 *  - 其余（含值里出现 `'` 的情况：单引号在 plain scalar 里虽合法，但统一转成单引号写法更便于人读回）
 *    → 单引号包裹，内部的 `'` 写成 `''`（YAML 单引号里只需转义它自己）。
 *
 * 读回注意：本文件的解析器走 `RimeConfigWriter.unquote()`，能去掉外层引号，
 * 所以「写进去带引号、读回来是原值」这条往返是通的（唯一的例外是值里含 `'`：
 * unquote 只剥外层不还原 `''`，但皮肤 id / base64 快照里不会出现单引号）。
 */
export function yamlScalar(v: string): string {
  if (v.length === 0) {
    return "''";
  }
  if (plainSafeYaml(v) && v.indexOf("'") < 0) {
    return v;
  }
  if (hasControlChar(v)) {
    return doubleQuotedYaml(v);
  }
  return "'" + v.split("'").join("''") + "'";
}

/**
 * 值必须过 `yamlScalar()` 的镜像键。写盘时除了「值变了」，还要额外检查「盘上写法是否规范」：
 * 老版本裸拼写过的 `%` 开头的坏行，值虽然没变也必须重写一次（见 blockLineOutdated）。
 */
const SCALAR_MIRROR_KEYS: string[] = ['style/color_scheme', 'style/color_scheme_dark',
  'style/hmrime_dark_mode', 'style/hmrime_layout', 'hmrime/schema',
  'hmrime/skin_light', 'hmrime/skin_dark'];

/**
 * 盘上那一行是不是「老版本裸拼」留下的非规范写法。
 *
 * 只比较 `key:` 右侧的原文（去行尾注释、去首尾空白）：相等就不动，用户手写的注释/排版保留；
 * 不等（如 `hmrime/skin_light: %7B…` vs 规范的 `hmrime/skin_light: '%7B…'`）→ 返回 true，
 * 由 writeSettings 强制重写一次。
 *
 * 为什么需要它：坏文件里的值和我们内存里的值**完全相同**，`sameSetting` 会判「没变」而跳过重写，
 * 于是装了修复版也修不好——librime 每次读那份文件仍然 `unknown token`，部署继续失败。
 * 文件里没有这个键 → false（缺键由 `present` 那套逻辑负责补）。
 */
export function blockLineOutdated(text: string, block: PatchBlock): boolean {
  const canonical: string = block.lines.length > 0 ? block.lines[0] : '';
  const colon: number = canonical.indexOf(':');
  if (colon < 0) {
    return false;
  }
  const want: string = canonical.substring(colon + 1).trim();
  for (const raw of text.split('\n')) {
    const bare: string = stripComment(raw.replace(/\r$/, '')).trim();
    if (bare.startsWith(block.key + ':')) {
      return bare.substring(block.key.length + 1).trim() !== want;
    }
  }
  return false;
}

/**
 * 引擎键：**永远**写在 `default.custom.yaml` 里（librime 直接读，跟我们的配置文件无关）。
 *
 * 目前只有 `menu/page_size`：它和 `hmrime/input/candidate_limit` 是同一个值的两种写法
 * （引擎页 = 显示页，翻页走引擎 page_next/page_prev），改候选数时两边一起对齐。
 */
function engineBlocks(s: RimeSettings): PatchBlock[] {
  const out: PatchBlock[] = [
    { key: 'menu/page_size', lines: ['  menu/page_size: ' + s.candidateLimit] } as PatchBlock
  ];
  return out;
}

/**
 * 镜像老键：`MIRROR_V1_KEYS` 期间跟着写进 `default.custom.yaml`，保证回退到旧版本 HAP
 * （或老扩展进程还没升级）时设置不丢。置 false 后这些键**只读不写**，绝不删除用户文件里
 * 已有的老键（让用户自己清理）。
 *
 * 其中 `style/color_scheme(_dark)` 是 librime/Weasel 口径的皮肤声明；新文件里的
 * `hmrime/look/skin_light` 才是权威设置，镜像只为老读法不失效。
 */
export function mirrorBlocks(s: RimeSettings): PatchBlock[] {
  // 字符串值一律走 yamlScalar()：皮肤 id 也允许用户自定义（含 `%`、`:`、`#` 等字符），
  // 裸拼进 YAML 就会重演 2026-12-17 的 `unknown token`（整份补丁解析失败 → 部署失败）。
  // 数字/布尔保持原样（`menu/page_size: 9`、`hmrime/fuzzy: true` 必须仍是数字/布尔，不能变字符串）。
  const out: PatchBlock[] = [
    { key: 'hmrime/candidate_limit', lines: ['  hmrime/candidate_limit: ' + s.candidateLimit] } as PatchBlock,
    { key: 'style/color_scheme', lines: ['  style/color_scheme: ' + yamlScalar(s.skin)] } as PatchBlock,
    { key: 'style/hmrime_font_point', lines: ['  style/hmrime_font_point: ' + s.fontSize] } as PatchBlock,
    { key: 'style/hmrime_dark_mode', lines: ['  style/hmrime_dark_mode: ' + yamlScalar(s.darkMode)] } as PatchBlock,
    { key: 'style/hmrime_layout', lines: ['  style/hmrime_layout: ' + yamlScalar(s.layout)] } as PatchBlock,
    { key: 'hmrime/simplified', lines: ['  hmrime/simplified: ' + String(s.simplified)] } as PatchBlock,
    { key: 'hmrime/punct', lines: ['  hmrime/punct: ' + String(s.punct)] } as PatchBlock,
    { key: 'hmrime/ascii', lines: ['  hmrime/ascii: ' + String(s.ascii)] } as PatchBlock,
    { key: 'hmrime/comment', lines: ['  hmrime/comment: ' + String(s.showComment)] } as PatchBlock,
    { key: 'hmrime/learn', lines: ['  hmrime/learn: ' + String(s.learn)] } as PatchBlock,
    { key: 'hmrime/fuzzy', lines: ['  hmrime/fuzzy: ' + String(s.fuzzy === true)] } as PatchBlock,
    { key: 'hmrime/schema', lines: ['  hmrime/schema: ' + yamlScalar(s.schema)] } as PatchBlock,
    // base64 调色板快照：跨进程通道的老载体（Q2 探测结论出来前保持原样，别删也别新增键）
    // 值以 `%` 开头（percent 编码），必须加引号（见 yamlScalar 的注释）
    { key: 'hmrime/skin_light', lines: ['  hmrime/skin_light: ' + yamlScalar(s.skinLight ?? '')] } as PatchBlock,
    { key: 'hmrime/skin_dark', lines: ['  hmrime/skin_dark: ' + yamlScalar(s.skinDark ?? '')] } as PatchBlock,
    { key: 'hmrime/deploy_seq', lines: ['  hmrime/deploy_seq: ' + (s.deploySeq ?? 0)] } as PatchBlock,
    { key: 'hmrime/reset_seq', lines: ['  hmrime/reset_seq: ' + (s.resetSeq ?? 0)] } as PatchBlock,
    { key: 'hmrime/clear_seq', lines: ['  hmrime/clear_seq: ' + (s.clearSeq ?? 0)] } as PatchBlock
  ];
  // 成对配色（T3）：浅色方案配了深色方案时同时写 style/color_scheme_dark，
  // 让 librime/Weasel 口径也一致（面板颜色仍走 skin.txt + 设置事件）。
  const darkId: string = pairedDarkIdOf(s.skin);
  if (darkId.length > 0) {
    out.push({ key: 'style/color_scheme_dark', lines: ['  style/color_scheme_dark: ' + yamlScalar(darkId)] } as PatchBlock);
  }
  return out;
}

/**
 * 部署前自愈：把 `default.custom.yaml` 里老版本**裸拼**的镜像标量行重写成规范写法。
 *
 * 为什么必须由部署链路自己做（2026-12-17 真机 P0 第二轮）：`writeSettings()` 只在设置页
 * 保存时跑，而扩展进程的部署链路（`RimeEngine.runDeployOnce`）从不保存设置 —— 于是坏文件
 * 一直躺在盘上：yaml-cpp 在 `  hmrime/skin_light: %7B…` 处报
 * `error at line 21, column 22: unknown token` → **整份**补丁解析失败 → 里面的 `schema_list`
 * 一起失效 → 目标方案永不被编译 → 部署永久失败，点「重试」也一样（重试只是再读一次同一份坏文件）。
 *
 * 判据是「盘上写法 vs 按**当前设置值**生成的规范行」（`blockLineOutdated`），与磁盘现值无关：
 * 坏行里存的旧值可能和我们内存里的值完全相同（`sameSetting` 会判「没变」而跳过），所以不能
 * 靠值比较来触发，只能靠写法比较。
 *
 * 只碰 `SCALAR_MIRROR_KEYS`（值必须过 `yamlScalar()` 的那几个键）且确实非规范的块：
 *  - 文件不存在 / 读不出 / 空文件 → `[]`，不写盘（首装交给正常写盘链路，别抢它的活）；
 *  - 写法已规范（含用户手写的行尾注释）→ 不动，返回 `[]`；
 *  - 命中 → `patchUserDefault()` 合并式原子写：只替换这几个键的块，其它键、注释、
 *    `schema_list` 与用户自己的补丁原样保留（同一个 merge/rebuild 实现，`writeSettings` 也在用）。
 * 幂等：修好后再调一次，`blockLineOutdated` 判 false → 返回 `[]` 且不写盘。
 *
 * @returns 本次真正重写了的镜像键（没命中就是空数组）
 */
export function healOutdatedMirror(context: common.Context): string[] {
  // 镜像关掉后不再生成这些行，「非规范写法」也就不存在了；只读不写，绝不删用户已有的键
  if (!MIRROR_V1_KEYS) {
    return [];
  }
  const path: string = userDefaultCustomPath(context);
  if (!fileExists(path)) {
    return [];
  }
  let text: string = '';
  try {
    text = fs.readTextSync(path);
  } catch (e) {
    // 读不出（权限/半写）就别动它：部署链路的其它自愈会处理，不在这里猜
    hilog.warn(DOMAIN, TAG, 'heal mirror read failed: %{public}s', (e as Error).message);
    return [];
  }
  if (text.length === 0) {
    return [];
  }
  // 值取「当前设置」，与盘上现状无关：目标是把这几行按现在的设置重写成规范写法。
  // loadSettings 有内容缓存（同一份文本不会重复解析），读不到就退回内存缓存。
  let s: RimeSettings = cache;
  try {
    s = loadSettings(context);
  } catch (e) {
    s = currentSettings();
  }
  // loadSettings 自己的 schema_list 自愈会走 writeSettings，可能刚重写了这份文件：重读再判
  try {
    const again: string = fs.readTextSync(path);
    if (again.length > 0) {
      text = again;
    }
  } catch (e) {
    // 重读失败就按上面那份文本判，不影响正确性（patchUserDefault 会再读一次盘）
  }
  const hits: PatchBlock[] = [];
  const keys: string[] = [];
  for (const b of mirrorBlocks(s)) {
    if (SCALAR_MIRROR_KEYS.indexOf(b.key) >= 0 && blockLineOutdated(text, b)) {
      hits.push(b);
      keys.push(b.key);
    }
  }
  if (hits.length === 0) {
    return [];
  }
  if (!patchUserDefault(context, hits)) {
    hilog.error(DOMAIN, TAG, 'heal mirror keys FAILED: %{public}s', keys.join(','));
    return [];
  }
  hilog.info(DOMAIN, TAG, 'heal mirror keys: %{public}s', keys.join(','));
  return keys;
}

/**
 * 新文件（`rime-user/hmrime.custom.yaml`）里的键值，顺序 = 写盘顺序。
 *
 * `hmrime/look/skin_dark` 写空串 = 「按命名约定自动推导」（等于 `pairedDarkIdOf(skin)`）；
 * 用户手写了非空值表示显式指定独立深色皮肤，写盘时**不覆盖**（HmrimeConfig 的
 * 「空串不盖非空」规则），本轮也不参与推导（面板仍按 skin 推导，保持行为不变）。
 */
function hmrimeFieldsOf(s: RimeSettings): HmrimeField[] {
  return [
    { key: KEY_CANDIDATE_LIMIT, value: String(s.candidateLimit) } as HmrimeField,
    { key: KEY_LAYOUT, value: s.layout } as HmrimeField,
    { key: KEY_ASCII, value: String(s.ascii) } as HmrimeField,
    { key: KEY_SIMPLIFIED, value: String(s.simplified) } as HmrimeField,
    { key: KEY_PUNCT, value: String(s.punct) } as HmrimeField,
    { key: KEY_FULL_SHAPE, value: String(s.fullShape === true) } as HmrimeField,
    { key: KEY_LEARN, value: String(s.learn) } as HmrimeField,
    { key: KEY_FUZZY, value: String(s.fuzzy === true) } as HmrimeField,
    { key: KEY_FUZZY_GROUPS, value: parseFuzzyGroups(s.fuzzyGroups ?? '') } as HmrimeField,
    { key: KEY_QUICK_INPUT, value: String(s.quickInput !== false) } as HmrimeField,
    { key: KEY_AUX_CODE, value: String(s.auxCode === true) } as HmrimeField,
    { key: KEY_AUX_DICT, value: (s.auxDict ?? DEFAULT_SETTINGS.auxDict ?? 'ZRM_Aux-code_4.3') } as HmrimeField,
    { key: KEY_SHOW_STATUS_BAR, value: String(s.showStatusBar !== false) } as HmrimeField,
    { key: KEY_COMMENT, value: String(s.showComment) } as HmrimeField,
    { key: KEY_SCHEMA, value: s.schema } as HmrimeField,
    { key: KEY_FONT_POINT, value: String(s.fontSize) } as HmrimeField,
    { key: KEY_DARK_MODE, value: s.darkMode } as HmrimeField,
    { key: KEY_SKIN_LIGHT, value: s.skin } as HmrimeField,
    { key: KEY_SKIN_DARK, value: '' } as HmrimeField,
    { key: KEY_DEPLOY_SEQ, value: String(s.deploySeq ?? 0) } as HmrimeField,
    { key: KEY_RESET_SEQ, value: String(s.resetSeq ?? 0) } as HmrimeField,
    { key: KEY_CLEAR_SEQ, value: String(s.clearSeq ?? 0) } as HmrimeField
  ];
}

/**
 * 找出 `key:` 后面那个整数的原文（找不到/不是整数返回空串）。
 *
 * 不用正则：ArkTS 会把 `RegExp.exec()` 的结果当结构体类型比（arkts-no-structural-typing），
 * 这里只需要两个候选数键的值比大小，手写扫描更稳。
 */
function numericValueAfter(text: string, key: string): string {
  const at: number = text.indexOf(key + ':');
  if (at < 0) {
    return '';
  }
  let i: number = at + key.length + 1;
  while (i < text.length && (text.charAt(i) === ' ' || text.charAt(i) === '\t')) {
    i++;
  }
  let out: string = '';
  while (i < text.length) {
    const ch: string = text.charAt(i);
    if (ch < '0' || ch > '9') {
      break;
    }
    out += ch;
    i++;
  }
  return out;
}

/** 两份设置里同一个键的值是否相同（决定要不要写这个键） */
function sameSetting(key: string, a: RimeSettings, b: RimeSettings): boolean {
  if (key === 'hmrime/candidate_limit') {
    return a.candidateLimit === b.candidateLimit;
  }
  if (key === 'menu/page_size') {
    // 与 hmrime/candidate_limit 同一个值（引擎页 = 显示页）：相等就不用重写，
    // 老文件里的 7/8 也会在保存时被对齐到用户当前候选数。
    return a.candidateLimit === b.candidateLimit;
  }
  if (key === 'style/color_scheme') {
    return a.skin === b.skin;
  }
  if (key === 'style/color_scheme_dark') {
    // 配对方案 id 由选择的皮肤推导，不是独立设置项
    return pairedDarkIdOf(a.skin) === pairedDarkIdOf(b.skin);
  }
  if (key === 'style/hmrime_font_point') {
    return a.fontSize === b.fontSize;
  }
  if (key === 'style/hmrime_dark_mode') {
    return a.darkMode === b.darkMode;
  }
  if (key === 'style/hmrime_layout') {
    return a.layout === b.layout;
  }
  if (key === 'hmrime/simplified') {
    return a.simplified === b.simplified;
  }
  if (key === 'hmrime/punct') {
    return a.punct === b.punct;
  }
  if (key === 'hmrime/full_shape') {
    return (a.fullShape === true) === (b.fullShape === true);
  }
  if (key === 'hmrime/ascii') {
    return a.ascii === b.ascii;
  }
  if (key === 'hmrime/comment') {
    return a.showComment === b.showComment;
  }
  if (key === 'hmrime/learn') {
    return a.learn === b.learn;
  }
  if (key === 'hmrime/fuzzy') {
    return (a.fuzzy === true) === (b.fuzzy === true);
  }
  if (key === 'hmrime/fuzzy_groups') {
    return parseFuzzyGroups(a.fuzzyGroups ?? '') === parseFuzzyGroups(b.fuzzyGroups ?? '');
  }
  if (key === 'hmrime/quick_input') {
    return (a.quickInput !== false) === (b.quickInput !== false);
  }
  if (key === 'hmrime/show_status_bar') {
    return (a.showStatusBar !== false) === (b.showStatusBar !== false);
  }
  if (key === 'hmrime/aux_code') {
    return (a.auxCode === true) === (b.auxCode === true);
  }
  if (key === 'hmrime/aux_code_dict') {
    return (a.auxDict ?? '') === (b.auxDict ?? '');
  }
  if (key === 'hmrime/schema') {
    return a.schema === b.schema;
  }
  if (key === 'hmrime/skin_light') {
    return (a.skinLight ?? '') === (b.skinLight ?? '');
  }
  if (key === 'hmrime/skin_dark') {
    return (a.skinDark ?? '') === (b.skinDark ?? '');
  }
  if (key === 'hmrime/deploy_seq') {
    return (a.deploySeq ?? 0) === (b.deploySeq ?? 0);
  }
  if (key === 'hmrime/reset_seq') {
    return (a.resetSeq ?? 0) === (b.resetSeq ?? 0);
  }
  if (key === 'hmrime/clear_seq') {
    return (a.clearSeq ?? 0) === (b.clearSeq ?? 0);
  }
  return true;
}

/**
 * 写入时确定模糊音分组（兼容三种调用口径）：
 *  - 带 fuzzyGroups（设置页/事件回存）→ 以它为准；
 *  - 只带老 fuzzy（旧 UI/引擎内部）：true 时保留缓存里的分组（没有则全部分组），false 时清空；
 *  - 两个都没带 → 沿用缓存。
 */
function resolveFuzzyGroups(next: RimeSettings, base: RimeSettings): string {
  if (next.fuzzyGroups !== undefined) {
    return parseFuzzyGroups(next.fuzzyGroups);
  }
  const cached: string = parseFuzzyGroups(base.fuzzyGroups ?? '');
  if (next.fuzzy === true) {
    return cached.length > 0 ? cached : ALL_FUZZY_GROUPS;
  }
  if (next.fuzzy === false) {
    return '';
  }
  return cached;
}

function writeSettings(context: common.Context, next: RimeSettings, broadcast: boolean): boolean {
  const groups: string = resolveFuzzyGroups(next, cache);
  const clean: RimeSettings = {
    candidateLimit: clampInt(next.candidateLimit, 1, 9, DEFAULT_SETTINGS.candidateLimit),
    fontSize: clampInt(next.fontSize, 12, 24, DEFAULT_SETTINGS.fontSize),
    darkMode: normalize(next.darkMode),
    showComment: next.showComment,
    ascii: next.ascii,
    simplified: next.simplified,
    punct: next.punct,
    fullShape: next.fullShape === undefined ? (cache.fullShape === true) : next.fullShape === true,
    learn: next.learn,
    // 旧调用方（设置页/引擎内部）构造字面量时可能不带 fuzzy：沿用现值而不是重置。
    // 1.1 起 fuzzy 是 fuzzyGroups 的派生值（有任一组 = true），旧版本回退时读它开启全分组。
    fuzzy: groups.length > 0,
    fuzzyGroups: groups,
    quickInput: next.quickInput === undefined ? (cache.quickInput !== false) : next.quickInput === true,
    auxCode: next.auxCode === undefined ? (cache.auxCode === true) : next.auxCode === true,
    auxDict: (next.auxDict ?? cache.auxDict ?? 'ZRM_Aux-code_4.3'),
    showStatusBar: next.showStatusBar === undefined ? (cache.showStatusBar !== false) : next.showStatusBar === true,
    schema: next.schema,
    skin: next.skin,
    // 皮肤颜色跟着设置一起过沙箱（见 Skin.ets 顶部说明）。调用方没带（设置页保存时）
    // 就在本进程解析；调用方带了（扩展收到事件后回存）必须原样保留——扩展进程看不到
    // 设置页写的皮肤 yaml，重算会把品红算成内置白色。
    skinLight: next.skinLight !== undefined && next.skinLight.length > 0 ? next.skinLight : skinPayload(next.skin)[0],
    skinDark: next.skinDark !== undefined && next.skinDark.length > 0 ? next.skinDark : skinPayload(next.skin)[1],
    layout: next.layout === LAYOUT_VERTICAL ? LAYOUT_VERTICAL : LAYOUT_HORIZONTAL,
    deploySeq: next.deploySeq ?? 0,
    resetSeq: next.resetSeq ?? 0,
    clearSeq: next.clearSeq ?? 0
  };
  const path: string = userDefaultCustomPath(context);
  const hmPath: string = hmrimeCustomPath(context);
  const exists: boolean = fileExists(path);
  // 文件里压根没有的键要补上：导入的 default.custom.yaml 可能只带 menu/page_size，
  // 而 hmrime/* 默认值（简繁、标点…）只存在于文件里，缺了就会变成「界面显示简体、
  // 输出繁体」。只补缺键，不动文件里已有的值。
  let present: string[] = [];
  // 文件里两个候选数键互相打架（`menu/page_size: 7` + `hmrime/candidate_limit: 5`）：
  // 读的时候按行序后者胜，写回时又因为「各自与基线相等」被双双跳过，文件就永久停在
  // 7/5 并存。真正生效的值会随行序变化，所以发现不一致就两个键一起重写成同一个数。
  let conflictingLimit: boolean = false;
  // 基线 = **文件现值**，不是本进程缓存。真机 2026-12-11 实证：扩展收到设置事件时
  // `subscribeSettings` 已经把 cache 覆盖成新值（7），若再拿 cache 当基线，
  // `menu/page_size` 就「看起来没变」被跳过，写盘只补了 schema_list，文件停在 9——
  // 于是「事件应用了 7、部署了 7」，一重启扩展又读回 9。
  let onDisk: RimeSettings | null = null;
  // 文件里到底有没有 `  schema_list:` —— 必须看**落盘文本**，不能用 `present`（=seenKeys）：
  // schema_list 是容器键，parse 只把它记进 seenContainerKeys，叶子键里永远没有它，
  // 所以 `present.indexOf('schema_list') < 0` 恒为真 → 每次保存都把 shared 版那 2 项补回去，
  // 冲掉 ensureSchemaListed 刚登记的方案（真机 2026-12-15 14:55 又复现了一次：日志先有
  // `lazy schema ... registered into schema_list`，随即 `schema_list missing in user patch,
  // restore from shared` + `patched 2 key(s)`，清单回到 luna,double）。
  let hasListOnDisk: boolean = false;
  // 盘上原文（老版本裸拼的坏行修复要用，见 blockLineOutdated）
  let textOnDisk: string = '';
  if (exists) {
    try {
      const text: string = fs.readTextSync(path);
      textOnDisk = text;
      const parsed: ParsedPatch = parseDetailed(text);
      onDisk = parsed.settings;
      present = parsed.keys;
      hasListOnDisk = /(^|\n)[ \t]*schema_list:/.test(text);
      const pageSize: string = numericValueAfter(text, 'menu/page_size');
      const limitKey: string = numericValueAfter(text, 'hmrime/candidate_limit');
      conflictingLimit = pageSize.length > 0 && limitKey.length > 0 && pageSize !== limitKey;
    } catch (e) {
      present = [];
      onDisk = null;
    }
  }
  // 只写「本次真的变了」的键，不能整段重写：真机 bug——用户导入 `menu/page_size: 5` 后，
  // 设置页 state 可能还是 9（比如旧版本 parse 读不出嵌套写法），点一下字号就把 5 覆盖回 9。
  // 以文件现值为基线后，没改过的键保留文件里的值，页面只负责它真正动过的那一个。
  const base: RimeSettings = onDisk !== null ? onDisk : cache;
  cache = clean;
  version++;
  // 默认补丁文件只放两类键：引擎键（永远）+ 老键镜像（MIRROR_V1_KEYS 期间）。
  // 我们的自有设置已经搬到 hmrime.custom.yaml，这里不再新增 hmrime 语义键。
  const all: PatchBlock[] = MIRROR_V1_KEYS
    ? engineBlocks(clean).concat(mirrorBlocks(clean))
    : engineBlocks(clean);
  // 老版本裸拼留下的非规范行（`%` 开头没引号）：值没变也要重写，否则 librime 永远读不动这份文件。
  // 只在文件存在时检查；一次修复后盘上写法即等于规范写法，不会反复写盘。
  const outdated: string[] = [];
  if (exists && textOnDisk.length > 0) {
    for (const b of all) {
      if (SCALAR_MIRROR_KEYS.indexOf(b.key) >= 0 && blockLineOutdated(textOnDisk, b)) {
        outdated.push(b.key);
      }
    }
  }
  // 文件不存在时全量写（首启就要有全部键，否则面板/librime 各用各的默认值）；
  // 文件存在时只写变化的键 + 文件里缺的键，其余键（含用户自己写的页面之外的补丁）原样保留。
  const items: PatchBlock[] = exists
    ? all.filter((b: PatchBlock) => present.indexOf(b.key) < 0 || !sameSetting(b.key, clean, base) ||
        outdated.indexOf(b.key) >= 0 ||
        (conflictingLimit && (b.key === 'menu/page_size' || b.key === 'hmrime/candidate_limit')))
    : all;
  if (outdated.length > 0 && items.length > 0) {
    hilog.info(DOMAIN, TAG, 'rescalar mirror keys: %{public}s', outdated.join(','));
  }
  // schema_list 必须留在用户文件里：librime 只认 user 目录那一份 default.custom.yaml，
  // 它覆盖掉 shared 版之后，共享版里的 schema_list 就一起被遮蔽，回落到上游 default.yaml
  // 的 bopomofo / cangjie5 / … → 部署 4 个 failure 并报 `missing input schema: bopomofo`。
  // 真机 2026-12-10：导入只带 menu/page_size 的配置后正是这个现象。缺就补回。
  // 只在用户文件里**真的缺** schema_list 时才补（判据是落盘文本，见上面的 hasListOnDisk）。
  // 旧写法 `present.indexOf('schema_list') < 0` 恒真——schema_list 从来不在 seenKeys 里，
  // 于是每次保存都会把整段清单重写成 shared 版那 2 项，把 ensureSchemaListed 刚登记进去的
  // 方案（double_pinyin_fuzhu/导入方案）冲掉。真机 2026-12-15 14:42 与 14:55 两次现场。
  if (!exists || !hasListOnDisk) {
    const listBlock: PatchBlock | null = schemaListBlock(context);
    if (listBlock !== null) {
      items.push(listBlock);
      hilog.info(DOMAIN, TAG, 'schema_list missing in user patch, restore from shared');
    }
  }
  let ok: boolean = true;
  if (!exists || items.length > 0) {
    ok = patchUserDefault(context, items, HEADER_LINES);
  }
  if (!ok) {
    hilog.error(DOMAIN, TAG, 'save failed: %{public}s', path);
    return false;
  }
  // 自有配置（唯一权威副本）：原子写 + 只写变化的键；文件缺失/老格式时整份落盘。
  // 失败不回滚默认补丁（镜像/引擎键已经写进去了，下次保存会再试），但要打出来：
  // 设置页读的是这份文件，写失败意味着「面板看得到、设置页看不到」。
  const hmOk: boolean = writeHmrime(context, hmrimeFieldsOf(clean), hmrimeFieldsOf(DEFAULT_SETTINGS));
  if (!hmOk) {
    hilog.error(DOMAIN, TAG, 'hmrime custom save failed: %{public}s', hmPath);
  }
  stamp = fileStamp(path);
  try {
    lastText = fs.readTextSync(path) + '\u0000' + readTextOrEmpty(hmPath);
  } catch (e) {
    lastText = '';
  }
  // 落盘后回读一次清单（真机复验判据：导入/懒登记后这里必须是 3 项，30 秒后仍 3 项）。
  if (lastText.length > 0) {
    hilog.info(DOMAIN, TAG, 'schema_list now=[%{public}s]', schemaIdsInUserPatch(lastText).join(','));
  }
  hilog.info(DOMAIN, TAG, 'saved limit=%{public}d size=%{public}d dark=%{public}s schema=%{public}s keys=%{public}s hmrime_ok=%{public}s',
    clean.candidateLimit, clean.fontSize, clean.darkMode, clean.schema,
    items.map((b: PatchBlock) => b.key).join(','), String(hmOk));
  if (broadcast) {
    publishSettings(clean);
  }
  return ok && hmOk;
}

/** 恢复默认（设置页「恢复默认」按钮） */
/**
 * 把「文件里写着、但引擎还没编制」的当前方案补进设置缓存（不广播）。
 *
 * 场景（2026-12-15 用户反馈「选 stroke 后打字仍是原生方案候选、重启又退回」）：
 * 用户选了还没编制过的方案 → 文件里已有 `hmrime/schema: stroke` 与 schema_list，
 * 但 `build/stroke.schema.yaml` 还不存在，引擎此刻切不过去。冷启动时
 * RimeEngine.applySavedModes 走懒编译，而 deployLazySchema() 只在
 * `currentSettings().schema === id` 时才真正 select；不在这里补一步，
 * 设置缓存仍是默认方案 → 永远「not switching」，且每次冷启动都退回默认。
 *
 * 用 persistSettings 而不是 saveSettings：后者会广播设置事件，扩展自己的订阅
 * 再进来一次就成「存盘 → 广播 → 再存盘」的自我循环。
 */
export function persistWantedSchema(context: common.Context, id: string): boolean {
  const cur: RimeSettings = loadSettings(context);
  if (cur.schema === id) {
    return true;
  }
  const next: RimeSettings = {
    candidateLimit: cur.candidateLimit, fontSize: cur.fontSize, darkMode: cur.darkMode,
    showComment: cur.showComment, ascii: cur.ascii, simplified: cur.simplified,
    punct: cur.punct, fullShape: cur.fullShape, learn: cur.learn, schema: id, skin: cur.skin,
    auxCode: cur.auxCode, auxDict: cur.auxDict,
    layout: cur.layout, fuzzy: cur.fuzzy, fuzzyGroups: cur.fuzzyGroups,
    quickInput: cur.quickInput, showStatusBar: cur.showStatusBar,
    skinLight: cur.skinLight,
    skinDark: cur.skinDark, deploySeq: cur.deploySeq, resetSeq: cur.resetSeq,
    clearSeq: cur.clearSeq
  };
  return persistSettings(context, next);
}

export function resetSettings(context: common.Context): boolean {
  return saveSettings(context, DEFAULT_SETTINGS);
}
/** 把设置写成 rime patch 风格的 YAML（设置窗口与配置文件共用这一份） */
function serializeYaml(s: RimeSettings): string {
  const lines: string[] = [
    '# 鸿蒙 Rime 用户设置（可直接编辑，改完在设置页点「重新部署」或重开设置窗口生效）',
    '# hmrime/candidate_limit 每页候选数（1-9；部署期 menu/page_size 跟随它，翻页走引擎）',
    '# style/color_scheme  配色方案 id（默认 harmony_ink_light；也可用自定义/导入方案 id）',
    '# style/hmrime_*      本输入法专用项，librime 不读，只给面板用',
    'patch:',
    '  menu/page_size: ' + s.candidateLimit,
    '  hmrime/candidate_limit: ' + s.candidateLimit,
    '  style/color_scheme: ' + s.skin
  ];
  // 成对配色（T3）：浅色方案配了深色方案时把 style/color_scheme_dark 一起写进去
  const pairedDark: string = pairedDarkIdOf(s.skin);
  if (pairedDark.length > 0) {
    lines.push('  style/color_scheme_dark: ' + pairedDark);
  }
  lines.push(
    '  style/hmrime_font_point: ' + s.fontSize,
    '  style/hmrime_dark_mode: ' + s.darkMode,
    '  style/hmrime_layout: ' + s.layout,
    '  hmrime/simplified: ' + String(s.simplified),
    '  hmrime/punct: ' + String(s.punct),
    '  hmrime/full_shape: ' + String(s.fullShape === true),
    '  hmrime/ascii: ' + String(s.ascii),
    '  hmrime/comment: ' + String(s.showComment),
    '  hmrime/learn: ' + String(s.learn),
    '  hmrime/fuzzy: ' + String(s.fuzzy),
    '  hmrime/fuzzy_groups: ' + yamlScalar(parseFuzzyGroups(s.fuzzyGroups ?? '')),
    '  hmrime/quick_input: ' + String(s.quickInput !== false),
    '  hmrime/aux_code: ' + String(s.auxCode === true),
    '  hmrime/aux_code_dict: ' + yamlScalar(s.auxDict ?? 'ZRM_Aux-code_4.3'),
    '  hmrime/show_status_bar: ' + String(s.showStatusBar !== false),
    '  hmrime/schema: ' + s.schema,
    '  hmrime/skin_light: ' + (s.skinLight ?? ''),
    '  hmrime/skin_dark: ' + (s.skinDark ?? ''),
    '  hmrime/deploy_seq: ' + (s.deploySeq ?? 0),
    '  hmrime/reset_seq: ' + (s.resetSeq ?? 0),
    '  hmrime/clear_seq: ' + (s.clearSeq ?? 0),
    ''
  );
  return lines.join('\n');
}

/** 把设置序列化成一行 JSON（文件与跨进程事件共用同一格式） */
function toJson(s: RimeSettings): string {
  // 必须带上全部字段：事件是跨进程唯一的实时通道，漏字段会让对面 parse 成默认值
  // （曾经漏了 simplified/punct，表现为「点繁体、对面仍是简体」）
  // 事件载荷复用同一份 YAML：保证「文件」与「跨进程事件」永远同构，解析器只有一个
  return serializeYaml(s);
}

/**
 * 广播设置变更。
 *
 * 设置页在 UIAbility 进程、输入法面板在扩展进程，两个进程的 filesDir 沙箱不是同一个
 * 物理目录（真机实测：扩展写出的 settings.json 在应用侧看不到），所以文件只能当
 * “本进程冷启动缓存”，跨进程靠公共事件把值送过去。
 */
function publishNamed(event: string, next: RimeSettings): void {
  const payload: string = toJson(next);
  const parameters: Record<string, Object> = { 'hmrimeSettings': payload };
  const data: commonEventManager.CommonEventPublishData = { parameters: parameters };
  try {
    commonEventManager.publish(event, data, (err: Error) => {
      if (err) {
        hilog.warn(DOMAIN, TAG, 'publish %{public}s failed: %{public}s', event, JSON.stringify(err));
      }
    });
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'publish %{public}s threw: %{public}s', event, String(e));
  }
}

function subscribeNamed(event: string, onApply: (next: RimeSettings) => void): void {
  try {
    commonEventManager.createSubscriber({ events: [event] },
      (err: Error, subscriber: commonEventManager.CommonEventSubscriber) => {
        if (err) {
          hilog.error(DOMAIN, TAG, 'createSubscriber %{public}s failed: %{public}s', event, JSON.stringify(err));
          return;
        }
        commonEventManager.subscribe(subscriber,
          (e: Error, data: commonEventManager.CommonEventData) => {
            if (e) {
              return;
            }
            const params: Record<string, Object> = data.parameters as Record<string, Object>;
            const raw: Object | undefined = params['hmrimeSettings'];
            if (typeof raw !== 'string' || raw.length === 0) {
              return;
            }
            try {
              onApply(parse(raw));
            } catch (err) {
              hilog.error(DOMAIN, TAG, 'snapshot parse failed');
            }
          });
      });
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'subscribeNamed threw: %{public}s', String(e));
  }
}

export function publishSettings(next: RimeSettings): void {
  const payload: string = toJson(next);
  const parameters: Record<string, Object> = { 'hmrimeSettings': payload };
  const data: commonEventManager.CommonEventPublishData = { parameters: parameters };
  // 跨进程不靠这个事件（本 SDK 未开放有序事件给三方），设置文件才是唯一通道；
  // 这里保留一次同进程广播，方便调试面板/设置页在同一进程时的即时刷新。
  try {
    commonEventManager.publish(SETTINGS_EVENT, data, (err: Error) => {
      if (err) {
        hilog.warn(DOMAIN, TAG, 'publish failed: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, 'published settings event');
    });
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'publish threw: %{public}s', String(e));
  }
}

/** 扩展把「自己这份」设置广播出去，设置页据此显示真实生效值（不是它自己沙箱里的旧值） */
export function publishSnapshot(next: RimeSettings): void {
  publishNamed(SETTINGS_SNAPSHOT, next);
}

/** 设置页订阅扩展发来的快照 */
export function subscribeSnapshot(onSnapshot: (next: RimeSettings) => void): void {
  subscribeNamed(SETTINGS_SNAPSHOT, onSnapshot);
}

/** 把外部（扩展）来的值直接作为当前值，不再写盘、不再广播，避免来回打架 */
export function adoptSettings(next: RimeSettings): void {
  cache = next;
  version++;
}

/** 输入法扩展侧订阅设置变更（在 onCreate 里调一次） */
export function subscribeSettings(onApply: (next: RimeSettings) => void): void {
  try {
    commonEventManager.createSubscriber({ events: [SETTINGS_EVENT] },
      (err: Error, subscriber: commonEventManager.CommonEventSubscriber) => {
        if (err) {
          hilog.error(DOMAIN, TAG, 'createSubscriber failed: %{public}s', JSON.stringify(err));
          return;
        }
        commonEventManager.subscribe(subscriber,
          (e: Error, data: commonEventManager.CommonEventData) => {
            if (e) {
              hilog.error(DOMAIN, TAG, 'subscribe callback err: %{public}s', JSON.stringify(e));
              return;
            }
            const params: Record<string, Object> = data.parameters as Record<string, Object>;
            const payload: Object = params['hmrimeSettings'];
            if (typeof payload !== 'string') {
              return;
            }
            cache = parse(payload as string);
            version++;
            hilog.info(DOMAIN, TAG, 'remote settings limit=%{public}d size=%{public}d dark=%{public}s',
              cache.candidateLimit, cache.fontSize, cache.darkMode);
            onApply(cache);
            try {
              subscriber.finishCommonEvent();
            } catch (e) {
              hilog.warn(DOMAIN, TAG, 'finishCommonEvent failed: %{public}s', String(e));
            }
          });
        hilog.info(DOMAIN, TAG, 'subscribed settings event');
      });
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'subscribe threw: %{public}s', String(e));
  }
}

/** 扩展侧：向应用进程要一份当前设置（应用侧用 subscribeSettingsRequest 应答） */
export function requestSettings(): void {
  try {
    const data: commonEventManager.CommonEventPublishData = { parameters: { 'hmrimeAsk': '1' } };
    commonEventManager.publish(SETTINGS_REQUEST, data, (err: Error) => {
      if (err) {
        hilog.warn(DOMAIN, TAG, 'request settings failed: %{public}s', JSON.stringify(err));
      }
    });
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'request settings threw: %{public}s', String(e));
  }
}

/** 应用侧：收到扩展的请求就回一份当前设置 */
export function subscribeSettingsRequest(onRequest: () => void): void {
  try {
    commonEventManager.createSubscriber({ events: [SETTINGS_REQUEST] },
      (err: Error, subscriber: commonEventManager.CommonEventSubscriber) => {
        if (err) {
          hilog.error(DOMAIN, TAG, 'createSubscriber(request) failed: %{public}s', JSON.stringify(err));
          return;
        }
        commonEventManager.subscribe(subscriber, (e: Error) => {
          if (e) {
            return;
          }
          hilog.info(DOMAIN, TAG, 'settings requested by extension');
          onRequest();
        });
      });
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'subscribeSettingsRequest threw: %{public}s', String(e));
  }
}
