/**
 * 符号面板用户数据（最近 / 收藏 / 自定义分类）。
 *
 * 落盘位置：`<应用级 filesDir>/rime-user/symbols-user.json`（扩展侧沙箱，librime 不读）。
 * 为什么不塞进设置文件：最近/收藏是「用的越多越大」的运行时数据，和设置（每个键都要
 * 走部署指纹/跨进程事件）职责不同；单独一份 JSON 写坏了也只影响符号面板。
 *
 * 结构：
 *   { "recent": ["→","★"], "favorites": ["①"], "custom": [{ "label":"数学2", "items":["∑"] }] }
 *
 * 约束：
 *   - recent 最多 30 条，重复的置顶（去重后插入队首）；
 *   - favorites 是集合（数组存，读时按去重处理）；
 *   - custom 最多 20 类、每类最多 100 项，超限截断；
 *   - 文件缺失 / 解析失败 / 字段类型不对 → 一律回落空结构，不抛错；
 *   - 写盘节流 ≥500ms：连续插入符号时合并成一次原子写（tmp → rename），
 *     需要立即落盘时调 flushSymbolsUser()（切后台/关闭面板前用）。
 *
 * 双沙箱：本模块只在**扩展进程**侧读写 rime-user；设置页只读展示时同样调
 * loadSymbolsUser()（它能读到同一份应用级目录，见 RimeConfigWriter.rimeFilesRoot）。
 */
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { atomicWriteText, rimeUserDir } from './RimeConfigWriter';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/SymbolsUser';

export const SYMBOLS_USER_FILE = 'symbols-user.json';
export const MAX_RECENT = 30;
export const MAX_CUSTOM_CATEGORIES = 20;
export const MAX_CUSTOM_ITEMS = 100;
/** 写盘节流窗口（毫秒）；需求是 ≥500ms 合并，这里取 500 */
const WRITE_DELAY_MS = 500;

/** 一个自定义分类 */
export interface SymbolCategory {
  label: string;
  items: string[];
}

/** symbols-user.json 的完整内容 */
export interface SymbolsUserData {
  recent: string[];
  favorites: string[];
  custom: SymbolCategory[];
}

function emptyData(): SymbolsUserData {
  return { recent: [], favorites: [], custom: [] } as SymbolsUserData;
}

export function symbolsUserPath(context: common.Context): string {
  return `${rimeUserDir(context)}/${SYMBOLS_USER_FILE}`;
}

/** 去重并保持首次出现顺序（顺带丢掉空串/非字符串） */
function cleanList(raw: string[]): string[] {
  const out: string[] = [];
  for (const v of raw) {
    if (typeof v !== 'string') {
      continue;
    }
    const s: string = v.trim();
    if (s.length > 0 && out.indexOf(s) < 0) {
      out.push(s);
    }
  }
  return out;
}

/** 把任意来源（磁盘 JSON / 调用方）收敛成合法结构 */
function sanitize(raw: SymbolsUserData | null): SymbolsUserData {
  const out: SymbolsUserData = emptyData();
  if (raw === null) {
    return out;
  }
  const recent: string[] = Array.isArray(raw.recent) ? cleanList(raw.recent) : [];
  out.recent = recent.length > MAX_RECENT ? recent.slice(0, MAX_RECENT) : recent;
  out.favorites = Array.isArray(raw.favorites) ? cleanList(raw.favorites) : [];
  const cats: SymbolCategory[] = [];
  if (Array.isArray(raw.custom)) {
    for (const c of raw.custom) {
      if (c === null || typeof c !== 'object') {
        continue;
      }
      const label: string = typeof c.label === 'string' ? c.label.trim() : '';
      if (label.length === 0) {
        continue;
      }
      let duplicate: boolean = false;
      for (const existing of cats) {
        if (existing.label === label) {
          duplicate = true;
          break;
        }
      }
      if (duplicate) {
        continue;
      }
      const items: string[] = Array.isArray(c.items) ? cleanList(c.items) : [];
      cats.push({
        label: label,
        items: items.length > MAX_CUSTOM_ITEMS ? items.slice(0, MAX_CUSTOM_ITEMS) : items
      } as SymbolCategory);
      if (cats.length >= MAX_CUSTOM_CATEGORIES) {
        break;
      }
    }
  }
  out.custom = cats;
  return out;
}

