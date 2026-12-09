/**
 * 用户设置（候选数 / 字号 / 深浅色 / 注释）。
 *
 * 存储：settings.json，放在应用共享的 filesDir 下。
 *
 * 为什么不用 preferences：鸿蒙的 preferences 是按进程缓存的，设置页（UIAbility 进程）
 * 写进去的值，输入法扩展进程（另一个进程）读不到——真机实测扩展侧一直读到默认值
 * （hilog 里反复出现 loaded limit=5，而设置页已经存了 3）。filesDir 是同一应用所有
 * 进程共享的，所以改成普通 JSON 文件 + mtime 变更检测。
 *
 * 生效：扩展每 2s 轮询一次 loadSettings()，面板每次 tick 读内存缓存 + 版本号，
 * 文件一变版本号就 +1，面板随即重绘。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { commonEventManager } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Settings';
const FILE_NAME = 'hmrime.custom.yaml';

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
  /** 输入方案 id（取 RimeEngine.SCHEMAS 里的 id：luna_pinyin / double_pinyin / double_pinyin_fuzhu） */
  schema: string;
  /** 外观皮肤 id（light / dark / sepia / ink） */
  skin: string;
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
  candidateLimit: 9,
  fontSize: 17,
  darkMode: DARK_AUTO,
  showComment: false,
  ascii: false,
  simplified: true,
  punct: true,
  learn: true,
  fuzzy: false,
  schema: 'luna_pinyin',
  skin: 'light',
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
  learn: DEFAULT_SETTINGS.learn,
  fuzzy: DEFAULT_SETTINGS.fuzzy,
  schema: DEFAULT_SETTINGS.schema,
  skin: DEFAULT_SETTINGS.skin,
  layout: DEFAULT_SETTINGS.layout,
  deploySeq: DEFAULT_SETTINGS.deploySeq
};
let version: number = 0;
/** 上次读到的文件戳（mtime*1e3 + size），用来判断要不要重新解析 */
let stamp: number = -1;
let lastText: string = '';

/** 当前生效的设置（内存缓存，读不到存储时的兜底也是它） */
export function currentSettings(): RimeSettings {
  return cache;
}

/** 设置版本号：文件每变一次 +1，面板据此判断要不要重绘 */
export function settingsVersion(): number {
  return version;
}

function appLevelFilesDir(context: common.Context): string {
  // 应用级目录（/data/storage/el2/base/files）：同应用的所有进程映射到同一个物理目录，
  // 扩展与设置窗口共用这一份，用户不先打开设置窗口也能读到已保存的设置。
  try {
    const app: common.ApplicationContext = context.getApplicationContext();
    if (app !== undefined && app !== null && app.filesDir !== undefined && app.filesDir.length > 0) {
      return app.filesDir;
    }
  } catch (e) {
    // 拿不到应用级上下文时退回模块级
  }
  return context.filesDir;
}

function settingsPath(context: common.Context): string {
  return appLevelFilesDir(context) + '/' + FILE_NAME;
}

