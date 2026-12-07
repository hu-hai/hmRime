/**
 * 皮肤（BL-2）：按 weasel 的语义抽象出「背景/文字/强调/分隔/高亮/圆角」六个可调项，
 * 先用内置预设 + 本地文件记忆，后续再接完整的 *.yaml 皮肤文件与竖排候选。
 *
 * 与 weasel.yaml 字段的对应关系：
 *   back / text / accent / divider / hilite  ← color_scheme 里同名项
 *   radius                                   ← corner_radius
 *   （font_point 暂由设置里的「字号」控制，避免两处打架）
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import type { BusinessError } from '@kit.BasicServicesKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Skin';
const FILE_NAME = 'skin.txt';

export interface Skin {
  id: string;
  label: string;
  back: string;
  text: string;
  accent: string;
  divider: string;
  hilite: string;
  radius: number;
}

/** 内置预设；id 用小写短名，写进 skin.txt */
export const SKIN_PRESETS: Skin[] = [
  {
    id: 'light',
    label: '素白',
    back: '#FFFFFF',
    text: '#202124',
    accent: '#1A73E8',
    divider: '#DADCE0',
    hilite: '#E8F0FE',
    radius: 6
  },
  {
    id: 'dark',
    label: '夜墨',
    back: '#2B2B2B',
    text: '#E8EAED',
    accent: '#8AB4F8',
    divider: '#3C4043',
    hilite: '#2D3A56',
    radius: 6
  },
  {
    id: 'sepia',
    label: '宣纸',
    back: '#FAF4E4',
    text: '#3B3226',
    accent: '#8C6D3F',
    divider: '#E2D6BE',
    hilite: '#F0E3C8',
    radius: 4
  },
  {
    id: 'ink',
    label: '墨韵',
    back: '#1F2124',
    text: '#D8DEE9',
    accent: '#F0B45A',
    divider: '#33373C',
    hilite: '#3A3226',
    radius: 10
  }
];

export function skinById(id: string): Skin {
  for (const s of SKIN_PRESETS) {
    if (s.id === id) {
      return s;
    }
  }
  return SKIN_PRESETS[0];
}

export function nextSkinId(id: string): string {
  const cur: Skin = skinById(id);
  for (let i = 0; i < SKIN_PRESETS.length; i++) {
    if (SKIN_PRESETS[i].id === cur.id) {
      return SKIN_PRESETS[(i + 1) % SKIN_PRESETS.length].id;
    }
  }
  return SKIN_PRESETS[0].id;
}

function skinPath(context: common.Context): string {
  return `${context.getApplicationContext().filesDir}/${FILE_NAME}`;
}

export function loadSkinId(context: common.Context): string {
  const path: string = skinPath(context);
  try {
    if (!fs.accessSync(path)) {
      return SKIN_PRESETS[0].id;
    }
    const text: string = fs.readTextSync(path).trim();
    return text.length > 0 ? skinById(text).id : SKIN_PRESETS[0].id;
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'load skin failed: %{public}s', (e as BusinessError).message);
    return SKIN_PRESETS[0].id;
  }
}

export function saveSkinId(context: common.Context, id: string): void {
  const path: string = skinPath(context);
  try {
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.writeSync(file.fd, skinById(id).id);
    fs.fsyncSync(file.fd);
    fs.closeSync(file);
    hilog.info(DOMAIN, TAG, 'skin saved %{public}s', id);
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'save skin failed: %{public}s', (e as BusinessError).message);
  }
}