/** 读文件；缺失/损坏/字段缺失都回落空结构（不抛错） */
export function loadSymbolsUser(context: common.Context): SymbolsUserData {
  const path: string = symbolsUserPath(context);
  let text: string = '';
  try {
    text = fs.readTextSync(path);
  } catch (e) {
    return emptyData();
  }
  if (text.trim().length === 0) {
    return emptyData();
  }
  try {
    const parsed: SymbolsUserData = JSON.parse(text) as SymbolsUserData;
    return sanitize(parsed);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, 'symbols-user.json broken, fallback to empty: %{public}s', (e as Error).message);
    return emptyData();
  }
}

// ---------------------------------------------------------------- 写盘（节流合并）
let timerId: number = -1;
let pendingData: SymbolsUserData | null = null;
let pendingPath: string = '';

function writeNow(path: string, data: SymbolsUserData): boolean {
  const text: string = JSON.stringify(data);
  const ok: boolean = atomicWriteText(path, text + '\n');
  if (!ok) {
    hilog.error(DOMAIN, TAG, 'write %{public}s failed', path);
  }
  return ok;
}

/** 立即落盘（若有待写数据）；节流窗口内重复调用是幂等的 */
export function flushSymbolsUser(): void {
  if (timerId >= 0) {
    clearTimeout(timerId);
    timerId = -1;
  }
  const data: SymbolsUserData | null = pendingData;
  const path: string = pendingPath;
  pendingData = null;
  pendingPath = '';
  if (data !== null && path.length > 0) {
    writeNow(path, data);
  }
}

/** 排一次延迟写：窗口内的多次修改都合并到 pendingData，最后只写一次 */
function scheduleWrite(context: common.Context, data: SymbolsUserData): void {
  pendingData = data;
  pendingPath = symbolsUserPath(context);
  if (timerId >= 0) {
    return;
  }
  timerId = setTimeout(() => {
    timerId = -1;
    const latest: SymbolsUserData | null = pendingData;
    const path: string = pendingPath;
    pendingData = null;
    pendingPath = '';
    if (latest !== null && path.length > 0) {
      writeNow(path, latest);
    }
  }, WRITE_DELAY_MS);
}

/** 取「当前可编辑」的数据：节流窗口内直接用内存里待写的那份，避免读到旧盘 */
function currentData(context: common.Context): SymbolsUserData {
  const path: string = symbolsUserPath(context);
  if (pendingData !== null && pendingPath === path) {
    return pendingData;
  }
  return loadSymbolsUser(context);
}

// ---------------------------------------------------------------- 对外 API（供 UI）
export function isRecent(data: SymbolsUserData, symbol: string): boolean {
  return data.recent.indexOf(symbol) >= 0;
}

export function isFavoriteSymbol(data: SymbolsUserData, symbol: string): boolean {
  return data.favorites.indexOf(symbol) >= 0;
}

/** 记录一次使用：去重后置顶，最多 MAX_RECENT 条 */
export function recordRecentSymbol(context: common.Context, symbol: string): SymbolsUserData {
  const data: SymbolsUserData = currentData(context);
  const s: string = symbol.trim();
  if (s.length === 0) {
    return data;
  }
  const rest: string[] = data.recent.filter((v: string) => v !== s);
  rest.unshift(s);
  data.recent = rest.length > MAX_RECENT ? rest.slice(0, MAX_RECENT) : rest;
  scheduleWrite(context, data);
  return data;
}

