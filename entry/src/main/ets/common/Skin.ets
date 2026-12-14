/**
 * 皮肤（BL-2）——按 weasel 的语义：一套「配色方案（color scheme）」= 一组颜色，
 * 再叠一个「明暗」开关（跟随系统 / 浅色 / 深色）。这样和 rime 社区的外观设定
 * （weasel.yaml 的 style/ 与 preset_color_schemes/）字段口径一致，方便直接搬运配置。
 *
 * 兼容口径（与 Weasel / Squirrel 官方文件一致，详见 docs/配置兼容性审计.md）：
 *  - 读入源：rime-user/weasel.custom.yaml（Windows）、rime-user/squirrel.custom.yaml（macOS），
 *    以及旧的 files/style.custom.yaml（只读兼容一版，读到会打迁移提示）。
 *  - 结构：顶层 patch:，方案在 "preset_color_schemes/<id>:" 下；
 *    也兼容没有 patch: 的裸 preset_color_schemes: 与单方案文件。
 *  - 颜色：Weasel 的 0x 值是 **0xBBGGRR**（wiki CustomizationGuide「順序是藍綠紅」），
 *    读到 0x 值时换位成内部 #RRGGBB；内部 #RRGGBB 与 JSON 里的 # 值不受影响。
 *  - 写盘：同样输出 patch + 0xBBGGRR，因此拷到 Weasel / Squirrel 也能直接用。
 *
 * 支持的 weasel 字段（preset_color_schemes/<id>/ 下）：
 *   name / author                             方案显示名
 *   back_color                                面板底色
 *   border_color                              边框/分隔线
 *   text_color / candidate_text_color         候选文字
 *   hilited_candidate_text_color              选中候选文字（做强调色）
 *   hilited_candidate_back_color              选中候选底色
 *   hilited_text_color / hilited_back_color   编码区（拼音）文字/底色
 *   comment_text_color                        注释文字
 *   label_color                               候选序号
 *   corner_radius                             圆角
 *   font_point                                字号（磅）
 *   horizontal                                true=横排（本工程横排时拼音一行、候选一行）
 *
 * style/ 段里的同名键（font_point / corner_radius / horizontal）作为全局默认值。
 *
 * 每个内置方案都带 light / dark 两套颜色；custom 配置文件里给出的方案只有一套，
 * 明暗两种模式共用（够用，且不逼用户写两份）。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import type { BusinessError } from '@kit.BasicServicesKit';
import { rimeFilesRoot, rimeUserDir, stripComment, unquote } from './RimeConfigWriter';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Skin';
const FILE_NAME = 'skin.txt';
/** 旧版自建文件名：只读兼容一版，读到会提示迁移 */
const LEGACY_CUSTOM_NAME = 'style.custom.yaml';
/** 官方（Weasel / Squirrel）的 per-app 定制文件名，按顺序读 */
const CUSTOM_NAMES: string[] = ['weasel.custom.yaml', 'squirrel.custom.yaml'];
/** 我们写盘的规范位置（Weasel 的 PC 端文件名） */
const CUSTOM_WRITE_NAME = 'weasel.custom.yaml';
/** 写出的文件带这个标记，读入时据此判断 0x 值是否 BGR（旧文件是 RRGGBB） */
const MARKER_LINE = 'source: hmrime';

export interface Skin {
  id: string;
  label: string;
  /** 来自自定义目录或导入（设置页据此显示「编辑」入口） */
  custom: boolean;
  back: string;
  text: string;
  accent: string;
  divider: string;
  hilite: string;
  labelColor: string;
  commentColor: string;
  radius: number;
  fontPoint: number;
  horizontal: boolean;
  darkBack: string;
  darkText: string;
  darkAccent: string;
  darkDivider: string;
  darkHilite: string;
  darkLabelColor: string;
  darkCommentColor: string;
}

/** 某一时刻真正用于绘制的一组颜色 */
export interface SkinColors {
  back: string;
  text: string;
  accent: string;
  divider: string;
  hilite: string;
  label: string;
  comment: string;
  radius: number;
  fontPoint: number;
  horizontal: boolean;
}

function mk(id: string, label: string, radius: number,
  back: string, text: string, accent: string, divider: string, hilite: string,
  darkBack: string, darkText: string, darkAccent: string, darkDivider: string,
  darkHilite: string, fontPoint: number, horizontal: boolean,
  labelColor: string, commentColor: string,
  darkLabelColor: string, darkCommentColor: string, custom: boolean = false): Skin {
  return {
    id, label, radius, fontPoint, horizontal, custom,
    back, text, accent, divider, hilite, labelColor, commentColor,
    darkBack, darkText, darkAccent, darkDivider, darkHilite, darkLabelColor, darkCommentColor
  };
}

