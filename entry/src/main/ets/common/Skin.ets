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
  /**
   * 候选窗外框宽度（vp）：0 = 不画；缺省 = DEFAULT_BORDER_WIDTH（老自定义皮肤外观不变）。
   * 来自皮肤 yaml/json 的 border_width（Weasel 没有此键，属本输入法扩展键）。
   */
  borderWidth?: number;
  fontPoint: number;
  horizontal: boolean;
  darkBack: string;
  darkText: string;
  darkAccent: string;
  darkDivider: string;
  darkHilite: string;
  darkLabelColor: string;
  darkCommentColor: string;
  // 可选扩展色（老皮肤没有这些键 → undefined，取色处按回退链兜底，行为与扩展前等价）
  hilitedLabel?: string;
  hilitedBorder?: string;
  candidateBack?: string;
  prevpage?: string;
  nextpage?: string;
  shadow?: string;
  darkHilitedLabel?: string;
  darkHilitedBorder?: string;
  darkCandidateBack?: string;
  darkPrevpage?: string;
  darkNextpage?: string;
  darkShadow?: string;
  // 编码区/首选注释/面板外框（2026-12-16 用户要求这四个键单独生效）：
  // 只有 yaml 里真的写了才有值，取色处按回退链兜底，老皮肤外观不变
  /** 编码区文字色（hilited_text_color），缺省回退 accent */
  codeText?: string;
  /** 编码区背景色（hilited_back_color），缺省 = ''（不画底色） */
  codeBack?: string;
  /** 首选候选右侧注释色（hilited_comment_text_color），缺省回退 comment */
  hilitedComment?: string;
  /** 面板外框描边色（border_color 优先，缺省回退 shadow_color） */
  panelBorder?: string;
  darkCodeText?: string;
  darkCodeBack?: string;
  darkHilitedComment?: string;
  darkPanelBorder?: string;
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
  /** 首选序号色（hilited_label_color / hilited_candidate_label_color） */
  hilitedLabel?: string;
  /** 首选描边色（hilited_candidate_border_color） */
  hilitedBorder?: string;
  /** 候选底（candidate_back_color） */
  candidateBack?: string;
  /** 翻页箭头（prevpage_color / nextpage_color，缺省回退 accent） */
  prevpage?: string;
  nextpage?: string;
  /** 阴影色（shadow_color；IME 面板裁外阴影，渲染用内缘描边近似） */
  shadow?: string;
  /** 编码区文字色（hilited_text_color），缺省回退 accent */
  codeText?: string;
  /** 编码区背景色（hilited_back_color）：'' = 不画底色（默认，与旧外观一致） */
  codeBack?: string;
  /** 首选候选右侧注释色（hilited_comment_text_color），缺省回退 comment */
  hilitedComment?: string;
  /** 面板外框描边色（border_color），缺省回退 shadow_color */
  panelBorder?: string;
  radius: number;
  /** 外框宽度（vp）：0 = 不画；undefined = 用 DEFAULT_BORDER_WIDTH（渲染处兜底） */
  borderWidth?: number;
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
/** 随包方案的 id 快照：writableSkinId / 影子文件判定要在「没跑过 loadBundledSkins」时也认得出内置 id */
let builtinSkinIds: string[] = [];
/** 皮肤目录（`<rime-user>/skin`）里出现过的文件名 id（不含扩展名）：历史自定义皮肤没有 u_ 前缀也不算内置 */
let skinFileIds: string[] = [];
/** style/ 里的全局默认（custom 文件没写方案时也生效） */
let styleDefaults: StyleDefaults = { fontPoint: 0, radius: 6, horizontal: true };

/** 候选窗外框默认宽度（vp）：皮肤没写 border_width 时沿用旧行为（原来是 1.5vp 内缘描边） */
export const DEFAULT_BORDER_WIDTH: number = 1.5;

interface StyleDefaults {
  fontPoint: number;
  radius: number;
  horizontal: boolean;
  /** style/layout/border_width 给的全局外框宽度；方案内 border_width 优先 */
  borderWidth?: number;
}

/**
 * 皮肤注册表版本：每次重扫（内置/自定义/随包）都 +1。
 * 面板用它判断「同一个 skin id、但颜色内容变了」——id 不变时组件不会重绘，颜色会停在旧值。
 */
let skinRevision: number = 0;
/** 自定义皮肤来源（文件 + rime-user/skin 目录）的 mtime/size 快照：变了才重扫 */
let skinsStamp: string = '';

export function skinRevisionValue(): number {
  return skinRevision;
}

/**
 * 颜色指纹（面板判定「要不要重绘」用）：覆盖 chip/序号/描边/翻页/阴影/圆角/字号/排布。
 * 只要这些里任何一项变了，指纹就变——同 id 但内容改了也能被发现。
 */
export function colorsSignature(c: SkinColors): string {
  const s = (v: string | undefined): string => (v === undefined || v === null ? '-' : v);
  return [c.back, c.text, c.accent, c.divider, c.hilite, c.label, c.comment,
    s(c.hilitedLabel), s(c.hilitedBorder), s(c.candidateBack), s(c.prevpage), s(c.nextpage), s(c.shadow),
    s(c.codeText), s(c.codeBack), s(c.hilitedComment), s(c.panelBorder),
    String(c.radius), String(c.fontPoint), String(c.horizontal), String(c.borderWidth)].join('|');
}

/** rawfile 读不到时的兜底（与 rawfile/skin/weasel.json 保持一致，键名同 Weasel） */
const WEASEL_FALLBACK: string = `{"source":"rime/weasel output/data/weasel.yaml 的 preset_color_schemes（与 squirrel.yaml 同源）。结构与 Weasel 的 weasel.custom.yaml 一致（patch + preset_color_schemes + 官方键名），与导入/自建皮肤共用同一解析器。本机无外网，取本地 squirrel.yaml 的同名方案配色对齐；颜色这里保留 #RRGGBB（解析器对 # 值不做 BGR 换位，0x 值才换）。","patch":{"style/color_scheme":"harmony_ink_light","style/color_scheme_dark":"harmony_ink_dark","preset_color_schemes":{"harmony_ink_light":{"name":"鸿蒙墨韵·浅 / Harmony Ink Light","label":"鸿蒙墨韵·浅","author":"鸿蒙 PC 输入法 · Color System","back_color":"0xFFE4EEF2","border_color":"0xFFC2CFD5","shadow_color":"0x33261812","text_color":"0xFF261812","hilited_text_color":"0xFF261812","hilited_back_color":"0xFF365AFF","candidate_back_color":"0xFFE4EEF2","candidate_text_color":"0xFF261812","comment_text_color":"0xFF616A6D","label_color":"0xFF616A6D","hilited_candidate_back_color":"0xFF365AFF","hilited_candidate_text_color":"0xFF261812","hilited_label_color":"0xFF261812","hilited_comment_text_color":"0xFF261812","hilited_mark_color":"0xFF261812","hilited_candidate_border_color":"0xFF365AFF","prevpage_color":"0xFF1234C8","nextpage_color":"0xFF1234C8","corner_radius":10,"font_point":15,"horizontal":true,"dark":false,"border_width":0},"harmony_ink_dark":{"name":"鸿蒙墨韵·深 / Harmony Ink Dark","label":"鸿蒙墨韵·深","author":"鸿蒙 PC 输入法 · Color System","back_color":"0xFF20130E","border_color":"0xFF48342A","shadow_color":"0x66000000","text_color":"0xFFE4EFF4","hilited_text_color":"0xFF20130E","hilited_back_color":"0xFF426BFF","candidate_back_color":"0xFF20130E","candidate_text_color":"0xFFE4EFF4","comment_text_color":"0xFFB5A39A","label_color":"0xFFB5A39A","hilited_candidate_back_color":"0xFF426BFF","hilited_candidate_text_color":"0xFF20130E","hilited_label_color":"0xFF20130E","hilited_comment_text_color":"0xFF20130E","hilited_mark_color":"0xFF20130E","hilited_candidate_border_color":"0xFF426BFF","prevpage_color":"0xFF426BFF","nextpage_color":"0xFF426BFF","corner_radius":10,"font_point":15,"horizontal":true,"dark":true,"border_width":0},"harmony_orange_light":{"name":"鸿蒙墨韵·焦橙 / Harmony Ink Burnt Orange","label":"鸿蒙墨韵·焦橙","author":"鸿蒙 PC 输入法 · Color System","back_color":"0xFFE4EEF2","border_color":"0xFFC2CFD5","shadow_color":"0x33261812","text_color":"0xFF261812","hilited_text_color":"0xFFEEF7FF","hilited_back_color":"0xFF1234C8","candidate_back_color":"0xFFE4EEF2","candidate_text_color":"0xFF261812","comment_text_color":"0xFF616A6D","label_color":"0xFF616A6D","hilited_candidate_back_color":"0xFF1234C8","hilited_candidate_text_color":"0xFFEEF7FF","hilited_label_color":"0xFFEEF7FF","hilited_comment_text_color":"0xFFE2ECFF","hilited_mark_color":"0xFFEEF7FF","hilited_candidate_border_color":"0xFF1234C8","prevpage_color":"0xFF1234C8","nextpage_color":"0xFF1234C8","corner_radius":10,"font_point":15,"horizontal":true,"dark":false,"hilited_candidate_label_color":"0xFFEEF7FF","border_width":0},"harmony_orange_dark":{"name":"鸿蒙墨韵·焦橙（深） / Harmony Ink Burnt Orange Dark","label":"鸿蒙墨韵·焦橙（深）","author":"鸿蒙 PC 输入法 · Color System","back_color":"0xFF20130E","border_color":"0xFF48342A","shadow_color":"0x66000000","text_color":"0xFFE4EFF4","hilited_text_color":"0xFFEEF7FF","hilited_back_color":"0xFF1234C8","candidate_back_color":"0xFF20130E","candidate_text_color":"0xFFE4EFF4","comment_text_color":"0xFFB5A39A","label_color":"0xFFB5A39A","hilited_candidate_back_color":"0xFF1234C8","hilited_candidate_text_color":"0xFFEEF7FF","hilited_label_color":"0xFFEEF7FF","hilited_comment_text_color":"0xFFE2ECFF","hilited_mark_color":"0xFFEEF7FF","hilited_candidate_border_color":"0xFF1234C8","prevpage_color":"0xFF426BFF","nextpage_color":"0xFF426BFF","corner_radius":10,"font_point":15,"horizontal":true,"dark":true,"hilited_candidate_label_color":"0xFFEEF7FF","border_width":0},"harmony_apricot_light":{"name":"鸿蒙墨韵·杏橙 / Harmony Ink Apricot","label":"鸿蒙墨韵·杏橙","author":"鸿蒙 PC 输入法 · Color System","back_color":"0xFFE4EEF2","border_color":"0xFFC2CFD5","shadow_color":"0x33261812","text_color":"0xFF261812","hilited_text_color":"0xFF261812","hilited_back_color":"0xFF88A4FF","candidate_back_color":"0xFFE4EEF2","candidate_text_color":"0xFF261812","comment_text_color":"0xFF616A6D","label_color":"0xFF616A6D","hilited_candidate_back_color":"0xFF88A4FF","hilited_candidate_text_color":"0xFF261812","hilited_label_color":"0xFF261812","hilited_comment_text_color":"0xFF202A4A","hilited_mark_color":"0xFF261812","hilited_candidate_border_color":"0xFF88A4FF","prevpage_color":"0xFF1234C8","nextpage_color":"0xFF1234C8","corner_radius":10,"font_point":15,"horizontal":true,"dark":false,"hilited_candidate_label_color":"0xFF261812","border_width":0},"harmony_apricot_dark":{"name":"鸿蒙墨韵·杏橙（深） / Harmony Ink Apricot Dark","label":"鸿蒙墨韵·杏橙（深）","author":"鸿蒙 PC 输入法 · Color System","back_color":"0xFF20130E","border_color":"0xFF48342A","shadow_color":"0x66000000","text_color":"0xFFE4EFF4","hilited_text_color":"0xFF261812","hilited_back_color":"0xFF88A4FF","candidate_back_color":"0xFF20130E","candidate_text_color":"0xFFE4EFF4","comment_text_color":"0xFFB5A39A","label_color":"0xFFB5A39A","hilited_candidate_back_color":"0xFF88A4FF","hilited_candidate_text_color":"0xFF261812","hilited_label_color":"0xFF261812","hilited_comment_text_color":"0xFF202A4A","hilited_mark_color":"0xFF261812","hilited_candidate_border_color":"0xFF88A4FF","prevpage_color":"0xFF426BFF","nextpage_color":"0xFF426BFF","corner_radius":10,"font_point":15,"horizontal":true,"dark":true,"hilited_candidate_label_color":"0xFF261812","border_width":0},"weasel_apathy":{"name":"Apathy","label":"冷漠（来自小狼毫）","author":"LIANG Hai","back_color":"#FFFFFF","text_color":"#424242","hilited_candidate_text_color":"#EE6E00","hilited_candidate_back_color":"#FFF0E4","border_color":"#E8E8E8","hilited_text_color":"#EE6E00","hilited_back_color":"#FFF0E4","label_color":"#888888","comment_text_color":"#999999","corner_radius":5,"font_point":16,"horizontal":true,"dark":false,"border_width":0},"weasel_aqua":{"name":"Aqua","label":"碧水（来自小狼毫）","author":"佛振","back_color":"#ECEEEE","text_color":"#606060","hilited_candidate_text_color":"#FA3A0A","hilited_candidate_back_color":"#FA3A0A","border_color":"#D8DCDC","hilited_text_color":"#FA3A0A","hilited_back_color":"#FA3A0A","label_color":"#909090","comment_text_color":"#5A5A5A","corner_radius":5,"font_point":16,"horizontal":true,"dark":false,"border_width":0},"weasel_lost_temple":{"name":"Lost Temple","label":"孤寺（来自小狼毫）","author":"rime","back_color":"#303030","text_color":"#E8F3F6","hilited_candidate_text_color":"#82E6CA","hilited_candidate_back_color":"#82E6CA","border_color":"#4A4A4A","hilited_text_color":"#82E6CA","hilited_back_color":"#82E6CA","label_color":"#9AB0B4","comment_text_color":"#82E6CA","corner_radius":5,"font_point":16,"horizontal":true,"dark":true,"border_width":0}}}}`;

