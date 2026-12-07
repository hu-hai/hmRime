/**
 * 用户设置（候选数 / 字号 / 深浅色 / 注释）。
 *
 * 存储：@ohos.data.preferences，同一 bundle 的设置页与输入法扩展共享同一个
 * preferencesDir，所以两边读写的是同一份数据。
 *
 * 生效：扩展与面板都不监听 change 事件，而是共享本模块的内存缓存 + 版本号，
 * 面板每 80ms 轮询时会比对版本号，改动即时可见。
 */
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Settings';
const STORE_NAME = 'hmrime_settings';

export const DARK_AUTO = 'auto';
export const DARK_LIGHT = 'light';
export const DARK_DARK = 'dark';

export interface RimeSettings {
  candidateLimit: number;
  fontSize: number;
  darkMode: string;
  showComment: boolean;
}

export const DEFAULT_SETTINGS: RimeSettings = {
  candidateLimit: 5,
  fontSize: 17,
  darkMode: DARK_AUTO,
  showComment: false
};

let cache: RimeSettings = {
  candidateLimit: DEFAULT_SETTINGS.candidateLimit,
  fontSize: DEFAULT_SETTINGS.fontSize,
  darkMode: DEFAULT_SETTINGS.darkMode,
  showComment: DEFAULT_SETTINGS.showComment
};
let version: number = 0;

/** 当前生效的设置（内存缓存，读不到存储时的兜底也是它） */
export function currentSettings(): RimeSettings {
  return cache;
}

/** 设置版本号：每次保存 +1，面板据此判断要不要重绘 */
export function settingsVersion(): number {
  return version;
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

/** 从存储读一次，写进缓存并返回 */
export function loadSettings(context: common.Context): RimeSettings {
  try {
    const store = preferences.getPreferencesSync(context, { name: STORE_NAME });
    cache = {
      candidateLimit: clampInt(store.getSync('candidateLimit', DEFAULT_SETTINGS.candidateLimit) as number, 3, 9,
        DEFAULT_SETTINGS.candidateLimit),
      fontSize: clampInt(store.getSync('fontSize', DEFAULT_SETTINGS.fontSize) as number, 12, 24,
        DEFAULT_SETTINGS.fontSize),
      darkMode: normalize(store.getSync('darkMode', DEFAULT_SETTINGS.darkMode) as string),
      showComment: store.getSync('showComment', DEFAULT_SETTINGS.showComment) as boolean
    };
    version++;
    hilog.info(DOMAIN, TAG, 'loaded limit=%{public}d size=%{public}d dark=%{public}s comment=%{public}s',
      cache.candidateLimit, cache.fontSize, cache.darkMode, String(cache.showComment));
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'load failed, use defaults');
  }
  return cache;
}

/** 保存并立即生效；返回是否落盘成功 */
export function saveSettings(context: common.Context, next: RimeSettings): boolean {
  const clean: RimeSettings = {
    candidateLimit: clampInt(next.candidateLimit, 3, 9, DEFAULT_SETTINGS.candidateLimit),
    fontSize: clampInt(next.fontSize, 12, 24, DEFAULT_SETTINGS.fontSize),
    darkMode: normalize(next.darkMode),
    showComment: next.showComment
  };
  cache = clean;
  version++;
  try {
    const store = preferences.getPreferencesSync(context, { name: STORE_NAME });
    store.putSync('candidateLimit', clean.candidateLimit);
    store.putSync('fontSize', clean.fontSize);
    store.putSync('darkMode', clean.darkMode);
    store.putSync('showComment', clean.showComment);
    store.flushSync();
    hilog.info(DOMAIN, TAG, 'saved limit=%{public}d size=%{public}d dark=%{public}s',
      clean.candidateLimit, clean.fontSize, clean.darkMode);
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'save failed');
    return false;
  }
}

/** 恢复默认（设置页「恢复默认」按钮） */
export function resetSettings(context: common.Context): boolean {
  return saveSettings(context, DEFAULT_SETTINGS);
}