/** 内置预设：id 也写进 skin.txt 与设置文件 */
const BUILTIN: Skin[] = [
  mk('light', '素白', 6, '#FFFFFF', '#202124', '#1A73E8', '#DADCE0', '#E8F0FE',
    '#202124', '#E8EAED', '#8AB4F8', '#3C4043', '#2D3A56',
    0, true, '#5F6368', '#5F6368', '#9AA0A6', '#9AA0A6'),
  mk('sepia', '宣纸', 4, '#FAF4E4', '#3B3226', '#8C6D3F', '#E2D6BE', '#F0E3C8',
    '#2A241B', '#EFE6D2', '#D8B36A', '#4A4234', '#3D3426',
    0, true, '#7A6B52', '#7A6B52', '#B7A88C', '#B7A88C'),
  mk('dark', '夜墨', 6, '#2B2B2B', '#E8EAED', '#8AB4F8', '#3C4043', '#2D3A56',
    '#1B1B1B', '#E8EAED', '#8AB4F8', '#3C4043', '#2D3A56',
    0, true, '#9AA0A6', '#9AA0A6', '#9AA0A6', '#9AA0A6'),
  mk('ink', '墨韵', 10, '#1F2124', '#D8DEE9', '#F0B45A', '#33373C', '#3A3226',
    '#141518', '#D8DEE9', '#F0B45A', '#2A2D31', '#3A3226',
    0, true, '#8A94A6', '#8A94A6', '#8A94A6', '#8A94A6')
];

/** 运行期可扩展：读 custom 文件后追加 */
let customSkins: Skin[] = [];
/** 随包内置的 weasel 配色（rawfile/skin/weasel.json），启动时读入 */
let bundledSkins: Skin[] = [];
/** style/ 里的全局默认（custom 文件没写方案时也生效） */
let styleDefaults: StyleDefaults = { fontPoint: 0, radius: 6, horizontal: true };

interface StyleDefaults {
  fontPoint: number;
  radius: number;
  horizontal: boolean;
}

/** rawfile 读不到时的兜底（与 rawfile/skin/weasel.json 保持一致，键名同 Weasel） */
const WEASEL_FALLBACK: string = `{"patch":{"preset_color_schemes":{
"weasel_apathy":{"name":"Apathy","label":"冷漠（来自小狼毫）","back_color":"#FFFFFF","text_color":"#424242","hilited_candidate_text_color":"#EE6E00","hilited_candidate_back_color":"#FFF0E4","border_color":"#E8E8E8","label_color":"#888888","comment_text_color":"#999999","corner_radius":5,"font_point":16,"horizontal":true,"dark":false},
"weasel_aqua":{"name":"Aqua","label":"碧水（来自小狼毫）","back_color":"#ECEEEE","text_color":"#606060","hilited_candidate_text_color":"#FA3A0A","hilited_candidate_back_color":"#FA3A0A","border_color":"#D8DCDC","label_color":"#909090","comment_text_color":"#5A5A5A","corner_radius":5,"font_point":16,"horizontal":true,"dark":false},
"weasel_lost_temple":{"name":"Lost Temple","label":"孤寺（来自小狼毫）","back_color":"#303030","text_color":"#E8F3F6","hilited_candidate_text_color":"#82E6CA","hilited_candidate_back_color":"#82E6CA","border_color":"#4A4A4A","label_color":"#9AB0B4","comment_text_color":"#82E6CA","corner_radius":5,"font_point":16,"horizontal":true,"dark":true}}}}`;

/** 读 rawfile/skin/weasel.json，注册为「（来自小狼毫）」内置皮肤 */
export function loadBundledSkins(context: common.Context): number {
  try {
    const bytes: Uint8Array = context.resourceManager.getRawFileContentSync('skin/weasel.json');
    const text: string = util.TextDecoder.create('utf-8').decodeToString(bytes);
    const parsed: SkinParseResult = parseSkinText(text, false);
    if (parsed.skins.length > 0) {
      bundledSkins = parsed.skins;
      hilog.info(DOMAIN, TAG, 'bundled weasel skins=%{public}d', parsed.skins.length);
      return parsed.skins.length;
    }
    hilog.warn(DOMAIN, TAG, 'rawfile weasel.json has no scheme: %{public}s', parsed.error);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'rawfile weasel.json unavailable, use fallback');
  }
  bundledSkins = parseSkinText(WEASEL_FALLBACK, false).skins;
  return bundledSkins.length;
}

export function allSkins(): Skin[] {
  const out: Skin[] = [];
  for (const s of BUILTIN) {
    out.push(s);
  }
  for (const s of bundledSkins) {
    out.push(s);
  }
  for (const s of customSkins) {
    out.push(s);
  }
  return out;
}

export function skinById(id: string): Skin {
  for (const s of allSkins()) {
    if (s.id === id) {
      return s;
    }
  }
  return BUILTIN[0];
}

export function nextSkinId(id: string, dir: number): string {
  const list: Skin[] = allSkins();
  const cur: Skin = skinById(id);
  const at: number = list.findIndex((s: Skin) => s.id === cur.id);
  const next: number = (at + dir + list.length) % list.length;
  return list[next].id;
}

/** 按明暗取出真正要用的颜色 */
export function colorsOf(id: string, dark: boolean): SkinColors {
  const s: Skin = skinById(id);
  return {
    back: dark ? s.darkBack : s.back,
    text: dark ? s.darkText : s.text,
    accent: dark ? s.darkAccent : s.accent,
    divider: dark ? s.darkDivider : s.divider,
    hilite: dark ? s.darkHilite : s.hilite,
    label: dark ? s.darkLabelColor : s.labelColor,
    comment: dark ? s.darkCommentColor : s.commentColor,
    radius: s.radius,
    fontPoint: s.fontPoint > 0 ? s.fontPoint : styleDefaults.fontPoint,
    horizontal: s.horizontal
  };
}

function skinPath(context: common.Context): string {
  return `${rimeFilesRoot(context)}/${FILE_NAME}`;
}