/** 读 rawfile/skin/weasel.json，注册为「（来自小狼毫）」内置皮肤 */
export function loadBundledSkins(context: common.Context): number {
  try {
    const bytes: Uint8Array = context.resourceManager.getRawFileContentSync('skin/weasel.json');
    const text: string = util.TextDecoder.create('utf-8').decodeToString(bytes);
    const parsed: SkinParseResult = parseSkinText(text, false);
    if (parsed.skins.length > 0) {
      bundledSkins = parsed.skins;
      const ids: string[] = [];
      for (const s of bundledSkins) {
        ids.push(s.id);
      }
      registerBuiltinSkinIds(ids);
      hilog.info(DOMAIN, TAG, 'bundled weasel skins=%{public}d', parsed.skins.length);
      return parsed.skins.length;
    }
    hilog.warn(DOMAIN, TAG, 'rawfile weasel.json has no scheme: %{public}s', parsed.error);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'rawfile weasel.json unavailable, use fallback');
  }
  bundledSkins = parseSkinText(WEASEL_FALLBACK, false).skins;
  const fbIds: string[] = [];
  for (const s of bundledSkins) {
    fbIds.push(s.id);
  }
  registerBuiltinSkinIds(fbIds);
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

/** 兜底皮肤：优先全新安装的默认皮肤（鸿蒙墨韵·浅），读不到再退第一个内置 */
function fallbackSkin(): Skin {
  for (const s of allSkins()) {
    if (s.id === DEFAULT_SKIN_ID) {
      return s;
    }
  }
  return BUILTIN[0];
}

export function skinById(id: string): Skin {
  for (const s of allSkins()) {
    if (s.id === id) {
      return s;
    }
  }
  // 配对方案里的深色 id 被合并进浅色条目后，仍要能按 id 解析（否则面板会退回默认皮肤）
  const alias: string | undefined = skinAliases.get(id);
  if (alias !== undefined) {
    for (const s of allSkins()) {
      if (s.id === alias) {
        return s;
      }
    }
  }
  return fallbackSkin();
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
  const hilite: string = dark ? s.darkHilite : s.hilite;
  const baseLabel: string = dark ? s.darkLabelColor : s.labelColor;
  const authoredHilitedLabel: string | undefined = dark ? s.darkHilitedLabel : s.hilitedLabel;
  // 老皮肤/内置皮肤没有 hilited_label：回退到 label，并按首选底收口到 ≥4.5（深色皮肤不再掉对比度）
  const hilitedLabel: string = authoredHilitedLabel !== undefined && authoredHilitedLabel.length > 0
    ? authoredHilitedLabel
    : readableOn(baseLabel, hilite, relativeLuminance(hilite) <= 0.5, 4.5);
  return {
    back: dark ? s.darkBack : s.back,
    text: dark ? s.darkText : s.text,
    accent: dark ? s.darkAccent : s.accent,
    divider: dark ? s.darkDivider : s.divider,
    hilite: dark ? s.darkHilite : s.hilite,
    label: dark ? s.darkLabelColor : s.labelColor,
    comment: dark ? s.darkCommentColor : s.commentColor,
    // 回退链（老皮肤没有扩展键时与扩展前完全等价）：hilitedLabel → label；hilitedBorder → hilite；
    // candidateBack → back；prev/next → accent；shadow → hilite
    hilitedLabel: hilitedLabel,
    hilitedBorder: dark ? (s.darkHilitedBorder ?? s.darkHilite) : (s.hilitedBorder ?? s.hilite),
    candidateBack: dark ? (s.darkCandidateBack ?? s.darkBack) : (s.candidateBack ?? s.back),
    prevpage: dark ? (s.darkPrevpage ?? s.darkAccent) : (s.prevpage ?? s.accent),
    nextpage: dark ? (s.darkNextpage ?? s.darkAccent) : (s.nextpage ?? s.accent),
    shadow: dark ? (s.darkShadow ?? s.darkHilite) : (s.shadow ?? s.hilite),
    // 编码区/首选注释/面板外框：只有皮肤真的写了对应键才生效，否则回退到「上一版表现」
    // （codeText←accent、codeBack←不画、hilitedComment←comment、panelBorder←shadow）
    codeText: dark ? (s.darkCodeText ?? s.darkAccent) : (s.codeText ?? s.accent),
    codeBack: dark ? (s.darkCodeBack ?? '') : (s.codeBack ?? ''),
    hilitedComment: dark ? (s.darkHilitedComment ?? s.darkCommentColor) : (s.hilitedComment ?? s.commentColor),
    panelBorder: dark ? (s.darkPanelBorder ?? s.darkShadow ?? s.darkHilite)
      : (s.panelBorder ?? s.shadow ?? s.hilite),
    // 外框宽度：皮肤没写就留 undefined，渲染处回退到 DEFAULT_BORDER_WIDTH（=旧行为）
    borderWidth: s.borderWidth,
    // 圆角夹 0~24：太大会把候选窗切成胶囊
    radius: s.radius > 0 ? Math.max(0, Math.min(s.radius, 24)) : 0,
    fontPoint: s.fontPoint > 0 ? s.fontPoint : styleDefaults.fontPoint,
    horizontal: s.horizontal
  };
}

function skinPath(context: common.Context): string {
  return `${rimeFilesRoot(context)}/${FILE_NAME}`;
}

/**
 * 读侧的皮肤注册表路径。
 *
 * 与 `skinPath` 的差别只在**只读沙箱**（基础模式下的扩展对共享组目录只读）：那时引擎写
 * 私有根、但面板必须从共享根读到设置页刚写的 `skin.txt`。可写时两者完全等价
 * （`rimeReadFilesRoot` 在有组目录时返回同一个根，写侧也是它）。
 */
function skinReadPath(context: common.Context): string {
  return `${rimeFilesRoot(context, true)}/${FILE_NAME}`;
}

// ============================================================ 跨进程皮肤颜色
//
// 面板（扩展进程）与设置页（App 进程）的 filesDir 是两个沙箱：设置页写进
// `rime-user/skin/*.yaml` 的皮肤，面板进程扫不到（2026-12-14 真机：设置页扫到 7 套、
// 面板只扫到 2 套，候选窗因此退回素白）。文件、preferences 都验证过不通，同一虚拟
// 路径在两个进程映射到不同物理目录（面板读到的是旧副本）。
//
// 唯一可用的跨进程通道是设置事件（commonEventManager，携带整份设置 YAML）：设置页把
// 解析好的浅/深两套颜色编码进 hmrime/skin_light|skin_dark，扩展收到事件后
// adoptSharedColors 存进本进程内存，面板（同进程）渲染时直接取。

/** 配色编码：URI 编码的 JSON。YAML 标量里安全（不含 `:` `{` `"` 等破坏解析的字符） */
export function encodeColors(c: SkinColors): string {
  try {
    return encodeURIComponent(JSON.stringify(c));
  } catch (e) {
    return '';
  }
}

export function decodeColors(text: string): SkinColors | null {
  if (text.length === 0) {
    return null;
  }
  try {
    const parsed: SkinColors = JSON.parse(decodeURIComponent(text)) as SkinColors;
    return completeColors(parsed);
  } catch (e) {
    return null;
  }
}

/**
 * 旧版事件载荷/旧皮肤没有扩展色字段：补齐回退链，避免面板读到 undefined。
 * 回退与 colorsOf 一致，保证「老数据 → 新渲染」行为不变。
 */
function completeColors(c: SkinColors): SkinColors {
  const pick = (v: string | undefined, fb: string): string => {
    return v !== undefined && v !== null && v.length > 0 ? v : fb;
  };
  c.hilitedLabel = pick(c.hilitedLabel, c.label);
  c.hilitedBorder = pick(c.hilitedBorder, c.hilite);
  c.candidateBack = pick(c.candidateBack, c.back);
  c.prevpage = pick(c.prevpage, c.accent);
  c.nextpage = pick(c.nextpage, c.accent);
  c.shadow = pick(c.shadow, c.hilite);
  c.codeText = pick(c.codeText, c.accent);
  c.codeBack = c.codeBack === undefined || c.codeBack === null ? '' : c.codeBack;
  c.hilitedComment = pick(c.hilitedComment, c.comment);
  c.panelBorder = pick(c.panelBorder, c.shadow);
  c.radius = c.radius > 0 ? Math.max(0, Math.min(c.radius, 24)) : 0;
  return c;
}

let sharedSkinId: string = '';
let sharedLight: SkinColors | null = null;
let sharedDark: SkinColors | null = null;

/** 扩展收到设置事件后调用：记下设置页解析好的配色（面板同进程，直接读内存） */
export function adoptSharedColors(id: string, light: string, dark: string): void {
  const l: SkinColors | null = decodeColors(light);
  const d: SkinColors | null = decodeColors(dark);
  if (id.length === 0 || l === null || d === null) {
    return;
  }
  sharedSkinId = id;
  sharedLight = l;
  sharedDark = d;
  hilog.info(DOMAIN, TAG, 'shared colors id=%{public}s back=%{public}s', id, l.back);
}

/** 设置页侧：把当前皮肤解析成 [light, dark] 两份编码（saveSettings 写盘前调用） */
export function skinPayload(id: string): string[] {
  return [encodeColors(colorsOf(id, false)), encodeColors(colorsOf(id, true))];
}

/** 面板侧兜底：返回设置页送来的颜色，没有则 null */
export function recalledColors(context: common.Context, id: string, dark: boolean): SkinColors | null {
  if (id.length === 0 || sharedSkinId !== id) {
    return null;
  }
  return dark ? sharedDark : sharedLight;
}

/** 设置页侧：保留旧调用点（页面上已有 rememberSkinColors 调用），现在只同步本进程内存 */
export function rememberSkinColors(context: common.Context, id: string): void {
  const l: SkinColors = colorsOf(id, false);
  const d: SkinColors = colorsOf(id, true);
  sharedSkinId = id;
  sharedLight = l;
  sharedDark = d;
}

// ------------------------------------------------------------ 皮肤文件变化检测
//
// 「改皮肤有时生效有时不生效」的根因之一：skin id 没变（同一个自定义皮肤被重新导入 /
// 编辑后覆盖），面板拿到的 id 一样，就不会重绘。这里按 mtime/size 做一份快照，
// 变了才重扫；重扫会推进 skinRevision，颜色指纹随后自然变化。

function stampOf(path: string): string {
  try {
    const st: fs.Stat = fs.statSync(path);
    return `${st.size}@${st.mtime}`;
  } catch (e) {
    return '-';
  }
}

/** 自定义皮肤来源的快照：候选文件 + rime-user/skin 目录里的每个文件 */
function skinFilesStamp(context: common.Context): string {
  const parts: string[] = [];
  for (const p of customCandidates(context)) {
    parts.push(stampOf(p));
  }
  const dir: string = readSkinDir(context);
  try {
    for (const n of fs.listFileSync(dir).sort()) {
      parts.push(stampOf(`${dir}/${n}`));
    }
  } catch (e) {
    parts.push('nodir');
  }
  return parts.join(',');
}