/** 收藏 / 取消收藏（集合语义），返回更新后的数据 */
export function toggleFavoriteSymbol(context: common.Context, symbol: string): SymbolsUserData {
  const data: SymbolsUserData = currentData(context);
  const s: string = symbol.trim();
  if (s.length === 0) {
    return data;
  }
  if (data.favorites.indexOf(s) >= 0) {
    data.favorites = data.favorites.filter((v: string) => v !== s);
  } else {
    data.favorites.push(s);
  }
  scheduleWrite(context, data);
  return data;
}

/** 用一份完整自定义分类替换（写盘前截断到上限） */
export function setCustomCategories(context: common.Context, cats: SymbolCategory[]): SymbolsUserData {
  const data: SymbolsUserData = currentData(context);
  const merged: SymbolsUserData = {
    recent: data.recent,
    favorites: data.favorites,
    custom: cats
  } as SymbolsUserData;
  const clean: SymbolsUserData = sanitize(merged);
  scheduleWrite(context, clean);
  return clean;
}

/** 新增（或取已有）一个自定义分类 */
export function addCustomCategory(context: common.Context, label: string): SymbolsUserData {
  const data: SymbolsUserData = currentData(context);
  const name: string = label.trim();
  if (name.length === 0) {
    return data;
  }
  for (const c of data.custom) {
    if (c.label === name) {
      return data;
    }
  }
  if (data.custom.length >= MAX_CUSTOM_CATEGORIES) {
    hilog.warn(DOMAIN, TAG, 'custom categories full (%{public}d), ignore %{public}s',
      MAX_CUSTOM_CATEGORIES, name);
    return data;
  }
  data.custom.push({ label: name, items: [] } as SymbolCategory);
  scheduleWrite(context, data);
  return data;
}

/** 往自定义分类里加符号（去重；满 100 项截断） */
export function addCustomSymbol(context: common.Context, label: string, symbol: string): SymbolsUserData {
  const data: SymbolsUserData = currentData(context);
  const name: string = label.trim();
  const s: string = symbol.trim();
  if (name.length === 0 || s.length === 0) {
    return data;
  }
  for (const c of data.custom) {
    if (c.label !== name) {
      continue;
    }
    if (c.items.indexOf(s) >= 0) {
      return data;
    }
    if (c.items.length >= MAX_CUSTOM_ITEMS) {
      hilog.warn(DOMAIN, TAG, 'custom category %{public}s full (%{public}d)', name, MAX_CUSTOM_ITEMS);
      return data;
    }
    c.items.push(s);
    scheduleWrite(context, data);
    return data;
  }
  // 分类不存在：先建再放（受分类上限约束；不再递归，避免满额时死循环）
  if (data.custom.length >= MAX_CUSTOM_CATEGORIES) {
    hilog.warn(DOMAIN, TAG, 'custom categories full (%{public}d), cannot add %{public}s',
      MAX_CUSTOM_CATEGORIES, name);
    return data;
  }
  data.custom.push({ label: name, items: [s] } as SymbolCategory);
  scheduleWrite(context, data);
  return data;
}

/** 从自定义分类里删符号 */
export function removeCustomSymbol(context: common.Context, label: string, symbol: string): SymbolsUserData {
  const data: SymbolsUserData = currentData(context);
  for (const c of data.custom) {
    if (c.label !== label) {
      continue;
    }
    const next: string[] = c.items.filter((v: string) => v !== symbol);
    if (next.length === c.items.length) {
      return data;
    }
    c.items = next;
    scheduleWrite(context, data);
    return data;
  }
  return data;
}

/** 删除一个自定义分类 */
export function removeCustomCategory(context: common.Context, label: string): SymbolsUserData {
  const data: SymbolsUserData = currentData(context);
  const next: SymbolCategory[] = data.custom.filter((c: SymbolCategory) => c.label !== label);
  if (next.length === data.custom.length) {
    return data;
  }
  data.custom = next;
  scheduleWrite(context, data);
  return data;
}
