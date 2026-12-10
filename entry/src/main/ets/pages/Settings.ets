/**
 * 独立设置窗口（普通 UIAbility 窗口，不依附输入框/宿主应用）。
 *
 * 注意：这里刻意不使用「带参数的 @Builder」来渲染可交互控件。
 * ArkUI 的 @Builder 参数是按值传入、不参与状态观察的，改了 @State 之后
 * Builder 里的高亮/数字不会重建（表现就是「点了没反应，重开才变」）。
 * 所以所有依赖状态的控件都直接写在 build() 里，让依赖绑定生效。
 */
import { common, bundleManager } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  loadSettings, saveSettings, resetSettings, currentSettings, publishSettings, subscribeSettingsRequest, subscribeSnapshot, adoptSettings, requestSettings,
  RimeSettings, LAYOUT_HORIZONTAL, LAYOUT_VERTICAL } from '../common/Settings';
import { RimeEngine, SCHEMAS, ENABLED_SCHEMAS, SchemaInfo } from '../common/RimeEngine';
import { allSkins, Skin, loadSkinId, saveSkinId, loadCustomSkins, skinById, parseSkinText,
  missingSkinFields, saveCustomSkin, copyAsCustom, updateCustomSkin, normalizeColor } from '../common/Skin';
import { loadPhrases, savePhrases, countPhrases } from '../common/Phrases';
import { exportUserDict } from '../common/Backup';
import { UserDictRequest, UserDictResult, writeRequest, readResult, saveImportText } from '../common/UserDict';
import { scanSchemas, pickSchemeFiles, importSchemeFiles, ImportReport, SchemaEntry, removeSchema,
  friendlyImportError, pickConfigFile, importConfigFile, fileNameFromUri, ConfigImportResult } from '../common/SchemeImport';
import { util } from '@kit.ArkTS';
import { readTextOrEmpty } from '../common/RimeConfigWriter';
import fs from '@ohos.file.fs';
import { picker } from '@kit.CoreFileKit';
import { promptAction } from '@kit.ArkUI';
import libhmrime from 'libhmrime.so';
// 首启隐私弹窗：同意状态只在 filesDir 里记一个版本号，不碰引擎/用户数据
import {
  PrivacyGate, privacyAcknowledged, savePrivacyAck, openExternalUrl
} from './PrivacyGate';
// 合规链接统一在 common/Links.ets 里维护（华为要求：不得指向 GitHub/博客/云笔记）
import { PRIVACY_URL, TERMS_URL } from '../common/Links';
// 鸿蒙 PC 规范：键盘焦点/快捷键判定用 KeyCode + getModifierKeyState，不用 keyText
import { KeyCode } from '@kit.InputKit';
// 设置页的行组件（hover + focusable + 焦点描边；危险操作红字）在 pages/settings/ 下
import { PcRow, PcLinkRow, SegChips, SettingsNavItem } from './settings/SettingRow';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/SettingsPage';
const DARK_AUTO = 'auto';
/** 版本号展示的兜底值：正常从 bundleManager 读，读不到时用它 */
const APP_VERSION_FALLBACK = '1.0.0';
/** 内置方案不允许在设置页删除 */
const BUILTIN_SCHEMAS: string[] = ['luna_pinyin', 'double_pinyin', 'double_pinyin_fuzhu'];

@Entry
@Component
struct Settings {
  /** 首启隐私弹窗：false 时整页只显示弹窗，且不初始化任何设置/引擎相关逻辑 */
  @State privacyAcked: boolean = true;
  /** 版本号（bundleManager 读的是真实 versionName，不再写死） */
  @State appVersion: string = APP_VERSION_FALLBACK;
  @State candidateLimit: number = 5;
  @State fontSize: number = 17;
  @State darkMode: string = DARK_AUTO;
  @State simplified: boolean = true;
  @State punct: boolean = true;
  @State skinId: string = 'light';
  @State skins: Skin[] = allSkins();
  /** 皮肤导入/复制/编辑的提示与编辑框 */
  @State skinHint: string = '';
  @State editBack: string = '';
  @State editText: string = '';
  @State editAccent: string = '';
  @State editHilite: string = '';
  /** 候选排布：horizontal 横排 / vertical 竖排 */
  @State layout: string = LAYOUT_HORIZONTAL;
  @State schemaId: string = 'luna_pinyin';
  @State ascii: boolean = false;
  @State hint: string = '';
  /** 候选注释（辅助码方案里显示编码）：原来是写死的 false，导致没有开关 */
  @State commentOn: boolean = false;
  /** 用户词学习开关（librime user_dict） */
  @State learnOn: boolean = true;
  /** 自定义短语文本（内容来自 rime-user/custom_phrase.txt） */
  @State phrasesText: string = '';
  @State phrasesHint: string = '';
  private ctx: common.Context = getContext(this) as common.Context;
  /** 用户词典互导：用户粘贴的官方文本 + 最近一次结果 */
  @State importText: string = '';
  @State userDictHint: string = '';
  /** 输入方案列表（含导入的外部方案；空则回落到内置 SCHEMAS） */
  @State schemas: SchemaEntry[] = [];
  /** 外部方案导入结果 */
  @State importHint: string = '';
  /** Rime 配置文件导入结果（default.custom.yaml / weasel.custom.yaml 等） */
  @State configHint: string = '';
  /** 「关于」页的许可文本（rawfile/legal 下随包分发） */
  @State legalText: string = '';
  @State aboutHint: string = '';
  /** 引擎组件自检结果（lua 插件是否注册），只用于诊断，不改任何行为 */
  @State luaProbe: string = '检测中…';
  /** 卡片内的展开面板（皮肤 / 用户词典 / 短语 / 许可全文） */
  @State showSkins: boolean = false;
  @State showUserDict: boolean = false;
  @State showPhrases: boolean = false;
  @State showLegal: boolean = false;
  /** 长按「方案」行：展开已导入方案的删除入口 */
  @State showSchemaManage: boolean = false;
  /** <600vp 时收起侧栏，改为顶部下拉切分类（鸿蒙 PC 窄窗口规范） */
  @State narrow: boolean = false;
  /** 当前分类（0..4），与 Ctrl+1..5 一一对应 */
  @State category: number = 0;
  /** 双分栏导航栈：分类页 + 子页都走 NavDestination，返回栈由系统管 */
  private pathStack: NavPathStack = new NavPathStack();
  private readonly navLabels: string[] = ['方案与词库', '输入', '外观', '数据', '关于'];
  private readonly navKeys: string[] = ['cat0', 'cat1', 'cat2', 'cat3', 'cat4'];

  aboutToAppear(): void {
    this.appVersion = this.readVersionName();
    if (!privacyAcknowledged(this.ctx)) {
      // 首启（或政策版本更新）：只显示隐私弹窗。同意前不 subscribeSettingsRequest、
      // 不 requestSettings、不 probeLua —— 即不碰设置文件、不读用户数据、不自检引擎。
      this.privacyAcked = false;
      hilog.info(DOMAIN, TAG, 'privacy gate shown (not acknowledged)');
      return;
    }
    this.privacyAcked = true;
    this.startup();
    // 首屏落在「方案与词库」；导航栈在 Navigation 挂载前 push 也有效（栈由 NavPathStack 持有）
    this.selectCategory(0);
  }

