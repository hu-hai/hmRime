/**
 * 皮肤（BL-2）——按 weasel 的语义：一套「配色方案（color scheme）」= 一组颜色，
 * 再叠一个「明暗」开关（跟随系统 / 浅色 / 深色）。这样和 rime 社区的外观设定
 * （weasel.yaml 的 style/ 与 preset_color_schemes/）字段口径一致，方便直接搬运配置。
 *
 * 字段对应（weasel → 本工程）：
 *   back_color                  → back
 *   text_color / candidate_text_color → text
 *   hilited_candidate_text_color → 浅色高亮正文用 accent
 *   hilited_candidate_back_color → hilite（选中项底色）
 *   hilited_candidate_text_color → accent（选中项文字色，简约起见复用）
 *   border_color                → divider
 *   corner_radius               → radius
 *
 * 每个内置方案都带 light / dark 两套颜色；custom 配置文件里给出的方案只有一套，
 * 明暗两种模式共用（够用，且不逼用户写两份）。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import type { BusinessError } from '@kit.BasicServicesKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Skin';
const FILE_NAME = 'skin.txt';
const CUSTOM_NAME = 'style.custom.yaml';

export interface Skin {
  id: string;
  label: string;
  back: string;
  text: string;
  accent: string;
  divider: string;
  hilite: string;
  radius: number;
  darkBack: string;
  darkText: string;
  darkAccent: string;
  darkDivider: string;
  darkHilite: string;
}

/** 某一时刻真正用于绘制的一组颜色 */
export interface SkinColors {
  back: string;
  text: string;
  accent: string;
  divider: string;
  hilite: string;
  radius: number;
}

function mk(id: string, label: string, radius: number,
  back: string, text: string, accent: string, divider: string, hilite: string,
  darkBack: string, darkText: string, darkAccent: string, darkDivider: string,
  darkHilite: string): Skin {
  return {
    id, label, radius,
    back, text, accent, divider, hilite,
    darkBack, darkText, darkAccent, darkDivider, darkHilite
  };
}

/** 内置预设：id 也写进 skin.txt 与设置文件 */
const BUILTIN: Skin[] = [
  mk('light', '素白', 6, '#FFFFFF', '#202124', '#1A73E8', '#DADCE0', '#E8F0FE',
    '#202124', '#E8EAED', '#8AB4F8', '#3C4043', '#2D3A56'),
  mk('sepia', '宣纸', 4, '#FAF4E4', '#3B3226', '#8C6D3F', '#E2D6BE', '#F0E3C8',
    '#2A241B', '#EFE6D2', '#D8B36A', '#4A4234', '#3D3426'),
  mk('dark', '夜墨', 6, '#2B2B2B', '#E8EAED', '#8AB4F8', '#3C4043', '#2D3A56',
    '#1B1B1B', '#E8EAED', '#8AB4F8', '#3C4043', '#2D3A56'),
  mk('ink', '墨韵', 10, '#1F2124', '#D8DEE9', '#F0B45A', '#33373C', '#3A3226',
    '#141518', '#D8DEE9', '#F0B45A', '#2A2D31', '#3A3226')
];

/** 运行期可扩展：读 custom 文件后追加 */
let customSkins: Skin[] = [];