export function loadSkinId(context: common.Context): string {
  const path: string = skinPath(context);
  try {
    if (!fs.accessSync(path)) {
      return BUILTIN[0].id;
    }
    const text: string = fs.readTextSync(path).trim();
    return text.length > 0 ? skinById(text).id : BUILTIN[0].id;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'load skin failed: %{public}s', (e as BusinessError).message);
    return BUILTIN[0].id;
  }
}

/** 用户是否在本应用里显式选过皮肤（skin.txt 存在即算；不存在 = 全新/未选过） */
function hasSavedChoice(context: common.Context): boolean {
  try {
    return fs.accessSync(skinPath(context));
  } catch (e) {
    return false;
  }
}

export function saveSkinId(context: common.Context, id: string): void {
  const path: string = skinPath(context);
  try {
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, skinById(id).id);
    fs.fsyncSync(file.fd);
    fs.closeSync(file);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'save skin failed: %{public}s', (e as BusinessError).message);
  }
}

// ---------------------------------------------------------------- custom 配置

/**
 * 颜色归一化：Weasel / Squirrel 的 0x 值按 **0xBBGGRR**（wiki 口径）换位成 #RRGGBB；
 * 内部已有的 #RRGGBB（以及 JSON 里的 # 值）原样保留。
 *
 * @param bgr true = 该来源的 0x 值按 BBGGRR 解读（weasel/squirrel 文件）；
 *            false = 内部值，0x 也当 RRGGBB（如设置页输入框）。
 */
