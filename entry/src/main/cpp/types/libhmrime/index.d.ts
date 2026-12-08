/**
 * hmRime native 模块（librime 静态链接）的 ArkTS 类型声明。
 * 与 entry/src/main/cpp/napi_init.cpp 的注册表保持一致。
 */

export interface EngineOptions {
  /** 共享数据目录（只读，含方案 yaml 与编译产物） */
  sharedDataDir: string;
  /** 用户数据目录（可写，含 user dict 与编译产物） */
  userDataDir: string;
  /** 日志目录，空字符串表示只输出到 stderr */
  logDir?: string;
}

export interface Candidate {
  text: string;
  comment?: string;
}

export interface RimeContext {
  preedit: string;
  cursor: number;
  selectKeys: string;
  highlighted: number;
  page: number;
  isLastPage: boolean;
  candidates: Candidate[];
}

/** 纯本地探活，用来区分「NAPI 通了」与「librime 链接通了」 */
export const nativePing: () => string;
/** librime 自身版本号 */
export const rimeVersion: () => string;
/** 初始化引擎并创建会话 */
export const initEngine: (options: EngineOptions) => boolean;
/** 异步部署（编译词典），返回 Promise */
export const deployEngine: () => Promise<boolean>;
/** 处理一个按键事件，返回是否被输入法消费 */
export const processKey: (keycode: number, mask: number) => boolean;
/** 取当前上下文（JSON 字符串，需在 ArkTS 侧 JSON.parse 成 RimeContext） */
export const getContext: () => string;
/** 取已上屏文本，无则为空串 */
export const getCommit: () => string;
/** 选择候选词 */
export const selectCandidate: (index: number) => boolean;
/** 清空当前组合 */
export const clearComposition: () => boolean;
/** 最近一次错误描述 */
export const lastError: () => string;
export const getOption: (name: string) => boolean;
/** 设置引擎选项（如 ascii_mode / simplification）；返回是否成功 */
export const setOption: (name: string, value: boolean) => boolean;

export const openccProbe: (configPath: string) => string;
export const selectSchema: (schemaId: string) => boolean;
export const schemaId: () => string;