/** 旧版本写在模块级 filesDir 里的那份，主文件读不到时兜底 */
function legacySettingsPath(context: common.Context): string {
  return context.filesDir + '/' + FILE_NAME;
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

/**
 * 解析 hmrime.custom.yaml。
 *
 * 格式固定成 rime 的 patch 风格（扁平键 + 缩进两级），只支持本项目用到的子集，
 * 目的是让「设置窗口」和「配置文件」是同一份真相：用户手改这个文件，
 * 下次打开设置窗口 / 下次重新部署都按文件走。
 *
 * 例：
 *   patch:
 *     menu/page_size: 7
 *     style/hmrime_font_point: 17
 *     style/hmrime_dark_mode: auto
 *     style/hmrime_layout: vertical
 *     style/color_scheme: mochi
 *     hmrime/simplified: true
 *     hmrime/punct: true
 *     hmrime/ascii: false
 *     hmrime/fuzzy: false
 *     hmrime/schema: luna_pinyin
 *     hmrime/deploy_seq: 0
 */
function parse(text: string): RimeSettings {
  const out: RimeSettings = {
    candidateLimit: DEFAULT_SETTINGS.candidateLimit,
    fontSize: DEFAULT_SETTINGS.fontSize,
    darkMode: DEFAULT_SETTINGS.darkMode,
    showComment: DEFAULT_SETTINGS.showComment,
    ascii: DEFAULT_SETTINGS.ascii,
    simplified: DEFAULT_SETTINGS.simplified,
    punct: DEFAULT_SETTINGS.punct,
    learn: DEFAULT_SETTINGS.learn,
    fuzzy: DEFAULT_SETTINGS.fuzzy,
    schema: DEFAULT_SETTINGS.schema,
    skin: DEFAULT_SETTINGS.skin,
    layout: DEFAULT_SETTINGS.layout
  };
  const lines: string[] = text.split('\n');
  for (const raw of lines) {
    const line: string = raw.replace('\r', '').trim();
    if (line.length === 0 || line.startsWith('#') || line === 'patch:') {
      continue;
    }
    const colon: number = line.indexOf(':');
    if (colon < 0) {
      continue;
    }
    const key: string = line.substring(0, colon).trim();
    const value: string = line.substring(colon + 1).trim();
    if (key === 'menu/page_size') {
      out.candidateLimit = clampInt(Number(value), 3, 9, DEFAULT_SETTINGS.candidateLimit);
    } else if (key === 'style/hmrime_font_point') {
      out.fontSize = clampInt(Number(value), 12, 24, DEFAULT_SETTINGS.fontSize);
    } else if (key === 'style/hmrime_dark_mode') {
      out.darkMode = normalize(value);
    } else if (key === 'style/hmrime_layout') {
      out.layout = value === LAYOUT_VERTICAL ? LAYOUT_VERTICAL : LAYOUT_HORIZONTAL;
    } else if (key === 'style/color_scheme') {
      if (value.length > 0) {
        out.skin = value;
      }
    } else if (key === 'hmrime/simplified') {
      out.simplified = value === 'true';
    } else if (key === 'hmrime/punct') {
      out.punct = value === 'true';
    } else if (key === 'hmrime/ascii') {
      out.ascii = value === 'true';
    } else if (key === 'hmrime/comment') {
      out.showComment = value === 'true';
    } else if (key === 'hmrime/learn') {
      out.learn = value === 'true';
    } else if (key === 'hmrime/fuzzy') {
      out.fuzzy = value === 'true';
    } else if (key === 'hmrime/schema') {
      if (value.length > 0) {
        out.schema = value;
      }
    } else if (key === 'hmrime/deploy_seq') {
      out.deploySeq = Number(value) || 0;
    } else if (key === 'hmrime/reset_seq') {
      out.resetSeq = Number(value) || 0;
    } else if (key === 'hmrime/clear_seq') {
      out.clearSeq = Number(value) || 0;
    }
  }
  return out;
}

/** 从共享文件读一次（文件没变就直接用缓存），写进缓存并返回 */
export function loadSettings(context: common.Context): RimeSettings {
  const path: string = settingsPath(context);
  let text: string = '';
  try {
    text = fs.readTextSync(path);
  } catch (e) {
    // 主路径（应用级目录）还没有：先试旧版本写在模块级目录里的那份
    try {
      text = fs.readTextSync(legacySettingsPath(context));
      hilog.info(DOMAIN, TAG, 'settings from legacy path');
      // 迁移：主路径（应用级目录）还没有时，把旧位置这份搬到主路径去。
      // 应用级目录是「整个应用」共享的，扩展进程也只认这一个位置。
      try {
        cache = parse(text);
        saveSettings(context, cache);
      } catch (e3) {
        hilog.warn(DOMAIN, TAG, 'migrate settings failed');
      }
    } catch (e2) {
      // 两份都没有：落一份默认值，避免每个进程反复 stat 不存在的路径（原生层会刷错误日志）
      hilog.info(DOMAIN, TAG, 'settings missing, write default: %{public}s', path);
      saveSettings(context, cache);
      return cache;
    }
  }
  // 用「文件内容」而不是 mtime/size 判断变化：文件只有百来字节，
  // 而 mtime 只到秒、size 又常常相同，连续改动会被判成“没变”而读到旧缓存。
  if (text === lastText) {
    return cache;
  }
  try {
    lastText = text;
    cache = parse(text);
    stamp = fileStamp(path);
    version++;
    hilog.info(DOMAIN, TAG, 'loaded limit=%{public}d size=%{public}d dark=%{public}s comment=%{public}s',
      cache.candidateLimit, cache.fontSize, cache.darkMode, String(cache.showComment));
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'read failed: %{public}s', String(e));
  }
  return cache;
}

/** 保存到共享文件并广播事件（设置窗口用）；返回是否落盘成功 */
export function saveSettings(context: common.Context, next: RimeSettings): boolean {
  return writeSettings(context, next, true);
}