export function normalizeColor(raw: string, bgr: boolean = false): string {
  let v: string = raw.trim();
  if ((v.startsWith('\'') && v.endsWith('\'')) || (v.startsWith('"') && v.endsWith('"'))) {
    v = v.substring(1, v.length - 1);
  }
  const fromHex0x: boolean = /^0x/i.test(v);
  v = v.replace(/^0x/i, '').replace(/^#/, '');
  if (v.length === 8) {
    // 0xAABBGGRR：前两位是 alpha，丢掉（颜色部分仍是 BBGGRR）
    v = v.substring(2);
  } else if (v.length === 7) {
    v = v.substring(1);
  }
  if (!/^[0-9a-fA-F]{6}$/.test(v)) {
    return '';
  }
  if (bgr && fromHex0x) {
    // BBGGRR -> RRGGBB
    v = `${v.substring(4, 6)}${v.substring(2, 4)}${v.substring(0, 2)}`;
  }
  return `#${v.toUpperCase()}`;
}

/** 内部 #RRGGBB → Weasel 的 0xBBGGRR（写盘用，保证 Weasel/Squirrel 能直接读） */
function toHex0x(c: string): string {
  const n: string = normalizeColor(c);
  if (n.length === 0) {
    return '0x000000';
  }
  return `0x${n.substring(5, 7)}${n.substring(3, 5)}${n.substring(1, 3)}`;
}

function rawString(v: string | undefined): string {
  if (v === undefined) {
    return '';
  }
  return v.trim().replace(/^['"]|['"]$/g, '');
}

/**
 * 极简 YAML 读取：只认「key: value」与缩进嵌套，产出 "a/b/c" → value 的扁平表。
 * 够解析 weasel 风格的 style/ 与 preset_color_schemes/；不是通用 YAML 解析器。
 *
 * 为「直接吃 Rime 官方示例」做三件事：
 *  1. 行尾注释按引号感知剥掉（`fore_color: 0x2B2B2B  # 深灰`、`name: "a#b"`）；
 *  2. 键/值两端的引号剥掉（`"speller/algebra"`、`"0x2B2B2B"`）；
 *  3. `patch:` 当透明层：它下面的键等同顶层——用户从其它平台拷来的
 *     `style.custom.yaml` 往往就是 `patch:` 包一层。
 */
export function flattenYaml(text: string): Map<string, string> {
  const out: Map<string, string> = new Map<string, string>();
  const stack: string[] = [];
  const indents: number[] = [];
  const lines: string[] = text.split('\n');
  for (const raw of lines) {
    // 先剥注释再取缩进：注释里的引号/井号不能影响判断
    const line: string = stripComment(raw.replace(/\r$/, '')).replace(/[ \t]+$/, '');
    const trimmed: string = line.trim();
    if (trimmed.length === 0) {
      continue;
    }
    let indent: number = 0;
    while (indent < line.length && (line.charAt(indent) === ' ' || line.charAt(indent) === '\t')) {
      indent += line.charAt(indent) === '\t' ? 2 : 1;
    }
    // patch 是补丁文件的透明层：不进栈，子项路径与顶层一致
    if (trimmed === 'patch:') {
      continue;
    }
    while (indents.length > 0 && indent <= indents[indents.length - 1]) {
      indents.pop();
      stack.pop();
    }
    const colon: number = trimmed.indexOf(':');
    if (colon <= 0) {
      continue;
    }
    const key: string = unquote(trimmed.substring(0, colon));
    const value: string = unquote(trimmed.substring(colon + 1));
    if (value.length === 0) {
      stack.push(key);
      indents.push(indent);
      continue;
    }
    const path: string = stack.length > 0 ? `${stack.join('/')}/${key}` : key;
    out.set(path, value);
  }
  return out;
}

function toNumber(v: string | undefined): number {
  const s: string = rawString(v);
  if (s.length === 0) {
    return 0;
  }
  const n: number = Number(s);
  return Number.isFinite(n) ? n : 0;
}

function toBool(v: string | undefined, fallback: boolean): boolean {
  const s: string = rawString(v).toLowerCase();
  if (s === 'true' || s === '1' || s === 'yes' || s === 'on') {
    return true;
  }
  if (s === 'false' || s === '0' || s === 'no' || s === 'off') {
    return false;
  }
  return fallback;
}

/**
 * 把扁平表聚合成方案。
 *
 * 支持三种写法：
 *  1. weasel 标准：preset_color_schemes/<id>/<field>（也认 schemes/ 与 skins/ 前缀）
 *  2. 单方案文件：顶层直接是 back_color/text_color/...（custom 目录里每文件一个方案）
 *  3. JSON：由 flattenJson 先转成同样的扁平表
 */
function schemesFromFlat(flat: Map<string, string>, custom: boolean, bgr: boolean = true): Skin[] {
  const ids: string[] = [];
  const bags: Map<string, Map<string, string>> = new Map<string, Map<string, string>>();
  flat.forEach((value: string, key: string) => {
    const all: string[] = key.split('/');
    // 顶层 patch:（Weasel / Squirrel 的标准写法）去掉后按同样的路径聚合
    const parts: string[] = all.length > 0 && all[0] === 'patch' ? all.slice(1) : all;
    const head: string = parts[0];
    if (parts.length === 3 && (head === 'preset_color_schemes' || head === 'schemes' || head === 'skins')) {
      const id: string = parts[1];
      if (!bags.has(id)) {
        bags.set(id, new Map<string, string>());
        ids.push(id);
      }
      (bags.get(id) as Map<string, string>).set(parts[2], value);
    }
  });
  // 单方案：顶层字段直接可用（patch/ 下的单方案字段同样认）
  if (ids.length === 0) {
    const single: Map<string, string> = new Map<string, string>();
    flat.forEach((value: string, key: string) => {
      const k: string = key.startsWith('patch/') ? key.substring(6) : key;
      if (k.indexOf('/') < 0) {
        single.set(k, value);
      }
    });
    if (single.size > 0) {
      const id: string = rawString(single.get('id')) || rawString(single.get('name')) || 'custom';
      bags.set(id, single);
      ids.push(id);
    }
  }
  const out: Skin[] = [];
  for (const id of ids) {
    const bag: Map<string, string> = bags.get(id) as Map<string, string>;
    const pick = (a: string, b: string, c: string): string => {
      const v1: string = normalizeColor(rawString(bag.get(a)), bgr);
      if (v1.length > 0) {
        return v1;
      }
      const v2: string = normalizeColor(rawString(bag.get(b)), bgr);
      if (v2.length > 0) {
        return v2;
      }
      return normalizeColor(rawString(bag.get(c)), bgr);
    };
    const back: string = pick('back_color', 'background_color', '');
    const text: string = pick('text_color', 'candidate_text_color', '');
    const accent: string = pick('hilited_candidate_text_color', 'hilited_text_color', 'text_color');
    const hilite: string = pick('hilited_candidate_back_color', 'hilited_back_color', 'back_color');
    const divider: string = pick('border_color', 'hilited_candidate_back_color', 'text_color');
    const labelColor: string = pick('label_color', 'text_color', '');
    const commentColor: string = pick('comment_text_color', 'text_color', '');
    const radius: number = toNumber(bag.get('corner_radius'));
    const fontPoint: number = toNumber(bag.get('font_point'));
    const horizontal: boolean = toBool(bag.get('horizontal'), styleDefaults.horizontal);
    const dark: boolean = toBool(bag.get('dark'), false);
    const bg: string = back.length > 0 ? back : '#FFFFFF';
    const fg: string = text.length > 0 ? text : '#202124';
    hilog.info(DOMAIN, TAG, 'custom scheme %{public}s back=%{public}s text=%{public}s',
      id, bg, fg);
    out.push(mk(id, rawString(bag.get('label')) || rawString(bag.get('name')) || id,
      radius > 0 ? radius : styleDefaults.radius,
      bg, fg, accent, divider, hilite,
      dark ? bg : '#1B1B1B', dark ? fg : '#E8EAED', dark ? accent : '#8AB4F8',
      dark ? divider : '#3C4043', dark ? hilite : '#2D3A56',
      fontPoint, horizontal,
      labelColor.length > 0 ? labelColor : fg, commentColor.length > 0 ? commentColor : fg,
      labelColor.length > 0 ? labelColor : '#9AA0A6',
      commentColor.length > 0 ? commentColor : '#9AA0A6', custom));
  }
  return out;
}

/**
 * 首次运行时写出的示例：设备上的应用沙箱不允许 adb 直接写，所以先由应用自己放一份，
 * 用户照着改即可；将来「导入外观」会通过文件选择器覆盖这个文件。
 */
const SEED_YAML = `# 皮肤 / 外观 —— 与 Weasel（小狼毫）的 weasel.custom.yaml 完全同构：
# 顶层 patch:，方案放在 "preset_color_schemes/<方案名>": 下。可直接从 Windows 小狼毫
# 或 macOS 鼠须管的配置里整段拷贝过来。
# 颜色是 0xBBGGRR（蓝绿红），与 Rime 官方 wiki 一致；改完重启输入法生效，UTF-8 无 BOM。
patch:
  "style/color_scheme": mochi
  "style/font_point": 16
  "style/corner_radius": 6
  "style/horizontal": true
  "preset_color_schemes/mochi":
    name: 麻薯
    author: rime
    back_color: 0xE4F4FA
    text_color: 0x26323B
    candidate_text_color: 0x26323B
    hilited_text_color: 0x3F6D8C
    hilited_back_color: 0xC8E3F0
    hilited_candidate_text_color: 0x3F6D8C
    hilited_candidate_back_color: 0xC8E3F0
    comment_text_color: 0x526B7A
    label_color: 0x526B7A
    border_color: 0xBED6E2
    corner_radius: 8
    font_point: 16
  "preset_color_schemes/midnight":
    name: 午夜
    author: rime
    back_color: 0x2F2010
    text_color: 0xECE2D8
    candidate_text_color: 0xECE2D8
    hilited_text_color: 0xFFD08F
    hilited_back_color: 0x563A1E
    hilited_candidate_text_color: 0xFFD08F
    hilited_candidate_back_color: 0x563A1E
    comment_text_color: 0xB4A08A
    label_color: 0xB4A08A
    border_color: 0x4A3622
    corner_radius: 8
    font_point: 16
`;

function seedIfMissing(path: string): void {
  try {
    if (fs.accessSync(path)) {
      return;
    }
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, SEED_YAML);
    fs.fsyncSync(file.fd);
    fs.closeSync(file);
    hilog.info(DOMAIN, TAG, 'seeded custom config %{public}s', path);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'seed style failed: %{public}s', (e as BusinessError).message);
  }
}

/** 用户自建/导入的皮肤目录（每文件一个方案） */
export function skinDir(context: common.Context): string {
  return `${rimeUserDir(context)}/skin`;
}

function ensureDir(dir: string): void {
  try {
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'mkdir %{public}s failed: %{public}s', dir, (e as BusinessError).message);
  }
}