  /** 版本号用 bundleManager 读真实 versionName（AppScope/app.json5） */
  private readVersionName(): string {
    try {
      const info: bundleManager.BundleInfo =
        bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      return info.versionName.length > 0 ? info.versionName : APP_VERSION_FALLBACK;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'read version failed: %{public}s', (e as Error).message);
      return APP_VERSION_FALLBACK;
    }
  }

  /** 同意隐私政策后才执行的原 aboutToAppear 逻辑 */
  private startup(): void {
    subscribeSettingsRequest(() => {
      publishSettings(currentSettings());
      this.loadLegal();
    });
    // 扩展进程才是设置的真正持有者：打开页面先要一份快照，
    // 否则本页显示的是自己沙箱里的旧文件（真机症状：这里显示 5 个候选 / 麻薯，实际打字却是默认值）
    subscribeSnapshot((next: RimeSettings) => {
      adoptSettings(next);
      this.reload();
    });
    requestSettings();
    this.reload();
    // 诊断用：setup() 注册模块后查 lua_translator / lua_filter 是否在 registry 里。
    // 这是"同意隐私政策之后"才做的事（原在 EntryAbility.onCreate，属同意前动引擎）。
    try {
      this.luaProbe = libhmrime.probeLua();
      this.writeLuaProbe();
    } catch (e) {
      this.luaProbe = '检测失败';
    }
  }

  /**
   * lua 自检结果落一份到 filesDir：设备上 hilog 常被过滤，文件是唯一可读证据。
   * 只在 startup() 里调用，即用户同意隐私政策之后才写。
   */
  private writeLuaProbe(): void {
    try {
      const path: string = `${this.ctx.filesDir}/lua-probe.txt`;
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(file.fd, this.luaProbe);
      fs.closeSync(file);
      hilog.info(DOMAIN, TAG, 'lua probe: %{public}s', this.luaProbe);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'lua probe write failed');
    }
  }

  /** 同意：落盘后立即跑本来该在 aboutToAppear 里做的事，不用重启应用 */
  private acceptPrivacy(): void {
    savePrivacyAck(this.ctx);
    this.privacyAcked = true;
    this.startup();
    this.selectCategory(0);
  }

  /** 不同意：按应用市场要求直接退出，不进设置页 */
  private rejectPrivacy(): void {
    hilog.info(DOMAIN, TAG, 'privacy rejected');
    try {
      (getContext(this) as common.UIAbilityContext).terminateSelf();
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'terminateSelf failed: %{public}s', (e as Error).message);
    }
  }

  private openUrl(url: string): void {
    openExternalUrl(getContext(this) as common.UIAbilityContext, url);
  }

  private reload(): void {
    const s: RimeSettings = loadSettings(this.ctx);
    this.candidateLimit = s.candidateLimit;
    this.fontSize = s.fontSize;
    this.darkMode = s.darkMode;
    this.simplified = s.simplified;
    this.punct = s.punct;
    this.commentOn = s.showComment;
    this.learnOn = s.learn;
    const custom: number = loadCustomSkins(this.ctx);
    this.skins = allSkins();
    if (custom > 0) {
      hilog.info(0x0A21, 'HmRime/Settings', 'custom skins=%{public}d', custom);
    }
    this.skinId = loadSkinId(this.ctx);
    this.schemaId = s.schema;
    this.ascii = s.ascii;
    this.reloadPhrases();
    this.skinId = s.skin;
    this.layout = s.layout;
    this.refreshSchemas();
    this.fillEditor();
  }

  /**
   * 方案列表文案的唯一真相源：
   * - 内置方案（luna_pinyin / double_pinyin / double_pinyin_fuzhu）一律用 RimeEngine.SCHEMAS 的 label，
   *   与输入法 subtype 列表（string.json 的三个 label）、候选窗「切换方案」提示同一套文案；
   * - 用户导入的外部方案没有 SCHEMAS 条目，仍用其 *.schema.yaml 里的 name。
   * 改方案名只改 RimeEngine.SCHEMAS + string.json 两处，别在这里另起一套。
   */
  private refreshSchemas(): void {
    const found: SchemaEntry[] = scanSchemas(this.ctx);
    if (found.length === 0) {
      this.schemas = SCHEMAS.filter((sc: SchemaInfo) => ENABLED_SCHEMAS.indexOf(sc.id) >= 0)
        .map((sc: SchemaInfo) => ({ id: sc.id, label: sc.label } as SchemaEntry));
      return;
    }
    this.schemas = found.map((e: SchemaEntry) => {
      for (let i = 0; i < SCHEMAS.length; i++) {
        if (SCHEMAS[i].id === e.id) {
          return { id: e.id, label: SCHEMAS[i].label } as SchemaEntry;
        }
      }
      return e;
    });
  }

  /** 选择并导入外部方案（官方 .zip 包、单个 yaml、码表文件均可） */
  private async importSchemes(): Promise<void> {
    this.importHint = '请选择文件…';
    let uris: string[] = [];
    try {
      uris = await pickSchemeFiles(this.ctx);
    } catch (e) {
      this.importHint = `打开文件选择器失败：${(e as Error).message}`;
      return;
    }
    if (uris.length === 0) {
      this.importHint = '已取消';
      return;
    }
    this.importHint = '导入中…';
    const report: ImportReport = await importSchemeFiles(this.ctx, uris);
    this.importHint = report.message + (report.missing.length > 0 ? '\n' + report.missing.join('\n') : '');
    this.refreshSchemas();
  }

  /**
   * 导入一份 Rime 配置文件（default.custom.yaml / *.custom.yaml / weasel.custom.yaml …）。
   *
   * 为什么必须有这个入口：真机上 `<filesDir>/rime-user` 是应用 uid 的 0770 目录，
   * hdc/shell 都写不进去，用户没法像 PC 那样直接把配置文件丢进去
   * （见 docs/配置兼容性审计.md §5「导入入口」）。
   *
   * 按文件名分流：`weasel.custom.yaml` / `squirrel.custom.yaml` 是外观配置，归我们的
   * Skin 读取器（面板每次显示都重读，不需要部署）；其余 `.custom.yaml` 是 librime 补丁，
   * 会影响部署结果（方案配置、模糊音、lua 规则等），必须让扩展进程重新部署。
   */
  private async importRimeConfig(): Promise<void> {
    let uris: string[] = [];
    try {
      uris = await pickConfigFile(this.ctx);
    } catch (e) {
      this.configHint = '打开文件选择器失败：' + (e as Error).message;
      return;
    }
    if (uris === undefined || uris === null || uris.length === 0) {
      this.configHint = '已取消';
      return;
    }
    const name: string = fileNameFromUri(uris[0]);
    this.configHint = '导入中…';
    const r: ConfigImportResult = importConfigFile(this.ctx, uris[0], name);
    this.configHint = r.message;
    if (!r.ok) {
      return;
    }
    if (r.kind === 'skin') {
      // 皮肤配置不需要重新部署：面板/设置页每次显示都按文件重读
      this.reloadSkins();
      this.skinHint = `已导入皮肤配置 ${r.name}（${r.path}）`;
      this.toast(r.message);
      return;
    }
    // 导入的可能是 default.custom.yaml：先让内存设置跟上文件（force 绕过「内容没变」缓存），
    // 再按文件里的值请求部署 —— 否则 apply(next(...)) 会拿页面旧状态把用户刚导入的值写回去
    loadSettings(this.ctx, true);
    this.reload();
    const msg: string = r.message.length > 0 ? r.message : `已导入 ${r.name}，正在重新部署`;
    this.apply(this.next(7, 0), msg);
    this.toast(msg);
  }

  /** Toast 只是锦上添花：部分窗口上下文里 showToast 会抛，不能因此中断导入流程 */
  private toast(msg: string): void {
    try {
      promptAction.showToast({ message: msg, duration: 2500 });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'toast failed: %{public}s', (e as Error).message);
    }
  }

  /**
   * 维护动作（部署 / 重置 / 清空学习记录）都必须在扩展进程执行：
   * 设置窗口与扩展是两个沙箱，这里写文件、那里看不到，所以只递增请求序号，
   * 由扩展收到设置事件后执行，避免"点了没反应"。
   */
  /** 发起一次用户词典请求：op = export | import | backup（扩展进程执行） */
  private requestUserDict(op: string): void {
    const ctx: common.Context = getContext(this) as common.Context;
    const req: UserDictRequest = new UserDictRequest();
    req.op = op;
    req.dict = 'luna_pinyin';
    if (op === 'import') {
      if (this.importText.trim().length === 0) {
        this.userDictHint = '请先粘贴要导入的文本（每行：文字<Tab>编码<Tab>权重<Tab>次数）';
        return;
      }
      req.src = saveImportText(ctx, this.importText);
    }
    writeRequest(ctx, req);
    const wantSeq: number = req.seq;
    this.userDictHint = op === 'export' ? '正在导出…' : '正在导入…';
    // 扩展进程只在输入会话期间运行，这里借一个 1x1 的 TextInput 唤起会话
    this.getUIContext().getFocusController().requestFocus('udSessionStarter');
    let tries: number = 0;
    const timer: number = setInterval(() => {
      tries++;
      const res: UserDictResult | null = readResult(ctx);
      if (res !== null && res.seq === wantSeq) {
        clearInterval(timer);
        this.getUIContext().getFocusController().clearFocus();
        if (res.ok) {
          if (op === 'export') {
            this.userDictHint = `已导出 ${res.count} 条 → ${res.path}`;
          } else {
            this.userDictHint = `已合并 ${res.count} 条`;
          }
        } else {
          this.userDictHint = `失败：${res.message}`;
        }
        return;
      }
      if (tries > 24) {
        clearInterval(timer);
        this.getUIContext().getFocusController().clearFocus();
        this.userDictHint = '超时：扩展没响应，请再点一次（会重新唤起输入会话）。';
      }
    }, 500);
  }

  private maintain(kind: string): void {
    const cur: RimeSettings = loadSettings(this.ctx);
    const next: RimeSettings = {
      candidateLimit: cur.candidateLimit,
      fontSize: cur.fontSize,
      darkMode: cur.darkMode,
      showComment: cur.showComment,
      ascii: cur.ascii,
      simplified: cur.simplified,
      punct: cur.punct,
      learn: cur.learn,
      schema: cur.schema,
      skin: cur.skin,
      layout: cur.layout,
      deploySeq: (cur.deploySeq ?? 0) + (kind === 'redeploy' ? 1 : 0),
      resetSeq: (cur.resetSeq ?? 0) + (kind === 'reset' ? 1 : 0),
      clearSeq: (cur.clearSeq ?? 0) + (kind === 'clear' ? 1 : 0)
    };
    const ok: boolean = saveSettings(this.ctx, next);
    this.hint = ok ? '已请求输入法进程执行，稍候在候选窗看进度' : '保存失败';
    hilog.info(DOMAIN, TAG, 'maintain %{public}s deploy=%{public}d reset=%{public}d clear=%{public}d',
      kind, next.deploySeq ?? 0, next.resetSeq ?? 0, next.clearSeq ?? 0);
  }

  private apply(next: RimeSettings, msg: string): void {
    const ok: boolean = saveSettings(this.ctx, next);
    hilog.info(DOMAIN, TAG, 'save %{public}s => %{public}s', msg, String(ok));
    // 直接用刚写入的值回填状态，不回读文件
    this.candidateLimit = next.candidateLimit;
    this.fontSize = next.fontSize;
    this.darkMode = next.darkMode;
    this.simplified = next.simplified;
    this.commentOn = next.showComment;
    this.learnOn = next.learn;
    this.punct = next.punct;
    this.layout = next.layout;
    this.hint = ok ? msg : '保存失败';
  }

  

  /** 只改皮肤，其余沿用当前状态 */
  private curSkin(skin: string): RimeSettings {
    return {
      candidateLimit: this.candidateLimit,
      fontSize: this.fontSize,
      darkMode: this.darkMode,
      showComment: this.commentOn,
      learn: this.learnOn,
      schema: this.schemaId,
      skin: skin,
      layout: this.layout,
      ascii: this.ascii,
      simplified: this.simplified,
      punct: this.punct,
    };
  }

  // ------------------------------------------------------------ 皮肤：导入 / 复制 / 编辑

  private reloadSkins(): void {
    loadCustomSkins(this.ctx);
    this.skins = allSkins();
  }

  private fillEditor(): void {
    const s: Skin = skinById(this.skinId);
    this.editBack = s.back;
    this.editText = s.text;
    this.editAccent = s.accent;
    this.editHilite = s.hilite;
  }

  private isCustomSkin(): boolean {
    return skinById(this.skinId).custom;
  }

  /** 选中皮肤后顺便把编辑框填好（内置皮肤只读，复制后再改） */
  private selectSkin(id: string): void {
    this.skinId = id;
    this.apply(this.curSkin(id), '皮肤 ' + skinById(id).label);
    this.fillEditor();
  }

  /** 导入皮肤文件（.yaml/.json，字段同 weasel preset_color_schemes，可一次含多个方案） */
  private async importSkin(): Promise<void> {
    let uris: string[] = [];
    try {
      const view = new picker.DocumentViewPicker(this.ctx);
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 5;
      options.fileSuffixFilters = ['yaml', 'yml', 'json'];
      uris = await view.select(options);
    } catch (e) {
      this.skinHint = '打开文件选择器失败：' + (e as Error).message;
      return;
    }
    if (uris === undefined || uris === null || uris.length === 0) {
      this.skinHint = '已取消';
      return;
    }
    let imported: number = 0;
    let firstId: string = '';
    let lastError: string = '';
    for (const uri of uris) {
      // picker 给的是 file://docs/... 这类 URI，fs.readTextSync 不认，stat 大小也可能为 0，
      // 统一走 readTextOrEmpty（内部回退到按 fd 分块读）——否则会出现"明明有内容却说空文件"
      const text: string = readTextOrEmpty(uri);
      if (text.trim().length === 0) {
        lastError = '文件读不出来或内容为空';
        continue;
      }
      const missing: string = missingSkinFields(text);
      if (missing.length > 0) {
        lastError = `缺少必填字段：${missing}`;
        continue;
      }
      const parsed = parseSkinText(text);
      if (parsed.skins.length === 0) {
        lastError = parsed.error;
        continue;
      }
      for (const s of parsed.skins) {
        const id: string = saveCustomSkin(this.ctx, s);
        if (id.length > 0) {
          imported++;
          if (firstId.length === 0) {
            firstId = id;
          }
        }
      }
    }
    this.reloadSkins();
    if (imported > 0) {
      this.skinHint = `已导入 ${imported} 套皮肤（存到 files/rime-user/skin/）`;
      if (firstId.length > 0) {
        this.selectSkin(firstId);
      }
    } else {
      this.skinHint = '导入失败：' + (lastError.length > 0 ? lastError : '没有找到配色方案');
    }
    hilog.info(DOMAIN, TAG, 'import skin done=%{public}d err=%{public}s', imported, lastError);
  }

  /** 复制当前皮肤为自定义（内置皮肤只读，要改色先复制） */
  private copyCurrentSkin(): void {
    const id: string = copyAsCustom(this.ctx, this.skinId);
    this.reloadSkins();
    if (id.length === 0) {
      this.skinHint = '复制失败（写文件没成功）';
      return;
    }
    this.skinHint = `已复制为 ${skinById(id).label}`;
    this.selectSkin(id);
  }

  /** 保存编辑框里的 4 个颜色到当前自定义皮肤 */
  private saveSkinEdit(): void {
    const s: Skin = skinById(this.skinId);
    if (!s.custom) {
      this.skinHint = '内置皮肤只读，先点「复制为自定义」';
      return;
    }
    const missing: string[] = [];
    if (normalizeColor(this.editBack).length === 0) {
      missing.push('背景色');
    }
    if (normalizeColor(this.editText).length === 0) {
      missing.push('文字色');
    }
    if (normalizeColor(this.editAccent).length === 0) {
      missing.push('高亮色');
    }
    if (normalizeColor(this.editHilite).length === 0) {
      missing.push('高亮底色');
    }
    if (missing.length > 0) {
      this.skinHint = `颜色格式不对（要 #RRGGBB）：${missing.join('、')}`;
      return;
    }
    const next: Skin | null = updateCustomSkin(this.ctx, this.skinId, this.editBack, this.editText,
      this.editAccent, this.editHilite);
    if (next === null) {
      this.skinHint = '保存失败（文件写入失败）';
      return;
    }
    this.reloadSkins();
    this.apply(this.curSkin(next.id), '皮肤 ' + next.label);
    this.fillEditor();
    this.skinHint = '已保存：' + next.label;
  }

  private cur(simplified: boolean, punct: boolean): RimeSettings {
    return {
      candidateLimit: this.candidateLimit,
      fontSize: this.fontSize,
      darkMode: this.darkMode,
      showComment: this.commentOn,
      learn: this.learnOn,
      schema: this.schemaId,
      skin: this.skinId,
      layout: this.layout,
      ascii: this.ascii,
      simplified: simplified,
      punct: punct,
    };
  }

  /**
   * 以当前状态为底，只改一项后再写。
   *
   * kind: 0=每页候选 1=字号 2=方案 3=明暗
   * 集中成一个入口，避免每个按钮手抄 10 个字段——之前就因为漏字段
   * 出现「点非方案设置把方案弹回全拼」这类问题。
   */
  private next(kind: number, value: number, schema?: string, darkMode?: string, layout?: string): RimeSettings {
    return {
      candidateLimit: kind === 0 ? value : this.candidateLimit,
      fontSize: kind === 1 ? value : this.fontSize,
      darkMode: kind === 3 ? (darkMode === undefined ? this.darkMode : darkMode) : this.darkMode,
      showComment: kind === 5 ? value === 1 : this.commentOn,
      learn: kind === 6 ? value === 1 : this.learnOn,
      schema: kind === 2 ? (schema === undefined ? this.schemaId : schema) : this.schemaId,
      skin: this.skinId,
      layout: kind === 4 ? (layout === undefined ? this.layout : layout) : this.layout,
      ascii: this.ascii,
      simplified: this.simplified,
      punct: this.punct,
      deploySeq: kind === 7 ? (loadSettings(this.ctx).deploySeq ?? 0) + 1 : (loadSettings(this.ctx).deploySeq ?? 0),
    };
  }

  private reloadPhrases(): void {
    this.phrasesText = loadPhrases(this.ctx);
    this.phrasesHint = `共 ${countPhrases(this.phrasesText)} 条`;
  }

  /** 长按方案：确认后删除（内置方案不可删） */
  private confirmRemoveSchema(sc: SchemaEntry): void {
    if (BUILTIN_SCHEMAS.indexOf(sc.id) >= 0) {
      this.hint = `${sc.label} 是内置方案，不能删除`;
      return;
    }
    if (sc.id === this.schemaId) {
      this.hint = '先切到别的方案，再删除它';
      return;
    }
    AlertDialog.show({
      title: '删除方案',
      message: `删除「${sc.label}」？只删方案文件，码表保留（可能被别的方案共用）。`,
      primaryButton: {
        value: '取消',
        action: () => {}
      },
      secondaryButton: {
        value: '删除',
        fontColor: $r('sys.color.warning'),
        action: () => {
          const ok: boolean = removeSchema(this.ctx, sc.id);
          if (ok) {
            this.refreshSchemas();
            this.hint = `已删除 ${sc.label}`;
          } else {
            this.hint = `删除 ${sc.label} 失败（看日志）`;
          }
        }
      }
    });
  }

  /** 读随包许可文本（NOTICE/LICENSE 在 rawfile/legal 下） */
  private loadLegal(): void {
    if (this.legalText.length > 0) {
      return;
    }
    const parts: string[] = [];
    for (const name of ['legal/NOTICE.txt', 'legal/LICENSE.txt']) {
      try {
        const bytes: Uint8Array = this.ctx.resourceManager.getRawFileContentSync(name);
        parts.push(util.TextDecoder.create('utf-8').decodeWithStream(bytes));
      } catch (e) {
        parts.push(`（读取 ${name} 失败：${friendlyImportError(e as Error)}）`);
      }
    }
    this.legalText = parts.join('\n\n');
  }

  /** 存短语 + 请扩展重新部署（不部署的话 librime 还是旧词典） */
  private savePhrasesNow(): void {
    if (!savePhrases(this.ctx, this.phrasesText)) {
      this.phrasesHint = '保存失败';
      return;
    }
    const n: number = countPhrases(this.phrasesText);
    this.apply(this.next(7, 0), `已保存 ${n} 条，正在重新部署`);
  }