/** 只落盘、不广播（扩展收到事件后持久化用，避免「存盘→广播→再收到」的自我循环） */
export function persistSettings(context: common.Context, next: RimeSettings): boolean {
  return writeSettings(context, next, false);
}

/** 双写：另一个进程可能还是旧版本、只读模块级目录，保持两份一致，避免读到旧值 */
function writeLegacyCopy(context: common.Context, yaml: string): void {
  const legacy: string = legacySettingsPath(context);
  try {
    if (legacy === settingsPath(context)) {
      return;
    }
    const f = fs.openSync(legacy, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, yaml);
      fs.fsyncSync(f.fd);
    } finally {
      fs.closeSync(f);
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'legacy copy failed: %{public}s', String(e));
  }
}

function writeSettings(context: common.Context, next: RimeSettings, broadcast: boolean): boolean {
  const clean: RimeSettings = {
    candidateLimit: clampInt(next.candidateLimit, 3, 9, DEFAULT_SETTINGS.candidateLimit),
    fontSize: clampInt(next.fontSize, 12, 24, DEFAULT_SETTINGS.fontSize),
    darkMode: normalize(next.darkMode),
    showComment: next.showComment,
    ascii: next.ascii,
    simplified: next.simplified,
    punct: next.punct,
    learn: next.learn,
    // 旧调用方（设置页/引擎内部）构造字面量时可能不带 fuzzy：沿用现值而不是重置
    fuzzy: next.fuzzy === undefined ? (cache.fuzzy === true) : next.fuzzy === true,
    schema: next.schema,
    skin: next.skin,
    layout: next.layout === LAYOUT_VERTICAL ? LAYOUT_VERTICAL : LAYOUT_HORIZONTAL,
    deploySeq: next.deploySeq ?? 0,
    resetSeq: next.resetSeq ?? 0,
    clearSeq: next.clearSeq ?? 0
  };
  cache = clean;
  version++;
  const path: string = settingsPath(context);
  const yaml: string = serializeYaml(clean);
  try {
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, yaml);
      fs.fsyncSync(file.fd);
    } finally {
      fs.closeSync(file);
    }
    stamp = fileStamp(path);
    writeLegacyCopy(context, yaml);
    hilog.info(DOMAIN, TAG, 'saved limit=%{public}d size=%{public}d dark=%{public}s',
      clean.candidateLimit, clean.fontSize, clean.darkMode);
    if (broadcast) {
      publishSettings(clean);
    }
    return true;
  } catch (e) {
    hilog.error(DOMAIN, TAG, 'save failed: %{public}s', String(e));
    return false;
  }
}

/** 恢复默认（设置页「恢复默认」按钮） */
export function resetSettings(context: common.Context): boolean {
  return saveSettings(context, DEFAULT_SETTINGS);
}
/** 把设置写成 rime patch 风格的 YAML（设置窗口与配置文件共用这一份） */
function serializeYaml(s: RimeSettings): string {
  const lines: string[] = [
    '# 鸿蒙 Rime 用户设置（可直接编辑，改完在设置页点「重新部署」或重开设置窗口生效）',
    '# menu/page_size      每页候选数（3-9，同时决定数字键可选范围）',
    '# style/color_scheme  配色方案 id（内置 light/dark/sepia/ink，或 style.custom.yaml 里的自定义方案）',
    '# style/hmrime_*      本输入法专用项，librime 不读，只给面板用',
    'patch:',
    '  menu/page_size: ' + s.candidateLimit,
    '  style/color_scheme: ' + s.skin,
    '  style/hmrime_font_point: ' + s.fontSize,
    '  style/hmrime_dark_mode: ' + s.darkMode,
    '  style/hmrime_layout: ' + s.layout,
    '  hmrime/simplified: ' + String(s.simplified),
    '  hmrime/punct: ' + String(s.punct),
    '  hmrime/ascii: ' + String(s.ascii),
    '  hmrime/comment: ' + String(s.showComment),
    '  hmrime/learn: ' + String(s.learn),
    '  hmrime/fuzzy: ' + String(s.fuzzy),
    '  hmrime/schema: ' + s.schema,
    '  hmrime/deploy_seq: ' + (s.deploySeq ?? 0),
    '  hmrime/reset_seq: ' + (s.resetSeq ?? 0),
    '  hmrime/clear_seq: ' + (s.clearSeq ?? 0),
    ''
  ];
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