/** 把 JSON 递归拍平成 "a/b/c" 表，喂给与 YAML 相同的聚合逻辑 */
function flattenJson(text: string): Map<string, string> {
  const out: Map<string, string> = new Map<string, string>();
  try {
    const obj: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
    walkJson(obj, '', out);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'json parse failed: %{public}s', (e as BusinessError).message);
  }
  return out;
}

function walkJson(obj: Record<string, Object>, prefix: string, out: Map<string, string>): void {
  const keys: string[] = Object.keys(obj);
  for (const k of keys) {
    const v: Object = obj[k];
    if (v === null || v === undefined) {
      continue;
    }
    const path: string = prefix.length > 0 ? `${prefix}/${k}` : k;
    if (typeof v === 'string') {
      out.set(path, v as string);
    } else if (typeof v === 'number' || typeof v === 'boolean') {
      out.set(path, `${v}`);
    } else if (Array.isArray(v)) {
      const arr: Object[] = v as Object[];
      for (let i = 0; i < arr.length; i++) {
        const item: Object = arr[i];
        if (item !== null && typeof item === 'object') {
          walkJson(item as Record<string, Object>, `${path}/${i}`, out);
        }
      }
    } else if (typeof v === 'object') {
      walkJson(v as Record<string, Object>, path, out);
    }
  }
}

/** 文本 → 扁平表：按首字符判断 JSON 还是 YAML */
function flattenAny(text: string): Map<string, string> {
  const head: string = text.trim();
  if (head.startsWith('{') || head.startsWith('[')) {
    return flattenJson(head);
  }
  return flattenYaml(text);
}

export interface SkinParseResult {
  skins: Skin[];
  error: string;
}

function cloneSkin(s: Skin): Skin {
  return mk(s.id, s.label, s.radius, s.back, s.text, s.accent, s.divider, s.hilite,
    s.darkBack, s.darkText, s.darkAccent, s.darkDivider, s.darkHilite, s.fontPoint,
    s.horizontal, s.labelColor, s.commentColor, s.darkLabelColor, s.darkCommentColor, s.custom);
}

/**
 * 解析一段皮肤定义（weasel/squirrel 风格 YAML/JSON，支持一个文件里多个方案）。
 * @param custom 解析结果是否算「用户自建」（设置页据此显示编辑入口）
 * @param bgr    true = 文件里的 0x 值按 Weasel 的 0xBBGGRR 解读；
 *               省略时自动判断：顶层有 id:（旧版本我们的写法）按 RRGGBB，否则按 BGR
 */
export function parseSkinText(text: string, custom: boolean = true, bgr?: boolean): SkinParseResult {
  const flat: Map<string, string> = flattenAny(text);
  if (flat.size === 0) {
    return { skins: [] as Skin[], error: '文件里没有可识别的 YAML/JSON 字段' } as SkinParseResult;
  }
  const bgrMode: boolean = bgr === undefined ? !flat.has('id') : bgr;
  const found: Skin[] = schemesFromFlat(flat, custom, bgrMode);
  if (found.length === 0) {
    return { skins: [] as Skin[], error: '缺少必填字段：back_color（背景色）、text_color（文字色）' } as SkinParseResult;
  }
  return { skins: found, error: '' } as SkinParseResult;
}

