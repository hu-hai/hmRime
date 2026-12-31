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
  /** 组合串长度（字符数；旧版本缺失按 0） */
  length?: number;
  /** 当前段起止（高亮区间；旧版本缺失按 0） */
  selStart?: number;
  selEnd?: number;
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
/** 上次 deployEngine() 失败的真实原因（空串=无错误记录） */
export const deployLastError: () => string;
/** 处理一个按键事件，返回是否被输入法消费 */
export const processKey: (keycode: number, mask: number) => boolean;
/** 取当前上下文（JSON 字符串，需在 ArkTS 侧 JSON.parse 成 RimeContext） */
export const getContext: () => string;
/** 取已上屏文本，无则为空串 */
export const getCommit: () => string;
/** 当前组合串（librime get_input；未就绪为空串） */
export const getInput: () => string;
/** 当前光标位置（字节偏移；未就绪为 0） */
export const getCaretPos: () => number;
/** 设置光标位置（字节偏移），返回是否成功 */
export const setCaretPos: (pos: number) => boolean;
/** 直接设置组合串（高级接口，返回是否成功） */
export const setInput: (text: string) => boolean;
/** 选择候选词（index 是全局序号，跨页；面板请用 selectCandidateOnCurrentPage） */
export const selectCandidate: (index: number) => boolean;
/** 选择当前页内第 index 个候选（0-based；数字键/点选用这个，避免跨页偏移） */
export const selectCandidateOnCurrentPage: (index: number) => boolean;
/** 清空当前组合 */
export const clearComposition: () => boolean;
/** 最近一次错误描述 */
export const lastError: () => string;
export const getOption: (name: string) => boolean;
/** 设置引擎选项（如 ascii_mode / simplification）；返回是否成功 */
export const setOption: (name: string, value: boolean) => boolean;

export const openccProbe: (configPath: string) => string;
export const selectSchema: (schemaId: string) => boolean;

/** 官方 rime_dict_manager：把用户词典导出成文本（每行 文字/编码/权重/提交次数），返回条目数 */
export const userDictExport: (dict: string, textPath: string) => number;
/** 官方 rime_dict_manager：把文本合并进用户词典，返回导入条目数 */
export const userDictImport: (dict: string, textPath: string) => number;
/** 列出已有 userdb 名 */
export const userDictList: () => string[];
/** 官方 -b：把用户词典快照成 <dict>.userdb.txt 备份 */
export const userDictBackup: (dict: string) => boolean;
export const schemaId: () => string;

/** librime 是否注册了该组件（如 lua_translator / lua_filter） */
export const hasComponent: (name: string) => boolean;

/**
 * lua 插件自检：只调 librime setup() 注册模块（不部署、不起会话），
 * 返回形如 "translator=1 filter=1 engine=0"。
 */
export const probeLua: () => string;
