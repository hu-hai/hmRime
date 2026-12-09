/**
 * 皮肤（BL-2）——按 weasel 的语义：一套「配色方案（color scheme）」= 一组颜色，
 * 再叠一个「明暗」开关（跟随系统 / 浅色 / 深色）。这样和 rime 社区的外观设定
 * （weasel.yaml 的 style/ 与 preset_color_schemes/）字段口径一致，方便直接搬运配置。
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

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Skin';
const FILE_NAME = 'skin.txt';
const CUSTOM_NAME = 'style.custom.yaml';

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

/** rawfile 读不到时的兜底（与 rawfile/skin/weasel.json 保持一致） */
const WEASEL_FALLBACK: string = `{"schemes":[
{"id":"weasel_apathy","name":"Apathy","label":"冷漠（来自小狼毫）","back":"#FFFFFF","text":"#424242","accent":"#EE6E00","divider":"#E8E8E8","hilite":"#FFF0E4","labelColor":"#888888","commentColor":"#999999","radius":5,"fontPoint":16,"horizontal":true,"dark":false},
{"id":"weasel_aqua","name":"Aqua","label":"碧水（来自小狼毫）","back":"#ECEEEE","text":"#606060","accent":"#FA3A0A","divider":"#D8DCDC","hilite":"#FA3A0A","labelColor":"#909090","commentColor":"#5A5A5A","radius":5,"fontPoint":16,"horizontal":true,"dark":false},
{"id":"weasel_lost_temple","name":"Lost Temple","label":"孤寺（来自小狼毫）","back":"#303030","text":"#E8F3F6","accent":"#82E6CA","divider":"#4A4A4A","hilite":"#82E6CA","labelColor":"#9AB0B4","commentColor":"#82E6CA","radius":5,"fontPoint":16,"horizontal":true,"dark":true}]}`;

interface WeaselJsonScheme {
  id?: string;
  name?: string;
  label?: string;
  back?: string;
  text?: string;
  accent?: string;
  divider?: string;
  hilite?: string;
  labelColor?: string;
  commentColor?: string;
  radius?: number;
  fontPoint?: number;
  horizontal?: boolean;
  dark?: boolean;
}

interface WeaselJsonFile {
  schemes?: WeaselJsonScheme[];
}

function skinsFromWeaselJson(text: string): Skin[] {
  const out: Skin[] = [];
  try {
    const doc: WeaselJsonFile = JSON.parse(text) as WeaselJsonFile;
    const list: WeaselJsonScheme[] = doc.schemes ?? [];
    for (const s of list) {
      const id: string = rawString(s.id);
      if (id.length === 0) {
        continue;
      }
      const back: string = normalizeColor(rawString(s.back));
      const fg: string = normalizeColor(rawString(s.text));
      out.push(mk(id, rawString(s.label) || rawString(s.name) || id,
        s.radius ?? 6,
        back.length > 0 ? back : '#FFFFFF', fg.length > 0 ? fg : '#202124',
        normalizeColor(rawString(s.accent)), normalizeColor(rawString(s.divider)),
        normalizeColor(rawString(s.hilite)),
        s.dark === true ? (back.length > 0 ? back : '#1B1B1B') : '#1B1B1B',
        s.dark === true ? (fg.length > 0 ? fg : '#E8EAED') : '#E8EAED',
        normalizeColor(rawString(s.accent)), '#3C4043', normalizeColor(rawString(s.hilite)),
        s.fontPoint ?? 0, s.horizontal !== false,
        normalizeColor(rawString(s.labelColor)), normalizeColor(rawString(s.commentColor)),
        normalizeColor(rawString(s.labelColor)) || '#9AA0A6',
        normalizeColor(rawString(s.commentColor)) || '#9AA0A6'));
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'parse weasel json failed: %{public}s', (e as BusinessError).message);
  }
  return out;
}