/** 查缺字段，给导入失败一个明确提示 */
export function missingSkinFields(text: string): string {
  const flat: Map<string, string> = flattenAny(text);
  const has = (k: string): boolean => {
    let hit: boolean = false;
    flat.forEach((v: string, key: string) => {
      if (key === k || key.endsWith(`/${k}`)) {
        hit = true;
      }
    });
    return hit;
  };
  const miss: string[] = [];
  if (!has('back_color') && !has('background_color')) {
    miss.push('back_color');
  }
  if (!has('text_color') && !has('candidate_text_color')) {
    miss.push('text_color');
  }
  return miss.join('、');
}

/**
 * 把方案序列化成单方案 YAML（patch + "preset_color_schemes/<id>"，颜色 0xBBGGRR），
 * 结构与 Weasel 完全一致：把这几个文件搬到小狼毫/鼠须管的用户目录也能直接用。
 */
export function serializeSkin(s: Skin): string {
  const lines: string[] = [];
  lines.push('# 本文件由「橙子Rime输入法 → 设置 → 外观」维护，也可手工编辑；');
  lines.push('# 格式与 Weasel（小狼毫）的 weasel.custom.yaml 相同：patch + preset_color_schemes，颜色 0xBBGGRR。');
  lines.push(`# ${MARKER_LINE}`);
  lines.push('patch:');
  lines.push(`  "preset_color_schemes/${s.id}":`);
  lines.push(`    name: ${s.label}`);
  lines.push(`    back_color: ${toHex0x(s.back)}`);
  lines.push(`    text_color: ${toHex0x(s.text)}`);
  lines.push(`    hilited_candidate_text_color: ${toHex0x(s.accent)}`);
  lines.push(`    hilited_candidate_back_color: ${toHex0x(s.hilite)}`);
  lines.push(`    comment_text_color: ${toHex0x(s.commentColor)}`);
  lines.push(`    label_color: ${toHex0x(s.labelColor)}`);
  lines.push(`    border_color: ${toHex0x(s.divider)}`);
  lines.push(`    corner_radius: ${s.radius}`);
  lines.push(`    font_point: ${s.fontPoint}`);
  lines.push(`    horizontal: ${s.horizontal}`);
  lines.push('    dark: false');
  return lines.join('\n') + '\n';
}

/** 取某个皮肤的可编辑文本（与写盘格式一致，可直接贴回 Weasel/Squirrel） */
export function skinText(context: common.Context, id: string): string {
  return serializeSkin(skinById(id));
}

export interface SkinTextResult {
  /** 保存成功后的皮肤 id；失败时为空串 */
  id: string;
  /** 失败原因，成功时为空串 */
  error: string;
}

/**
 * 保存用户贴进来的 YAML/JSON 文本。
 *
 * - 解析不出方案、缺必需字段、颜色不合法时不落盘，把原因交给设置页显示；
 * - editingId 是当前正在编辑的自定义皮肤时沿用它的 id，避免同一个皮肤改两次变成两个；
 * - 其它情况按文本里的 id 新建（saveCustomSkin 会补 u_ 前缀）。
 */
export function saveSkinText(context: common.Context, text: string, editingId: string): SkinTextResult {
  const missing: string = missingSkinFields(text);
  if (missing.length > 0) {
    return { id: '', error: `缺少必需字段：${missing}` };
  }
  const parsed: SkinParseResult = parseSkinText(text, true);
  if (parsed.error.length > 0) {
    return { id: '', error: parsed.error };
  }
  if (parsed.skins.length === 0) {
    return { id: '', error: '没有解析到方案：需要有 preset_color_schemes/<方案名>: 段，或顶层 back_color 等字段' };
  }
  const next: Skin = cloneSkin(parsed.skins[0]);
  const editing: Skin = skinById(editingId);
  if (editing.custom && next.id.length === 0) {
    next.id = editing.id;
  }
  if (editing.custom && safeId(next.id) === safeId(editing.id)) {
    next.id = editing.id;
  }
  if (next.label.length === 0) {
    next.label = '自定义皮肤';
  }
  const saved: string = saveCustomSkin(context, next);
  if (saved.length === 0) {
    return { id: '', error: '写入皮肤文件失败' };
  }
  return { id: saved, error: '' };
}

function safeId(id: string): string {
  let out: string = '';
  for (let i = 0; i < id.length; i++) {
    const ch: string = id.charAt(i);
    if (/[A-Za-z0-9_-]/.test(ch)) {
      out += ch;
    }
  }
  return out.length > 0 ? out : 'skin';
}

/** 写一个方案到 custom 目录，返回最终 id（与内置 id 冲突时加 u_ 前缀） */
export function saveCustomSkin(context: common.Context, skin: Skin): string {
  const dir: string = skinDir(context);
  ensureDir(dir);
  let id: string = safeId(skin.id);
  if (!id.startsWith('u_')) {
    id = `u_${id}`;
  }
  const path: string = `${dir}/${id}.yaml`;
  const tags: Skin = cloneSkin(skin);
  tags.id = id;
  try {
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, serializeSkin(tags));
    fs.fsyncSync(file.fd);
    fs.closeSync(file);
    hilog.info(DOMAIN, TAG, 'saved custom skin %{public}s', id);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'save custom skin failed: %{public}s', (e as BusinessError).message);
    return '';
  }
  return id;
}

/** 复制一套现有皮肤为自定义（保留全部颜色，标签加「副本」） */
export function copyAsCustom(context: common.Context, fromId: string): string {
  const src: Skin = skinById(fromId);
  const copy: Skin = cloneSkin(src);
  copy.id = `u_${safeId(src.id)}_copy`;
  copy.label = `${src.label} 副本`;
  return saveCustomSkin(context, copy);
}