export function allSkins(): Skin[] {
  const out: Skin[] = [];
  for (const s of BUILTIN) {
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
    radius: s.radius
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

function normalizeColor(raw: string): string {
  let v: string = raw.trim();
  if ((v.startsWith('\'') && v.endsWith('\'')) || (v.startsWith('"') && v.endsWith('"'))) {
    v = v.substring(1, v.length - 1);
  }
  v = v.replace(/^0x/i, '#').replace(/^0X/, '#');
  // weasel 里也常用 0xRRGGBBAA / #RRGGBBAA，先去掉 alpha 通道
  const m: RegExpMatchArray | null = v.match(/^#?([0-9a-fA-F]{6})([0-9a-fA-F]{2})$/);
  if (m !== null) {
    return `#${m[1]}`;
  }
  if (v.length === 9 && v.startsWith('#')) {
    return v.substring(0, 7);
  }
  if (v.length === 7 && v.startsWith('#')) {
    return v;
  }
  return '';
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

/** 把 preset_color_schemes/<id>/<field> 聚合成方案 */
function schemesFromFlat(flat: Map<string, string>): Skin[] {
  const ids: string[] = [];
  const colors: Map<string, Map<string, string>> = new Map<string, Map<string, string>>();
  flat.forEach((value: string, key: string) => {
    const parts: string[] = key.split('/');
    if (parts.length === 3 && parts[0] === 'preset_color_schemes') {
      const id: string = parts[1];
      if (!colors.has(id)) {
        colors.set(id, new Map<string, string>());
        ids.push(id);
      }
      const bag: Map<string, string> = colors.get(id) as Map<string, string>;
      bag.set(parts[2], value);
    }
  });
  const out: Skin[] = [];
  for (const id of ids) {
    const bag: Map<string, string> = colors.get(id) as Map<string, string>;
    const pick = (a: string, b: string): string => {
      const x: string = normalizeColor(bag.get(a) ?? '');
      return x.length > 0 ? x : normalizeColor(bag.get(b) ?? '');
    };
    const back: string = pick('back_color', 'background_color') || '#FFFFFF';
    const text: string = pick('text_color', 'candidate_text_color') || '#202124';
    const accent: string = pick('hilited_candidate_text_color', 'text_color') || '#1A73E8';
    const hilite: string = pick('hilited_candidate_back_color', 'hilited_back_color') || '#E8F0FE';
    const divider: string = pick('border_color', 'hilited_candidate_back_color') || '#DADCE0';
    const label: string = (bag.get('name') ?? id).replace(/^['"]|['"]$/g, '');
    const dark: boolean = bag.get('dark') === 'true' || bag.get('dark') === '1';
    const bg: string = back;
    const fg: string = text;
    out.push(mk(id, label, 6,
      bg, fg, accent, divider, hilite,
      dark ? bg : '#1B1B1B', dark ? fg : '#E8EAED', dark ? accent : '#8AB4F8',
      dark ? divider : '#3C4043', dark ? hilite : '#2D3A56'));
  }
  return out;
}

/**
 * 首次运行时写出的示例：设备上的应用沙箱不允许 adb 直接写，所以先由应用自己放一份，
 * 用户照着改即可；将来「导入外观」会通过文件选择器覆盖这个文件。
 */
const SEED_YAML = `# 自定义配色方案（字段口径同 weasel 的 preset_color_schemes）
# 改完重启应用生效；保存为 UTF-8、无 BOM。
preset_color_schemes:
  mochi:
    name: 麻薯
    back_color: 0xFAF4E4
    text_color: 0x3B3226
    hilited_candidate_back_color: 0xF0E3C8
    hilited_candidate_text_color: 0x8C6D3F
    border_color: 0xE2D6BE
  midnight:
    name: 午夜
    back_color: 0x10202F
    text_color: 0xD8E2EC
    hilited_candidate_back_color: 0x1E3A56
    hilited_candidate_text_color: 0x8FD0FF
    border_color: 0x22364A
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

/**
 * 读 filesDir/style.custom.yaml（weasel 风格），把 preset_color_schemes 注册进来。
 * 返回可用方案数量，便于设置页显示提示。
 */
export function loadCustomSkins(context: common.Context): number {
  const path: string = `${context.filesDir}/${CUSTOM_NAME}`;
  try {
    seedIfMissing(path);
    if (!fs.accessSync(path)) {
      return 0;
    }
    const text: string = fs.readTextSync(path);
    const flat: Map<string, string> = flattenYaml(text);
    const found: Skin[] = schemesFromFlat(flat);
    if (found.length === 0) {
      hilog.warn(DOMAIN, TAG, 'custom style has no preset_color_schemes');
      return 0;
    }
    customSkins = found;
    hilog.info(DOMAIN, TAG, 'custom skins loaded=%{public}d', found.length);
    return found.length;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'load custom style failed: %{public}s', (e as BusinessError).message);
    return 0;
  }
}