/** 读 rawfile/skin/weasel.json，注册为「（来自小狼毫）」内置皮肤 */
export function loadBundledSkins(context: common.Context): number {
  try {
    const bytes: Uint8Array = context.resourceManager.getRawFileContentSync('skin/weasel.json');
    const text: string = util.TextDecoder.create('utf-8').decodeToString(bytes);
    const list: Skin[] = skinsFromWeaselJson(text);
    if (list.length > 0) {
      bundledSkins = list;
      hilog.info(DOMAIN, TAG, 'bundled weasel skins=%{public}d', list.length);
      return list.length;
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'rawfile weasel.json unavailable, use fallback');
  }
  bundledSkins = skinsFromWeaselJson(WEASEL_FALLBACK);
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
  return `${context.filesDir}/${FILE_NAME}`;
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

/** weasel 的颜色：0xRRGGBB / 0xAARRGGBB（alpha 在前）/ #RRGGBB / #RRGGBBAA */
export function normalizeColor(raw: string): string {
  let v: string = raw.trim();
  if ((v.startsWith('\'') && v.endsWith('\'')) || (v.startsWith('"') && v.endsWith('"'))) {
    v = v.substring(1, v.length - 1);
  }
  v = v.replace(/^0x/i, '').replace(/^#/, '');
  if (v.length === 8) {
    // 0xAARRGGBB：前两位是 alpha，丢掉
    v = v.substring(2);
  } else if (v.length === 7) {
    v = v.substring(1);
  }
  if (!/^[0-9a-fA-F]{6}$/.test(v)) {
    return '';
  }
  return `#${v.toUpperCase()}`;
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
 */
export function flattenYaml(text: string): Map<string, string> {
  const out: Map<string, string> = new Map<string, string>();
  const stack: string[] = [];
  const indents: number[] = [];
  const lines: string[] = text.split('\n');
  for (const raw of lines) {
    const line: string = raw.replace(/\r$/, '');
    const trimmed: string = line.trim();
    if (trimmed.length === 0 || trimmed.startsWith('#')) {
      continue;
    }
    let indent: number = 0;
    while (indent < line.length && (line.charAt(indent) === ' ' || line.charAt(indent) === '\t')) {
      indent += line.charAt(indent) === '\t' ? 2 : 1;
    }
    while (indents.length > 0 && indent <= indents[indents.length - 1]) {
      indents.pop();
      stack.pop();
    }
    const colon: number = trimmed.indexOf(':');
    if (colon <= 0) {
      continue;
    }
    let key: string = trimmed.substring(0, colon).trim();
    if ((key.startsWith('"') && key.endsWith('"')) || (key.startsWith('\'') && key.endsWith('\''))) {
      key = key.substring(1, key.length - 1);
    }
    const value: string = trimmed.substring(colon + 1).trim();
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
function schemesFromFlat(flat: Map<string, string>, custom: boolean): Skin[] {
  const ids: string[] = [];
  const bags: Map<string, Map<string, string>> = new Map<string, Map<string, string>>();
  flat.forEach((value: string, key: string) => {
    const parts: string[] = key.split('/');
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
  // 单方案：顶层字段直接可用
  if (ids.length === 0) {
    const single: Map<string, string> = new Map<string, string>();
    flat.forEach((value: string, key: string) => {
      if (key.indexOf('/') < 0) {
        single.set(key, value);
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
      const v1: string = normalizeColor(rawString(bag.get(a)));
      if (v1.length > 0) {
        return v1;
      }
      const v2: string = normalizeColor(rawString(bag.get(b)));
      if (v2.length > 0) {
        return v2;
      }
      return normalizeColor(rawString(bag.get(c)));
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
const SEED_YAML = `# 自定义配色方案 / 外观（字段口径同 weasel 的 preset_color_schemes 与 style）
# 改完重启输入法生效；保存为 UTF-8、无 BOM。
style:
  length: 5
  horizontal: true
  font_point: 16
  corner_radius: 6

preset_color_schemes:
  mochi:
    name: 麻薯
    author: rime
    back_color: 0xFAF4E4
    text_color: 0x3B3226
    candidate_text_color: 0x3B3226
    hilited_text_color: 0x8C6D3F
    hilited_back_color: 0xF0E3C8
    hilited_candidate_text_color: 0x8C6D3F
    hilited_candidate_back_color: 0xF0E3C8
    comment_text_color: 0x7A6B52
    label_color: 0x7A6B52
    border_color: 0xE2D6BE
    corner_radius: 8
    font_point: 16
  midnight:
    name: 午夜
    author: rime
    back_color: 0x10202F
    text_color: 0xD8E2EC
    candidate_text_color: 0xD8E2EC
    hilited_text_color: 0x8FD0FF
    hilited_back_color: 0x1E3A56
    hilited_candidate_text_color: 0x8FD0FF
    hilited_candidate_back_color: 0x1E3A56
    comment_text_color: 0x8AA0B4
    label_color: 0x8AA0B4
    border_color: 0x22364A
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
    hilog.info(DOMAIN, TAG, 'seeded style.custom.yaml');
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'seed style failed: %{public}s', (e as BusinessError).message);
  }
}

/** 用户自建/导入的皮肤目录（每文件一个方案） */
export function skinDir(context: common.Context): string {
  return `${context.filesDir}/rime-user/skin`;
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

/** 解析一段皮肤定义（weasel 风格 YAML/JSON，支持一个文件里多个方案） */
export function parseSkinText(text: string): SkinParseResult {
  const flat: Map<string, string> = flattenAny(text);
  if (flat.size === 0) {
    return { skins: [] as Skin[], error: '文件里没有可识别的 YAML/JSON 字段' } as SkinParseResult;
  }
  const found: Skin[] = schemesFromFlat(flat, true);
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

function toHex0x(c: string): string {
  const n: string = normalizeColor(c);
  return n.length > 0 ? `0x${n.substring(1)}` : '0x000000';
}

/** 把方案序列化成单方案 YAML（custom 目录里的落盘格式） */
export function serializeSkin(s: Skin): string {
  const lines: string[] = [];
  lines.push('# 本文件由「橙子Rime输入法 → 设置 → 外观」维护，也可手工编辑（字段同 weasel preset_color_schemes）');
  lines.push(`id: ${s.id}`);
  lines.push(`name: ${s.label}`);
  lines.push(`back_color: ${toHex0x(s.back)}`);
  lines.push(`text_color: ${toHex0x(s.text)}`);
  lines.push(`hilited_candidate_text_color: ${toHex0x(s.accent)}`);
  lines.push(`hilited_candidate_back_color: ${toHex0x(s.hilite)}`);
  lines.push(`comment_text_color: ${toHex0x(s.commentColor)}`);
  lines.push(`label_color: ${toHex0x(s.labelColor)}`);
  lines.push(`border_color: ${toHex0x(s.divider)}`);
  lines.push(`corner_radius: ${s.radius}`);
  lines.push(`font_point: ${s.fontPoint}`);
  lines.push('dark: false');
  return lines.join('\n') + '\n';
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
      const parsed: SkinParseResult = parseSkinText(text);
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
 * 注册自定义皮肤：
 *  1. files/rime-user/skin/ 下的每个文件（导入 / 复制的副本）
 *  2. files/style.custom.yaml（weasel 风格的多个 preset_color_schemes）
 *
 * 返回可用方案数量，便于设置页显示提示。
 *
 * 注意：设置页与输入法扩展是两个进程，各自都要调用一次，否则面板进程里
 * customSkins 是空的（表现为「设置里能看到麻薯/午夜，面板里换不过去」）。
 */
export function loadCustomSkins(context: common.Context): number {
  // 内置「来自小狼毫」皮肤先注册（两个进程都要有）
  loadBundledSkins(context);
  const collected: Skin[] = loadSkinDir(context);
  const path: string = `${context.filesDir}/${CUSTOM_NAME}`;
  try {
    seedIfMissing(path);
    if (!fs.accessSync(path)) {
      customSkins = collected;
      return collected.length;
    }
    const text: string = fs.readTextSync(path);
    const flat: Map<string, string> = flattenYaml(text);
    const fontPoint: number = toNumber(flat.get('style/font_point'));
    const radius: number = toNumber(flat.get('style/corner_radius'));
    styleDefaults = {
      fontPoint: fontPoint,
      radius: radius > 0 ? radius : 6,
      horizontal: toBool(flat.get('style/horizontal'), true)
    };
    const found: Skin[] = schemesFromFlat(flat, true);
    if (found.length === 0) {
      hilog.warn(DOMAIN, TAG, 'custom style has no preset_color_schemes');
    }
    for (const s of found) {
      collected.push(s);
    }
    customSkins = collected;
    hilog.info(DOMAIN, TAG, 'custom skins loaded=%{public}d', customSkins.length);
    return customSkins.length;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'load custom style failed: %{public}s', (e as BusinessError).message);
    customSkins = collected;
    return collected.length;
  }
}