/** 改现有自定义皮肤的几个颜色并落盘 */
export function updateCustomSkin(context: common.Context, id: string, back: string, text: string,
  accent: string, hilite: string): Skin | null {
  const cur: Skin = skinById(id);
  if (!cur.custom) {
    return null;
  }
  const nb: string = normalizeColor(back);
  const nt: string = normalizeColor(text);
  const na: string = normalizeColor(accent);
  const nh: string = normalizeColor(hilite);
  if (nb.length === 0 || nt.length === 0 || na.length === 0 || nh.length === 0) {
    return null;
  }
  const next: Skin = cloneSkin(cur);
  next.back = nb;
  next.text = nt;
  next.accent = na;
  next.hilite = nh;
  const saved: string = saveCustomSkin(context, next);
  if (saved.length === 0) {
    return null;
  }
  return next;
}

/** 读 custom 目录里的每个文件，逐个注册（样式文件 + 导入的皮肤） */
function loadSkinDir(context: common.Context): Skin[] {
  const dir: string = skinDir(context);
  ensureDir(dir);
  const out: Skin[] = [];
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    return out;
  }
  for (const n of names) {
    const lower: string = n.toLowerCase();
    if (!(lower.endsWith('.yaml') || lower.endsWith('.yml') || lower.endsWith('.json'))) {
      continue;
    }
    try {
      const text: string = fs.readTextSync(`${dir}/${n}`);
      // 我们新写出的文件带 source 标记、颜色是 0xBBGGRR；Weasel/Squirrel 拷来的文件同样是 0xBBGGRR；
      // 旧版本我们写的是「顶层 id: + 0xRRGGBB」，按旧格式读，避免升级后红蓝互换。
      const writtenByUs: boolean = text.indexOf(MARKER_LINE) >= 0;
      const legacyFormat: boolean = !writtenByUs && flattenYaml(text).has('id');
      if (legacyFormat) {
        hilog.info(DOMAIN, TAG, 'legacy skin file %{public}s (0xRRGGBB) read as legacy', n);
      }
      const parsed: SkinParseResult = parseSkinText(text, true, !legacyFormat);
      for (const s of parsed.skins) {
        out.push(s);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'read skin file %{public}s failed', n);
    }
  }
  return out;
}

/**
 * 官方定制文件的候选路径（按优先级）：
 *  rime-user/weasel.custom.yaml → rime-user/squirrel.custom.yaml →
 *  files/weasel.custom.yaml → files/squirrel.custom.yaml → files/style.custom.yaml（旧）
 * 前两个是「用户把 Rime 配置直接放进用户目录」的官方用法；后三个是应用自己维护/兼容的位置。
 */
function customCandidates(context: common.Context): string[] {
  const user: string = `${rimeUserDir(context)}`;
  const out: string[] = [];
  for (const n of CUSTOM_NAMES) {
    out.push(`${user}/${n}`);
  }
  // style.custom.yaml 是「旧版 Weasel 皮肤文件」，用户导入的也是它（导入就落在 rime-user/），
  // 所以用户目录也要认；读取优先级 = 用户目录 > 文件根目录。
  out.push(`${user}/${LEGACY_CUSTOM_NAME}`);
  for (const n of CUSTOM_NAMES) {
    out.push(`${rimeFilesRoot(context)}/${n}`);
  }
  out.push(`${rimeFilesRoot(context)}/${LEGACY_CUSTOM_NAME}`);
  return out;
}

/**
 * 我们写盘的规范位置：files/weasel.custom.yaml（Weasel 的 PC 端文件名）。
 * 不写进 rime-user：那是 librime 的用户目录，会扫描 *.custom.yaml 去 patch 同名配置，
 * 放 weasel.custom.yaml 会生成无害但吵闹的部署告警。
 */
function customWritePath(context: common.Context): string {
  return `${rimeFilesRoot(context)}/${CUSTOM_WRITE_NAME}`;
}

/** style/ 段的全局默认（兼容 patch 前缀），只覆盖文件里真的写了的字段 */
function applyStyleDefaults(flat: Map<string, string>): void {
  const get = (k: string): string | undefined => {
    const v: string | undefined = flat.get(`patch/${k}`);
    return v !== undefined ? v : flat.get(k);
  };
  const fp: number = toNumber(get('style/font_point'));
  if (fp > 0) {
    styleDefaults.fontPoint = fp;
  }
  const r: number = toNumber(get('style/corner_radius'));
  if (r > 0) {
    styleDefaults.radius = r;
  }
  const h: string | undefined = get('style/horizontal');
  if (h !== undefined && rawString(h).length > 0) {
    styleDefaults.horizontal = toBool(h, true);
  }
}

/**
 * 注册自定义皮肤：
 *  1. files/rime-user/skin/ 下的每个文件（导入 / 复制的副本，可含 Weasel 方案）
 *  2. files/rime-user/weasel.custom.yaml（Windows 小狼毫，官方格式）
 *  3. files/rime-user/squirrel.custom.yaml（macOS 鼠须管）
 *  4. files/style.custom.yaml（旧版自建文件，只读兼容一版，读到会提示迁移）
 *
 * 返回可用方案数量，便于设置页显示提示。
 *
 * 注意：设置页与输入法扩展是两个进程，各自都要调用一次，否则面板进程里
 * customSkins 是空的（表现为「设置里能看到麻薯/午夜，面板里换不过去」）。
 */