// ------------------------------------------------------------ 新版界面（HMOS 设计语言）
  // 说明：布局全部写在 build()/ListItem 里，不通过「带参数的 @Builder」渲染可交互控件——
  // ArkUI 的 @Builder 参数按值传入、不参与状态观察，改了 @State 后控件不会重建。

  private schemaOptions(): SelectOption[] {
    const out: SelectOption[] = [];
    for (const sc of this.schemas) {
      out.push({ value: sc.label });
    }
    return out;
  }

  /** 可删除的方案（内置不给删） */
  private deletableSchemas(): SchemaEntry[] {
    const out: SchemaEntry[] = [];
    for (const sc of this.schemas) {
      if (BUILTIN_SCHEMAS.indexOf(sc.id) < 0) {
        out.push(sc);
      }
    }
    return out;
  }

  private schemaLabel(): string {
    for (const sc of this.schemas) {
      if (sc.id === this.schemaId) {
        return sc.label;
      }
    }
    return this.schemaId;
  }

  private schemaIndex(): number {
    for (let i = 0; i < this.schemas.length; i++) {
      if (this.schemas[i].id === this.schemaId) {
        return i;
      }
    }
    return 0;
  }


  private currentSkinLabel(): string {
    return skinById(this.skinId).label;
  }


  private toggleSkins(): void {
    this.showSkins = !this.showSkins;
  }

  private toggleUserDict(): void {
    this.showUserDict = !this.showUserDict;
  }

  private togglePhrases(): void {
    this.showPhrases = !this.showPhrases;
  }

  private toggleLegal(): void {
    this.showLegal = !this.showLegal;
  }