/**
 * 自定义皮肤文件变了就重扫一次（面板每秒调一次，开销只有几次 stat）。
 * 返回 true 表示注册表已更新——此时即使 skin id 没变，颜色也可能变了。
 */
export function refreshSkinsIfChanged(context: common.Context): boolean {
  const stamp: string = skinFilesStamp(context);
  if (stamp === skinsStamp) {
    return false;
  }
  skinsStamp = stamp;
  loadCustomSkins(context);
  return true;
}

export function loadSkinId(context: common.Context): string {
  // 扩展进程已经收到设置事件：以事件里的 id 为准（本进程 skin.txt 可能是旧副本）
  if (sharedSkinId.length > 0) {
    return sharedSkinId;
  }
  const path: string = skinReadPath(context);
  try {
    if (!fs.accessSync(path)) {
      // 全新安装（用户没在本应用里选过皮肤）：默认就是鸿蒙墨韵·浅
      return fallbackSkin().id;
    }
    const text: string = fs.readTextSync(path).trim();
    // 原样返回 id：若在这里用 skinById() 归一化，自定义 id 会被抹成内置 light，
    // 面板再也没机会用共享颜色兜底（复制的素白2 不生效）。
    return text.length > 0 ? text : fallbackSkin().id;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'load skin failed: %{public}s', (e as BusinessError).message);
    return fallbackSkin().id;
  }
}