export function loadCustomSkins(context: common.Context): number {
  // 内置「来自小狼毫」皮肤先注册（两个进程都要有）
  loadBundledSkins(context);
  styleDefaults = { fontPoint: 0, radius: 6, horizontal: true };
  const collected: Skin[] = loadSkinDir(context);
  const candidates: string[] = customCandidates(context);
  let foundAny: boolean = false;
  // 官方语义：weasel.custom.yaml 里的 "style/color_scheme" 就是「当前启用的方案」
  let declared: string = '';
  for (const path of candidates) {
    let exists: boolean = false;
    try {
      exists = fs.accessSync(path);
    } catch (e) {
      exists = false;
    }
    if (!exists) {
      continue;
    }
    foundAny = true;
    if (path.endsWith(LEGACY_CUSTOM_NAME)) {
      hilog.warn(DOMAIN, TAG,
        'legacy style.custom.yaml detected (read-only compat): migrate to rime-user/weasel.custom.yaml');
    }
    try {
      const text: string = fs.readTextSync(path);
      const flat: Map<string, string> = flattenYaml(text);
      applyStyleDefaults(flat);
      const d: string = rawString(flat.get('style/color_scheme'));
      if (d.length > 0) {
        declared = d;
      }
      const found: Skin[] = schemesFromFlat(flat, true, true);
      for (const s of found) {
        collected.push(s);
      }
      hilog.info(DOMAIN, TAG, 'custom file %{public}s schemes=%{public}d', path, found.length);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'read custom file %{public}s failed: %{public}s', path, (e as BusinessError).message);
    }
  }
  if (!foundAny) {
    // 一份都没有：写一份 Weasel 同构的种子到规范位置
    const target: string = customWritePath(context);
    seedIfMissing(target);
    try {
      if (fs.accessSync(target)) {
        const flat: Map<string, string> = flattenYaml(fs.readTextSync(target));
        applyStyleDefaults(flat);
        const found: Skin[] = schemesFromFlat(flat, true, true);
        for (const s of found) {
          collected.push(s);
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'seed read failed: %{public}s', (e as BusinessError).message);
    }
  }
  // 很多用户把配色直接写在 rime-user/default.custom.yaml 里（官方补丁文件同样可以带
  // preset_color_schemes/*），只认 weasel/squirrel 会表现为「导入了配色却没生效」。
  // 它不参与 foundAny 判断：default.custom.yaml 本来就是我们自己的设置文件，永远存在。
  const userDefault: string = `${rimeUserDir(context)}/default.custom.yaml`;
  let declaredDefault: string = '';
  try {
    if (fs.accessSync(userDefault)) {
      const flat: Map<string, string> = flattenYaml(fs.readTextSync(userDefault));
      const d: string = rawString(flat.get('style/color_scheme'));
      if (d.length > 0) {
        declaredDefault = d;
      }
      // 只在这个文件真的写了 preset_color_schemes/* 时才聚合：否则 schemesFromFlat 的
      // 「单方案文件」兜底会把 default.custom.yaml 里零散的顶层标量误认成一个方案。
      let hasPresets: boolean = false;
      flat.forEach((v: string, k: string) => {
        if (k.indexOf('preset_color_schemes/') === 0) {
          hasPresets = true;
        }
      });
      if (hasPresets) {
        const fromDefault: Skin[] = schemesFromFlat(flat, true, true);
        for (const s of fromDefault) {
          collected.push(s);
        }
        hilog.info(DOMAIN, TAG, 'default.custom.yaml schemes=%{public}d', fromDefault.length);
      }
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read default.custom.yaml failed: %{public}s', (e as BusinessError).message);
  }

  customSkins = collected;
  // 内置 / 随包 / 本次收集到的方案里能不能解析出这个 id
  const known: (id: string) => boolean = (id: string): boolean => {
    for (const s of collected) {
      if (s.id === id) {
        return true;
      }
    }
    for (const s of BUILTIN) {
      if (s.id === id) {
        return true;
      }
    }
    for (const s of bundledSkins) {
      if (s.id === id) {
        return true;
      }
    }
    return false;
  };
  // 只有在「我们还没记录过选择」时才采纳 weasel/squirrel 文件里的 style/color_scheme，
  // 不覆盖用户在本设置页选过的皮肤（选择记在 skin.txt）。
  if (declared.length > 0 && !hasSavedChoice(context)) {
    for (const s of collected) {
      if (s.id === declared) {
        saveSkinId(context, declared);
        hilog.info(DOMAIN, TAG, 'adopt style/color_scheme=%{public}s from custom file', declared);
        break;
      }
    }
  }
  // default.custom.yaml 的 style/color_scheme 是设置页自己写的那份（改皮肤就会更新它），
  // 它指向的方案只要存在就用：用户从别处导入一整套配色 + 改成 apathy_demo 时，
  // 面板不需要重新选皮肤就能生效。指向不存在的 id 时保持原选择，不把界面切成「素白」。
  if (declaredDefault.length > 0 && known(declaredDefault)) {
    saveSkinId(context, declaredDefault);
    hilog.info(DOMAIN, TAG, 'adopt style/color_scheme=%{public}s from default.custom.yaml', declaredDefault);
  }
  hilog.info(DOMAIN, TAG, 'custom skins loaded=%{public}d', customSkins.length);
  return customSkins.length;
}