build() {
    if (!this.privacyAcked) {
      // 首启/政策更新：整页只显示弹窗，背景里没有任何设置控件可点
      PrivacyGate({
        onAgree: () => { this.acceptPrivacy(); },
        onReject: () => { this.rejectPrivacy(); }
      })
    } else {
      Column() {
        if (this.narrow) {
          this.narrowBar()
        }
        Navigation(this.pathStack) {
          this.sideNav()
        }
        .mode(this.narrow ? NavigationMode.Stack : NavigationMode.Split)
        .navBarWidth(240)
        .hideNavBar(this.narrow)
        .hideTitleBar(true)
        .navDestination(this.pageMap)
        .layoutWeight(1)
        .width('100%')
        .backgroundColor($r('sys.color.background_secondary'))
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('sys.color.background_secondary'))
      .onAreaChange((oldValue: Area, newValue: Area) => {
        const w: number = Number(newValue.width);
        if (w > 0) {
          this.narrow = w < 600;
        }
      })
      .onKeyEvent((event: KeyEvent) => { this.handleKeyEvent(event); })
    }
  }

  // ================================================================ 骨架

  /** 窄窗口（<600vp）顶部：分类下拉，替代被收起的侧边导航 */
  @Builder narrowBar() {
    Row() {
      Text(this.navLabels[this.category])
        .fontSize($r('sys.float.ohos_id_text_size_body1'))
        .fontColor($r('sys.color.font_primary'))
        .layoutWeight(1)
      Select(this.navOptions())
        .selected(this.category)
        .value(this.navLabels[this.category])
        .font({ size: $r('sys.float.ohos_id_text_size_body2') })
        .onSelect((index: number) => { this.selectCategory(index); })
    }
    .width('100%')
    .height(52)
    .padding({ left: $r('sys.float.padding_level6'), right: $r('sys.float.padding_level6') })
    .backgroundColor($r('sys.color.comp_background_primary'))
  }

  /** 侧边导航：240vp，分组标题 + 5 项，选中态左侧 3vp 强调条 */
  @Builder sideNav() {
    Column() {
      Text('Rime 输入法')
        .fontSize($r('sys.float.ohos_id_text_size_body1'))
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
        .padding({
          left: $r('sys.float.padding_level6'),
          right: $r('sys.float.padding_level6'),
          top: $r('sys.float.padding_level8'),
          bottom: $r('sys.float.padding_level4')
        })
      List() {
        this.navGroupHeader('输入设置')
        this.navItem(0)
        this.navItem(1)
        this.navItem(2)
        this.navGroupHeader('维护')
        this.navItem(3)
        this.navItem(4)
      }
      .layoutWeight(1)
      .width('100%')
      .padding({ left: $r('sys.float.padding_level2'), right: $r('sys.float.padding_level2') })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.comp_background_primary'))
  }

  @Builder navGroupHeader(text: string) {
    Text(text)
      .fontSize($r('sys.float.ohos_id_text_size_caption'))
      .fontColor($r('sys.color.font_secondary'))
      .width('100%')
      .padding({
        left: $r('sys.float.padding_level6'),
        top: $r('sys.float.padding_level4'),
        bottom: $r('sys.float.padding_level2')
      })
  }

  @Builder navItem(index: number) {
    SettingsNavItem({
      label: this.navLabels[index],
      selected: this.category === index,
      onTap: () => { this.selectCategory(index); }
    })
      .margin({ top: 2, bottom: 2 })
  }

  /** 页头：应用名 + 版本 + 帮助入口（帮助 = 许可/隐私/协议子页） */
  @Builder titleBar() {
    Row() {
      Text('Rime 输入法 设置')
        .fontSize($r('sys.float.ohos_id_text_size_body1'))
        .fontColor($r('sys.color.font_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text('v' + this.appVersion)
        .fontSize($r('sys.float.ohos_id_text_size_caption'))
        .fontColor($r('sys.color.font_secondary'))
        .margin({ left: $r('sys.float.padding_level4') })
      Blank()
      Text('帮助')
        .fontSize($r('sys.float.ohos_id_text_size_body2'))
        .fontColor($r('sys.color.comp_background_emphasize'))
        .height(32)
        .padding({ left: $r('sys.float.padding_level4'), right: $r('sys.float.padding_level4') })
        .borderRadius($r('sys.float.corner_radius_level8'))
        .textAlign(TextAlign.Center)
        .focusable(true)
        .onClick(() => { this.openSub('legal'); })
    }
    .width('100%')
    .height(52)
    .padding({ left: $r('sys.float.padding_level8'), right: $r('sys.float.padding_level8') })
  }

  @Builder groupHeader(text: string) {
    Text(text)
      .fontSize($r('sys.float.ohos_id_text_size_caption'))
      .fontColor($r('sys.color.font_secondary'))
      .width('100%')
      .padding({
        left: $r('sys.float.padding_level2'),
        top: $r('sys.float.padding_level4'),
        bottom: $r('sys.float.padding_level2')
      })
  }

  /** 卡片：ListItemGroup 统一外观 */
  @Styles card() {
    .backgroundColor($r('sys.color.comp_background_primary'))
    .borderRadius($r('sys.float.corner_radius_level16'))
    .padding({ top: $r('sys.float.padding_level2'), bottom: $r('sys.float.padding_level2') })
    .margin({ bottom: $r('sys.float.padding_level4') })
  }

  // ================================================================ 页面分发

  @Builder pageMap(name: string) {
    if (name === 'cat0') {
      NavDestination() {
        this.catPlan()
      }
      .title(this.titleBar)
    } else if (name === 'cat1') {
      NavDestination() {
        this.catInput()
      }
      .title(this.titleBar)
    } else if (name === 'cat2') {
      NavDestination() {
        this.catLook()
      }
      .title(this.titleBar)
    } else if (name === 'cat3') {
      NavDestination() {
        this.catData()
      }
      .title(this.titleBar)
    } else if (name === 'cat4') {
      NavDestination() {
        this.catAbout()
      }
      .title(this.titleBar)
    } else if (name === 'skin') {
      NavDestination() {
        this.skinPanel()
      }
      .title('皮肤')
    } else if (name === 'dict') {
      NavDestination() {
        this.dictPanel()
      }
      .title('用户词典')
    } else if (name === 'phrases') {
      NavDestination() {
        this.phrasesPanel()
      }
      .title('自定义短语')
    } else if (name === 'legal') {
      NavDestination() {
        this.legalPanel()
      }
      .title('开源许可 / 隐私 / 用户协议')
    } else if (name === 'schema') {
      NavDestination() {
        this.schemaPanel()
      }
      .title('管理方案')
    }
  }

  // ================================================================ 分类 1：方案与词库

  @Builder catPlan() {
    List() {
      ListItemGroup({ header: this.groupHeader('方案') }) {
        ListItem() {
          PcRow({ label: '当前方案' }) {
            Select(this.schemaOptions())
              .selected(this.schemaIndex())
              .value(this.schemaLabel())
              .font({ size: $r('sys.float.ohos_id_text_size_body2') })
              .optionFont({ size: $r('sys.float.ohos_id_text_size_body2') })
              .onSelect((index: number, value: string) => {
                if (index < 0 || index >= this.schemas.length) {
                  return;
                }
                const sc: SchemaEntry = this.schemas[index];
                this.schemaId = sc.id;
                this.apply(this.next(2, 0, sc.id), '方案 ' + sc.label);
              })
          }
        }
        .gesture(LongPressGesture({ repeat: false, duration: 700 }).onAction(() => {
          this.showSchemaManage = true;
          this.openSub('schema');
        }))
        ListItem() {
          PcLinkRow({
            label: '导入方案',
            value: 'zip / yaml / txt',
            onTap: () => { this.importSchemes(); }
          })
        }
        if (this.importHint.length > 0) {
          ListItem() {
            Text(this.importHint)
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
              .maxLines(3)
              .padding({
                left: $r('sys.float.padding_level6'),
                right: $r('sys.float.padding_level6'),
                bottom: $r('sys.float.padding_level4')
              })
          }
        }
      }
      .divider({
        strokeWidth: 1,
        color: $r('sys.color.comp_divider'),
        startMargin: $r('sys.float.padding_level6'),
        endMargin: $r('sys.float.padding_level6')
      })
      .card()

      ListItemGroup({ header: this.groupHeader('词库') }) {
        ListItem() {
          PcLinkRow({
            label: '用户词典',
            value: '导出 / 互导',
            onTap: () => { this.openSub('dict'); }
          })
        }
        ListItem() {
          PcLinkRow({
            label: '自定义短语',
            value: this.phrasesHint,
            onTap: () => { this.openSub('phrases'); }
          })
        }
      }
      .divider({
        strokeWidth: 1,
        color: $r('sys.color.comp_divider'),
        startMargin: $r('sys.float.padding_level6'),
        endMargin: $r('sys.float.padding_level6')
      })
      .card()
    }
    .width('100%')
    .height('100%')
    .padding({
      left: $r('sys.float.padding_level8'),
      right: $r('sys.float.padding_level8'),
      top: $r('sys.float.padding_level4')
    })
    .backgroundColor($r('sys.color.background_secondary'))
    .scrollBar(BarState.Auto)
  }

  // ================================================================ 分类 2：输入

  @Builder catInput() {
    List() {
      ListItemGroup({ header: this.groupHeader('字形与标点') }) {
        ListItem() {
          PcRow({ label: '字形' }) {
            SegChips({
              labels: ['简体', '繁体'],
              selected: this.simplified ? 0 : 1,
              onPick: (index: number) => { this.apply(this.cur(index === 0, this.punct), index === 0 ? '简体' : '繁体'); }
            })
          }
        }
        ListItem() {
          PcRow({ label: '标点' }) {
            SegChips({
              labels: ['中文标点', '英文标点'],
              selected: this.punct ? 0 : 1,
              onPick: (index: number) => { this.apply(this.cur(this.simplified, index === 0), index === 0 ? '中文标点' : '英文标点'); }
            })
          }
        }
      }
      .divider({
        strokeWidth: 1,
        color: $r('sys.color.comp_divider'),
        startMargin: $r('sys.float.padding_level6'),
        endMargin: $r('sys.float.padding_level6')
      })
      .card()

      ListItemGroup({ header: this.groupHeader('输入行为') }) {
        ListItem() {
          PcRow({ label: '显示注释' }) {
            Toggle({ type: ToggleType.Switch, isOn: this.commentOn })
              .onChange((isOn: boolean) => {
                if (isOn === this.commentOn) {
                  return;
                }
                this.apply(this.next(5, isOn ? 1 : 0), isOn ? '显示注释' : '隐藏注释');
              })
          }
        }
        ListItem() {
          PcRow({ label: '学习' }) {
            Toggle({ type: ToggleType.Switch, isOn: this.learnOn })
              .onChange((isOn: boolean) => {
                if (isOn === this.learnOn) {
                  return;
                }
                this.apply(this.next(6, isOn ? 1 : 0), isOn ? '已开启学习' : '已关闭学习');
              })
          }
        }
        ListItem() {
          PcLinkRow({
            label: '导入 Rime 配置',
            value: '.custom.yaml',
            onTap: () => { this.importRimeConfig(); }
          })
        }
        if (this.configHint.length > 0) {
          ListItem() {
            Text(this.configHint)
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
              .maxLines(3)
              .padding({
                left: $r('sys.float.padding_level6'),
                right: $r('sys.float.padding_level6'),
                bottom: $r('sys.float.padding_level4')
              })
          }
        }
      }
      .divider({
        strokeWidth: 1,
        color: $r('sys.color.comp_divider'),
        startMargin: $r('sys.float.padding_level6'),
        endMargin: $r('sys.float.padding_level6')
      })
      .card()
    }
    .width('100%')
    .height('100%')
    .padding({
      left: $r('sys.float.padding_level8'),
      right: $r('sys.float.padding_level8'),
      top: $r('sys.float.padding_level4')
    })
    .backgroundColor($r('sys.color.background_secondary'))
    .scrollBar(BarState.Auto)
  }

  // ================================================================ 分类 3：外观

  @Builder catLook() {
    List() {
      ListItemGroup({ header: this.groupHeader('皮肤') }) {
        ListItem() {
          PcLinkRow({
            label: '皮肤',
            value: this.currentSkinLabel(),
            onTap: () => { this.openSub('skin'); }
          })
        }
      }
      .divider({
        strokeWidth: 1,
        color: $r('sys.color.comp_divider'),
        startMargin: $r('sys.float.padding_level6'),
        endMargin: $r('sys.float.padding_level6')
      })
      .card()

      ListItemGroup({ header: this.groupHeader('窗口与排版') }) {
        ListItem() {
          PcRow({ label: '明暗' }) {
            SegChips({
              labels: ['跟随系统', '浅色', '深色'],
              selected: this.darkMode === DARK_AUTO ? 0 : (this.darkMode === 'light' ? 1 : 2),
              onPick: (index: number) => {
                const mode: string = index === 0 ? DARK_AUTO : (index === 1 ? 'light' : 'dark');
                this.apply(this.next(3, 0, '', mode), index === 0 ? '跟随系统' : (index === 1 ? '浅色' : '深色'));
              }
            })
          }
        }
        ListItem() {
          PcRow({ label: '排布' }) {
            SegChips({
              labels: ['横排', '竖排'],
              selected: this.layout === LAYOUT_HORIZONTAL ? 0 : 1,
              onPick: (index: number) => {
                const lay: string = index === 0 ? LAYOUT_HORIZONTAL : LAYOUT_VERTICAL;
                this.apply(this.next(4, 0, '', undefined, lay), index === 0 ? '横排' : '竖排');
              }
            })
          }
        }
        ListItem() {
          PcRow({ label: '每页候选', hint: String(this.candidateLimit) }) {
            Slider({ value: this.candidateLimit, min: 1, max: 9, step: 1, style: SliderStyle.OutSet })
              .width(160)
              .onChange((value: number, mode: SliderChangeMode) => {
                if (mode === SliderChangeMode.End) {
                  this.apply(this.next(0, Math.round(value)), '每页候选');
                }
              })
          }
        }
        ListItem() {
          PcRow({ label: '候选字号', hint: String(this.fontSize) }) {
            Slider({ value: this.fontSize, min: 12, max: 24, step: 1, style: SliderStyle.OutSet })
              .width(160)
              .onChange((value: number, mode: SliderChangeMode) => {
                if (mode === SliderChangeMode.End) {
                  this.apply(this.next(1, Math.round(value)), '候选字号');
                }
              })
          }
        }
      }
      .divider({
        strokeWidth: 1,
        color: $r('sys.color.comp_divider'),
        startMargin: $r('sys.float.padding_level6'),
        endMargin: $r('sys.float.padding_level6')
      })
      .card()
    }
    .width('100%')
    .height('100%')
    .padding({
      left: $r('sys.float.padding_level8'),
      right: $r('sys.float.padding_level8'),
      top: $r('sys.float.padding_level4')
    })
    .backgroundColor($r('sys.color.background_secondary'))
    .scrollBar(BarState.Auto)
  }

  // ================================================================ 分类 4：数据

  @Builder catData() {
    List() {
      ListItemGroup({ header: this.groupHeader('数据') }) {
        ListItem() {
          PcLinkRow({
            label: '导出整库目录',
            value: 'rime-user',
            onTap: () => {
              const dir: string = exportUserDict(this.ctx);
              this.hint = dir.length > 0 ? `已导出到 ${dir}` : '还没有学习记录（没有 .userdb）';
            }
          })
        }
        ListItem() {
          PcLinkRow({
            label: '重新部署',
            value: '编译词库',
            onTap: () => { this.maintain('redeploy'); }
          })
        }
      }
      .divider({
        strokeWidth: 1,
        color: $r('sys.color.comp_divider'),
        startMargin: $r('sys.float.padding_level6'),
        endMargin: $r('sys.float.padding_level6')
      })
      .card()

      // 危险操作：独立卡片 + 二次确认
      ListItemGroup({ header: this.groupHeader('危险操作') }) {
        ListItem() {
          PcLinkRow({
            label: '清空学习记录',
            value: '不可恢复',
            danger: true,
            onTap: () => { this.confirmMaintain('clear', '清空学习记录'); }
          })
        }
        ListItem() {
          PcLinkRow({
            label: '重置并重装数据',
            value: '重新拷贝随包词库',
            danger: true,
            onTap: () => { this.confirmMaintain('reset', '重置并重装数据'); }
          })
        }
        ListItem() {
          PcLinkRow({
            label: '恢复默认设置',
            value: '清空自定义',
            danger: true,
            onTap: () => {
              AlertDialog.show({
                title: '恢复默认设置',
                message: '会清空候选数/字号/皮肤/方案等所有自定义设置，确定继续？',
                primaryButton: { value: '取消', action: () => {} },
                secondaryButton: {
                  value: '恢复',
                  fontColor: $r('sys.color.warning'),
                  action: () => {
                    resetSettings(this.ctx);
                    this.hint = '已恢复默认';
                    this.reload();
                  }
                }
              });
            }
          })
        }
      }
      .divider({
        strokeWidth: 1,
        color: $r('sys.color.comp_divider'),
        startMargin: $r('sys.float.padding_level6'),
        endMargin: $r('sys.float.padding_level6')
      })
      .card()

      if (this.hint.length > 0) {
        ListItem() {
          Text(this.hint)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .maxLines(3)
            .padding({
              left: $r('sys.float.padding_level6'),
              right: $r('sys.float.padding_level6'),
              top: $r('sys.float.padding_level4')
            })
        }
      }
    }
    .width('100%')
    .height('100%')
    .padding({
      left: $r('sys.float.padding_level8'),
      right: $r('sys.float.padding_level8'),
      top: $r('sys.float.padding_level4')
    })
    .backgroundColor($r('sys.color.background_secondary'))
    .scrollBar(BarState.Auto)
  }

  // ================================================================ 分类 5：关于

  @Builder catAbout() {
    List() {
      ListItemGroup({ header: this.groupHeader('关于') }) {
        ListItem() {
          PcRow({ label: '版本' }) {
            Text(this.appVersion)
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .fontColor($r('sys.color.font_secondary'))
          }
        }
        ListItem() {
          PcLinkRow({
            label: '开源许可与第三方声明',
            onTap: () => { this.openSub('legal'); }
          })
        }
        ListItem() {
          PcLinkRow({
            label: '隐私政策',
            onTap: () => { this.openUrl(PRIVACY_URL); }
          })
        }
        ListItem() {
          PcLinkRow({
            label: '用户协议',
            onTap: () => { this.openUrl(TERMS_URL); }
          })
        }
        ListItem() {
          PcRow({ label: 'Lua 插件自检' }) {
            Text(this.luaProbe)
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
      }
      .divider({
        strokeWidth: 1,
        color: $r('sys.color.comp_divider'),
        startMargin: $r('sys.float.padding_level6'),
        endMargin: $r('sys.float.padding_level6')
      })
      .card()
    }
    .width('100%')
    .height('100%')
    .padding({
      left: $r('sys.float.padding_level8'),
      right: $r('sys.float.padding_level8'),
      top: $r('sys.float.padding_level4')
    })
    .backgroundColor($r('sys.color.background_secondary'))
    .scrollBar(BarState.Auto)
  }

  // ================================================================ 子页：皮肤

  @Builder skinPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
          ForEach(this.skins, (sk: Skin) => {
            Column() {
              Text(sk.label)
                .fontSize($r('sys.float.ohos_id_text_size_caption'))
                .fontColor(sk.text)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Text(sk.id)
                .fontSize($r('sys.float.ohos_id_text_size_caption'))
                .fontColor($r('sys.color.font_tertiary'))
                .margin({ top: 2 })
            }
            .width('31%')
            .height(56)
            .margin({ right: '3.5%', bottom: $r('sys.float.padding_level2') })
            .justifyContent(FlexAlign.Center)
            .backgroundColor(sk.back)
            .borderRadius($r('sys.float.corner_radius_level8'))
            .border({
              width: this.skinId === sk.id ? 2 : 1,
              color: this.skinId === sk.id ? sk.accent : $r('sys.color.comp_divider')
            })
            .focusable(true)
            .onClick(() => {
              this.selectSkin(sk.id);
              this.hint = '皮肤 ' + sk.label;
            })
          }, (sk: Skin) => sk.id)
        }
        .width('100%')

        Row({ space: $r('sys.float.padding_level2') }) {
          Button('导入皮肤')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .onClick(() => { this.importSkin(); })
          Button('复制为自定义')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.copyCurrentSkin(); })
        }
        .width('100%')

        if (this.isCustomSkin()) {
          Text('改色（#RRGGBB，保存后立即生效）')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .margin({ top: $r('sys.float.padding_level4') })
          Row({ space: $r('sys.float.padding_level2') }) {
            Text('背景')
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .width(44)
            TextInput({ text: this.editBack, placeholder: '#RRGGBB' })
              .layoutWeight(1)
              .height(36)
              .onChange((v: string) => { this.editBack = v; })
          }.width('100%')
          Row({ space: $r('sys.float.padding_level2') }) {
            Text('文字')
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .width(44)
            TextInput({ text: this.editText, placeholder: '#RRGGBB' })
              .layoutWeight(1)
              .height(36)
              .onChange((v: string) => { this.editText = v; })
          }.width('100%')
          Row({ space: $r('sys.float.padding_level2') }) {
            Text('高亮字')
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .width(44)
            TextInput({ text: this.editAccent, placeholder: '#RRGGBB' })
              .layoutWeight(1)
              .height(36)
              .onChange((v: string) => { this.editAccent = v; })
          }.width('100%')
          Row({ space: $r('sys.float.padding_level2') }) {
            Text('高亮底')
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .width(44)
            TextInput({ text: this.editHilite, placeholder: '#RRGGBB' })
              .layoutWeight(1)
              .height(36)
              .onChange((v: string) => { this.editHilite = v; })
          }.width('100%')
          Button('保存颜色')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .width('100%')
            .onClick(() => { this.saveSkinEdit(); })
        }
        if (this.skinHint.length > 0) {
          Text(this.skinHint)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.warning'))
            .width('100%')
        }
        Text('内置：浅色 / 棕褐 / 深色 / 墨黑 + 小狼毫 Apathy / Aqua / Lost Temple；导入的皮肤存到 files/rime-user/skin/。')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
    .scrollBar(BarState.Auto)
  }

  // ================================================================ 子页：用户词典

  @Builder dictPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        Row({ space: $r('sys.float.padding_level2') }) {
          Button('导出官方文本')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .onClick(() => { this.requestUserDict('export'); })
          Button('备份快照')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.requestUserDict('backup'); })
        }.width('100%')
        TextInput({ placeholder: '粘贴 *.userdb.txt 内容（文字\\t编码\\t权重\\t次数）' })
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .width('100%')
          .height(36)
          .onChange((v: string) => { this.importText = v; })
        Row({ space: $r('sys.float.padding_level2') }) {
          Button('导入（合并）')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .onClick(() => { this.requestUserDict('import'); })
          Text(this.userDictHint)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .layoutWeight(1)
            .maxLines(3)
        }.width('100%')
        Text('导出产物在 files/export/ 下，可拷到电脑用 rime_dict_manager -i 导入；反之亦然。')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
        // 隐藏的会话唤起器：点导出/导入后聚焦它，系统会拉起输入法扩展进程执行请求
        TextInput({ text: '' }).id('udSessionStarter').width(1).height(1).opacity(0)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
  }

  // ================================================================ 子页：自定义短语

  @Builder phrasesPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        Text('每行一条：文字<Tab>编码[<Tab>权重]。例如「谢谢<Tab>shsh」；改完点下面按钮重新部署。')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
        TextArea({ text: this.phrasesText, placeholder: '谢谢	shsh' })
          .width('100%')
          .height(240)
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .onChange((value: string) => { this.phrasesText = value; })
        Row({ space: $r('sys.float.padding_level2') }) {
          Button('保存并重新部署')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .onClick(() => { this.savePhrasesNow(); })
          Button('重新载入')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => {
              this.reloadPhrases();
              this.phrasesHint = '已重新载入';
            })
        }.width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
  }

  // ================================================================ 子页：许可 / 隐私 / 协议

  @Builder legalPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        Text(this.legalText.length > 0 ? this.legalText : '正在读取…')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
          .lineHeight(20)
        Row({ space: $r('sys.float.padding_level2') }) {
          Button('重新读取')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.legalText = ''; this.loadLegal(); this.aboutHint = '已重新读取'; })
          Text(this.aboutHint)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
        }.width('100%')
        Text('本项目代码 BSD-3-Clause；引擎 librime BSD-3-Clause；随包方案/词库来自 rime 官方仓库，' +
          '辅助码码表来自 rime-zrm（GPL-3.0，仅作数据文件分发）。')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
        Row({ space: $r('sys.float.padding_level2') }) {
          Button('隐私政策')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .onClick(() => { this.openUrl(PRIVACY_URL); })
          Button('用户协议')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.openUrl(TERMS_URL); })
        }.width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
    .scrollBar(BarState.Auto)
  }

  // ================================================================ 子页：管理方案（删除导入方案）

  @Builder schemaPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        Text('长按「当前方案」行或点这里进入。内置方案不可删除；删除只删方案文件，码表保留。')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
        if (this.deletableSchemas().length === 0) {
          Text('没有可删除的导入方案')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .padding({ top: $r('sys.float.padding_level4') })
        } else {
          ForEach(this.deletableSchemas(), (sc: SchemaEntry) => {
            Row() {
              Text(sc.label)
                .fontSize($r('sys.float.ohos_id_text_size_body1'))
                .fontColor($r('sys.color.font_primary'))
                .layoutWeight(1)
              Text('删除')
                .fontSize($r('sys.float.ohos_id_text_size_caption'))
                .fontColor($r('sys.color.warning'))
            }
            .width('100%')
            .height(48)
            .padding({ left: $r('sys.float.padding_level6'), right: $r('sys.float.padding_level6') })
            .borderRadius($r('sys.float.corner_radius_level8'))
            .backgroundColor($r('sys.color.comp_background_primary'))
            .focusable(true)
            .onClick(() => { this.confirmRemoveSchema(sc); })
          }, (sc: SchemaEntry) => sc.id)
        }
        Button('导入方案')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .height(32)
          .width('100%')
          .margin({ top: $r('sys.float.padding_level4') })
          .onClick(() => { this.importSchemes(); })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
    .scrollBar(BarState.Auto)
  }

  // ================================================================ 交互辅助

  private navOptions(): SelectOption[] {
    const out: SelectOption[] = [];
    for (const label of this.navLabels) {
      out.push({ value: label });
    }
    return out;
  }

  /** Ctrl+1..5 切分类；Esc 从子页返回 */
  private handleKeyEvent(event: KeyEvent): void {
    if (event.keyCode === KeyCode.KEYCODE_ESCAPE) {
      if (this.pathStack.size() > 1) {
        this.pathStack.pop();
        event.stopPropagation();
      }
      return;
    }
    let ctrl: boolean = false;
    if (event.getModifierKeyState !== undefined) {
      ctrl = event.getModifierKeyState(['Ctrl']);
    }
    if (!ctrl) {
      return;
    }
    const index: number = event.keyCode - KeyCode.KEYCODE_1;
    if (index >= 0 && index < this.navLabels.length) {
      this.selectCategory(index);
      event.stopPropagation();
    }
  }

  private selectCategory(index: number): void {
    const i: number = Math.max(0, Math.min(index, this.navLabels.length - 1));
    this.category = i;
    this.showSchemaManage = false;
    this.pathStack.clear();
    this.pathStack.pushPathByName(this.navKeys[i], '');
  }

  private openSub(name: string): void {
    this.pathStack.pushPathByName(name, '');
  }

  private confirmMaintain(kind: string, title: string): void {
    AlertDialog.show({
      title: title,
      message: '该操作会立即下发到输入法进程，无法撤销，确定继续？',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '继续',
        fontColor: $r('sys.color.warning'),
        action: () => { this.maintain(kind); }
      }
    });
  }
}
