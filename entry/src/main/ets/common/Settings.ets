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
const FILE_NAME = 'settings-v2.json';

export const SETTINGS_EVENT = 'org.hmrime.settings.changed';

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
  /** 输入方案 id（luna_pinyin / double_pinyin_flypy …） */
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

function settingsPath(context: common.Context): string {
  // 走「模块级」filesDir：UIAbility 与 InputMethodExtensionAbility 都指向
  // /data/storage/el2/base/haps/entry/files，是同一个物理目录，能直接共享一个 JSON。
  // （getApplicationContext().filesDir 指向 /data/storage/el2/base/files，
  //   实测两边写入并不落盘，不能用作跨进程通道。）
  // 实测：UIAbility 与 InputMethodExtensionAbility 的 filesDir 落到同一个物理目录
  // /data/app/el2/100/base/<bundle>/haps/entry/files，两边能共享同一个 JSON。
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

function parse(text: string): RimeSettings {
  const out: RimeSettings = {
    candidateLimit: DEFAULT_SETTINGS.candidateLimit,
    fontSize: DEFAULT_SETTINGS.fontSize,
    darkMode: DEFAULT_SETTINGS.darkMode,
    showComment: DEFAULT_SETTINGS.showComment,
    ascii: DEFAULT_SETTINGS.ascii,
    simplified: DEFAULT_SETTINGS.simplified,
    punct: DEFAULT_SETTINGS.punct,
    schema: DEFAULT_SETTINGS.schema,
    skin: DEFAULT_SETTINGS.skin,
    layout: DEFAULT_SETTINGS.layout
  };
  try {
    const obj: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
    const limit: Object = obj['candidateLimit'];
    const size: Object = obj['fontSize'];
    const dark: Object = obj['darkMode'];
    const comment: Object = obj['showComment'];
    const asciiObj: Object = obj['ascii'];
    const simObj: Object = obj['simplified'];
    const punctObj: Object = obj['punct'];
    if (typeof limit === 'number') {
      out.candidateLimit = clampInt(limit as number, 3, 9, DEFAULT_SETTINGS.candidateLimit);
    }
    if (typeof size === 'number') {
      out.fontSize = clampInt(size as number, 12, 24, DEFAULT_SETTINGS.fontSize);
    }
    if (typeof dark === 'string') {
      out.darkMode = normalize(dark as string);
    }
    if (typeof comment === 'boolean') {
      out.showComment = comment as boolean;
    }
    if (typeof asciiObj === 'boolean') {
      out.ascii = asciiObj as boolean;
    }
    if (typeof simObj === 'boolean') {
      out.simplified = simObj as boolean;
    }
    if (typeof punctObj === 'boolean') {
      out.punct = punctObj as boolean;
    }
    const schemaObj: Object = obj['schema'];
    if (typeof schemaObj === 'string' && (schemaObj as string).length > 0) {
      out.schema = schemaObj as string;
    }
    const skinObj: Object = obj['skin'];
    if (typeof skinObj === 'string' && (skinObj as string).length > 0) {
      out.skin = skinObj as string;
    }
    const layoutObj: Object = obj['layout'];
    if (typeof layoutObj === 'string') {
      out.layout = (layoutObj as string) === LAYOUT_VERTICAL ? LAYOUT_VERTICAL : LAYOUT_HORIZONTAL;
    }
    const dseq: Object = obj['deploySeq'];
    if (typeof dseq === 'number') {
      out.deploySeq = dseq as number;
    }
    const rseq: Object = obj['resetSeq'];
    if (typeof rseq === 'number') {
      out.resetSeq = rseq as number;
    }
    const cseq: Object = obj['clearSeq'];
    if (typeof cseq === 'number') {
      out.clearSeq = cseq as number;
    }
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'parse failed, keep defaults');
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
    // 文件还不存在：先落一份默认值，避免每个进程都去 stat 一个不存在的路径（原生层会刷错误日志）
    hilog.info(DOMAIN, TAG, 'settings missing, write default: %{public}s', path);
    saveSettings(context, cache);
    return cache;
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

function writeSettings(context: common.Context, next: RimeSettings, broadcast: boolean): boolean {
  const clean: RimeSettings = {
    candidateLimit: clampInt(next.candidateLimit, 3, 9, DEFAULT_SETTINGS.candidateLimit),
    fontSize: clampInt(next.fontSize, 12, 24, DEFAULT_SETTINGS.fontSize),
    darkMode: normalize(next.darkMode),
    showComment: next.showComment,
    ascii: next.ascii,
    simplified: next.simplified,
    punct: next.punct,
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
  const json: string = '{"candidateLimit":' + clean.candidateLimit + ',"fontSize":' + clean.fontSize
    + ',"darkMode":"' + clean.darkMode + '","showComment":' + clean.showComment
    + ',"ascii":' + clean.ascii + ',"simplified":' + clean.simplified + ',"punct":' + clean.punct
    + ',"schema":"' + clean.schema + '","skin":"' + clean.skin + '","layout":"' + clean.layout + '"'
    + ',"deploySeq":' + (clean.deploySeq ?? 0) + ',"resetSeq":' + (clean.resetSeq ?? 0)
    + ',"clearSeq":' + (clean.clearSeq ?? 0) + '}';
  try {
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, json);
      fs.fsyncSync(file.fd);
    } finally {
      fs.closeSync(file);
    }
    stamp = fileStamp(path);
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
/** 把设置序列化成一行 JSON（文件与跨进程事件共用同一格式） */
function toJson(s: RimeSettings): string {
  // 必须带上全部字段：事件是跨进程唯一的实时通道，漏字段会让对面 parse 成默认值
  // （曾经漏了 simplified/punct，表现为「点繁体、对面仍是简体」）
  return '{"candidateLimit":' + s.candidateLimit + ',"fontSize":' + s.fontSize
    + ',"darkMode":"' + s.darkMode + '","showComment":' + s.showComment
    + ',"ascii":' + s.ascii + ',"simplified":' + s.simplified + ',"punct":' + s.punct
    + ',"schema":"' + s.schema + '","skin":"' + s.skin + '","layout":"' + s.layout + '"'
    + ',"deploySeq":' + (s.deploySeq ?? 0) + ',"resetSeq":' + (s.resetSeq ?? 0)
    + ',"clearSeq":' + (s.clearSeq ?? 0) + '}';
}

/**
 * 广播设置变更。
 *
 * 设置页在 UIAbility 进程、输入法面板在扩展进程，两个进程的 filesDir 沙箱不是同一个
 * 物理目录（真机实测：扩展写出的 settings.json 在应用侧看不到），所以文件只能当
 * “本进程冷启动缓存”，跨进程靠公共事件把值送过去。
 */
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