/** 用户是否在本应用里显式选过皮肤（skin.txt 存在即算；不存在 = 全新/未选过） */
function hasSavedChoice(context: common.Context): boolean {
  try {
    return fs.accessSync(skinReadPath(context));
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
  // 8 位色保留 alpha：weasel 的 0xAABBGGRR / 内部 #AARRGGBB 统一输出 #AARRGGBB
  let alpha: string = '';
  if (v.length === 8) {
    alpha = v.substring(0, 2);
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
  // alpha=FF 即不透明：与扩展前输出保持完全一致（weasel 的 0xFFBBGGRR 都走这条路）
  if (alpha.toUpperCase() === 'FF') {
    alpha = '';
  }
  return `#${alpha}${v}`.toUpperCase();
}

/** 内部 #RRGGBB → Weasel 的 0xBBGGRR（写盘用，保证 Weasel/Squirrel 能直接读） */
function toHex0x(c: string): string {
  const n: string = normalizeColor(c);
  // 有 alpha 时丢弃 alpha（weasel 的 0x 值不带透明度），只写 RGB
  const rgb: string = n.length === 9 ? n.substring(3) : (n.length === 7 ? n.substring(1) : '');
  if (rgb.length === 0) {
    return '0x000000';
  }
  return `0x${rgb.substring(4, 6)}${rgb.substring(2, 4)}${rgb.substring(0, 2)}`;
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

// ============================================================ 明暗配色推导
//
// 导入方案常只有一侧颜色（Weasel 的 dark: false/true）。缺的一侧按优先级补：
//   显式配对（style/color_scheme + style/color_scheme_dark）> 作者自带另一侧 >
//   本文件推导 > 统一兜底。
// 推导目标：保持色相、反转明度；accent（首选文字）与底色/首选底对比度 ≥ 4.5:1。

/** 全新安装的默认皮肤（鸿蒙墨韵·浅，深色由配对方案 harmony_ink_dark 提供） */
export const DEFAULT_SKIN_ID: string = 'harmony_ink_light';

/** 解析期填：浅色方案 id → 配对深色方案 id */
let skinDarkIds: Map<string, string> = new Map<string, string>();
// 内置配对先占位：设置页在皮肤文件解析之前写回设置时（persistSettings/序列化 YAML），
// 也能正确写出 style/color_scheme_dark；解析到同一配对时结果一致。
skinDarkIds.set(DEFAULT_SKIN_ID, 'harmony_ink_dark');
/** 解析期填：被吸收入配对条目的深色方案 id → 浅色方案 id（panel 按 id 取色仍可解析） */
let skinAliases: Map<string, string> = new Map<string, string>();

export interface Palette {
  back: string;
  text: string;
  accent: string;
  divider: string;
  hilite: string;
  label: string;
  comment: string;
  hilitedLabel: string;
  hilitedBorder: string;
  candidateBack: string;
  prevpage: string;
  nextpage: string;
  shadow: string;
  /** 编码区文字色（hilited_text_color） */
  codeText: string;
  /** 编码区背景色（hilited_back_color）：'' = 不画 */
  codeBack: string;
  /** 首选候选注释色（hilited_comment_text_color） */
  hilitedComment: string;
  /** 面板外框描边色（border_color，缺省 = shadow） */
  panelBorder: string;
}

interface Rgb {
  r: number;
  g: number;
  b: number;
}

interface Hsl {
  h: number;
  s: number;
  l: number;
}

function rgbOfColor(hex: string): Rgb {
  const n: string = normalizeColor(hex);
  // 9 位 #AARRGGBB：跳过 alpha 再取 RGB（透明度在 ArkUI 里由 opacity/Color 另算）
  const v: string = n.length === 9 ? n.substring(3) : (n.length === 7 ? n.substring(1) : '000000');
  return { r: parseInt(v.substring(0, 2), 16), g: parseInt(v.substring(2, 4), 16),
    b: parseInt(v.substring(4, 6), 16) } as Rgb;
}

function hexOfRgb(c: Rgb): string {
  const part = (x: number): string => {
    const v: number = Math.max(0, Math.min(255, Math.round(x)));
    return v < 16 ? `0${v.toString(16)}` : v.toString(16);
  };
  return `#${part(c.r)}${part(c.g)}${part(c.b)}`.toUpperCase();
}

/** WCAG 相对亮度（0~1）。qa 断言「推导出的深底 < 20%」直接用这个 */
export function relativeLuminance(hex: string): number {
  const c: Rgb = rgbOfColor(hex);
  const ch = (x: number): number => {
    const s: number = x / 255;
    return s <= 0.03928 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
  };
  return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b);
}

/** WCAG 对比度（1~21）。qa 断言「accent 对比度 ≥ 4.5」直接用这个 */
export function contrastRatio(a: string, b: string): number {
  const l1: number = relativeLuminance(a);
  const l2: number = relativeLuminance(b);
  const hi: number = Math.max(l1, l2);
  const lo: number = Math.min(l1, l2);
  return (hi + 0.05) / (lo + 0.05);
}

function hslOfRgb(c: Rgb): Hsl {
  const r: number = c.r / 255;
  const g: number = c.g / 255;
  const b: number = c.b / 255;
  const max: number = Math.max(r, Math.max(g, b));
  const min: number = Math.min(r, Math.min(g, b));
  const l: number = (max + min) / 2;
  const d: number = max - min;
  if (d === 0) {
    return { h: 0, s: 0, l } as Hsl;
  }
  const s: number = l > 0.5 ? d / (2 - max - min) : d / (max + min);
  let h: number = 0;
  if (max === r) {
    h = (g - b) / d + (g < b ? 6 : 0);
  } else if (max === g) {
    h = (b - r) / d + 2;
  } else {
    h = (r - g) / d + 4;
  }
  return { h: h / 6, s, l } as Hsl;
}

function channelOf(p: number, q: number, t0: number): number {
  let t: number = t0;
  if (t < 0) {
    t += 1;
  }
  if (t > 1) {
    t -= 1;
  }
  if (t < 1 / 6) {
    return p + (q - p) * 6 * t;
  }
  if (t < 1 / 2) {
    return q;
  }
  if (t < 2 / 3) {
    return p + (q - p) * (2 / 3 - t) * 6;
  }
  return p;
}

function rgbOfHsl(c: Hsl): Rgb {
  if (c.s === 0) {
    const v: number = Math.round(c.l * 255);
    return { r: v, g: v, b: v } as Rgb;
  }
  const q: number = c.l < 0.5 ? c.l * (1 + c.s) : c.l + c.s - c.l * c.s;
  const p: number = 2 * c.l - q;
  return { r: Math.round(channelOf(p, q, c.h + 1 / 3) * 255),
    g: Math.round(channelOf(p, q, c.h) * 255), b: Math.round(channelOf(p, q, c.h - 1 / 3) * 255) } as Rgb;
}

function tune(h: number, s: number, l: number): string {
  return hexOfRgb(rgbOfHsl({ h, s, l } as Hsl));
}

/** 让 fg 在 back 上达到 minRatio：不够就沿 up 方向逐步调明度 */
function readableOn(hexFg: string, back: string, up: boolean, minRatio: number): string {
  const c: Hsl = hslOfRgb(rgbOfColor(hexFg));
  let l: number = c.l;
  let best: string = hexOfRgb(rgbOfColor(hexFg));
  for (let i = 0; i < 30; i++) {
    best = tune(c.h, c.s, l);
    if (contrastRatio(best, back) >= minRatio) {
      return best;
    }
    l = up ? Math.min(0.95, l + 0.02) : Math.max(0.05, l - 0.02);
  }
  return best;
}

/** 首选底（hilite）：要能和底色区分，又要让首选文字（accent）读得清 */
function backdropFor(accent: string, hueHex: string, darkMode: boolean): string {
  const c: Hsl = hslOfRgb(rgbOfColor(hueHex));
  let l: number = darkMode ? 0.32 : 0.84;
  let best: string = tune(c.h, Math.min(c.s, 0.55), l);
  for (let i = 0; i < 30; i++) {
    best = tune(c.h, Math.min(c.s, 0.55), l);
    if (contrastRatio(accent, best) >= 4.5) {
      return best;
    }
    l = darkMode ? Math.max(0.10, l - 0.02) : Math.min(0.94, l + 0.02);
  }
  return best;
}

/**
 * 对比度收口：作者/推导的配色都要保证「字看得清」。
 * 只调明度（色相不动），不过线才动——过线就原样返回，避免无谓改色。
 */
function ensureReadable(p: Palette): Palette {
  const darkText: boolean = relativeLuminance(p.back) <= 0.5;
  const text: string = contrastRatio(p.text, p.back) >= 4.5 ? p.text : readableOn(p.text, p.back, darkText, 4.5);
  const darkHilite: boolean = relativeLuminance(p.hilite) <= 0.5;
  const accent: string = contrastRatio(p.accent, p.hilite) >= 4.5 ? p.accent
    : readableOn(p.accent, p.hilite, darkHilite, 4.5);
  // 首选序号画在首选底上：深色皮肤最容易在这里掉对比度，超线就只调明度救回来
  const hilitedLabel: string = p.hilitedLabel.length === 0 ? ''
    : (contrastRatio(p.hilitedLabel, p.hilite) >= 4.5 ? p.hilitedLabel
      : readableOn(p.hilitedLabel, p.hilite, darkHilite, 4.5));
  // 编码区文字画在 codeBack 上（有底色才算），否则画在面板底上：同样要保证读得清
  const codeText: string = p.codeBack.length === 0 ? p.codeText
    : (contrastRatio(p.codeText, p.codeBack) >= 4.5 ? p.codeText
      : readableOn(p.codeText, p.codeBack, relativeLuminance(p.codeBack) <= 0.5, 4.5));
  if (text === p.text && accent === p.accent && hilitedLabel === p.hilitedLabel && codeText === p.codeText) {
    return p;
  }
  return {
    back: p.back,
    text: text,
    accent: accent,
    divider: p.divider,
    hilite: p.hilite,
    label: p.label,
    comment: p.comment,
    hilitedLabel: hilitedLabel,
    hilitedBorder: p.hilitedBorder,
    candidateBack: p.candidateBack,
    prevpage: p.prevpage,
    nextpage: p.nextpage,
    shadow: p.shadow,
    codeText: codeText,
    codeBack: p.codeBack,
    hilitedComment: p.hilitedComment,
    panelBorder: p.panelBorder
  } as Palette;
}

/** 浅色 → 深色：只动明度/饱和度、保持色相；推导结果再走一遍 ensureReadable 兜对比度 */
export function deriveDarkPalette(light: Palette): Palette {
  const b: Hsl = hslOfRgb(rgbOfColor(light.back));
  const back: string = tune(b.h, Math.min(b.s, 0.30), 0.10);
  const t: Hsl = hslOfRgb(rgbOfColor(light.text));
  const accentSrc: Hsl = hslOfRgb(rgbOfColor(light.accent));
  const accent: string = readableOn(tune(accentSrc.h, Math.max(accentSrc.s, 0.55), 0.64), back, true, 4.5);
  return {
    back,
    text: readableOn(tune(t.h, Math.min(t.s, 0.32), 0.88), back, true, 7),
    accent,
    divider: tune(b.h, Math.min(b.s, 0.25), 0.26),
    hilite: backdropFor(accent, light.hilite, true),
    label: readableOn(tune(t.h, Math.min(t.s, 0.30), 0.62), back, true, 4.5),
    comment: readableOn(tune(t.h, Math.min(t.s, 0.30), 0.55), back, true, 4.5),
    hilitedLabel: readableOn(tune(t.h, Math.min(t.s, 0.30), 0.75), backdropFor(accent, light.hilite, true), true, 4.5),
    hilitedBorder: tune(b.h, Math.min(b.s, 0.20), 0.34),
    candidateBack: back,
    prevpage: accent,
    nextpage: accent,
    shadow: tune(b.h, Math.min(b.s, 0.30), 0.04),
    // 推导侧不新造编码区底色：保持「没有背景层」的老观感；外框跟随推导出的阴影色
    codeText: accent,
    codeBack: '',
    hilitedComment: readableOn(tune(t.h, Math.min(t.s, 0.30), 0.55), back, true, 4.5),
    panelBorder: tune(b.h, Math.min(b.s, 0.30), 0.04)
  } as Palette;
}

/** 深色 → 浅色：同一条推导反向（作者只给 dark: true 那套时用） */
export function deriveLightPalette(dark: Palette): Palette {
  const b: Hsl = hslOfRgb(rgbOfColor(dark.back));
  const back: string = tune(b.h, Math.min(b.s, 0.12), 0.97);
  const t: Hsl = hslOfRgb(rgbOfColor(dark.text));
  const accentSrc: Hsl = hslOfRgb(rgbOfColor(dark.accent));
  const accent: string = readableOn(tune(accentSrc.h, Math.max(accentSrc.s, 0.55), 0.45), back, false, 4.5);
  return {
    back,
    text: readableOn(tune(t.h, Math.min(t.s, 0.18), 0.14), back, false, 7),
    accent,
    divider: tune(b.h, Math.min(b.s, 0.15), 0.86),
    hilite: backdropFor(accent, dark.hilite, false),
    label: readableOn(tune(t.h, Math.min(t.s, 0.20), 0.42), back, false, 4.5),
    comment: readableOn(tune(t.h, Math.min(t.s, 0.20), 0.48), back, false, 4.5),
    hilitedLabel: readableOn(tune(t.h, Math.min(t.s, 0.20), 0.22), backdropFor(accent, dark.hilite, false), false, 4.5),
    hilitedBorder: tune(b.h, Math.min(b.s, 0.12), 0.78),
    candidateBack: back,
    prevpage: accent,
    nextpage: accent,
    shadow: tune(b.h, Math.min(b.s, 0.20), 0.88),
    codeText: accent,
    codeBack: '',
    hilitedComment: readableOn(tune(t.h, Math.min(t.s, 0.20), 0.48), back, false, 4.5),
    panelBorder: tune(b.h, Math.min(b.s, 0.20), 0.88)
  } as Palette;
}

/** style/ 段取值（兼容 patch 前缀） */
function styleValue(flat: Map<string, string>, key: string): string {
  const direct: string | undefined = flat.get(key);
  if (direct !== undefined) {
    return rawString(direct);
  }
  const patched: string | undefined = flat.get(`patch/${key}`);
  return patched !== undefined ? rawString(patched) : '';
}

function paletteOf(bag: Map<string, string>, bgr: boolean): Palette {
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
  // 扩展键（weasel/squirrel 均认）：缺省由回退链兜底，老皮肤行为不变
  const hilitedLabelRaw: string = pick('hilited_candidate_label_color', 'hilited_label_color', 'label_color');
  const hilitedBorderRaw: string = pick('hilited_candidate_border_color', 'hilited_back_color', 'hilited_candidate_back_color');
  const candidateBackRaw: string = pick('candidate_back_color', 'back_color', '');
  const prevpageRaw: string = pick('prevpage_color', 'hilited_candidate_text_color', '');
  const nextpageRaw: string = pick('nextpage_color', 'hilited_candidate_text_color', '');
  const shadowRaw: string = pick('shadow_color', 'hilited_candidate_back_color', 'text_color');
  // 2026-12-16 用户要求单独生效的四个键：只认自己的键名，不回退到别的键（回退在 colorsOf 里做，
  // 这样「皮肤写了才生效、没写 = 上一版表现」这条边界在一处可见）
  const codeTextRaw: string = pick('hilited_text_color', '', '');
  const codeBackRaw: string = pick('hilited_back_color', '', '');
  const hilitedCommentRaw: string = pick('hilited_comment_text_color', '', '');
  const panelBorderRaw: string = pick('border_color', '', '');
  // 兜底不再写死白底/深灰字：缺哪一侧就按已有颜色的色相推出来，
  // 保证「导入的浅色皮肤深色模式不会变成白底黑字」这类情况有确定的落点。
  let bg: string = back;
  if (bg.length === 0) {
    if (text.length > 0) {
      const t: Hsl = hslOfRgb(rgbOfColor(text));
      bg = tune(t.h, Math.min(t.s, 0.15), relativeLuminance(text) > 0.5 ? 0.10 : 0.97);
    } else if (accent.length > 0) {
      const a: Hsl = hslOfRgb(rgbOfColor(accent));
      bg = tune(a.h, Math.min(a.s, 0.12), 0.97);
    } else {
      bg = tune(0, 0, 0.97);
    }
  }
  let fg: string = text;
  if (fg.length === 0) {
    const b: Hsl = hslOfRgb(rgbOfColor(bg));
    const darkBack: boolean = relativeLuminance(bg) <= 0.5;
    fg = readableOn(tune(b.h, Math.min(b.s, 0.20), darkBack ? 0.92 : 0.14), bg, darkBack, 4.5);
  }
  return ensureReadable({
    back: bg,
    text: fg,
    accent: accent.length > 0 ? accent : fg,
    divider: divider.length > 0 ? divider : fg,
    hilite: hilite.length > 0 ? hilite : bg,
    label: labelColor.length > 0 ? labelColor : fg,
    comment: commentColor.length > 0 ? commentColor : fg,
    // 回退链：hilitedLabel → label → text；hilitedBorder → hilite；candidateBack → back；
    // prev/next → accent；shadow → hilite（再经 ensureReadable 保证首选态可读）
    hilitedLabel: hilitedLabelRaw.length > 0 ? hilitedLabelRaw : (labelColor.length > 0 ? labelColor : fg),
    hilitedBorder: hilitedBorderRaw.length > 0 ? hilitedBorderRaw : (hilite.length > 0 ? hilite : bg),
    candidateBack: candidateBackRaw.length > 0 ? candidateBackRaw : bg,
    prevpage: prevpageRaw.length > 0 ? prevpageRaw : (accent.length > 0 ? accent : fg),
    nextpage: nextpageRaw.length > 0 ? nextpageRaw : (accent.length > 0 ? accent : fg),
    shadow: shadowRaw.length > 0 ? shadowRaw : (hilite.length > 0 ? hilite : fg),
    codeText: codeTextRaw.length > 0 ? codeTextRaw : (accent.length > 0 ? accent : fg),
    codeBack: codeBackRaw,
    hilitedComment: hilitedCommentRaw.length > 0 ? hilitedCommentRaw : (commentColor.length > 0 ? commentColor : fg),
    panelBorder: panelBorderRaw.length > 0 ? panelBorderRaw : (shadowRaw.length > 0 ? shadowRaw : (hilite.length > 0 ? hilite : fg))
  } as Palette);
}

/** 浅色方案 id → 配对深色方案 id；没有配对时返回空串（Settings 写 style/color_scheme_dark 用） */
export function pairedDarkIdOf(id: string): string {
  const v: string | undefined = skinDarkIds.get(id);
  return v === undefined ? '' : v;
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
  // 显式配对：Weasel 0.16+ 用 style/color_scheme + style/color_scheme_dark 指定明暗两套；
  // 没有显式配对时按 <base>_light / <base>_dark 命名约定兜底。
  const darkOf: Map<string, string> = new Map<string, string>();
  const lightOf: Map<string, string> = new Map<string, string>();
  const link = (lightId: string, darkId: string): void => {
    if (lightId.length === 0 || darkId.length === 0 || lightId === darkId) {
      return;
    }
    if (!bags.has(lightId) || !bags.has(darkId) || darkOf.has(lightId)) {
      return;
    }
    darkOf.set(lightId, darkId);
    lightOf.set(darkId, lightId);
  };
  link(styleValue(flat, 'style/color_scheme'), styleValue(flat, 'style/color_scheme_dark'));
  bags.forEach((v: Map<string, string>, id: string) => {
    if (id.endsWith('_light')) {
      link(id, `${id.substring(0, id.length - 6)}_dark`);
    }
  });
  bags.forEach((v: Map<string, string>, id: string) => {
    if (id.endsWith('_dark')) {
      link(`${id.substring(0, id.length - 5)}_light`, id);
    }
  });
  for (const id of ids) {
    const bag: Map<string, string> = bags.get(id) as Map<string, string>;
    const light: Palette = paletteOf(bag, bgr);
    const darkAuthored: boolean = toBool(bag.get('dark'), false);
    // 圆角优先级：方案内 corner_radius > style/corner_radius > style/layout/round_corner > 默认 6
    // （后两者已在 applyStyleDefaults 里并进 styleDefaults.radius）
    const radius: number = toNumber(bag.get('corner_radius'));
    const fontPoint: number = toNumber(bag.get('font_point'));
    // 外框宽度：方案内 border_width 优先，其次 style/layout/border_width；
    // 显式 0 = 不画；都没有 → undefined → 渲染处用 DEFAULT_BORDER_WIDTH（老皮肤外观不变）
    const borderWidth: number | undefined = bag.has('border_width')
      ? toNumber(bag.get('border_width'))
      : styleDefaults.borderWidth;
    const horizontal: boolean = toBool(bag.get('horizontal'), styleDefaults.horizontal);
    const label: string = rawString(bag.get('label')) || rawString(bag.get('name')) || id;
    hilog.info(DOMAIN, TAG, 'custom scheme %{public}s back=%{public}s text=%{public}s dark=%{public}s',
      id, light.back, light.text, String(darkAuthored));
    let lightPal: Palette = light;
    let darkPal: Palette;
    // 深色那侧「作者自己写了哪些键」的来源 bag：作者深色方案 → 自己；
    // 配对方案 → 配对那个 bag；纯推导 → 空表（推导出来的值不算作者写了）
    let darkBag: Map<string, string> = new Map<string, string>();
    if (darkAuthored) {
      const absorbed: string | undefined = lightOf.get(id);
      if (absorbed !== undefined) {
        // 这套深色已配给某个浅色方案：合并成一条，设置页只显示浅色那套
        skinAliases.set(id, absorbed);
        hilog.info(DOMAIN, TAG, 'skin %{public}s merged as dark side of %{public}s', id, absorbed);
        continue;
      }
      lightPal = deriveLightPalette(light);
      darkPal = light;
      darkBag = bag;
      hilog.info(DOMAIN, TAG, 'skin %{public}s light derived from dark back=%{public}s', id, lightPal.back);
    } else {
      const paired: string | undefined = darkOf.get(id);
      if (paired !== undefined) {
        darkPal = paletteOf(bags.get(paired) as Map<string, string>, bgr);
        darkBag = bags.get(paired) as Map<string, string>;
        skinDarkIds.set(id, paired);
        skinAliases.set(paired, id);
        hilog.info(DOMAIN, TAG, 'skin %{public}s pairs with %{public}s', id, paired);
      } else {
        darkPal = deriveDarkPalette(light);
        hilog.info(DOMAIN, TAG, 'skin %{public}s dark derived from light back=%{public}s', id, darkPal.back);
      }
    }
    // T1 兜底：作者标记的深色那侧也可能其实很亮（导入文件常见），这时按浅色推导一份，
    // 保证深色模式下不是白底黑字；浅色那侧若本身偏暗则尊重作者原样，不改用户文件观感。
    if (relativeLuminance(darkPal.back) >= 0.35) {
      darkPal = deriveDarkPalette(lightPal);
      hilog.info(DOMAIN, TAG, 'skin %{public}s dark side too bright, derived instead', id);
    }
    lightPal = ensureReadable(lightPal);
    darkPal = ensureReadable(darkPal);
    const sk: Skin = mk(id, label, radius > 0 ? radius : styleDefaults.radius,
      lightPal.back, lightPal.text, lightPal.accent, lightPal.divider, lightPal.hilite,
      darkPal.back, darkPal.text, darkPal.accent, darkPal.divider, darkPal.hilite,
      fontPoint, horizontal,
      lightPal.label, lightPal.comment, darkPal.label, darkPal.comment, custom);
    sk.hilitedLabel = lightPal.hilitedLabel;
    sk.hilitedBorder = lightPal.hilitedBorder;
    sk.candidateBack = lightPal.candidateBack;
    sk.prevpage = lightPal.prevpage;
    sk.nextpage = lightPal.nextpage;
    sk.shadow = lightPal.shadow;
    sk.borderWidth = borderWidth;
    sk.darkHilitedLabel = darkPal.hilitedLabel;
    sk.darkHilitedBorder = darkPal.hilitedBorder;
    sk.darkCandidateBack = darkPal.candidateBack;
    sk.darkPrevpage = darkPal.prevpage;
    sk.darkNextpage = darkPal.nextpage;
    sk.darkShadow = darkPal.shadow;
    // 编码区/首选注释/面板外框（2026-12-16）：只认作者写在本方案（或配对深色方案）里的键；
  // 没写 = undefined → colorsOf 回退到「上一版表现」，老皮肤不受影响
  const authored = (m: Map<string, string>, key: string): string | undefined => {
    const v: string = normalizeColor(rawString(m.get(key)), bgr);
    return v.length > 0 ? v : undefined;
  };
  sk.codeText = authored(bag, 'hilited_text_color');
  sk.codeBack = authored(bag, 'hilited_back_color');
  sk.hilitedComment = authored(bag, 'hilited_comment_text_color');
  sk.panelBorder = authored(bag, 'border_color');
  sk.darkCodeText = authored(darkBag, 'hilited_text_color');
  sk.darkCodeBack = authored(darkBag, 'hilited_back_color');
  sk.darkHilitedComment = authored(darkBag, 'hilited_comment_text_color');
  sk.darkPanelBorder = authored(darkBag, 'border_color');
    out.push(sk);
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

/**
 * 读侧的皮肤目录（只读沙箱下走共享组目录，可写时与 `skinDir` 同一路径）。
 *
 * 面板要在扩展进程里列出设置页写入的皮肤；扩展对共享组目录只读时，写侧仍留在私有根，
 * 但读侧必须看共享根才能除「names=0」这个老症。
 */
function readSkinDir(context: common.Context): string {
  return `${rimeUserDir(context, true)}/skin`;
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
 * 文件里有没有声明 `color_format`（Weasel 的 style/color_format，也认顶层/方案内同名键），
 * 且值表示颜色是 RRGGBB 顺序（argb / rgba / 0xRRGGBB）——这时 0x 值不能再按 BGR 换位。
 * 只认这几种写法，其余（abgr / 缺省）仍走「无 id: 就按 BGR」的老逻辑。
 */
function declaresRgbColorFormat(flat: Map<string, string>): boolean {
  let hit: boolean = false;
  flat.forEach((v: string, k: string) => {
    if (hit || (k !== 'color_format' && !k.endsWith('/color_format'))) {
      return;
    }
    const s: string = rawString(v).toLowerCase();
    if (s === 'argb' || s === 'rgba' || s === '0xrrggbb') {
      hit = true;
    }
  });
  return hit;
}

/**
 * 解析一段皮肤定义（weasel/squirrel 风格 YAML/JSON，支持一个文件里多个方案）。
 * @param custom 解析结果是否算「用户自建」（设置页据此显示编辑入口）
 * @param bgr    true = 文件里的 0x 值按 Weasel 的 0xBBGGRR 解读；
 *               省略时自动判断：顶层有 id:（旧版本我们的写法）或 color_format 声明了
 *               argb/rgba/0xRRGGBB → 按 RRGGBB，否则按 Weasel 默认的 BGR
 */
export function parseSkinText(text: string, custom: boolean = true, bgr?: boolean): SkinParseResult {
  const flat: Map<string, string> = flattenAny(text);
  if (flat.size === 0) {
    return { skins: [] as Skin[], error: '文件里没有可识别的 YAML/JSON 字段' } as SkinParseResult;
  }
  const bgrMode: boolean = bgr === undefined ? (!flat.has('id') && !declaresRgbColorFormat(flat)) : bgr;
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
  if (s.borderWidth !== undefined) {
    lines.push(`    border_width: ${s.borderWidth}`);
  }
  lines.push(`    font_point: ${s.fontPoint}`);
  lines.push(`    horizontal: ${s.horizontal}`);
  lines.push('    dark: false');
  return lines.join('\n') + '\n';
}

// ============================================================ 合并写：保住未知键
//
// 用户会把别的平台的 weasel.custom.yaml 整个拷进定制目录（40+ 键、明暗两套方案、
// 大段注释）。serializeSkin 只写「我们认识的那几个键」，直接覆盖等于把用户文件剪成
// 骨架：shadow_color / hilited_* / author / style/* / 第二个方案段全没了，深色方案
// 还会被硬写 `dark: false` 写坏。所以对**已存在**的文件一律走文本级合并：
//   只改目标方案段里 MERGE_KEYS 这几个键的**值**；其余行（未知键、注释、空行、
//   别的方案段、style/ 段、dark: 行）逐字保留；换行风格跟随原文件；
//   值没变时输出与上一次逐字节一致（幂等）。

/** 合并写会读写的键：只替换这些行的值，块里没有才在段末追加；其它一律不动 */
const MERGE_KEYS: string[] = [
  'name', 'back_color', 'text_color', 'hilited_candidate_text_color',
  'hilited_candidate_back_color', 'comment_text_color', 'label_color',
  'border_color', 'corner_radius', 'border_width', 'font_point', 'horizontal'
];
/** 这些键在文件里是颜色：原值 0xBBGGRR 就继续写 0x，原值 #RRGGBB 就继续写 # */
const MERGE_COLOR_KEYS: string[] = [
  'back_color', 'text_color', 'hilited_candidate_text_color', 'hilited_candidate_back_color',
  'comment_text_color', 'label_color', 'border_color'
];
/** 方案段可能出现的三种前缀（与 schemesFromFlat 的读入口径一致） */
const SCHEME_PREFIXES: string[] = ['preset_color_schemes/', 'schemes/', 'skins/'];

/** 缩进宽度：tab 记 2，与 flattenYaml 一致 */
function indentWidth(line: string): number {
  let n: number = 0;
  while (n < line.length) {
    const c: string = line.charAt(n);
    if (c === ' ') {
      n += 1;
    } else if (c === '\t') {
      n += 2;
    } else {
      break;
    }
  }
  return n;
}

/** 行内第一个「不在引号里」的冒号位置；没有返回 -1（`"a:b": x` 里的冒号要跳过） */
function keyColonAt(line: string): number {
  let inS: boolean = false;
  let inD: boolean = false;
  for (let i = 0; i < line.length; i++) {
    const c: string = line.charAt(i);
    if (c === '\'' && !inD) {
      inS = !inS;
    } else if (c === '"' && !inS) {
      inD = !inD;
    } else if (c === ':' && !inS && !inD) {
      return i;
    }
  }
  return -1;
}

/** 行 → 键名（先剥行尾注释、再剥引号）；不是「key:」行返回空串 */
function lineKey(line: string): string {
  const body: string = stripComment(line);
  const colon: number = keyColonAt(body);
  if (colon <= 0) {
    return '';
  }
  return unquote(body.substring(0, colon));
}

/** 行 → 值（剥注释、剥两端引号）；没有值返回空串 */
function lineValue(line: string): string {
  const body: string = stripComment(line);
  const colon: number = keyColonAt(body);
  if (colon <= 0) {
    return '';
  }
  return unquote(body.substring(colon + 1));
}

function spaces(n: number): string {
  let out: string = '';
  for (let i = 0; i < n; i++) {
    out += ' ';
  }
  return out;
}

/** 目标方案段在文件里的位置 */
interface MergeBlock {
  /** 段头行号；-1 = 顶层单方案文件（整个文件就是方案） */
  start: number;
  /** 段结束行号（不含） */
  end: number;
  /** 段头缩进 */
  startIndent: number;
  /** 子键缩进（段里还没有子键时 = 段头缩进 + 2） */
  childIndent: number;
  /** true = 顶层单方案文件，子键缩进 0 */
  top: boolean;
}

/** 段头之后的区间：遇到第一个缩进 <= 段头 的实内容行就结束（空行/注释行不算结束） */
function blockAfter(lines: string[], start: number, startIndent: number): MergeBlock {
  let end: number = lines.length;
  for (let j = start + 1; j < lines.length; j++) {
    const body: string = stripComment(lines[j]);
    if (body.trim().length === 0) {
      continue;
    }
    if (indentWidth(body) <= startIndent) {
      end = j;
      break;
    }
  }
  let childIndent: number = startIndent + 2;
  for (let j = start + 1; j < end; j++) {
    const body: string = stripComment(lines[j]);
    if (body.trim().length === 0) {
      continue;
    }
    childIndent = indentWidth(body);
    break;
  }
  return { start, end, startIndent, childIndent, top: false } as MergeBlock;
}

/**
 * 找「目标方案」的字段块：优先 preset_color_schemes/<id>（也认 patch/ 前缀、schemes/、skins/），
 * 支持 `"preset_color_schemes/x":` 一行式与 `preset_color_schemes:` + `x:` 两段式两种写法。
 */
function findSchemeBlock(lines: string[], id: string): MergeBlock | null {
  const stack: string[] = [];
  const indents: number[] = [];
  for (let i = 0; i < lines.length; i++) {
    const body: string = stripComment(lines[i]);
    if (body.trim().length === 0) {
      continue;
    }
    const ind: number = indentWidth(body);
    while (indents.length > 0 && ind <= indents[indents.length - 1]) {
      indents.pop();
      stack.pop();
    }
    const colon: number = keyColonAt(body);
    if (colon <= 0) {
      continue;
    }
    const key: string = unquote(body.substring(0, colon));
    const value: string = unquote(body.substring(colon + 1));
    let path: string = stack.length > 0 ? `${stack.join('/')}/${key}` : key;
    if (path.startsWith('patch/')) {
      path = path.substring(6);
    }
    if (value.length === 0) {
      for (const p of SCHEME_PREFIXES) {
        if (path === `${p}${id}`) {
          return blockAfter(lines, i, ind);
        }
      }
      stack.push(key);
      indents.push(ind);
    }
  }
  return null;
}

/** 兜底：单方案文件（顶层直接是 back_color/text_color/...） */
function findTopLevelBlock(lines: string[]): MergeBlock | null {
  let hits: number = 0;
  for (const line of lines) {
    const body: string = stripComment(line);
    if (body.trim().length === 0 || indentWidth(body) !== 0) {
      continue;
    }
    const k: string = lineKey(line);
    if (k.length > 0 && MERGE_KEYS.indexOf(k) >= 0) {
      hits++;
    }
  }
  // 至少两个已知方案字段才敢认：避免把只有 patch:/style/ 的补丁文件当成方案覆盖
  if (hits < 2) {
    return null;
  }
  return { start: -1, end: lines.length, startIndent: 0, childIndent: 0, top: true } as MergeBlock;
}

/** 新值的中性写法（颜色是内部 #RRGGBB；空串 = 这个键本次不写） */
function mergeValueOf(s: Skin, key: string): string {
  switch (key) {
    case 'name':
      return s.label;
    case 'back_color':
      return s.back;
    case 'text_color':
      return s.text;
    case 'hilited_candidate_text_color':
      return s.accent;
    case 'hilited_candidate_back_color':
      return s.hilite;
    case 'comment_text_color':
      return s.commentColor;
    case 'label_color':
      return s.labelColor;
    case 'border_color':
      return s.divider;
    case 'corner_radius':
      return `${Math.round(s.radius)}`;
    case 'border_width':
      // undefined = 这套皮肤没写过外框宽度：不新增、也不删原有的行
      return s.borderWidth === undefined ? '' : `${Math.round(s.borderWidth)}`;
    case 'font_point':
      return `${Math.round(s.fontPoint)}`;
    case 'horizontal':
      return s.horizontal ? 'true' : 'false';
    default:
      return '';
  }
}

/** YAML 标量要不要加引号（只处理会破解析的那几种） */
function yamlNeedsQuote(v: string): boolean {
  if (v.length === 0) {
    return true;
  }
  if (v !== v.trim()) {
    return true;
  }
  return /[:#\[\]{}&*!|>%@`]/.test(v) || v.charAt(0) === '"' || v.charAt(0) === '\'';
}

/** 写进引号里的值：单引号按 YAML 规则翻倍，双引号转义反斜杠与引号 */
function escapeForQuote(v: string, q: string): string {
  if (q === '\'') {
    return v.replace(/'/g, '\'\'');
  }
  return v.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
}

/** 按目标键的写法产出最终值字符串（颜色：跟原值风格；name：必要时加引号） */
function formatMergeValue(key: string, neutral: string, origRaw: string, hex0x: boolean): string {
  if (MERGE_COLOR_KEYS.indexOf(key) < 0) {
    if (key === 'name' && yamlNeedsQuote(neutral)) {
      return `"${escapeForQuote(neutral, '"')}"`;
    }
    return neutral;
  }
  const orig: string = unquote(origRaw).trim();
  let use0x: boolean = hex0x;
  if (orig.startsWith('0x') || orig.startsWith('0X')) {
    use0x = true;
  } else if (orig.startsWith('#')) {
    use0x = false;
  }
  if (!use0x) {
    return normalizeColor(neutral);
  }
  // 0xAABBGGRR 风格：原值带 alpha（8 位）就继续带，skin 自己带 alpha 时用 skin 的
  const hx: string = toHex0x(neutral);
  let alpha: string = '';
  const norm: string = normalizeColor(neutral);
  if (norm.length === 9) {
    alpha = norm.substring(1, 3);
  } else if (/^0[xX][0-9a-fA-F]{8}$/.test(orig)) {
    alpha = orig.substring(2, 4).toUpperCase();
  }
  return alpha.length === 2 ? `0x${alpha}${hx.substring(2)}` : hx;
}

/** 只替换一行里的值：保留缩进、原引号风格、冒号后的空格、行尾注释 */
function rewriteLineValue(line: string, newValue: string): string {
  const bodyLen: number = stripComment(line).length;
  const body: string = line.substring(0, bodyLen);
  const comment: string = line.substring(bodyLen);
  const colon: number = keyColonAt(body);
  if (colon <= 0) {
    return line;
  }
  const prefix: string = body.substring(0, colon + 1);
  const rest: string = body.substring(colon + 1);
  let lead: string = '';
  let k: number = 0;
  while (k < rest.length && (rest.charAt(k) === ' ' || rest.charAt(k) === '\t')) {
    lead += rest.charAt(k);
    k += 1;
  }
  let val: string = rest.substring(k);
  let trail: string = '';
  while (val.length > 0) {
    const c: string = val.charAt(val.length - 1);
    if (c !== ' ' && c !== '\t') {
      break;
    }
    trail = c + trail;
    val = val.substring(0, val.length - 1);
  }
  let q: string = '';
  if (val.length >= 2) {
    const a: string = val.charAt(0);
    if ((a === '"' || a === '\'') && val.charAt(val.length - 1) === a) {
      q = a;
    }
  }
  let outVal: string = newValue;
  if (q.length > 0) {
    outVal = `${q}${escapeForQuote(newValue, q)}${q}`;
  } else if (yamlNeedsQuote(newValue)) {
    outVal = `"${escapeForQuote(newValue, '"')}"`;
  }
  // 行尾注释和值之间必须有空白，否则 `1# c` 不是注释而是标量的一部分
  const gap: string = trail.length > 0 || comment.trim().length === 0 ? trail : ' ';
  return `${prefix}${lead}${outVal}${gap}${comment}`;
}

/** 段里颜色写成 0x 还是 #（平手按 Weasel 惯例写 0x；追加新键时用它定风格） */
function blockUsesHex0x(lines: string[], b: MergeBlock): boolean {
  let hex: number = 0;
  let hash: number = 0;
  for (let j = b.top ? 0 : b.start + 1; j < b.end; j++) {
    if (MERGE_COLOR_KEYS.indexOf(lineKey(lines[j])) < 0) {
      continue;
    }
    const v: string = unquote(lineValue(lines[j]));
    if (v.startsWith('0x') || v.startsWith('0X')) {
      hex += 1;
    } else if (v.startsWith('#')) {
      hash += 1;
    }
  }
  return hex >= hash;
}

/** 追加新键的位置：段里最后一个实内容行之后（后面的空行/注释留给下一个段） */
function blockInsertIndex(lines: string[], b: MergeBlock): number {
  let last: number = b.top ? -1 : b.start;
  for (let j = b.top ? 0 : b.start + 1; j < b.end; j++) {
    if (stripComment(lines[j]).trim().length > 0) {
      last = j;
    }
  }
  return last + 1;
}

/**
 * 纯文本级合并：以 existingText 为底，只改目标方案段里 MERGE_KEYS 的值。
 * 找不到目标方案段时返回空串（调用方回退 serializeSkin 骨架写）。
 *
 * 不依赖任何 ArkTS 类型/文件 IO，只用字符串 —— tests/skin-merge.test.mjs 里有同算法的 JS 对照。
 */
export function mergeSkinYaml(existingText: string, s: Skin): string {
  const nl: string = existingText.indexOf('\r\n') >= 0 ? '\r\n' : '\n';
  const rawLines: string[] = existingText.split('\n');
  const lines: string[] = [];
  for (const r of rawLines) {
    lines.push(r.endsWith('\r') ? r.substring(0, r.length - 1) : r);
  }
  while (lines.length > 0 && lines[lines.length - 1].trim().length === 0) {
    lines.pop();
  }
  if (lines.length === 0) {
    return '';
  }
  let block: MergeBlock | null = findSchemeBlock(lines, s.id);
  if (block === null) {
    block = findTopLevelBlock(lines);
  }
  if (block === null) {
    return '';
  }
  const hex0x: boolean = blockUsesHex0x(lines, block);
  const out: string[] = [];
  for (const line of lines) {
    out.push(line);
  }
  const append: string[] = [];
  const from: number = block.top ? 0 : block.start + 1;
  for (const key of MERGE_KEYS) {
    const neutral: string = mergeValueOf(s, key);
    if (neutral.length === 0) {
      continue;
    }
    let found: boolean = false;
    for (let j = from; j < block.end; j++) {
      const body: string = stripComment(lines[j]);
      if (body.trim().length === 0) {
        continue;
      }
      const ind: number = indentWidth(body);
      if (block.top ? ind !== 0 : ind <= block.startIndent) {
        continue;
      }
      if (lineKey(lines[j]) !== key) {
        continue;
      }
      const written: string = formatMergeValue(key, neutral, lineValue(lines[j]), hex0x);
      out[j] = rewriteLineValue(lines[j], written);
      found = true;
    }
    if (!found) {
      const pad: string = spaces(block.childIndent);
      append.push(`${pad}${key}: ${formatMergeValue(key, neutral, '', hex0x)}`);
    }
  }
  if (append.length > 0) {
    const at: number = blockInsertIndex(lines, block);
    const merged: string[] = [];
    for (let i = 0; i < out.length; i++) {
      if (i === at) {
        for (const a of append) {
          merged.push(a);
        }
      }
      merged.push(out[i]);
    }
    if (at >= out.length) {
      for (const a of append) {
        merged.push(a);
      }
    }
    return merged.join(nl) + nl;
  }
  return out.join(nl) + nl;
}

/**
 * 复制皮肤时的「整段搬运」：以源皮肤自己的文件文本为底，只换方案 id 与 name，
 * 其余行（不认识的键 author / style/* / hilited_mark_color、注释、颜色写法）逐字保留。
 *
 * 2026-12-16 用户要求：「不生效的不要给我删掉，保留在 yaml 里面」。复制如果不走这条路，
 * 新文件走 serializeSkin 骨架 = 用户从 Weasel 拷来的 40+ 键在副本里全丢。
 *
 * @returns '' = 源文本里定位不到该方案段（调用方退回 saveCustomSkin 的骨架路径）
 */
export function carrySchemeText(existingText: string, fromId: string, toId: string, label: string): string {
  const nl: string = existingText.indexOf('\r\n') >= 0 ? '\r\n' : '\n';
  const lines: string[] = [];
  for (const r of existingText.split('\n')) {
    lines.push(r.endsWith('\r') ? r.substring(0, r.length - 1) : r);
  }
  const from: MergeBlock | null = findSchemeBlock(lines, fromId);
  if (from === null) {
    return '';
  }
  const hex0x: boolean = blockUsesHex0x(lines, from);
  const children: string[] = [];
  let hasName: boolean = false;
  for (let i = from.start + 1; i < from.end; i++) {
    const body: string = stripComment(lines[i]);
    if (body.trim().length === 0) {
      continue;
    }
    const ind: number = indentWidth(body);
    if (ind <= from.startIndent) {
      continue;
    }
    if (lineKey(lines[i]) === 'name') {
      children.push(`    name: ${formatMergeValue('name', label, lineValue(lines[i]), hex0x)}`);
      hasName = true;
      continue;
    }
    // 子键缩进归一成 4；更深层（style/ 之类嵌套）保留相对缩进；行尾注释跟着原文保留
    children.push(`    ${spaces(Math.max(0, ind - from.childIndent))}${lines[i].substring(ind)}`);
  }
  if (children.length === 0) {
    return '';
  }
  const out: string[] = [];
  out.push(`# ${MARKER_LINE}：从 ${fromId} 复制，未支持的键原样保留`);
  out.push('patch:');
  out.push(`  "preset_color_schemes/${toId}":`);
  if (!hasName) {
    out.push(`    name: ${formatMergeValue('name', label, '', hex0x)}`);
  }
  for (const c of children) {
    out.push(c);
  }
  return out.join(nl) + nl;
}

/**
 * 「原文即真值」的纯文本层校验（2026-12-16 用户要求：编辑框内容逐字节落盘）。
 *
 * 只判断「能不能被我们解析出至少一个配色方案」，**不** trim、不改行尾、不重写任何字节。
 * 文本里的 scheme id 与文件名 id 不一致是合法的（用户贴的是小狼毫原文），由 rawSkinIdentitySkin 处理。
 *
 * @returns '' = 可以写；否则是给设置页直接显示的原因
 */
export function skinRawValidate(text: string): string {
  if (text.length === 0) {
    return '内容为空';
  }
  const parsed: SkinParseResult = parseSkinText(text, true);
  if (parsed.error.length > 0) {
    return parsed.error;
  }
  if (parsed.skins.length === 0) {
    return '没有解析到配色方案：需要在 patch: 下有 preset_color_schemes/<方案名>: 段（或顶层 back_color 等字段）';
  }
  return '';
}

/**
 * 原文的身份归一：解析结果的 id 一律改成**文件名 id**，文本一个字节都不动。
 * 用户把小狼毫原文（scheme id 是 weasel_apathy 之类）贴进编辑框时就是这种不一致，属正常情况。
 *
 * @returns null = 文本解析不出方案
 */
export function rawSkinIdentitySkin(text: string, fileId: string): Skin | null {
  const parsed: SkinParseResult = parseSkinText(text, true);
  if (parsed.error.length > 0 || parsed.skins.length === 0) {
    return null;
  }
  const out: Skin = cloneSkin(parsed.skins[0]);
  const cleanId: string = safeId(fileId);
  if (cleanId.length > 0) {
    out.id = cleanId;
  }
  return out;
}

/**
 * 逐字节保留的「换身份」：只改两处 —— 方案 key 行里的 id 路径、`name:` 的值。
 * 注释、未知键、键顺序、缩进、行尾（LF/CRLF 混排）全部原样不动（复制 / 重命名共用）。
 *
 * @returns '' = 文本里定位不到该方案段
 */
export function reidentifySchemeText(text: string, fromId: string, toId: string, label: string): string {
  const parts: string[] = text.match(/[^\n]*\n|[^\n]+$/g) ?? [];
  if (parts.length === 0) {
    return '';
  }
  const bare: string[] = [];
  for (const p of parts) {
    if (p.endsWith('\r\n')) {
      bare.push(p.substring(0, p.length - 2));
    } else if (p.endsWith('\n')) {
      bare.push(p.substring(0, p.length - 1));
    } else {
      bare.push(p);
    }
  }
  const block: MergeBlock | null = findSchemeBlock(bare, fromId);
  if (block === null) {
    return '';
  }
  const out: string[] = [];
  for (let i = 0; i < parts.length; i++) {
    let line: string = bare[i];
    if (i === block.start) {
      line = replaceIdToken(line, fromId, toId);
    } else if (i > block.start && i < block.end && lineKey(line) === 'name') {
      if (nameValueOf(line) !== label) {
        line = replaceNameScalar(line, label);
      }
    }
    out.push(line + parts[i].substring(bare[i].length));
  }
  return out.join('');
}

/** 只替换 key 行里的 id token（带边界匹配，避免 u_a 命中 u_ab） */
function replaceIdToken(line: string, fromId: string, toId: string): string {
  let at: number = -1;
  let idx: number = line.indexOf(fromId);
  while (idx >= 0) {
    const before: string = idx > 0 ? line.charAt(idx - 1) : '';
    const after: string = line.charAt(idx + fromId.length);
    const okBefore: boolean = before === '' || before === '/' || before === '"' || before === '\'' || before === ' ';
    const okAfter: boolean = after === '' || after === '"' || after === '\'' || after === ':' || after === ' ';
    if (okBefore && okAfter) {
      at = idx;
      break;
    }
    idx = line.indexOf(fromId, idx + 1);
  }
  if (at < 0) {
    return line;
  }
  return line.substring(0, at) + toId + line.substring(at + fromId.length);
}

/** 读 `name:` 行当前的值（引号/行尾注释都不算进去）；自映射时用它判断「其实没变」 */
function nameValueOf(line: string): string {
  const colon: number = line.indexOf(':');
  if (colon < 0) {
    return '';
  }
  const v: string = line.substring(colon + 1).trim();
  if (v.length === 0) {
    return '';
  }
  const q: string = v.charAt(0);
  if (q === '"' || q === '\'') {
    const end: number = v.indexOf(q, 1);
    if (end > 0) {
      return v.substring(1, end);
    }
  }
  const hash: number = v.indexOf(' #');
  return unquote(hash >= 0 ? v.substring(0, hash).trim() : v);
}

/** 只替换 `name:` 的值，保留原引号风格与行尾注释 */
function replaceNameScalar(line: string, value: string): string {
  const colon: number = line.indexOf(':');
  if (colon < 0) {
    return line;
  }
  const head: string = line.substring(0, colon + 1);
  const rest: string = line.substring(colon + 1);
  const trimmed: string = rest.trim();
  const quoted: boolean = trimmed.length > 0 && (trimmed.charAt(0) === '"' || trimmed.charAt(0) === '\'');
  const q: string = quoted ? trimmed.charAt(0) : '';
  let tail: string = '';
  if (!quoted) {
    const hash: number = trimmed.indexOf(' #');
    if (hash >= 0) {
      tail = trimmed.substring(hash);
    }
  }
  return `${head} ${q}${value}${q}${tail}`;
}

/** 原子替换写：先写 `<path>.tmp-<ts>` 再 rename；失败清理临时文件、目标文件保持原状 */
function writeSkinFileAtomic(path: string, text: string): string {
  const tmp: string = `${path}.tmp-${Date.now()}`;
  try {
    const file = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, text);
    fs.fsyncSync(file.fd);
    fs.closeSync(file);
    try {
      fs.renameSync(tmp, path);
    } catch (e) {
      // 某些实现 rename 不覆盖已存在目标：退一步先删目标再 rename
      if (fs.accessSync(path)) {
        fs.unlinkSync(path);
      }
      fs.renameSync(tmp, path);
    }
  } catch (e) {
    try {
      if (fs.accessSync(tmp)) {
        fs.unlinkSync(tmp);
      }
    } catch (e2) {
      // 临时文件清不掉也不影响目标文件：它从未被写过
    }
    return `写入皮肤文件失败：${(e as BusinessError).message}`;
  }
  return '';
}

/** 读某个自定义皮肤自己的文件原文（没有 = ''） */
function readOwnSkinText(context: common.Context, id: string): string {
  const path: string = `${skinDir(context)}/${safeId(id)}.yaml`;
  try {
    if (fs.accessSync(path)) {
      return fs.readTextSync(path);
    }
  } catch (e) {
    return '';
  }
  return '';
}

/**
 * **原样写入口**（ui 设置了「保存并应用」直接调这个）：
 * 逐字节写入编辑框里的 `text`（不 trim、不改行尾、不重排、不增删注释、不重写引号），
 * 只做解析校验；落盘 `<userDir>/skin/<id>.yaml`，原子替换，失败回滚且不留半截。
 *
 * 文本里的 scheme id 与文件名 id 不一致时**不改文本**，只让解析结果的 identity 跟随文件名。
 *
 * @returns '' = 成功；非空 = 给设置页直接显示的失败原因
 */
export function writeSkinRaw(context: common.Context, id: string, text: string): string {
  // 兜底归一：即使调用方传了内置 id（harmony_ink_light / weasel_apathy …），也绝不能写出
  // 没有 u_ 前缀的影子文件（否则以后加载会跟内置方案重名冲突）
  const cleanId: string = writableSkinId(id);
  if (cleanId.length === 0) {
    return '缺少皮肤 id';
  }
  const bad: string = skinRawValidate(text);
  if (bad.length > 0) {
    return bad;
  }
  const dir: string = skinDir(context);
  ensureDir(dir);
  const failed: string = writeSkinFileAtomic(`${dir}/${rawSkinFileName(cleanId)}`, text);
  if (failed.length > 0) {
    hilog.error(DOMAIN, TAG, 'write raw skin %{public}s failed: %{public}s', cleanId, failed);
    return failed;
  }
  if (skinFileIds.indexOf(cleanId) < 0) {
    skinFileIds.push(cleanId);
  }
  const identity: Skin | null = rawSkinIdentitySkin(text, cleanId);
  if (identity !== null) {
    let found: boolean = false;
    for (const s of customSkins) {
      if (s.id === cleanId) {
        s.label = identity.label;
        found = true;
      }
    }
    if (!found) {
      customSkins.push(identity);
    }
  }
  hilog.info(DOMAIN, TAG, 'wrote raw skin %{public}s verbatim (%{public}d bytes)', cleanId, text.length);
  return '';
}

/**
 * 写皮肤文件（合并写）：目标文件已存在 → 以 existingText 为底做文本级合并，
 * 未知键/注释/其它方案段原样保留；不存在（existingText 为空）→ 用 serializeSkin 骨架新建。
 *
 * @returns true = 已落盘
 */
export function writeSkinMerged(path: string, skin: Skin, existingText: string): boolean {
  let text: string = '';
  if (existingText.trim().length > 0) {
    text = mergeSkinYaml(existingText, skin);
    if (text.length === 0) {
      hilog.warn(DOMAIN, TAG,
        'merge skin %{public}s: 文件里没有可定位的方案段，退回骨架写（该文件里的未知字段会丢）', path);
      text = serializeSkin(skin);
    }
  } else {
    text = serializeSkin(skin);
  }
  try {
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, text);
    fs.fsyncSync(file.fd);
    fs.closeSync(file);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'write skin %{public}s failed: %{public}s', path, (e as BusinessError).message);
    return false;
  }
  return true;
}

/**
 * 取某个皮肤的可编辑文本：自定义皮肤有自己的文件时**返回文件原文**（编辑框 = 唯一真值，
 * 打开编辑器不改写用户的注释/键顺序）；没有文件的（内置方案）才按内部模型序列化。
 */
export function skinText(context: common.Context, id: string): string {
  const own: string = readOwnSkinText(context, id);
  return own.length > 0 ? own : serializeSkin(skinById(id));
}

export interface SkinTextResult {
  /** 保存成功后的皮肤 id；失败时为空串 */
  id: string;
  /** 失败原因，成功时为空串 */
  error: string;
}

/**
 * 保存用户贴进来的 YAML/JSON 文本 —— **原文逐字节落盘**（2026-12-16 用户要求）。
 *
 * 以前这里是「解析 → 用内部颜色模型重新序列化」，用户的注释、键顺序、未识别的键全被洗掉；
 * 现在文本就是唯一真值：只校验能解析出方案，然后 writeSkinRaw 原样写。
 *
 * - editingId 是当前正在编辑的自定义皮肤时沿用它的 id（同一个皮肤改两次不会变两个）；
 * - 否则按文本里的第一个方案 id 新建（补 u_ 前缀）；
 * - 文本里的 id 与最终文件名 id 不一致时不改文本（小狼毫原文贴进来就是这种）。
 */
export function saveSkinText(context: common.Context, text: string, editingId: string): SkinTextResult {
  const bad: string = skinRawValidate(text);
  if (bad.length > 0) {
    return { id: '', error: bad };
  }
  const parsed: SkinParseResult = parseSkinText(text, true);
  const editing: Skin = skinById(editingId);
  let id: string = '';
  if (editing.custom && editing.id.length > 0) {
    id = safeId(editing.id);
  } else {
    const want: string = parsed.skins.length > 0 && parsed.skins[0].id.length > 0 ? parsed.skins[0].id : 'custom';
    const base: string = safeId(want);
    id = base.startsWith('u_') ? base : `u_${base}`;
  }
  const failed: string = writeSkinRaw(context, id, text);
  if (failed.length > 0) {
    return { id: '', error: failed };
  }
  return { id, error: '' };
}

/** 只保留 id 合法字符；全非法/空串返回 ''（调用方自己决定怎么兜底） */
function safeIdOrEmpty(id: string): string {
  let out: string = '';
  for (let i = 0; i < id.length; i++) {
    const ch: string = id.charAt(i);
    if (/[A-Za-z0-9_-]/.test(ch)) {
      out += ch;
    }
  }
  return out;
}

function safeId(id: string): string {
  const out: string = safeIdOrEmpty(id);
  return out.length > 0 ? out : 'skin';
}

/**
 * 是否「内置/随包」方案 id（内置 4 套 + rawfile/skin/weasel.json 里的方案）。
 * 用来区分「用户自定义皮肤」和「内置皮肤」——前者原样当 id，后者必须加 u_ 前缀才允许落盘。
 */
export function isBuiltinSkinId(id: string): boolean {
  const clean: string = safeIdOrEmpty(id);
  if (clean.length === 0) {
    return false;
  }
  for (const s of BUILTIN) {
    if (s.id === clean) {
      return true;
    }
  }
  for (const bid of builtinSkinIds) {
    if (bid === clean) {
      return true;
    }
  }
  for (const s of bundledSkins) {
    if (s.id === clean) {
      return true;
    }
  }
  return false;
}

/** 随包方案加载完后注册 id 快照（loadBundledSkins 调用；测试也用它模拟随包方案） */
export function registerBuiltinSkinIds(ids: string[]): void {
  builtinSkinIds = ids.slice();
}

/**
 * **可写 id 归一**（ui 保存前调它）：
 * - 自定义皮肤（`u_` 前缀，或皮肤目录里已有同名文件）→ 原样返回；
 * - 内置/随包皮肤（`light`、`harmony_ink_light`、`weasel_apathy` …）→ `u_` + id。
 *
 * 幂等：`u_` 开头的 id 永远不会被叠成 `u__u_xx`。
 * 空/非法 id 返回 ''。
 */
export function writableSkinId(id: string): string {
  const clean: string = safeIdOrEmpty(id);
  if (clean.length === 0) {
    return '';
  }
  if (clean.startsWith('u_')) {
    return clean;
  }
  if (isBuiltinSkinId(clean)) {
    return `u_${clean}`;
  }
  for (const f of skinFileIds) {
    if (f === clean) {
      return clean;
    }
  }
  return clean;
}

/** 原样写盘的最终文件名（`u_<id>.yaml` 归一后的结果；测试直接断言它） */
export function rawSkinFileName(id: string): string {
  const clean: string = writableSkinId(id);
  return clean.length === 0 ? '' : `${clean}.yaml`;
}

/**
 * 历史影子文件判定：皮肤目录里**没有 `u_` 前缀**、且文本里的方案 id 命中内置/随包方案 → 加载时忽略。
 * （旧 bug 允许把内置皮肤原文存成 `harmony_ink_light.yaml`，不忽略就会跟内置方案重名打架。）
 */
export function isShadowSkinFile(fileName: string, schemeIds: string[]): boolean {
  const base: string = safeIdOrEmpty(fileName.replace(/\.(yaml|yml|json)$/i, ''));
  if (base.length === 0 || base.startsWith('u_')) {
    return false;
  }
  for (const id of schemeIds) {
    if (isBuiltinSkinId(id)) {
      return true;
    }
  }
  return false;
}

/**
 * 写一个方案到 custom 目录，返回最终 id（与内置 id 冲突时加 u_ 前缀）。
 *
 * 目标文件已经存在时走**合并写**（writeSkinMerged）：用户从 Weasel 拷来的文件里
 * 我们不认识的键（shadow_color / hilited_* / author / style/* …）、注释、别的方案段
 * 全部原样保留，只更新目标方案段里我们管得着的键。文件不存在时仍用 serializeSkin 骨架新建。
 */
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
  let existing: string = '';
  try {
    if (fs.accessSync(path)) {
      existing = fs.readTextSync(path);
    }
  } catch (e) {
    existing = '';
  }
  if (!writeSkinMerged(path, tags, existing)) {
    hilog.error(DOMAIN, TAG, 'save custom skin failed: %{public}s', id);
    return '';
  }
  hilog.info(DOMAIN, TAG, 'saved custom skin %{public}s (%{public}s)',
    id, existing.length > 0 ? 'merged' : 'new');
  return id;
}

/** 复制一套现有皮肤为自定义（保留全部颜色，标签加「副本」；源皮肤有自己的文件时整段搬运） */
export function copyAsCustom(context: common.Context, fromId: string): string {
  const src: Skin = skinById(fromId);
  const copy: Skin = cloneSkin(src);
  copy.id = `u_${safeId(src.id)}_copy`;
  copy.label = `${src.label} 副本`;
  const dir: string = skinDir(context);
  ensureDir(dir);
  // 源皮肤文件（自定义目录里每文件一个方案）→ 整段搬运，未支持键/注释原样保留
  const srcPath: string = `${dir}/${safeId(src.id)}.yaml`;
  let ownText: string = '';
  try {
    if (src.custom && fs.accessSync(srcPath)) {
      ownText = fs.readTextSync(srcPath);
    }
  } catch (e) {
    ownText = '';
  }
  if (ownText.length > 0) {
    // 逐字节搬运：只改方案 id 路径与 name 值；注释 / 未知键 / 键顺序 / 行尾全留
    const carried: string = reidentifySchemeText(ownText, src.id, copy.id, copy.label);
    if (carried.length > 0) {
      const failed: string = writeSkinFileAtomic(`${dir}/${safeId(copy.id)}.yaml`, carried);
      if (failed.length > 0) {
        hilog.error(DOMAIN, TAG, 'copy skin %{public}s failed: %{public}s', copy.id, failed);
        return '';
      }
      hilog.info(DOMAIN, TAG, 'copied skin %{public}s -> %{public}s (verbatim except id+name)', src.id, copy.id);
      return copy.id;
    }
  }
  return saveCustomSkin(context, copy);
}

/** 删除自定义皮肤：只删本应用写在 skin/ 目录下的文件；来自 weasel.custom.yaml 的方案不在此列 */
export function deleteCustomSkin(context: common.Context, id: string): boolean {
  const cur: Skin = skinById(id);
  if (!cur.custom) {
    return false;
  }
  const path: string = `${skinDir(context)}/${safeId(id)}.yaml`;
  try {
    if (!fs.accessSync(path)) {
      hilog.warn(DOMAIN, TAG, 'delete skin %{public}s: no own file', id);
      return false;
    }
    fs.unlinkSync(path);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'delete skin failed: %{public}s', (e as BusinessError).message);
    return false;
  }
  const kept: Skin[] = [];
  for (const s of customSkins) {
    if (s.id !== id) {
      kept.push(s);
    }
  }
  customSkins = kept;
  hilog.info(DOMAIN, TAG, 'deleted custom skin %{public}s', id);
  return true;
}

/**
 * 重命名自定义皮肤：只改 name，id 不变（已写进设置的 color_scheme 继续有效）。
 *
 * 走**逐字节保留**路径：读原文 → 只替换 `name:` 的值 → 原子写回；
 * 不再「重新序列化」（否则注释/未知键/键顺序会丢，2026-12-16 用户实测反馈）。
 */
export function renameCustomSkin(context: common.Context, id: string, label: string): string {
  const cur: Skin = skinById(id);
  const name: string = label.trim();
  if (!cur.custom || name.length === 0) {
    return '';
  }
  const own: string = readOwnSkinText(context, id);
  if (own.length > 0) {
    const next: string = reidentifySchemeText(own, id, id, name);
    if (next.length === 0) {
      hilog.warn(DOMAIN, TAG, 'rename skin %{public}s: 文件里定位不到方案段', id);
      return '';
    }
    const failed: string = writeSkinFileAtomic(`${skinDir(context)}/${safeId(id)}.yaml`, next);
    if (failed.length > 0) {
      hilog.error(DOMAIN, TAG, 'rename skin %{public}s failed: %{public}s', id, failed);
      return '';
    }
    for (const s of customSkins) {
      if (s.id === id) {
        s.label = name;
      }
    }
    hilog.info(DOMAIN, TAG, 'renamed skin %{public}s -> %{public}s (verbatim except name)', id, name);
    return name;
  }
  const nextSkin: Skin = cloneSkin(cur);
  nextSkin.label = name;
  const saved: string = saveCustomSkin(context, nextSkin);
  if (saved.length === 0) {
    return '';
  }
  hilog.info(DOMAIN, TAG, 'renamed skin %{public}s -> %{public}s', id, name);
  return name;
}

/** 表单保存：把编辑好的 7 个颜色 + 圆角 + 字号 + 横排写回自定义皮肤 */
export function saveSkinForm(context: common.Context, id: string, c: SkinColors): string {
  const cur: Skin = skinById(id);
  if (!cur.custom) {
    return '';
  }
  const next: Skin = cloneSkin(cur);
  next.back = normalizeColor(c.back);
  next.text = normalizeColor(c.text);
  next.accent = normalizeColor(c.accent);
  next.divider = normalizeColor(c.divider);
  next.hilite = normalizeColor(c.hilite);
  next.labelColor = normalizeColor(c.label);
  next.commentColor = normalizeColor(c.comment);
  if (next.back.length === 0 || next.text.length === 0 || next.accent.length === 0
    || next.divider.length === 0 || next.hilite.length === 0
    || next.labelColor.length === 0 || next.commentColor.length === 0) {
    return '';
  }
  next.radius = Math.max(0, Math.min(24, Math.round(c.radius)));
  next.fontPoint = Math.max(0, Math.min(32, Math.round(c.fontPoint)));
  next.horizontal = c.horizontal;
  return saveCustomSkin(context, next);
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

/** 诊断用：`fs.accessSync` 的可读结论；'err:<code>' 才是判定依据（旧代码只 catch、不说话） */
function accessProbe(dir: string): string {
  if (dir.length === 0) {
    return 'nopath';
  }
  try {
    return fs.accessSync(dir) ? 'yes' : 'no';
  } catch (e) {
    const err = e as BusinessError;
    return err !== undefined && err !== null ? `err:${err.code}` : 'err:?';
  }
}

/**
 * 读自定义皮肤目录（`<rime-user>/skin`）里的每个文件，逐个注册（样式文件 + 导入的皮肤）。
 *
 * 只读**本进程自己的根**：2026-12-16 真机证明面板（扩展进程）与 App 的 `/data/storage/el2/base/files`
 * 是同一路径字符串、两份物理沙箱（App `names=3` / 面板 `names=0`），跨根兜底不可能命中，已删除。
 *
 * 目录不存在/读不了**不再静默**：以前这里 `catch { return out }`，面板就表现为「皮肤目录贡献 0 套、
 * 但日志里连一行原因都没有」——这两行 info/warn 是以后判断「面板到底看到什么」的唯一手段。
 */
function loadSkinDir(context: common.Context): Skin[] {
  const dir: string = readSkinDir(context);
  const out: Skin[] = [];
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir);
  } catch (e) {
    const err = e as BusinessError;
    const code: string = err !== undefined && err !== null ? String(err.code) : '?';
    const msg: string = err !== undefined && err !== null ? String(err.message) : String(e);
    const acc: string = accessProbe(dir);
    // 刻意不在读路径上 ensureDir：现建空目录会把「目录不存在」伪装成「目录是空的」，
    // 那正是面板 0 套皮肤却查不出原因的歧义来源。建目录只发生在写盘前（saveCustomSkin）。
    if (acc === 'no' || acc === 'err:13900002') {
      hilog.info(DOMAIN, TAG, 'skin dir missing dir=%{public}s access=%{public}s (never created yet)', dir, acc);
    } else {
      hilog.warn(DOMAIN, TAG, 'skin dir read failed dir=%{public}s access=%{public}s err=%{public}s/%{public}s',
        dir, acc, code, msg);
    }
    return out;
  }
  hilog.info(DOMAIN, TAG, 'skin dir dir=%{public}s access=%{public}s names=%{public}d',
    dir, accessProbe(dir), names.length);
  for (const n of names) {
    const lower: string = n.toLowerCase();
    if (!(lower.endsWith('.yaml') || lower.endsWith('.yml') || lower.endsWith('.json'))) {
      continue;
    }
    // 记住目录里出现过的文件 id：历史自定义皮肤没有 u_ 前缀，writableSkinId 不能把它误判成内置
    const base: string = safeIdOrEmpty(n.replace(/\.(yaml|yml|json)$/i, ''));
    if (base.length > 0 && skinFileIds.indexOf(base) < 0) {
      skinFileIds.push(base);
    }
    try {
      const text: string = fs.readTextSync(`${dir}/${n}`);
      // 我们新写出的文件带 source 标记、颜色是 0xBBGGRR；Weasel/Squirrel 拷来的文件同样是 0xBBGGRR；
      // 旧版本我们写的是「顶层 id: + 0xRRGGBB」，按旧格式读，避免升级后红蓝互换。
      const flat: Map<string, string> = flattenYaml(text);
      const writtenByUs: boolean = text.indexOf(MARKER_LINE) >= 0;
      const legacyFormat: boolean = !writtenByUs && flat.has('id');
      // color_format: argb/rgba 的文件例外：它声明了自己的 0x 顺序，不能再按 BGR 换位
      const rgbFormat: boolean = !legacyFormat && declaresRgbColorFormat(flat);
      if (legacyFormat) {
        hilog.info(DOMAIN, TAG, 'legacy skin file %{public}s (0xRRGGBB) read as legacy', n);
      } else if (rgbFormat) {
        hilog.info(DOMAIN, TAG, 'skin file %{public}s declares rgb color_format', n);
      }
      const parsed: SkinParseResult = parseSkinText(text, true, !(legacyFormat || rgbFormat));
      if (parsed.skins.length === 0) {
        // 文件在、但一个方案都没解析出来：以前完全静默，看上去就像「目录里明明有文件，皮肤还是 0 套」
        hilog.warn(DOMAIN, TAG, 'skin file %{public}s/%{public}s schemes=0 chars=%{public}d cause=%{public}s keys=%{public}d',
          dir, n, text.length, parsed.error, flat.size);
      } else {
        hilog.info(DOMAIN, TAG, 'skin file %{public}s/%{public}s schemes=%{public}d', dir, n, parsed.skins.length);
      }
      for (const s of parsed.skins) {
        // 历史 bug 可能把内置皮肤存成 `<内置id>.yaml`（无 u_ 前缀）：不忽略就会跟内置方案同 id 打架
        if (isShadowSkinFile(n, [s.id])) {
          hilog.warn(DOMAIN, TAG,
            'ignored shadow skin file %{public}s (builtin id=%{public}s without u_ prefix)', n, s.id);
          continue;
        }
        out.push(s);
      }
    } catch (e) {
      const err = e as BusinessError;
      const code: string = err !== undefined && err !== null ? String(err.code) : '?';
      const msg: string = err !== undefined && err !== null ? String(err.message) : String(e);
      hilog.warn(DOMAIN, TAG, 'read skin file %{public}s/%{public}s failed: %{public}s/%{public}s',
        dir, n, code, msg);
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
  // 读侧（forRead=true）：只读沙箱下走共享组目录（可写时与写侧同一路径），
  // 否则面板看不见设置页写的皮肤
  const user: string = `${rimeUserDir(context, true)}`;
  const out: string[] = [];
  for (const n of CUSTOM_NAMES) {
    out.push(`${user}/${n}`);
  }
  // style.custom.yaml 是「旧版 Weasel 皮肤文件」，用户导入的也是它（导入就落在 rime-user/），
  // 所以用户目录也要认；读取优先级 = 用户目录 > 文件根目录。
  out.push(`${user}/${LEGACY_CUSTOM_NAME}`);
  for (const n of CUSTOM_NAMES) {
    out.push(`${rimeFilesRoot(context, true)}/${n}`);
  }
  out.push(`${rimeFilesRoot(context, true)}/${LEGACY_CUSTOM_NAME}`);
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
  // 圆角缺省链：style/corner_radius > style/layout/round_corner（Weasel 官方位置）> 默认 6
  const r: number = toNumber(get('style/corner_radius'));
  if (r > 0) {
    styleDefaults.radius = r;
  } else {
    const rr: number = toNumber(get('style/layout/round_corner'));
    if (rr > 0) {
      styleDefaults.radius = rr;
    }
  }
  // 外框宽度：Weasel 官方位置是 style/layout/border_width；方案内 border_width 优先（见 schemesFromFlat）
  const bw: string | undefined = get('style/layout/border_width');
  if (bw !== undefined && rawString(bw).length > 0) {
    styleDefaults.borderWidth = toNumber(bw);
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
  skinsStamp = skinFilesStamp(context);
  skinRevision++;
  hilog.info(DOMAIN, TAG, 'custom skins loaded=%{public}d skin-dir=%{public}s', customSkins.length, readSkinDir(context));
  return customSkins.length;
}
