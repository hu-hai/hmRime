/**
 * 独立设置窗口（普通 UIAbility 窗口，不依附输入框/宿主应用）。
 *
 * 注意：这里刻意不使用「带参数的 @Builder」来渲染可交互控件。
 * ArkUI 的 @Builder 参数是按值传入、不参与状态观察的，改了 @State 之后
 * Builder 里的高亮/数字不会重建（表现就是「点了没反应，重开才变」）。
 * 所以所有依赖状态的控件都直接写在 build() 里，让依赖绑定生效。
 */
// Want / OpenLinkOptions：拉起文件管理器定位目录时构造 Want 与 Deep Link 参数
import { common, bundleManager, Want, OpenLinkOptions } from '@kit.AbilityKit';
// 「复制路径」走系统粘贴板（不申请权限，也不需要拉起文件管理器）
import { pasteboard, BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  loadSettings, saveSettings, resetSettings, currentSettings, publishSettings, subscribeSettingsRequest, subscribeSnapshot, adoptSettings, requestSettings,
  RimeSettings, LAYOUT_HORIZONTAL, LAYOUT_VERTICAL,
  ALL_FUZZY_GROUPS, parseFuzzyGroups, fuzzyGroupsOf } from '../common/Settings';
import { RimeEngine, SCHEMAS, ENABLED_SCHEMAS, SchemaInfo } from '../common/RimeEngine';
import { allSkins, Skin, loadSkinId, saveSkinId, loadCustomSkins, skinById, colorsOf,
  parseSkinText, missingSkinFields, saveCustomSkin, copyAsCustom, skinText, writeSkinRaw,
  writableSkinId, rememberSkinColors, deleteCustomSkin, renameCustomSkin } from '../common/Skin';
import { loadPhrases, savePhrases, countPhrases } from '../common/Phrases';
import { exportUserDict } from '../common/Backup';
import { UserDictRequest, UserDictResult, writeRequest, readResult, saveImportText } from '../common/UserDict';
import { scanSchemas, pickSchemeFiles, importSchemeFiles, ImportReport, ImportedDict, SchemaEntry, removeSchema,
  friendlyImportError, pickConfigFile, importConfigFile, fileNameFromUri, ConfigImportResult,
  bundledSchemas, BundledSchema, allSchemaEntries, applyFuzzyGroupsSetting, applyQuickInputSetting,
  applyAuxSetting } from '../common/SchemeImport';
import { DictApplyMeta, listImportedDicts, currentDictApply, applyImportedDict, restoreSchemaDict,
  dictStatusLabel } from '../common/DictApply';
import { prepareSharedDir } from '../common/SharedDir';
import { util } from '@kit.ArkTS';
import { readTextOrEmpty } from '../common/RimeConfigWriter';
import fs from '@ohos.file.fs';
import { picker } from '@kit.CoreFileKit';
// promptAction：轻提示。注：CopyOptions 是 ArkUI 全局枚举，不能从 @kit.ArkUI import
import { promptAction } from '@kit.ArkUI';
import libhmrime from 'libhmrime.so';
// 合规链接统一在 common/Links.ets 里维护（华为要求：不得指向 GitHub/博客/云笔记）
// 用户协议已改应用内页（rawfile/legal/terms.txt），这里只留外部托管的隐私政策
import { PRIVACY_URL } from '../common/Links';
// 鸿蒙 PC 规范：键盘事件判定用 KeyCode（Esc 返回子页），不用 keyText
import { KeyCode } from '@kit.InputKit';
// 启用引导的「输入法启用状态 / 当前输入法」检测（不可用时降级显示「无法检测」）
import { inputMethod } from '@kit.IMEKit';
// 设置页的行组件（hover + focusable + 焦点描边；危险操作红字）在 pages/settings/ 下
import { PcRow, PcLinkRow, SegChips, SettingsNavItem } from './settings/SettingRow';
import { SkinPreview } from './settings/SkinPreview';
// 高级配置的界面 API（engine-data，22eedf2）：路径只能是扩展进程视角，设置页不自己拼
import {
  customDirView as customDirViewApi,
  listCustomFiles as listCustomFilesApi,
  ensureCustomSamples as ensureCustomSamplesApi,
  exportCustomZip as exportCustomZipApi,
  exportCustomDirToDownload
} from '../common/CustomDir';
import { AuxTableInfo, AuxActionResult, AuxImportResult, listAuxTables, readAuxTable, importAuxTable, saveAuxTable, deleteAuxTable, applyAuxDictSetting } from '../common/AuxCode';
import { DeployStatus, readDeployStatus } from '../common/DeployStatus';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/SettingsPage';
const CUSTOM_LIST_W: number = 260;
const CUSTOM_LIST_H: number = 168;
const DARK_AUTO = 'auto';
/** 版本号展示的兜底值：正常从 bundleManager 读，读不到时用它 */
const APP_VERSION_FALLBACK = '1.0.0';
/** rime/MANIFEST.json 里只关心数据版本 */
interface ManifestData {
  dataVersion?: string;
}
/** 帮助页「概念说明」一行 */
interface HelpConcept {
  name: string;
  what: string;
  where: string;
  when: string;
}
/** 启用与排障子页的步骤文案（「复制启用步骤」原样复制这一段） */
const GUIDE_STEPS: string = '1. 打开系统「设置 → 输入法」；\n' +
  '2. 在输入法列表启用「橙子输入法」；\n' +
  '3. 切换为当前输入法，在任意输入框聚焦；屏幕出现「中 / Ω / ⚙」状态条即表示生效。\n' +
  '4. 备注：基础访问模式限制剪贴板等能力，需要时在系统输入法设置里切换「完整体验模式」。';

@Entry
@Component
struct Settings {
  /** 版本号（bundleManager 读的是真实 versionName，不再写死） */
  @State appVersion: string = APP_VERSION_FALLBACK;
  @State candidateLimit: number = 5;
  @State sliderCandidate: number = 5;
  @State sliderFontSize: number = 16;
  @State fontSize: number = 17;
  @State darkMode: string = DARK_AUTO;
  @State simplified: boolean = true;
  @State punct: boolean = true;
  @State skinId: string = 'light';
  /** 左栏皮肤行鼠标悬停的 id；空串表示没有悬停（选中行不受它影响） */
  @State hoverSkinId: string = '';
  /** 左栏皮肤行按下的 id（鼠标按下/触摸按下，抬起即清），仅做按压反馈 */
  @State pressedSkinId: string = '';
  /** 左栏皮肤行键盘焦点的 id（Tab 进入时画描边，Enter 应用） */
  @State focusedSkinId: string = '';
  @State skins: Skin[] = allSkins();
  /** 皮肤导入/复制/编辑的提示与编辑框 */
  @State skinHint: string = '';
  /** 当前皮肤的 YAML 文本（右侧编辑区）；选中/保存后刷新 */
  @State skinYaml: string = '';
  /** YAML 校验失败原因，空串表示没错 */
  @State yamlError: string = '';
  /** 预览用深色还是浅色配色 */
  @State previewDark: boolean = false;
  /** 重命名：展开输入框的标记与草稿 */
  @State renameOpen: boolean = false;
  @State renameDraft: string = '';
  /** 候选排布：horizontal 横排 / vertical 竖排 */
  @State layout: string = LAYOUT_HORIZONTAL;
  @State schemaId: string = 'luna_pinyin';
  @State ascii: boolean = false;
  /** 全角/半角（librime full_shape），默认半角 */
  @State fullShape: boolean = false;
  @State hint: string = '';
  /** 启用与排障子页：检测结果与提示 */
  @State imeEnabled: string = '检测中…';
  @State currentIme: string = '未知（在输入框聚焦后自动更新）';
  @State dataVersion: string = '读取中…';
  @State guideHint: string = '';
  /** imeChange 监听只注册一次 */
  private imeWatchBound: boolean = false;
  /** 高级配置子页：文件清单 / 当前文件 / 只读内容（改 yaml 后点「重新载入」刷新） */
  @State customFiles: string[] = [];
  @State selectedFile: string = '';
  @State fileContent: string = '';
  @State fileNote: string = '';
  @State fileErr: string = '';
  /** 子页可用宽度（onAreaChange 更新）：<800vp 上下排，否则左右两栏 */
  @State customPanelWidth: number = 1000;
  /** 候选注释（辅助码方案里显示编码）：原来是写死的 false，导致没有开关 */
  @State commentOn: boolean = false;
  /** 用户词学习开关（librime user_dict） */
  @State learnOn: boolean = true;
  /** 快捷输入总开关（date/time/week/rmb） */
  @State quickInputOn: boolean = true;
  /** 辅助码筛选总开关（首版固定自然码表） */
  @State auxCodeOn: boolean = false;
  @State auxDictName: string = 'ZRM_Aux-code_4.3';
  @State auxTables: AuxTableInfo[] = [];
  @State auxEditName: string = '';
  @State auxEditText: string = '';
  @State auxHint: string = '';
  /** 有改动尚未确认部署生效 */
  @State pendingDeploy: boolean = false;
  /** 部署请求已发出、短暂显示进行中 */
  @State deploying: boolean = false;
  /** 部署完成后短暂显示成功态 */
  @State deployDone: boolean = false;
  /** 真实部署失败原因 */
  @State deployError: string = '';
  private deployTimer: number = -1;
  private deployPollTimer: number = -1;
  private deploySeqWanted: number = -1;
  /** 模糊音分组（规范串，空 = 关闭） */
  @State fuzzyGroups: string = '';
  /** 模糊音开关改完后等扩展进程重新部署：期间禁用全部开关（进度由全局 pendingBanner 展示） */
  @State fuzzyDeploying: boolean = false;
  /** 状态条显隐（只 saveSettings，扩展进程自己 show/hide） */
  @State showStatusBar: boolean = true;
  /** 自定义短语文本（内容来自 rime-user/custom_phrase.txt） */
  @State phrasesText: string = '';
  @State phrasesHint: string = '';
  private ctx: common.Context = getContext(this) as common.Context;
  /** 用户词互导：用户粘贴的官方文本 + 最近一次结果 */
  @State importText: string = '';
  @State userDictHint: string = '';
  /** 输入方案列表（含导入的外部方案；空则回落到内置 SCHEMAS） */
  @State schemas: SchemaEntry[] = [];
  /** 全量方案（内置+随包+导入），统一列表渲染用 */
  @State allSchemas: SchemaEntry[] = [];
  /** 当前实际生效的方案 id（注册表镜像，引擎为权威） */
  @State activeSchemaId: string = '';
  /** 方案列表行的 hover / 焦点 id */
  @State hoverSchemaId: string = '';
  @State focusSchemaId: string = '';
  /**
   * 随包但还没部署的方案（rawfile 里有、部署目录里没有，scanSchemas 扫不到）。
   * 例如「笔画」：设置页在扩展进程之外，看不到扩展进程的部署目录，只能靠 engine-data
   * 的 bundledSchemas() 提供清单。选中它走和已部署方案完全相同的切换路径。
   */
  @State bundled: BundledSchema[] = [];
  /** 「随包方案」卡片行的 hover / 焦点 id（复用皮肤行的电脑端交互样式） */
  @State hoverBundledId: string = '';
  @State focusedBundledId: string = '';
  /** 自定义配置内容页返回键的 hover / 焦点态 */
  @State backHovered: boolean = false;
  @State backFocused: boolean = false;
  /** 外部方案导入结果 */
  @State importHint: string = '';
  /** 当前方案词库状态（默认 / 已合并 N 个 / 已替换），与「词库」子页共用 */
  @State dictStatus: string = '默认';
  /** rime-user 下可应用的基础词库 */
  @State importedDicts: ImportedDict[] = [];
  /** 当前方案的词库应用元数据（null = 默认） */
  @State dictMeta: DictApplyMeta | null = null;
  /** 词库操作最近一次结果 */
  @State dictHint: string = '';
  /** Rime 配置文件导入结果（default.custom.yaml / weasel.custom.yaml 等） */
  @State configHint: string = '';
  /** 「关于」页的许可文本（rawfile/legal 下随包分发） */
  @State legalText: string = '';
  /** 《用户协议》正文（rawfile/legal/terms.txt，应用内页展示，不再跳浏览器） */
  @State termsText: string = '';
  /** terms.txt 是否已成功读过（失败时保持 false，下次进页面重试） */
  private termsLoaded: boolean = false;
  @State aboutHint: string = '';
  /** 引擎组件自检结果（lua 插件是否注册），只用于诊断，不改任何行为 */
  @State luaProbe: string = '检测中…';
  /** 卡片内的展开面板（皮肤 / 用户词 / 短语 / 许可全文） */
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
  private readonly helpConcepts: HelpConcept[] = [
    { name: '输入方案', what: 'Rime 的 .schema.yaml 方案，决定拼音/双拼等输入规则',
      where: '「输入方案」页导入或切换', when: '切换/导入后部署完成生效' },
    { name: '基础词库', what: '方案的 .dict.yaml 词库，提供候选词',
      where: '「基础词库」页合并/替换/恢复', when: '应用后重新部署约几秒' },
    { name: '用户词', what: '打字学习到的词（.userdb）',
      where: '「用户词」页导出/导入/清空', when: '导入或清空后重新部署' },
    { name: '自定义短语', what: '固定的输入→输出映射',
      where: '「自定义短语」页编辑', when: '保存后重新部署' },
    { name: '辅助码', what: '按 ; 用辅助码筛选候选，;; 不学习',
      where: '「辅助码」页开关、选表、编辑或导入', when: '切换后重新部署' },
    { name: '高级配置', what: '直接覆盖默认配置的 .custom.yaml',
      where: '「数据 → 高级配置」页', when: '导入/编辑后点重新部署' }
  ];

  aboutToAppear(): void {
    this.appVersion = this.readVersionName();
    // 隐私声明交给平台隐私托管（华为 AGC 审核要求），本页不再做首启隐私弹窗：
    // 打开页面即初始化设置/引擎，无「未同意」门槛。
    this.startup();
    this.bindImeWatch();
    // 首屏落在「方案与词库」；导航栈在 Navigation 挂载前 push 也有效（栈由 NavPathStack 持有）
    this.selectCategory(0);
  }

  aboutToDisappear(): void {
    if (this.deployPollTimer >= 0) {
      clearInterval(this.deployPollTimer);
      this.deployPollTimer = -1;
    }
    if (this.deployTimer >= 0) {
      clearTimeout(this.deployTimer);
      this.deployTimer = -1;
    }
  }

  /** 订阅输入法切换事件（只注册一次）；API 不可用时静默降级 */
  private bindImeWatch(): void {
    if (this.imeWatchBound) {
      return;
    }
    this.imeWatchBound = true;
    try {
      const setting: inputMethod.InputMethodSetting = inputMethod.getSetting();
      setting.on('imeChange', (prop: inputMethod.InputMethodProperty) => {
        const s: string = JSON.stringify(prop);
        this.currentIme = s.indexOf('org.hmrime.ime') >= 0 ? '橙子输入法' : '其他输入法';
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'imeChange watch failed: %{public}s', (e as Error).message);
      this.currentIme = '无法检测';
    }
  }

  /** 启用引导打开前先刷新检测结果：启用列表（异步）+ 数据版本（同步读 rawfile） */
  private loadGuideStatus(): void {
    try {
      const setting: inputMethod.InputMethodSetting = inputMethod.getSetting();
      this.imeEnabled = '检测中…';
      setting.getInputMethods(true).then((list: inputMethod.InputMethodProperty[]) => {
        const s: string = JSON.stringify(list);
        this.imeEnabled = s.indexOf('org.hmrime.ime') >= 0 ? '已启用' : '未启用';
      }).catch((e: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'getInputMethods failed: %{public}d', e.code);
        this.imeEnabled = '无法检测';
      });
    } catch (e) {
      this.imeEnabled = '无法检测';
    }
    try {
      const bytes: Uint8Array = this.ctx.resourceManager.getRawFileContentSync('rime/MANIFEST.json');
      const text: string = util.TextDecoder.create('utf-8').decodeToString(bytes);
      const m: ManifestData = JSON.parse(text) as ManifestData;
      this.dataVersion = m.dataVersion !== undefined ? m.dataVersion : '未知';
    } catch (e) {
      this.dataVersion = '读取失败';
    }
  }

  private openGuide(): void {
    this.guideHint = '';
    this.loadGuideStatus();
    this.openSub('help');
  }

  /** 设置页各处「复制」统一走系统粘贴板（无权限申请） */
  private copyText(text: string, okMsg: string): void {
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.guideHint = okMsg;
      }).catch((e: BusinessError) => {
        this.guideHint = '复制失败：' + e.message;
      });
    } catch (e) {
      this.guideHint = '复制失败：' + (e as Error).message;
    }
  }

  private copyGuideSteps(): void {
    this.copyText(GUIDE_STEPS, '已复制启用步骤');
  }

  /** 诊断信息按行拼接（纯文本，方便贴给开发者） */
  private diagnosticText(): string {
    return [
      '应用版本：' + this.appVersion,
      '输入法启用状态：' + this.imeEnabled,
      '当前输入法：' + this.currentIme,
      '数据版本：' + this.dataVersion,
      '当前方案：' + this.currentSchemaDisplay(),
      '候选数：' + this.candidateLimit,
      '字号：' + this.fontSize,
      '全角状态：' + (this.fullShape ? '全角' : '半角'),
      'Lua 自检：' + this.luaProbe
    ].join('\n');
  }

  private copyDiagnostics(): void {
    this.copyText(this.diagnosticText(), '已复制诊断信息');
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

  /** 原「同意隐私政策后」才执行的启动逻辑；现在无门槛，aboutToAppear 直接调用 */
  private startup(): void {
    subscribeSettingsRequest(() => {
      publishSettings(currentSettings());
      this.loadLegal();
      // 与许可正文同一时机预读协议正文：进「用户协议」子页立刻有内容
      this.loadTerms();
    });
    // 扩展进程才是设置的真正持有者：打开页面先要一份快照，
    // 否则本页显示的是自己沙箱里的旧文件（真机症状：这里显示 5 个候选 / 麻薯，实际打字却是默认值）
    subscribeSnapshot((next: RimeSettings) => {
      adoptSettings(next);
      this.reload();
    });
    // 先解析共享沙箱（data-group-id），再读设置：否则会先读私有根（filesDir）里的旧文件，
    // 与扩展进程（组目录）看到的不一致 —— 真机「当前方案显示 cangjie5、实际是自然码」就是这。
    prepareSharedDir(this.ctx).then(() => {
      requestSettings();
      this.reload();
    }).catch(() => {
      requestSettings();
      this.reload();
    });
    // 诊断用：setup() 注册模块后查 lua_translator / lua_filter 是否在 registry 里。
    // 原在 EntryAbility.onCreate 做（那时属"同意前动引擎"）；现在无隐私门槛，直接在启动段执行。
    try {
      this.luaProbe = libhmrime.probeLua();
      this.writeLuaProbe();
    } catch (e) {
      this.luaProbe = '检测失败';
    }
  }

  /**
   * lua 自检结果落一份到 filesDir：设备上 hilog 常被过滤，文件是唯一可读证据。
   * 只在 startup() 里调用（即打开设置页时写一次）。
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

  /**
   * 高级配置（扩展进程视角）绝对路径：统一由 common/CustomDir.customDirView() 给出，
   * 设置页不自己拼 /data/storage/... 绝对路径。接口异常时返回空串，卡片显示提示文案。
   */
  private customDirView(): string {
    try {
      return customDirViewApi();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'customDirView failed: %{public}s', (e as Error).message);
      return '';
    }
  }

  /**
   * 用系统浏览器打开外部托管页面（如 AGC 托管的《隐私政策》）。
   * 以前由首启弹窗组件提供，弹窗删除后在本页内联实现；拉起失败只记日志，不影响页面。
   */
  private openUrl(url: string): void {
    const ctx: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    const want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: url
    };
    ctx.startAbility(want).then(() => {
      hilog.info(DOMAIN, TAG, 'opened %{public}s', url);
    }).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'open %{public}s failed: %{public}d', url, err.code);
    });
  }

  /** 打开「用户协议」子页（应用内页面，可滚动 + 系统返回）；先确保正文已读 */
  private openTerms(): void {
    this.loadTerms();
    this.pathStack.pushPath({ name: 'terms' });
  }

  private reload(): void {
    // force=true：以本页自己的设置文件为准，不被扩展进程发来的旧快照（adoptSettings 覆盖的 cache）盖掉
    const s: RimeSettings = loadSettings(this.ctx, true);
    this.candidateLimit = s.candidateLimit;
    this.sliderCandidate = s.candidateLimit;
    this.fontSize = s.fontSize;
    this.sliderFontSize = s.fontSize;
    this.darkMode = s.darkMode;
    this.simplified = s.simplified;
    this.punct = s.punct;
    this.commentOn = s.showComment;
    this.learnOn = s.learn;
    this.quickInputOn = s.quickInput !== false;
    this.auxCodeOn = s.auxCode === true;
    this.auxDictName = s.auxDict || 'ZRM_Aux-code_4.3';
    this.fuzzyGroups = fuzzyGroupsOf(s);
    this.showStatusBar = s.showStatusBar !== false;
    this.fullShape = s.fullShape === true;
    const custom: number = loadCustomSkins(this.ctx);
    this.skins = allSkins();
    if (custom > 0) {
      hilog.info(0x0A21, 'HmRime/Settings', 'custom skins=%{public}d', custom);
    }
    this.skinId = loadSkinId(this.ctx);
    this.schemaId = s.schema;
    this.refreshDictStatus();
    this.ascii = s.ascii;
    this.reloadPhrases();
    this.skinId = s.skin;
    // 进设置页即刷新一次共享快照：面板进程读不到皮肤 yaml，靠 preferences 里的
    // `current` + 颜色兜底（老用户升级后也能立刻生效，不必先点一次皮肤）。
    rememberSkinColors(this.ctx, s.skin);
    this.layout = s.layout;
    this.refreshSchemas();
    this.refreshSkinText();
  }

  /**
   * 方案列表文案的唯一真相源：
   * - 内置方案（luna_pinyin / double_pinyin；辅码已移出默认包、改为导入）一律用 RimeEngine.SCHEMAS 的 label，
   *   与输入法 subtype 列表（string.json 的三个 label）、候选窗「切换方案」提示同一套文案；
   * - 用户导入的外部方案没有 SCHEMAS 条目，仍用其 *.schema.yaml 里的 name。
   * 改方案名只改 RimeEngine.SCHEMAS + string.json 两处，别在这里另起一套。
   */
  private refreshSchemas(): void {
    // 随包未部署的方案是异步取的（要读 rawfile），先不阻塞已部署列表的同步渲染
    this.refreshBundledSchemas();
    // 统一列表：内置+随包+导入全量，带来源/状态
    this.allSchemas = allSchemaEntries(this.ctx);
    // 「当前」以本页设置文件（reload 刚 force 读过）的 schema 为准：设置进程和引擎可能不共用
    // 同一个 rime 根，注册表里的 active 可能是另一份旧值（真机：显示 cangjie5、实际自然码）。
    this.activeSchemaId = this.schemaId;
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

  /**
   * 合并「随包但未部署」的方案：
   * - 已部署的照旧来自 scanSchemas（this.schemas，顺序不变）；
   * - 未部署的保留 bundledSchemas() 的整个对象（id/name/listed/built/pendingCompile），
   *   给「随包方案」卡片用；**不并进 this.schemas**——否则会混进「管理方案」的删除列表、
   *   也会让下拉多一条假的已部署项。
   */
  private refreshBundledSchemas(): void {
    bundledSchemas(this.ctx).then((list: BundledSchema[]) => {
      this.bundled = list;
    }).catch((e: Error) => {
      hilog.warn(DOMAIN, TAG, 'bundled schemas failed: %{public}s', e.message);
    });
  }

  /**
   * 卡片要显示的随包方案：只隐藏「已登记且已编译」（`listed && built`，已能正常切换）的；
   * `listed && !built`（登记了但还没产物）必须留在这里点选并触发懒编译。
   * 判断口径统一用 bundledSchemas 返回的字段，不再交叉 scanSchemas 的字符串列表
   * （两边口径不同：scanSchemas 的 listed 是引擎 schema_list，与产物存在与否会不一致）。
   */
  private bundledUndeployed(): BundledSchema[] {
    const out: BundledSchema[] = [];
    for (const b of this.bundled) {
      if (!(b.listed && b.built)) {
        out.push(b);
      }
    }
    return out;
  }

  /**
   * 随包方案的显示名：rawfile 里 stroke.schema.yaml 的 name 是繁体「五筆畫」，
   * 设置页统一显示简体「笔画」。其它方案沿用 yaml 里的 name，不改 rawfile。
   */
  private bundledLabel(b: BundledSchema): string {
    if (b.id === 'stroke') {
      return '笔画';
    }
    return b.name;
  }

  /** 副标题：还没编出产物时提示首次选择要等编译（约 15 秒） */
  private bundledSubtitle(b: BundledSchema): string {
    return b.pendingCompile ? '首次选择需编译，约 15 秒' : '';
  }

  /**
   * 选一个随包但还没部署的方案：走和「当前方案」下拉完全相同的切换路径
   * （apply → saveSettings → 引擎侧收到设置后自己部署），不新造部署逻辑。
   *
   * 不置 loading、不禁点：引擎侧对同一方案的重复切换已有 in-flight 去重，
   * 编译期间再点一次只是再发一次同样的设置，不会排队也不会卡 UI。
   */
  private pickBundledSchema(b: BundledSchema): void {
    const label: string = this.bundledLabel(b);
    this.schemaId = b.id;
    // 与「当前方案」下拉同一条链路：saveSettings → 引擎 applyLiveSettings
    // （其中已包含 ensureSchemaListed + scheduleLazySchemaDeploy，见 RimeEngine.ets:2561-2591），
    // 面板那侧会推「部署中…」，设置页不重复造状态。
    this.apply(this.next(2, 0, b.id), '方案 ' + label);
    if (b.pendingCompile) {
      this.toast('首次使用该方案需编译，约 15 秒');
    }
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
    this.loadWordBank();
    this.dictHint = report.message;
    if (report.dicts.length === 1 && report.schemas.length === 0) {
      this.confirmApplyDict(report.dicts[0]);
    } else if (report.dicts.length > 1) {
      this.dictHint = `已导入 ${report.dicts.length} 个词库，请在『词库』页选择应用`;
      this.notify(this.dictHint);
    } else {
      if (report.schemas.length > 0) {
        this.markDeploy();
      }
      this.notify(this.importHint);
    }
  }

  /** 统一文档选择器：只选指定后缀，最多 1 个文件 */
  private async pickUris(suffixes: string[]): Promise<string[]> {
    const view = new picker.DocumentViewPicker(this.ctx);
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    options.fileSuffixFilters = suffixes;
    return await view.select(options);
  }

  /** 输入方案导入：纯词库文件引导去基础词库，不自动切换 */
  private async importSchemePackage(): Promise<void> {
    this.importHint = '请选择文件…';
    let uris: string[] = [];
    try {
      uris = await this.pickUris(['zip', 'yaml']);
    } catch (e) {
      this.importHint = '打开文件选择器失败：' + (e as Error).message;
      this.notify(this.importHint, false);
      return;
    }
    if (uris.length === 0) {
      this.importHint = '已取消';
      return;
    }
    this.importHint = '导入中…';
    const report: ImportReport = await importSchemeFiles(this.ctx, uris);
    this.importHint = report.message + (report.missing.length > 0 ? '\n' + report.missing.join('\n') : '');
    this.loadWordBank();
    if (report.dicts.length > 0 && report.schemas.length === 0) {
      this.importHint = '这是词库文件，请到 方案与词库 → 基础词库 导入';
      this.notify(this.importHint, false);
      return;
    }
    this.refreshSchemas();
    if (report.schemas.length > 0) {
      this.markDeploy();
    }
    if (report.dicts.length > 1) {
      this.dictHint = `已导入 ${report.dicts.length} 个词库，请在『基础词库』页选择应用`;
      this.notify(this.dictHint);
      return;
    }
    this.notify(report.message);
  }

  /** 基础词库导入：没有 .dict.yaml 时引导去输入方案/辅助码页 */
  private async importBaseDict(): Promise<void> {
    this.dictHint = '请选择文件…';
    let uris: string[] = [];
    try {
      uris = await this.pickUris(['zip', 'yaml']);
    } catch (e) {
      this.dictHint = '打开文件选择器失败：' + (e as Error).message;
      this.notify(this.dictHint, false);
      return;
    }
    if (uris.length === 0) {
      this.dictHint = '已取消';
      return;
    }
    this.dictHint = '导入中…';
    const report: ImportReport = await importSchemeFiles(this.ctx, uris);
    this.dictHint = report.message;
    if (report.dicts.length === 0) {
      this.dictHint = '未发现 .dict.yaml，这是输入方案/辅助码？请到对应页面';
      this.notify(this.dictHint, false);
      return;
    }
    this.refreshSchemas();
    this.loadWordBank();
    if (report.dicts.length === 1) {
      this.confirmApplyDict(report.dicts[0]);
    } else {
      this.dictHint = `已导入 ${report.dicts.length} 个词库，请在列表中选择应用`;
      this.notify(this.dictHint);
    }
  }

  // ------------------------------------------------------------ 基础词库：状态 / 列表 / 应用

  /** 只刷新当前方案的词库状态（切方案、reload 后调用） */
  private refreshDictStatus(): void {
    this.dictStatus = dictStatusLabel(this.ctx, this.schemaId);
    this.dictMeta = currentDictApply(this.ctx, this.schemaId);
  }

  /** 读出 rime-user 下可应用词库，并同步当前方案状态 */
  private loadWordBank(): void {
    this.importedDicts = listImportedDicts(this.ctx);
    this.refreshDictStatus();
  }

  private openWordBank(): void {
    this.openSub('wordbank');
    setTimeout(() => { this.loadWordBank(); }, 0);
  }

  /** 词库大小：已知条数时带条数，未统计（entries=0）时只显示 KB；KB 四舍五入、最小 1 */
  private dictSizeLabel(d: ImportedDict): string {
    const kb: number = Math.max(1, Math.round(d.bytes / 1024));
    return d.entries > 0 ? `${d.entries} 条 · ${kb} KB` : `${kb} KB`;
  }

  /** 导入后仅含一个词库：询问是否直接合并到当前方案（替换路径留在词库子页） */
  private confirmApplyDict(d: ImportedDict): void {
    AlertDialog.show({
      title: '应用词库到当前方案？',
      message: `词库：${d.name}（${d.entries} 条）\n当前方案：${this.currentSchemaDisplay()}\n\n` +
        '合并会保留原词库，替换只使用该词库。',
      primaryButton: {
        value: '合并到当前方案',
        action: () => { this.applyDict(d.file, 'merge'); }
      },
      secondaryButton: {
        value: '暂不',
        action: () => {
          this.dictHint = '已导入，可在『方案与词库 → 词库』里应用';
          this.toast(this.dictHint);
        }
      }
    });
  }

  private applyDict(file: string, mode: string): void {
    const r = applyImportedDict(this.ctx, this.schemaId, file, mode);
    this.dictHint = r.ok ? r.message + '（首次编译约几秒）' : r.message;
    if (r.ok) {
      this.markDeploy();
    }
    this.loadWordBank();
    this.notify(this.dictHint, r.ok);
  }

  private confirmReplaceDict(d: ImportedDict): void {
    AlertDialog.show({
      title: '替换当前方案词库？',
      message: `将只用 ${d.name}（${d.entries} 条）作为当前方案词库，不再使用原词库。`,
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '替换',
        fontColor: $r('sys.color.warning'),
        action: () => { this.applyDict(d.file, 'replace'); }
      }
    });
  }

  private confirmRestoreDict(): void {
    AlertDialog.show({
      title: '恢复默认词库？',
      message: '将移除当前方案的基础词库补丁并重新部署，恢复为方案自带词库。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: {
        value: '恢复',
        fontColor: $r('sys.color.warning'),
        action: () => {
          const ok: boolean = restoreSchemaDict(this.ctx, this.schemaId);
          this.dictHint = ok ? '已恢复默认词库，正在重新部署' : '恢复失败，请重试';
          if (ok) {
            this.markDeploy();
          }
          this.loadWordBank();
          this.notify(this.dictHint, ok);
        }
      }
    });
  }

  private dictModeLabel(): string {
    if (this.dictMeta === null) {
      return '默认';
    }
    return this.dictMeta.mode === 'replace' ? '替换' : '合并';
  }

  private dictAppliedNames(): string {
    if (this.dictMeta === null || this.dictMeta.imports.length === 0) {
      return '—';
    }
    return this.dictMeta.imports.join('、');
  }

  private isDictApplied(name: string): boolean {
    return this.dictMeta !== null && this.dictMeta.imports.indexOf(name) >= 0;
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
      this.notify(this.configHint, false);
      return;
    }
    if (r.kind === 'skin') {
      // 皮肤配置不需要重新部署：面板/设置页每次显示都按文件重读
      this.reloadSkins();
      this.skinHint = `已导入皮肤配置 ${r.name}（${r.path}）`;
      this.notify(r.message);
      return;
    }
    // 导入的可能是 default.custom.yaml：先让内存设置跟上文件（force 绕过「内容没变」缓存），
    // 再按文件里的值请求部署 —— 否则 apply(next(...)) 会拿页面旧状态把用户刚导入的值写回去
    loadSettings(this.ctx, true);
    this.reload();
    const msg: string = r.message.length > 0 ? r.message : `已导入 ${r.name}，正在重新部署`;
    this.apply(this.next(7, 0), msg);
    this.markDeploy();
    this.notify(msg);
  }

  /** Toast 只是锦上添花：部分窗口上下文里 showToast 会抛，不能因此中断导入流程 */
  private toast(msg: string): void {
    try {
      promptAction.showToast({ message: msg, duration: 2500 });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'toast failed: %{public}s', (e as Error).message);
    }
  }

  /** 操作结果统一出口：成功/失败都给 Toast */
  private notify(msg: string, ok: boolean = true): void {
    this.toast(msg.length > 0 ? msg : (ok ? '已完成' : '操作失败'));
  }

  /**
   * 启动一次真实部署监控：扩展进程在 runMaintenance 里写 deploy-status.json，
   * 这里按当前 deploySeq 轮询到 done/error 才算结束。
   */
  private markDeploy(): void {
    if (this.deployPollTimer >= 0) {
      clearInterval(this.deployPollTimer);
      this.deployPollTimer = -1;
    }
    if (this.deployTimer >= 0) {
      clearTimeout(this.deployTimer);
      this.deployTimer = -1;
    }
    let seq: number = 0;
    try {
      seq = loadSettings(this.ctx, true).deploySeq ?? 0;
    } catch (e) {
      seq = 0;
    }
    this.deploySeqWanted = seq;
    this.deployDone = false;
    this.deployError = '';
    this.pendingDeploy = true;
    this.deploying = true;
    const started: number = Date.now();
    this.deployPollTimer = setInterval(() => {
      const st: DeployStatus | null = readDeployStatus(this.ctx);
      if (st !== null && st.seq >= seq) {
        if (st.state === 'done') {
          this.finishDeploy(true, '部署完成，可以输入了');
          return;
        }
        if (st.state === 'error') {
          this.finishDeploy(false, st.message.length > 0 ? st.message : '部署失败');
          return;
        }
      }
      if (Date.now() - started > 30000) {
        this.finishDeploy(false, '部署超时：请到数据页重新部署或查看排障');
      }
    }, 300);
  }

  private finishDeploy(ok: boolean, message: string): void {
    if (this.deployPollTimer >= 0) {
      clearInterval(this.deployPollTimer);
      this.deployPollTimer = -1;
    }
    this.deploying = false;
    this.pendingDeploy = false;
    this.fuzzyDeploying = false;
    if (!ok) {
      this.deployDone = false;
      this.deployError = message;
      this.notify(message, false);
      return;
    }
    this.deployError = '';
    this.deployDone = true;
    if (this.deployTimer >= 0) {
      clearTimeout(this.deployTimer);
    }
    this.deployTimer = setTimeout(() => {
      this.deployDone = false;
      this.deployTimer = -1;
    }, 1800);
  }

  /**
   * 维护动作（部署 / 重置 / 清空学习记录）都必须在扩展进程执行：
   * 设置窗口与扩展是两个沙箱，这里写文件、那里看不到，所以只递增请求序号，
   * 由扩展收到设置事件后执行，避免"点了没反应"。
   */
  /** 发起一次用户词请求：op = export | import | backup（扩展进程执行） */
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
    rememberSkinColors(this.ctx, next.skin);
    if (kind === 'redeploy') {
      if (ok) {
        this.markDeploy();
        this.hint = '正在应用更改…';
        this.notify(this.hint);
      } else {
        this.hint = '部署请求保存失败';
        this.notify(this.hint, false);
      }
    } else {
      this.hint = ok ? '已请求输入法进程执行，稍候在候选窗看进度' : '保存失败';
      this.notify(this.hint, ok);
    }
    hilog.info(DOMAIN, TAG, 'maintain %{public}s deploy=%{public}d reset=%{public}d clear=%{public}d',
      kind, next.deploySeq ?? 0, next.resetSeq ?? 0, next.clearSeq ?? 0);
  }

  private apply(next: RimeSettings, msg: string): void {
    const ok: boolean = saveSettings(this.ctx, next);
    rememberSkinColors(this.ctx, next.skin);
    hilog.info(DOMAIN, TAG, 'save %{public}s => %{public}s', msg, String(ok));
    // 直接用刚写入的值回填状态，不回读文件
    this.candidateLimit = next.candidateLimit;
    this.sliderCandidate = next.candidateLimit;
    this.fontSize = next.fontSize;
    this.sliderFontSize = next.fontSize;
    this.darkMode = next.darkMode;
    this.simplified = next.simplified;
    this.commentOn = next.showComment;
    this.learnOn = next.learn;
    this.punct = next.punct;
    this.layout = next.layout;
    this.schemaId = next.schema;
    this.refreshDictStatus();
    this.hint = ok ? msg : '保存失败';
  }

  

  /** 只改皮肤，其余沿用当前状态 */
  private curSkin(skin: string): RimeSettings {
    const base: RimeSettings = this.liveModes();
    return {
      candidateLimit: this.candidateLimit,
      fontSize: this.fontSize,
      darkMode: this.darkMode,
      showComment: this.commentOn,
      learn: this.learnOn,
      schema: this.schemaId,
      skin: skin,
      layout: this.layout,
      ascii: base.ascii,
      simplified: base.simplified,
      punct: base.punct,
    };
  }

  // ------------------------------------------------------------ 皮肤：导入 / 复制 / 编辑

  private reloadSkins(): void {
    loadCustomSkins(this.ctx);
    this.skins = allSkins();
    this.refreshSkinText();
  }

  /** 把当前选中皮肤序列化成 YAML 填进右侧编辑区（格式与写盘、与 Weasel 一致） */
  private refreshSkinText(): void {
    if (skinById(this.skinId) === undefined) {
      return;
    }
    this.skinYaml = skinText(this.ctx, this.skinId);
    this.yamlError = '';
    this.renameOpen = false;
    this.renameDraft = '';
  }

  /**
   * 删除指定自定义皮肤（列表行与右栏「删除」共用这一个确认流程）。
   * 删的是正在用的：回退素白并提示「已切回素白」；删的是别的：只刷新列表。
   * 内置皮肤没有可删文件，直接拒绝。
   */
  private removeSkinById(id: string): void {
    const skin: Skin = skinById(id);
    if (!skin.custom) {
      this.skinHint = '内置皮肤不能删除';
      return;
    }
    const label: string = skin.label;
    AlertDialog.show({
      title: '删除皮肤',
      message: `删除「${label}」？文件会从 files/rime-user/skin/ 里移除，无法撤销。`,
      primaryButton: {
        value: '取消',
        action: () => {}
      },
      secondaryButton: {
        value: '删除',
        fontColor: Color.Red,
        action: () => {
          const wasCurrent: boolean = this.skinId === id;
          const ok: boolean = deleteCustomSkin(this.ctx, id);
          this.reloadSkins();
          if (!ok) {
            this.skinHint = '删除失败：这个皮肤不在应用自己的目录里';
            return;
          }
          if (wasCurrent) {
            this.selectSkin('light');
            this.skinHint = `已删除「${label}」，已切回素白`;
          } else {
            this.skinHint = `已删除「${label}」`;
          }
        }
      }
    });
  }

  /**
   * 打开高级配置：沙箱目录文件管理器进不去，所以由 CustomDir 自动把 yaml/txt 导出到
   * `Download/<包名>/`（不再弹目录选择器），拿到该目录 uri 后拉起文件管理器定位过去。
   * 用户在那里改完，回本页点「导入」把文件搬回高级配置，再点「重新部署」生效。
   */
  private async openCustomDirInFileManager(): Promise<void> {
    try {
      const dirUri: string = await exportCustomDirToDownload();
      if (!dirUri) {
        this.hint = '导出高级配置失败，稍后再试';
        return;
      }
      // 设置页挂在主 UIAbility 上，startAbility 只有 UIAbilityContext 才有，基类 Context 没有
      const ctx = this.ctx as common.UIAbilityContext;
      // 定位参数必须放 parameters.fileUri：旧的 want.uri 文件管理器会忽略，只停在「主页」。
      // 启动方式用 startAbilityForResult（官方/社区示例都是它，文件管理器只认这条路上的参数）。
      // 键写成字符串字面量：ArkTS 的 arkts-no-untyped-obj-literals 不认裸标识符键的 Record 字面量。
      const params: Record<string, Object> = { 'fileUri': dirUri };
      const want: Want = {
        bundleName: 'com.huawei.hmos.filemanager',
        abilityName: 'MainAbility',
        parameters: params
      };
      try {
        // 注意：这个 Promise 要等文件管理器窗口销毁才回结果，所以只能拿它判「启动调用是否抛错」，
        // 不能拿 resultCode 判定位成功——否则用户关窗后会被误判失败、窗口被重新拉起。
        const res: common.AbilityResult = await ctx.startAbilityForResult(want);
        hilog.info(DOMAIN, TAG, 'filemanager started dirUri=%{public}s resultCode=%{public}d',
          dirUri, res.resultCode);
      } catch (startErr) {
        const serr = startErr as BusinessError;
        hilog.warn(DOMAIN, TAG, 'startAbilityForResult failed dirUri=%{public}s code=%{public}d msg=%{public}s',
          dirUri, serr.code ?? -1, serr.message);
        // 兜底：官方 Deep Link（API 12+），参数同样放 parameters.fileUri
        try {
          const linkParams: Record<string, Object> = { 'fileUri': dirUri };
          const options: OpenLinkOptions = { parameters: linkParams };
          await ctx.openLink('filemanager://openDirectory', options);
          hilog.info(DOMAIN, TAG, 'open filemanager via deeplink dirUri=%{public}s', dirUri);
        } catch (linkErr) {
          const lerr = linkErr as BusinessError;
          hilog.warn(DOMAIN, TAG, 'openLink filemanager failed dirUri=%{public}s code=%{public}d msg=%{public}s',
            dirUri, lerr.code ?? -1, lerr.message);
          this.hint = '打开文件管理器失败';
          return;
        }
      }
      this.hint = '已导出到「下载/hmRime」并打开；改完点「导入」把文件搬回高级配置，再点「重新部署」才生效';
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'open custom dir failed: %{public}s', (e as Error).message);
      this.hint = '打开文件管理器失败';
    }
  }

  /** 生成示例文件（已存在不覆盖）：提示「新建 N 个、跳过 M 个（已存在不覆盖）」 */
  private ensureCustomSamples(): void {
    try {
      const res = ensureCustomSamplesApi();
      const skipped: string = res.skipped.length > 0 ? `、跳过 ${res.skipped.length} 个（已存在不覆盖）` : '';
      this.hint = `新建 ${res.created.length} 个${skipped}`;
    } catch (e) {
      this.hint = '生成示例失败：' + (e as Error).message;
    }
  }

  /** 查看高级配置下的文件：弹窗列表，点文件名只读预览内容（.yaml/.txt，名称升序） */
  /** 打开「查看文件」子页：左列表选文件、右内容只读预览；空目录只提示不跳转 */
  private viewCustomFiles(): void {
    let names: string[] = [];
    try {
      names = listCustomFilesApi();
    } catch (e) {
      this.hint = '读取目录失败：' + (e as Error).message;
      return;
    }
    if (names.length === 0) {
      this.hint = '目录里还没有文件，可先点「生成示例」';
      return;
    }
    this.customFiles = names;
    this.selectedFile = names[0];
    this.loadCustomFile(names[0]);
    this.openSub('customdir');
  }

  /** 从数据页进入高级配置：先刷新文件列表，避免直接 openSub 后左栏为空 */
  private openCustomDirPanel(): void {
    this.reloadCustomFileList();
    this.openSub('customdir');
  }

  /** 重新扫描高级配置目录；空目录清空预览，有文件时保持/选中首项 */
  private reloadCustomFileList(): void {
    let names: string[] = [];
    try {
      names = listCustomFilesApi();
    } catch (e) {
      this.hint = '读取目录失败：' + (e as Error).message;
      return;
    }
    this.customFiles = names;
    if (names.length === 0) {
      this.selectedFile = '';
      this.fileContent = '';
      this.fileNote = '';
      this.fileErr = '';
      this.hint = '目录里还没有文件，可先点「生成示例」';
      return;
    }
    if (names.indexOf(this.selectedFile) < 0) {
      this.selectedFile = names[0];
    }
    this.loadCustomFile(this.selectedFile);
  }

  private copyCustomDirPath(): void {
    const dir: string = this.customDirView();
    if (dir.length === 0) {
      this.hint = '高级配置目录未统一，请联系开发者';
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, dir);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.hint = '已复制路径';
      }).catch((e: Error) => {
        this.hint = '复制失败：' + e.message;
      });
    } catch (e) {
      this.hint = '复制失败：' + (e as Error).message;
    }
  }

  /** Lua 自检人类可读文本；原始 translator=... 只进复制诊断文本 */
  private luaStatusText(): string {
    const s: string = this.luaProbe;
    if (s.indexOf('检测') >= 0) {
      return s;
    }
    if (s.indexOf('translator=1') >= 0 && s.indexOf('filter=1') >= 0) {
      return '可用';
    }
    return '当前环境不支持';
  }

  /** 文件名白名单：只收 .yaml/.txt，名称里出现 / \ .. 一律拒绝（路径穿越） */
  private safeCustomName(name: string): boolean {
    if (name.length === 0) {
      return false;
    }
    if (name.indexOf('/') >= 0 || name.indexOf('\\') >= 0 || name.indexOf('..') >= 0) {
      return false;
    }
    return name.endsWith('.yaml') || name.endsWith('.txt');
  }

  /** 切换左侧列表选中项：只读、不重开页面；读取失败/空文件在右侧给文案 */
  private selectCustomFile(name: string): void {
    this.selectedFile = name;
    this.loadCustomFile(name);
  }

  /** 读当前选中文件：上限 64KB / 1000 行，超出明确提示「已截断」 */
  private loadCustomFile(name: string): void {
    this.fileContent = '';
    this.fileNote = '';
    this.fileErr = '';
    if (!this.safeCustomName(name)) {
      this.fileErr = '文件名不合法，已拒绝读取';
      return;
    }
    const path: string = `${this.customDirView()}/${name}`;
    try {
      const size: number = fs.statSync(path).size;
      if (size === 0) {
        this.fileNote = '（空文件）';
        return;
      }
      const cap: number = 64 * 1024;
      const readLen: number = Math.min(size, cap);
      const buf: ArrayBuffer = new ArrayBuffer(readLen);
      const file: fs.File = fs.openSync(path, fs.OpenMode.READ_ONLY);
      const got: number = fs.readSync(file.fd, buf);
      fs.closeSync(file);
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { fatal: false });
      const text: string = decoder.decodeToString(new Uint8Array(buf.slice(0, got)));
      const lines: string[] = text.split('\n');
      this.fileContent = lines.slice(0, 1000).join('\n');
      if (size > cap) {
        this.fileNote = '已截断，仅显示前 64KB';
      } else if (lines.length > 1000) {
        this.fileNote = `已截断，共 ${lines.length} 行（显示前 1000 行）`;
      } else {
        this.fileNote = `共 ${lines.length} 行`;
      }
    } catch (e) {
      this.fileErr = '读取失败：' + (e as Error).message;
    }
  }

  /** 复制当前文件完整内容到剪贴板（只读预览，不写盘） */
  private copyCustomFileContent(): void {
    if (this.fileContent.length === 0) {
      this.hint = '当前文件内容为空，无可复制';
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.fileContent);
      pasteboard.getSystemPasteboard().setData(data).then(() => {
        this.toast('已复制到剪贴板');
      }).catch((e: Error) => {
        this.hint = '复制失败：' + e.message;
      });
    } catch (e) {
      this.hint = '复制失败：' + (e as Error).message;
    }
  }

  /** 导入：复用文档选择器，把 .yaml/.yml/.json 复制进高级配置（同名直接覆盖） */
  private importCustomYaml(): Promise<void> {
    const dir: string = this.customDirView();
    if (dir.length === 0) {
      this.hint = '自定义目录未统一，请联系开发者';
      return Promise.resolve();
    }
    const view = new picker.DocumentViewPicker(this.ctx);
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 5;
    options.fileSuffixFilters = ['yaml', 'yml', 'json'];
    return view.select(options).then((uris: string[]) => {
      if (uris.length === 0) {
        return;
      }
      let copied: number = 0;
      for (const uri of uris) {
        try {
          const name: string = uri.substring(uri.lastIndexOf('/') + 1);
          const size: number = fs.statSync(uri).size;
          const buf: ArrayBuffer = new ArrayBuffer(size);
          const src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
          fs.readSync(src.fd, buf);
          fs.closeSync(src);
          const dst = fs.openSync(`${dir}/${name}`, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
          fs.writeSync(dst.fd, buf);
          fs.closeSync(dst);
          copied++;
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'import custom file failed: %{public}s', (e as Error).message);
        }
      }
      this.hint = copied > 0 ? `已导入 ${copied} 个文件到高级配置，点「重新部署」生效` : '导入失败：文件没读进来';
    }).catch((e: Error) => {
      this.hint = '导入失败：' + e.message;
    });
  }

  /**
   * 导出：先由扩展进程把高级配置打成 zip（沙箱内），再用保存选择器让用户选位置并拷贝。
   * 不加 READ_WRITE_DOWNLOAD_DIRECTORY 权限（保持 0 权限），取消选择静默不报错。
   */
  private exportCustomZip(): void {
    this.runExportCustomZip();
  }

  private async runExportCustomZip(): Promise<void> {
    let zipPath: string = '';
    try {
      zipPath = await exportCustomZipApi();
    } catch (e) {
      const msg: string = (e as Error).message;
      this.hint = msg.indexOf('empty') >= 0 ? '高级配置为空，没有可导出的内容' : '导出失败：' + msg;
      return;
    }
    const view = new picker.DocumentViewPicker(this.ctx);
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = ['hmRime-custom.zip'];
    let uris: string[] = [];
    try {
      uris = await view.save(options);
    } catch (e) {
      this.hint = '导出失败：' + (e as Error).message;
      return;
    }
    if (uris.length === 0) {
      return; // 用户取消：静默
    }
    try {
      const size: number = fs.statSync(zipPath).size;
      const buf: ArrayBuffer = new ArrayBuffer(size);
      const src = fs.openSync(zipPath, fs.OpenMode.READ_ONLY);
      fs.readSync(src.fd, buf);
      fs.closeSync(src);
      const dst = fs.openSync(uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      fs.writeSync(dst.fd, buf);
      fs.closeSync(dst);
      const uri: string = uris[0];
      this.hint = `已导出到 ${uri.substring(0, uri.lastIndexOf('/'))}`;
    } catch (e) {
      this.hint = '导出失败：' + (e as Error).message;
    }
  }

  /** 右栏「删除」：删当前选中的自定义皮肤 */
  private removeSkin(): void {
    this.removeSkinById(this.skinId);
  }

  private startRename(): void {
    if (!this.isCustomSkin()) {
      this.skinHint = '内置皮肤不能重命名，先点「复制」生成自定义皮肤';
      return;
    }
    this.renameDraft = skinById(this.skinId).label;
    this.renameOpen = true;
  }

  private finishRename(): void {
    const name: string = renameCustomSkin(this.ctx, this.skinId, this.renameDraft);
    if (name.length === 0) {
      this.skinHint = '重命名失败：名字不能为空';
      return;
    }
    this.reloadSkins();
    this.skinHint = `已重命名为 ${name}`;
  }

  private isCustomSkin(): boolean {
    return skinById(this.skinId).custom;
  }

  /** 选中皮肤后顺便刷新右侧文本与预览 */
  private selectSkin(id: string): void {
    this.skinId = id;
    this.apply(this.curSkin(id), '皮肤 ' + skinById(id).label);
    this.refreshSkinText();
    this.notify('皮肤已应用，候选窗下次显示时生效');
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

  /**
   * 保存右侧 YAML 文本。
   *
   * 编辑框里的文本就是真值：原样逐字写盘（不 trim、不重新序列化），我们解析得出来的键
   * 负责生效，解析不出来/不认识的键、注释原样留在文件里（weasel 同构文件里那些
   * shadow_color / style/* 之类不会被我们的模型吃掉）。
   */
  private saveSkinYaml(): void {
    const raw: string = this.skinYaml;
    // 内置皮肤不能直接落盘：写出与本内置 id 同名的文件会变成「影子皮肤」。
    // 统一映射到可写 id（内置 → u_<id>，自定义原样），前缀规则由 Skin.ets 唯一持有。
    const targetId: string = writableSkinId(this.skinId);
    const renamed: boolean = targetId !== this.skinId;
    const error: string = writeSkinRaw(this.ctx, targetId, raw);
    if (error.length > 0) {
      // 失败原样显示在编辑框下方：不清空编辑框、不回写文件，用户还能接着改
      this.yamlError = error;
      this.skinHint = '未保存：' + error;
      return;
    }
    this.yamlError = '';
    if (renamed) {
      this.skinId = targetId;
    }
    const id: string = this.skinId;
    this.reloadSkins();
    const saved: Skin = skinById(id);
    if (saved === undefined) {
      // 不该发生：写成功却解析不出当前 id。退回文件原文，避免编辑框显示错乱
      this.refreshSkinText();
      this.skinHint = '已写入文件，但当前皮肤解析不到，请重新选择';
      return;
    }
    this.skinId = id;
    this.apply(this.curSkin(id), '皮肤 ' + saved.label);
    this.skinHint = renamed
      ? `已另存为自定义皮肤 ${saved.label}（${saved.id}），候选窗下次显示即生效`
      : `已保存 ${saved.label}（${saved.id}），候选窗下次显示即生效`;
  }

  /**
   * 中/英、简/繁、标点是**引擎 live 状态**：面板里随时会切，并立刻写进设置文件。
   * 页面里的 `this.ascii/simplified/punct` 只在 onAppear 时读一次，之后就是旧值；
   * 以前每次写设置都把它抄回去，于是「在设置页换个皮肤」会把输入法顺手切回英文
   * （真机反馈 2026-12-16）。写盘时一律回读文件的当前值，页面只覆盖自己编辑的那项。
   */
  private liveModes(): RimeSettings {
    return loadSettings(this.ctx);
  }

  private cur(simplified: boolean, punct: boolean): RimeSettings {
    const base: RimeSettings = this.liveModes();
    return {
      candidateLimit: this.candidateLimit,
      fontSize: this.fontSize,
      darkMode: this.darkMode,
      showComment: this.commentOn,
      learn: this.learnOn,
      schema: this.schemaId,
      skin: this.skinId,
      layout: this.layout,
      ascii: base.ascii,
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
    // 中/英、简/繁、标点回读文件（面板随时改），其余用页面状态
    const base: RimeSettings = this.liveModes();
    return {
      candidateLimit: kind === 0 ? value : this.candidateLimit,
      fontSize: kind === 1 ? value : this.fontSize,
      darkMode: kind === 3 ? (darkMode === undefined ? this.darkMode : darkMode) : this.darkMode,
      showComment: kind === 5 ? value === 1 : this.commentOn,
      learn: kind === 6 ? value === 1 : this.learnOn,
      schema: kind === 2 ? (schema === undefined ? this.schemaId : schema) : this.schemaId,
      skin: this.skinId,
      layout: kind === 4 ? (layout === undefined ? this.layout : layout) : this.layout,
      ascii: base.ascii,
      simplified: base.simplified,
      punct: base.punct,
      deploySeq: kind === 7 ? (base.deploySeq ?? 0) + 1 : (base.deploySeq ?? 0),
    };
  }

  private reloadPhrases(): void {
    this.phrasesText = loadPhrases(this.ctx);
    this.phrasesHint = `共 ${countPhrases(this.phrasesText)} 条`;
  }

  // ------------------------------------------------------------ 模糊音 / 快捷输入 / 状态条

  /** 「常用」预设：平翘舌 + 前后鼻（任务书 F1 定义） */
  private readonly fuzzyCommon: string = 'zh,ch,sh,an,en,in';

  /** 输入分类「模糊音」行的 value 文案 */
  private fuzzyValueText(): string {
    if (this.fuzzyGroups.length === 0) {
      return '关闭';
    }
    return `已开启 ${this.fuzzyGroups.split(',').length} 组`;
  }

  /** 子页预设 chip 的选中项：0 关闭 / 1 常用 / 2 全部；都不是返回 -1（自定义组合） */
  private fuzzyPresetIndex(): number {
    if (this.fuzzyGroups.length === 0) {
      return 0;
    }
    if (this.fuzzyGroups === parseFuzzyGroups(this.fuzzyCommon)) {
      return 1;
    }
    if (this.fuzzyGroups === ALL_FUZZY_GROUPS) {
      return 2;
    }
    return -1;
  }

  private fuzzyHas(id: string): boolean {
    if (this.fuzzyGroups.length === 0) {
      return false;
    }
    return this.fuzzyGroups.split(',').indexOf(id) >= 0;
  }

  /** 分组 id 的展示名（顺序与 FUZZY_GROUP_IDS 一致） */
  private fuzzyLabel(id: string): string {
    if (id === 'zh') {
      return 'zh 平翘舌 z/zh';
    }
    if (id === 'ch') {
      return 'ch c/ch';
    }
    if (id === 'sh') {
      return 'sh s/sh';
    }
    if (id === 'an') {
      return 'an an/ang';
    }
    if (id === 'en') {
      return 'en en/eng';
    }
    if (id === 'in') {
      return 'in in/ing';
    }
    if (id === 'nl') {
      return 'nl n/l';
    }
    if (id === 'fh') {
      return 'fh f/h';
    }
    if (id === 'rl') {
      return 'rl r/l';
    }
    return id;
  }

  /**
   * 写模糊音分组并请求重新部署；fuzzyDeploying 仅用于期间禁用开关与行尾「部署中…」，
   * 进度由全局 pendingBanner 展示。
   */
  private applyFuzzyGroups(groups: string): void {
    const normalized: string = parseFuzzyGroups(groups);
    this.fuzzyGroups = normalized;
    this.fuzzyDeploying = true;
    const ok: boolean = applyFuzzyGroupsSetting(this.ctx, normalized);
    if (!ok) {
      this.fuzzyDeploying = false;
      this.notify('设置保存失败，请重试', false);
      return;
    }
    this.markDeploy();
    this.notify('模糊音已保存，正在应用更改');
  }

  private pickFuzzyPreset(index: number): void {
    if (this.fuzzyDeploying || index === this.fuzzyPresetIndex()) {
      return;
    }
    if (index === 0) {
      this.applyFuzzyGroups('');
    } else if (index === 1) {
      this.applyFuzzyGroups(this.fuzzyCommon);
    } else {
      this.applyFuzzyGroups(ALL_FUZZY_GROUPS);
    }
  }

  private setFuzzyGroup(id: string, on: boolean): void {
    if (this.fuzzyDeploying) {
      return;
    }
    const parts: string[] = this.fuzzyGroups.length > 0 ? this.fuzzyGroups.split(',') : [];
    const idx: number = parts.indexOf(id);
    if (on && idx < 0) {
      parts.push(id);
    } else if (!on && idx >= 0) {
      parts.splice(idx, 1);
    } else {
      return;
    }
    this.applyFuzzyGroups(parts.join(','));
  }

  private setQuickInput(on: boolean): void {
    this.quickInputOn = on;
    const ok: boolean = applyQuickInputSetting(this.ctx, on);
    this.hint = ok ? (on ? '已开启快捷输入，正在重新部署' : '已关闭快捷输入，正在重新部署') : '保存失败';
    if (ok) {
      this.markDeploy();
    }
    this.notify(this.hint, ok);
  }

  private setAuxCode(on: boolean): void {
    this.auxCodeOn = on;
    const ok: boolean = applyAuxSetting(this.ctx, on);
    this.hint = ok ? (on ? '已开启辅助码筛选，正在重新部署' : '已关闭辅助码筛选，正在重新部署') : '保存失败';
    if (ok) {
      this.markDeploy();
    }
    this.notify(this.hint, ok);
  }

  private loadAuxTables(): void {
    this.auxTables = listAuxTables(this.ctx);
  }

  private openAuxTables(): void {
    this.loadAuxTables();
    this.auxEditName = '';
    this.auxEditText = '';
    this.auxHint = '';
    this.openSub('auxcode');
  }

  /** 选用码表：写设置并触发重新部署 */
  private useAuxTable(name: string): void {
    if (applyAuxDictSetting(this.ctx, name)) {
      this.auxDictName = name;
      this.auxHint = '已切换，正在重新部署';
      this.markDeploy();
      this.notify(this.auxHint);
    } else {
      this.auxHint = '切换失败';
      this.notify(this.auxHint, false);
    }
  }

  /** 编辑：读入文本（内置表保存时会落成用户覆盖副本） */
  private editAuxTable(name: string): void {
    this.auxEditName = name;
    this.auxEditText = readAuxTable(this.ctx, name);
    this.auxHint = '';
  }

  private saveAuxEdit(): void {
    if (this.auxEditName.length === 0) {
      return;
    }
    const r: AuxActionResult = saveAuxTable(this.ctx, this.auxEditName, this.auxEditText);
    if (!r.ok) {
      this.auxHint = r.message;
      this.notify(this.auxHint, false);
      return;
    }
    this.loadAuxTables();
    if (this.auxEditName === this.auxDictName) {
      applyAuxDictSetting(this.ctx, this.auxEditName);
      this.markDeploy();
      this.auxHint = '已保存，正在重新部署';
    } else {
      this.auxHint = '已保存；当前未使用该码表，切换后生效';
    }
    this.notify(this.auxHint);
  }

  /** 删除用户码表：若删的是当前表，切回默认（或第一张） */
  private deleteAux(name: string): void {
    AlertDialog.show({
      title: '删除码表',
      message: `删除「${name}」？内置表不可删除，用户表删除后回落内置表。`,
      primaryButton: {
        value: '取消',
        action: () => {}
      },
      secondaryButton: {
        value: '删除',
        fontColor: $r('sys.color.warning'),
        action: () => {
          const r: AuxActionResult = deleteAuxTable(this.ctx, name);
          if (!r.ok) {
            this.auxHint = r.message;
            this.notify(this.auxHint, false);
            return;
          }
          if (this.auxEditName === name) {
            this.auxEditName = '';
            this.auxEditText = '';
          }
          this.loadAuxTables();
          if (this.auxDictName !== name) {
            this.auxHint = '已删除';
            this.notify(this.auxHint);
            return;
          }
          let next: string = '';
          for (const t of this.auxTables) {
            if (t.name === 'ZRM_Aux-code_4.3') {
              next = t.name;
              break;
            }
          }
          if (next.length === 0 && this.auxTables.length > 0) {
            next = this.auxTables[0].name;
          }
          if (next.length > 0) {
            this.useAuxTable(next);
          } else {
            this.auxHint = '已删除，暂无可用码表';
            this.notify(this.auxHint);
          }
        }
      }
    });
  }

  /** 导入 .txt 码表：成功后自动切换并重新部署 */
  private importAuxTableFile(): void {
    const view = new picker.DocumentViewPicker(this.ctx);
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    options.fileSuffixFilters = ['txt'];
    view.select(options).then((uris: string[]) => {
      if (uris.length === 0) {
        return;
      }
      const uri: string = uris[0];
      const r: AuxImportResult = importAuxTable(this.ctx, uri, fileNameFromUri(uri));
      if (!r.ok) {
        this.auxHint = r.message;
        this.notify(this.auxHint, false);
        return;
      }
      this.loadAuxTables();
      if (applyAuxDictSetting(this.ctx, r.name)) {
        this.auxDictName = r.name;
        this.markDeploy();
        this.auxHint = `${r.message}，正在重新部署`;
      } else {
        this.auxHint = r.message;
      }
      this.notify(this.auxHint, this.auxHint.indexOf('失败') < 0);
    }).catch((e: Error) => {
      this.auxHint = '导入失败：' + e.message;
      this.notify(this.auxHint, false);
    });
  }

  /** 状态条显隐只落设置：扩展进程监听设置事件自行 show/hide，不触发部署 */
  private setStatusBar(on: boolean): void {
    const c: RimeSettings = this.liveModes();
    const next: RimeSettings = {
      candidateLimit: c.candidateLimit,
      fontSize: c.fontSize,
      darkMode: c.darkMode,
      showComment: c.showComment,
      ascii: c.ascii,
      simplified: c.simplified,
      punct: c.punct,
      learn: c.learn,
      fuzzy: c.fuzzy,
      fuzzyGroups: c.fuzzyGroups,
      quickInput: c.quickInput,
      showStatusBar: on,
      fullShape: c.fullShape,
      schema: c.schema,
      skin: c.skin,
      skinLight: c.skinLight,
      skinDark: c.skinDark,
      layout: c.layout,
      deploySeq: c.deploySeq,
      resetSeq: c.resetSeq,
      clearSeq: c.clearSeq
    };
    const ok: boolean = saveSettings(this.ctx, next);
    this.showStatusBar = on;
    this.hint = ok ? (on ? '已显示状态条' : '已隐藏状态条') : '保存失败';
  }

  /** 全角/半角只落设置：扩展进程监听设置事件后 setOption('full_shape')，不触发部署 */
  private setFullShape(on: boolean): void {
    const c: RimeSettings = this.liveModes();
    const next: RimeSettings = {
      candidateLimit: c.candidateLimit,
      fontSize: c.fontSize,
      darkMode: c.darkMode,
      showComment: c.showComment,
      ascii: c.ascii,
      simplified: c.simplified,
      punct: c.punct,
      fullShape: on,
      learn: c.learn,
      fuzzy: c.fuzzy,
      fuzzyGroups: c.fuzzyGroups,
      quickInput: c.quickInput,
      showStatusBar: c.showStatusBar,
      schema: c.schema,
      skin: c.skin,
      skinLight: c.skinLight,
      skinDark: c.skinDark,
      layout: c.layout,
      deploySeq: c.deploySeq,
      resetSeq: c.resetSeq,
      clearSeq: c.clearSeq
    };
    const ok: boolean = saveSettings(this.ctx, next);
    this.fullShape = on;
    this.hint = ok ? (on ? '已切换为全角' : '已切换为半角') : '保存失败';
  }

  /** 长按方案：确认后删除（只有导入方案可删） */
  private confirmRemoveSchema(sc: SchemaEntry): void {
    if (sc.source !== 'imported') {
      this.hint = `${sc.label} 是${sc.source === 'bundled' ? '随包' : '内置'}方案，不能删除`;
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

  /**
   * 读《用户协议》正文（rawfile/legal/terms.txt，随包分发）。
   * 以前「用户协议」是跳系统浏览器看托管网页，应用内页才能保证审核/离线都读得到。
   * 失败不 throw：正文位置给一句中文兜底，原因写 hilog；termsLoaded 只在成功时置真，
   * 所以下次进页面会重试一次（线上遇到读失败不必重启应用）。
   */
  private loadTerms(): void {
    if (this.termsLoaded) {
      return;
    }
    try {
      const bytes: Uint8Array = this.ctx.resourceManager.getRawFileContentSync('legal/terms.txt');
      const text: string = util.TextDecoder.create('utf-8').decodeWithStream(bytes);
      if (text.length > 0) {
        this.termsText = text;
        this.termsLoaded = true;
        hilog.info(DOMAIN, TAG, 'terms loaded: %{public}d chars', text.length);
      } else {
        this.termsText = '用户协议正文为空，请重新安装应用后再试。';
        hilog.warn(DOMAIN, TAG, 'legal/terms.txt is empty');
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'read legal/terms.txt failed: %{public}s', (e as Error).message);
      this.termsText = `用户协议读取失败，请返回后重试。（${friendlyImportError(e as Error)}）`;
    }
  }

  /** 存短语 + 请扩展重新部署（不部署的话 librime 还是旧词典） */
  private savePhrasesNow(): void {
    if (!savePhrases(this.ctx, this.phrasesText)) {
      this.phrasesHint = '保存失败';
      this.notify(this.phrasesHint, false);
      return;
    }
    const n: number = countPhrases(this.phrasesText);
    this.apply(this.next(7, 0), `已保存 ${n} 条，正在重新部署`);
    this.markDeploy();
    this.notify(this.hint);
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

  /** 来源徽标：内置 / 随包 / 已导入 */
  private sourceTag(sc: SchemaEntry): string {
    if (sc.source === 'imported') {
      return '已导入';
    }
    if (sc.source === 'bundled') {
      return '随包';
    }
    return '内置';
  }

  /** 统一列表里的状态文案：当前 / 待编译 / 未启用 / 需语法模型 */
  private schemaStateText(sc: SchemaEntry): string {
    if (sc.id === this.activeSchemaId) {
      return '当前';
    }
    if (sc.gramDeps !== undefined && sc.gramDeps.length > 0) {
      return '需语法模型（暂未启用）';
    }
    if (sc.source === 'builtin') {
      return '已启用';
    }
    if (sc.built === true) {
      return sc.listed === true ? '已启用' : '已编译';
    }
    if (sc.listed === true) {
      return '待编译';
    }
    return '未启用';
  }

  /** 点统一列表的一行：已编译的直接切；随包未编译的登记 + 懒编译；导入的切。 */
  private pickSchemaEntry(sc: SchemaEntry): void {
    if (sc.id === this.activeSchemaId && sc.built !== false) {
      return;
    }
    this.schemaId = sc.id;
    // 已编译/内置：乐观地把「当前」移过去（引擎切换是异步的，稍后 refresh 再校正）
    if (sc.built === true || sc.source === 'builtin') {
      this.activeSchemaId = sc.id;
    }
    this.apply(this.next(2, 0, sc.id), '方案 ' + sc.label);
    if (sc.source === 'bundled' && sc.built !== true) {
      this.toast('首次使用该方案需编译，约 15 秒');
    }
    // 选完方案回到上一层（本列表在子页里，选完没必要停留在列表）
    if (this.pathStack.size() > 1) {
      this.pathStack.pop();
    }
    // 部署/切换是异步的：稍后刷新「当前/待编译」状态
    setTimeout(() => { this.refreshSchemas(); }, 4000);
  }

  /** 当前方案在主页上的展示文案（找不到就用 id/未配置） */
  private currentSchemaDisplay(): string {
    for (const sc of this.allSchemas) {
      if (sc.id === this.activeSchemaId) {
        return sc.label;
      }
    }
    for (const sc of this.schemas) {
      if (sc.id === this.activeSchemaId) {
        return sc.label;
      }
    }
    return this.activeSchemaId.length > 0 ? this.activeSchemaId : '未配置';
  }

  private schemaLabel(): string {
    for (const sc of this.schemas) {
      if (sc.id === this.schemaId) {
        return sc.label;
      }
    }
    // 刚选了随包未部署的方案：它还没进已部署列表，用随包清单兜一下，别显示成裸 id
    for (const b of this.bundled) {
      if (b.id === this.schemaId) {
        return this.bundledLabel(b) + '（随包）';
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
      .backgroundColor($r('app.color.hm_page_bg'))
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .onAreaChange((oldValue: Area, newValue: Area) => {
      const w: number = Number(newValue.width);
      if (w > 0) {
        this.narrow = w < 600;
      }
    })
    .onKeyEvent((event: KeyEvent) => { this.handleKeyEvent(event); })
  }

  // ================================================================ 骨架

  /** 窄窗口（<600vp）顶部：分类下拉，替代被收起的侧边导航 */
  @Builder narrowBar() {
    Row() {
      Select(this.navOptions())
        .selected(this.category)
        .value(this.navLabels[this.category])
        .font({ size: $r('sys.float.ohos_id_text_size_body2') })
        .layoutWeight(1)
        .onSelect((index: number) => { this.selectCategory(index); })
    }
    .width('100%')
    .height(52)
    .justifyContent(FlexAlign.Start)
    .padding({ left: $r('sys.float.padding_level6'), right: $r('sys.float.padding_level6') })
    .backgroundColor($r('app.color.hm_page_bg'))
  }

  /** 侧边导航：240vp，分组标题 + 5 项，选中态左侧 3vp 强调条 */
  @Builder sideNav() {
    Column() {
      Text('橙子输入法')
        .fontSize($r('sys.float.ohos_id_text_size_body1'))
        .fontWeight(FontWeight.Medium)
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
        this.navGroupHeader('系统')
        this.navItem(3)
        this.navItem(4)
      }
      .layoutWeight(1)
      .width('100%')
      .padding({ left: $r('sys.float.padding_level2'), right: $r('sys.float.padding_level2') })
      // 边界反馈：侧栏项少时一屏装得下，需要 alwaysEnabled 才有回弹
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      if (this.imeEnabled === '未启用' || this.currentIme === '其他输入法') {
        Row() {
          Text(this.currentIme === '其他输入法' ? '当前输入法：其他输入法 · 去启用' : '输入法未启用 · 去启用')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
        .height(40)
        .padding({ left: $r('sys.float.padding_level6'), right: $r('sys.float.padding_level6') })
        .borderRadius($r('sys.float.corner_radius_level8'))
        .onClick(() => { this.openGuide(); })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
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

  /** 页头：当前页名 + 帮助入口（帮助 = 帮助与排障子页） */
  @Builder titleBar() {
    Row() {
      if (!this.narrow) {
        // 页头主标题：24vp（无标题级 token，按规范固定 24）
        Text(this.navLabels[this.category])
          .fontSize(24)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      Blank()
      Button('帮助', { type: ButtonType.Normal, stateEffect: true })
        .fontSize($r('sys.float.ohos_id_text_size_body2'))
        .fontColor($r('sys.color.font_secondary'))
        .backgroundColor(Color.Transparent)
        .height(40)
        .padding({ left: $r('sys.float.padding_level4'), right: $r('sys.float.padding_level4') })
        .borderRadius($r('sys.float.corner_radius_level8'))
        .onClick(() => { this.openGuide(); })
    }
    .width('100%')
    .height(52)
    .padding({ left: $r('sys.float.padding_level8'), right: $r('sys.float.padding_level8') })
    .backgroundColor($r('app.color.hm_page_bg'))
  }

// ================================================================ 页面分发

  @Builder pageMap(name: string) {
    if (name === 'cat0') {
      NavDestination() {
        Row() {
          this.catPlan()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title(this.titleBar)
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'cat1') {
      NavDestination() {
        Row() {
          this.catInput()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title(this.titleBar)
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'cat2') {
      NavDestination() {
        Row() {
          this.catLook()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title(this.titleBar)
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'cat3') {
      NavDestination() {
        Row() {
          this.catData()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title(this.titleBar)
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'cat4') {
      NavDestination() {
        Row() {
          this.catAbout()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title(this.titleBar)
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'skin') {
      NavDestination() {
        Row() {
          this.skinPanel()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title('皮肤')
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'dict') {
      NavDestination() {
        Row() {
          this.dictPanel()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title('用户词')
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'phrases') {
      NavDestination() {
        Row() {
          this.phrasesPanel()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title('自定义短语')
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'wordbank') {
      NavDestination() {
        Row() {
          this.wordBankPanel()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title('基础词库')
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'fuzzy') {
      NavDestination() {
        Row() {
          this.fuzzyPanel()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title('模糊音')
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'legal') {
      NavDestination() {
        Row() {
          this.legalPanel()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title('开源许可与隐私')
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'terms') {
      NavDestination() {
        Row() {
          this.termsPanel()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title('用户协议')
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'help') {
      NavDestination() {
        Row() {
          this.helpPanel()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title('帮助与排障')
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'schema') {
      NavDestination() {
        Row() {
          this.schemaPanel()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title('输入方案')
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'auxcode') {
      NavDestination() {
        Row() {
          this.auxTablesPanel()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      .title('辅助码')
      .backgroundColor($r('app.color.hm_page_bg'))
    } else if (name === 'customdir') {
      NavDestination() {
        Row() {
          this.customFilesPanel()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Top)
        .backgroundColor($r('app.color.hm_page_bg'))
      }
      // 自己画工具条（BackButton + 文件名 + 复制/重新载入），不要系统标题栏
      .hideTitleBar(true)
    }
  }

  // ================================================================ 卡片与分区（标题在卡片外，官方样式）

  /** 分区标题：独立一行，12fp、次要色，左边距 12vp，与卡片间距 8vp */
  @Builder sectionTitle(text: string) {
    Text(text)
      .fontSize($r('sys.float.ohos_id_text_size_body2'))
      .fontColor($r('sys.color.font_secondary'))
      .width('100%')
      .padding({ left: 12 })
      .margin({ top: 20, bottom: 8 })
  }

  /** 行内分隔线：只在卡片内部、首末行不加 */
  @Builder rowSep() {
    Divider()
      .strokeWidth(1)
      .color($r('sys.color.comp_divider'))
      .margin({ left: 16 })
  }

  /** 卡片外壳：12vp 圆角 + clip（官方控件规范「卡片 12vp」）；左右留白由外层 List 的 padding 提供，
   *  卡片自身不再加 margin —— width('100%') 的卡片再加 margin 会横向溢出被裁。 */
  @Styles cardShell() {
    .backgroundColor($r('app.color.hm_card_bg'))
    .borderRadius($r('sys.float.corner_radius_level12'))
    .clip(true)
  }

  // ================================================================ 分类 1：方案与词库

  /** 部署状态条：真实进行中 / 完成 / 失败重试 */
  @Builder pendingBanner() {
    Row({ space: 12 }) {
      if (!this.deployDone && this.deployError.length === 0) {
        LoadingProgress()
          .width(22)
          .height(22)
          .color(Color.White)
      }
      Column({ space: 2 }) {
        Text(this.deployError.length > 0 ? '部署失败' : (this.deployDone ? '部署完成' : '正在应用更改…'))
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_on_primary'))
        Text(this.deployError.length > 0 ? this.deployError :
          (this.deployDone ? '可以输入了' : '部署完成后自动生效'))
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_on_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      if (this.deployError.length > 0) {
        Button('重试')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .height(32)
          .enabled(!this.deploying)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .fontColor($r('sys.color.font_primary'))
          .onClick(() => { this.maintain('redeploy'); })
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 56 })
    .padding({ left: $r('sys.float.padding_level4'), right: $r('sys.float.padding_level4'), top: $r('sys.float.padding_level2'), bottom: $r('sys.float.padding_level2') })
    .borderRadius($r('sys.float.corner_radius_level12'))
    .backgroundColor(this.deployError.length > 0 ? $r('sys.color.warning') : $r('sys.color.comp_background_emphasize'))
  }

  @Builder catPlan() {
    List() {
      if (this.pendingDeploy || this.deployDone || this.deployError.length > 0) {
        ListItem() {
          this.pendingBanner()
        }
      }
      ListItem() {
        this.sectionTitle('方案')
      }
      ListItem() {
        Column() {
          PcLinkRow({
            label: '输入方案',
            value: this.currentSchemaDisplay(),
            onTap: () => { this.openSub('schema'); }
          })
        }
        .width('100%')
        .cardShell()
      }
      ListItem() {
        this.sectionTitle('词库')
      }
      ListItem() {
        Column() {
          PcLinkRow({
            label: '用户词',
            value: '导出 / 导入',
            desc: '打字学到的词，导出/导入在此页',
            onTap: () => { this.openSub('dict'); }
          })
          this.rowSep()
          PcLinkRow({
            label: '基础词库',
            value: this.dictStatus,
            onTap: () => { this.openWordBank(); }
          })
          this.rowSep()
          PcLinkRow({
            label: '自定义短语',
            value: this.phrasesHint,
            onTap: () => { this.openSub('phrases'); }
          })
        }
        .width('100%')
        .cardShell()
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .padding({ left: 16, right: 16, bottom: 16 })
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    // 边界反馈：List 默认 Spring 但 alwaysEnabled=false（不满一屏不回弹），显式打开
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 分类 2：输入

  @Builder catInput() {
    List() {
      if (this.pendingDeploy || this.deployDone || this.deployError.length > 0) {
        ListItem() {
          this.pendingBanner()
        }
      }
      ListItem() {
        this.sectionTitle('字形与标点')
      }
      ListItem() {
        Column() {
          PcRow({ label: '字形' }) {
            SegChips({
              labels: ['简体', '繁体'],
              selected: this.simplified ? 0 : 1,
              onPick: (index: number) => { this.apply(this.cur(index === 0, this.punct), index === 0 ? '简体' : '繁体'); }
            })
          }
          this.rowSep()
          PcRow({ label: '标点' }) {
            SegChips({
              labels: ['中文标点', '英文标点'],
              selected: this.punct ? 0 : 1,
              onPick: (index: number) => { this.apply(this.cur(this.simplified, index === 0), index === 0 ? '中文标点' : '英文标点'); }
            })
          }
          this.rowSep()
          PcRow({ label: '全角/半角' }) {
            SegChips({
              labels: ['半角', '全角'],
              selected: this.fullShape ? 1 : 0,
              onPick: (index: number) => {
                const on: boolean = index === 1;
                if (on === this.fullShape) {
                  return;
                }
                this.setFullShape(on);
              }
            })
          }
        }
        .width('100%')
        .cardShell()
      }
      ListItem() {
        this.sectionTitle('输入行为')
      }
      ListItem() {
        Column() {
          PcRow({ label: '显示编码提示' }) {
            Toggle({ type: ToggleType.Switch, isOn: this.commentOn })
              .onChange((isOn: boolean) => {
                if (isOn === this.commentOn) {
                  return;
                }
                this.apply(this.next(5, isOn ? 1 : 0), isOn ? '显示注释' : '隐藏注释');
              })
          }
          this.rowSep()
          PcRow({ label: '学习新词', desc: '重启输入法后生效' }) {
            Toggle({ type: ToggleType.Switch, isOn: this.learnOn })
              .onChange((isOn: boolean) => {
                if (isOn === this.learnOn) {
                  return;
                }
                this.apply(this.next(6, isOn ? 1 : 0), isOn ? '已开启学习' : '已关闭学习');
              })
          }
          this.rowSep()
          PcRow({ label: '快捷输入', hint: 'date / time / week / rmb123.45' }) {
            Toggle({ type: ToggleType.Switch, isOn: this.quickInputOn })
              .onChange((isOn: boolean) => {
                if (isOn === this.quickInputOn) {
                  return;
                }
                this.setQuickInput(isOn);
              })
          }
          this.rowSep()
          PcLinkRow({
            label: '辅助码',
            value: this.auxCodeOn ? '已开启 · ' + this.auxDictName : '关闭',
            onTap: () => this.openAuxTables()
          })
          this.rowSep()
          PcLinkRow({
            label: '模糊音',
            value: this.fuzzyValueText(),
            onTap: () => { this.openSub('fuzzy'); }
          })
        }
        .width('100%')
        .cardShell()
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .padding({ left: 16, right: 16, bottom: 16 })
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    // 边界反馈：List 默认 Spring 但 alwaysEnabled=false（不满一屏不回弹），显式打开
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 分类 3：外观

  @Builder catLook() {
    List() {
      ListItem() {
        this.sectionTitle('皮肤')
      }
      ListItem() {
        Column() {
          PcLinkRow({
            label: '皮肤',
            value: this.currentSkinLabel(),
            onTap: () => { this.openSub('skin'); }
          })
        }
        .width('100%')
        .cardShell()
      }
      ListItem() {
        this.sectionTitle('外观')
      }
      ListItem() {
        Column() {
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
        .width('100%')
        .cardShell()
      }
      ListItem() {
        this.sectionTitle('窗口与排版')
      }
      ListItem() {
        Column() {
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
          this.rowSep()
          PcRow({ label: '每页候选', hint: String(this.sliderCandidate) }) {
            Slider({ value: this.sliderCandidate, min: 1, max: 9, step: 1, style: SliderStyle.OutSet })
              .width(160)
              .onChange((value: number, mode: SliderChangeMode) => {
                this.sliderCandidate = Math.round(value);
                if (mode === SliderChangeMode.End) {
                  this.apply(this.next(0, Math.round(value)), '每页候选');
                }
              })
          }
          this.rowSep()
          PcRow({ label: '候选字号', hint: String(this.sliderFontSize) + ' vp' }) {
            Slider({ value: this.sliderFontSize, min: 12, max: 24, step: 1, style: SliderStyle.OutSet })
              .width(160)
              .onChange((value: number, mode: SliderChangeMode) => {
                this.sliderFontSize = Math.round(value);
                if (mode === SliderChangeMode.End) {
                  this.apply(this.next(1, Math.round(value)), '候选字号');
                }
              })
          }
          this.rowSep()
          PcRow({ label: '显示状态条', hint: '隐藏后候选窗与中英切换不受影响' }) {
            Toggle({ type: ToggleType.Switch, isOn: this.showStatusBar })
              .onChange((isOn: boolean) => {
                if (isOn === this.showStatusBar) {
                  return;
                }
                this.setStatusBar(isOn);
              })
          }
        }
        .width('100%')
        .cardShell()
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .padding({ left: 16, right: 16, bottom: 16 })
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    // 边界反馈：List 默认 Spring 但 alwaysEnabled=false（不满一屏不回弹），显式打开
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 分类 4：数据

  @Builder catData() {
    List() {
      if (this.pendingDeploy || this.deployDone || this.deployError.length > 0) {
        ListItem() {
          this.pendingBanner()
        }
      }
      ListItem() {
        this.sectionTitle('维护')
      }
      ListItem() {
        Column() {
          PcLinkRow({
            label: '高级配置',
            value: '.custom.yaml',
            onTap: () => { this.openCustomDirPanel(); }
          })
          this.rowSep()
          PcLinkRow({
            label: '重新部署',
            value: '使修改生效',
            chevron: false,
            interactive: !this.deploying,
            onTap: () => { this.maintain('redeploy'); }
          })
          this.rowSep()
          PcLinkRow({
            label: '恢复默认设置',
            value: '保留词库与学习记录',
            onTap: () => {
              AlertDialog.show({
                title: '恢复默认设置',
                message: '会清空候选数/字号/皮肤/方案等设置；词库与学习记录保留。',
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
        .width('100%')
        .cardShell()
      }
      ListItem() {
        this.sectionTitle('危险操作')
      }
      ListItem() {
        Column() {
          PcLinkRow({
            label: '清空学习记录',
            value: '将删除学习记录，不可恢复',
            danger: true,
            interactive: !this.deploying,
            onTap: () => { this.confirmMaintain('clear', '清空学习记录'); }
          })
          this.rowSep()
          PcLinkRow({
            label: '重置并重装数据',
            value: '恢复随包词库',
            danger: true,
            interactive: !this.deploying,
            onTap: () => { this.confirmMaintain('reset', '重置并重装数据'); }
          })
        }
        .width('100%')
        .cardShell()
      }
      if (this.hint.length > 0) {
        ListItem() {
          Text(this.hint)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .maxLines(3)
            .padding({ left: 12, right: 12, top: 8 })
        }
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .padding({ left: 16, right: 16, bottom: 16 })
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    // 边界反馈：List 默认 Spring 但 alwaysEnabled=false（不满一屏不回弹），显式打开
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 分类 5：关于

  @Builder catAbout() {
    List() {
      ListItem() {
        Column() {
          Row({ space: $r('sys.float.padding_level4') }) {
            Image($r('app.media.app_icon_opaque'))
              .width(56)
              .height(56)
              .borderRadius($r('sys.float.corner_radius_level12'))
              .objectFit(ImageFit.Cover)
            Column({ space: 4 }) {
              // 关于页 hero 品牌：24vp
              Text('橙子输入法')
                .fontSize(24)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
              Text('v' + this.appVersion)
                .fontSize($r('sys.float.ohos_id_text_size_caption'))
                .fontColor($r('sys.color.font_secondary'))
              Text('基于 Rime 引擎')
                .fontSize($r('sys.float.ohos_id_text_size_caption'))
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
          }
          .width('100%')
          .padding($r('sys.float.padding_level6'))
        }
        .width('100%')
        .cardShell()
      }
      ListItem() {
        Column() {
          PcLinkRow({
            label: '帮助与排障',
            onTap: () => { this.openGuide(); }
          })
          this.rowSep()
          PcLinkRow({
            label: '开源许可与第三方声明',
            onTap: () => { this.openSub('legal'); }
          })
          this.rowSep()
          PcLinkRow({
            label: '隐私政策',
            onTap: () => { this.openUrl(PRIVACY_URL); }
          })
          this.rowSep()
          PcLinkRow({
            label: '用户协议',
            onTap: () => { this.openTerms(); }
          })
        }
        .width('100%')
        .margin({ top: $r('sys.float.padding_level3') })
        .cardShell()
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .padding({ left: 16, right: 16, bottom: 16 })
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    // 边界反馈：List 默认 Spring 但 alwaysEnabled=false（不满一屏不回弹），显式打开
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 子页：皮肤

  @Builder skinPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level4') }) {
        if (this.narrow) {
          Column({ space: $r('sys.float.padding_level4') }) {
            this.skinLister(true)
            this.skinEditor()
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
        } else {
          Row({ space: $r('sys.float.padding_level6') }) {
            this.skinLister(false)
            this.skinEditor()
          }
          .width('100%')
          .alignItems(VerticalAlign.Top)
        }
        Text('内置：素白 / 宣纸 / 夜墨 / 墨韵 + 小狼毫 Apathy / Aqua / Lost Temple；导入与自定义皮肤存到 files/rime-user/skin/。')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    // 边界反馈：Scroll 默认 EdgeEffect.None，显式给 Spring 才有回弹/越界动效
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  /** 左侧皮肤列表：每行＝色块缩略 + 名称 + 标记，点击即应用 */
  @Builder skinLister(fullWidth: boolean) {
    Column({ space: 2 }) {
      Text('皮肤列表')
        .fontSize($r('sys.float.ohos_id_text_size_caption'))
        .fontColor($r('sys.color.font_secondary'))
        .width('100%')
        .padding({ left: 8, bottom: 4 })
      ForEach(this.skins, (sk: Skin) => {
        Row({ space: 8 }) {
          // 选中区（缩略 + 名称 + ✓）单独包一层：行尾「删」是它的兄弟节点，点「删」不会冒泡触发选中
          Row({ space: 8 }) {
            // 缩略：底 3 条竖色：底色 / 文字色 / 高亮色
          Row() {
            Column().width(6).height('100%').backgroundColor(sk.back)
            Column().width(6).height('100%').backgroundColor(sk.text)
            Column().width(6).height('100%').backgroundColor(sk.accent)
          }
          .height(24)
          .clip(true)
          .borderRadius(4)
          .border({ width: 1, color: $r('sys.color.comp_divider') })
          Column({ space: 2 }) {
            Text(sk.label)
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .fontColor($r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(sk.custom ? `自定义 · ${sk.id}` : `内置 · ${sk.id}`)
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
          if (this.skinId === sk.id) {
              Text('✓')
                .fontSize($r('sys.float.ohos_id_text_size_body2'))
                .fontColor($r('sys.color.comp_background_emphasize'))
            }
          }
          .layoutWeight(1)
          .height('100%')
          .onClick(() => {
            this.selectSkin(sk.id);
            this.hint = '皮肤 ' + sk.label;
          })
          // 行内只保留选中区；改名/删除入口统一放在右侧编辑区按钮行（与导入/复制同排）
        }
        .width('100%')
        .height(46)
        .padding({ left: 8, right: 8 })
        .borderRadius($r('sys.float.corner_radius_level8'))
        // 选中行恒用 comp_background_secondary，不被 hover/按下覆盖；未选中行 hover 用 interactive_hover、
        // 按下用 interactive_pressed（PC 桌面按压反馈）
        .backgroundColor(this.skinId === sk.id ? $r('sys.color.comp_background_secondary') :
          (this.pressedSkinId === sk.id ? $r('sys.color.interactive_pressed') :
            (this.hoverSkinId === sk.id ? $r('sys.color.interactive_hover') : Color.Transparent)))
        // 键盘焦点描边：与 SettingRow 的 focused 样式一致（2vp 强调色），border 画在盒内不改尺寸
        .border({
          width: this.focusedSkinId === sk.id ? 2 : 0,
          color: $r('sys.color.comp_background_emphasize'),
          radius: $r('sys.float.corner_radius_level8')
        })
        .onHover((isHover: boolean) => {
          if (isHover) {
            this.hoverSkinId = sk.id;
          } else if (this.hoverSkinId === sk.id) {
            this.hoverSkinId = '';
          }
        })
        .onTouch((e: TouchEvent) => {
          if (e.type === TouchType.Down) {
            this.pressedSkinId = sk.id;
          } else if (this.pressedSkinId === sk.id) {
            this.pressedSkinId = '';
          }
        })
        .focusable(true)
        .onFocus(() => { this.focusedSkinId = sk.id; })
        .onBlur(() => {
          if (this.focusedSkinId === sk.id) {
            this.focusedSkinId = '';
          }
        })
        // 键盘可达：Tab 到行后 Enter/空格=应用（与点击同一条路径，避免两套逻辑）
        .onKeyEvent((event: KeyEvent) => {
          if (event.type === KeyType.Down &&
            (event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER ||
              event.keyCode === KeyCode.KEYCODE_SPACE)) {
            this.selectSkin(sk.id);
            this.hint = '皮肤 ' + sk.label;
            event.stopPropagation();
          }
        })
      }, (sk: Skin) => sk.id)
    }
    .width(fullWidth ? '100%' : 248)
    .alignItems(HorizontalAlign.Start)
  }

  /** 右侧：预览 + 操作 + YAML 编辑，保存后立即生效 */
  @Builder skinEditor() {
    Column({ space: $r('sys.float.padding_level2') }) {
      SkinPreview({
        colors: colorsOf(this.skinId, this.previewDark),
        vertical: this.layout === LAYOUT_VERTICAL
      })
        .width('100%')

      Row({ space: 6 }) {
        SegChips({
          labels: ['浅色预览', '深色预览'],
          selected: this.previewDark ? 1 : 0,
          onPick: (index: number) => { this.previewDark = index === 1; }
        })
        Blank()
        Text(skinById(this.skinId).id)
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_tertiary'))
      }
      .width('100%')

      // 四个动作同一行、同尺寸、默认按钮样式：导入 / 复制 / 重命名 / 删除
      Row({ space: $r('sys.float.padding_level2') }) {
        Button('导入')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .layoutWeight(1)
          .height(32)
          .onClick(() => { this.importSkin(); })
        Button('复制')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .layoutWeight(1)
          .height(32)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .fontColor($r('sys.color.font_primary'))
          .onClick(() => { this.copyCurrentSkin(); })
        Button('重命名')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .layoutWeight(1)
          .height(32)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .fontColor($r('sys.color.font_primary'))
          .onClick(() => { this.startRename(); })
        Button('删除')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .layoutWeight(1)
          .height(32)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .fontColor($r('sys.color.font_primary'))
          .onClick(() => { this.removeSkin(); })
      }
      .width('100%')

      // 重命名输入行：点「重命名」后展开；「确定」即二次确认，取消退出不改名
      if (this.renameOpen) {
        Row({ space: 6 }) {
          TextInput({ text: this.renameDraft, placeholder: '新名称' })
            .layoutWeight(1)
            .height(32)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .onChange((v: string) => { this.renameDraft = v; })
            .onSubmit(() => { this.finishRename(); })
          Button('确定')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .onClick(() => { this.finishRename(); })
          Button('取消')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(32)
            .onClick(() => { this.renameOpen = false; })
        }
        .width('100%')
      }
      Text('皮肤配置（与 weasel.custom.yaml 同构，颜色 0xBBGGRR）：')
        .fontSize($r('sys.float.ohos_id_text_size_caption'))
        .fontColor($r('sys.color.font_secondary'))
        .width('100%')
        .margin({ top: $r('sys.float.padding_level2') })

      TextArea({ text: this.skinYaml, placeholder: '从 rime 皮肤配置里整段粘贴 preset_color_schemes 段' })
        .fontSize($r('sys.float.ohos_id_text_size_caption'))
        .width('100%')
        .height(220)
        .onChange((v: string) => {
          this.skinYaml = v;
          this.yamlError = '';
        })

      if (this.yamlError.length > 0) {
        Text(this.yamlError)
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.warning'))
          .width('100%')
          .maxLines(3)
      }

      Row({ space: $r('sys.float.padding_level2') }) {
        Button('保存并应用')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .height(32)
          .onClick(() => { this.saveSkinYaml(); })
        Text('保存后候选窗下次显示即生效，不需要部署')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .layoutWeight(1)
      }
      .width('100%')

      if (this.skinHint.length > 0) {
        Text(this.skinHint)
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
          .maxLines(3)
      }
    }
    .width(this.narrow ? '100%' : undefined)
    .layoutWeight(this.narrow ? 0 : 1)
    .alignItems(HorizontalAlign.Start)
  }

  // ================================================================ 子页：用户词

  @Builder dictPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        Row({ space: $r('sys.float.padding_level2') }) {
          Button('导出官方文本')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.requestUserDict('export'); })
          Button('备份快照')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.requestUserDict('backup'); })
        }.width('100%')
        TextInput({ placeholder: '粘贴 *.userdb.txt 内容（文字\\t编码\\t权重\\t次数）' })
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .width('100%')
          .height(32)
          .onChange((v: string) => { this.importText = v; })
        Row({ space: $r('sys.float.padding_level2') }) {
          Button('导入（合并）')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .enabled(!this.deploying)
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
      .cardShell()
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 子页：基础词库

  @Builder wordBankPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        if (this.pendingDeploy || this.deployDone || this.deployError.length > 0) {
          this.pendingBanner()
        }
        Row({ space: 8 }) {
          Button('导入基础词库')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .enabled(!this.deploying)
            .onClick(() => { this.importBaseDict(); })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
        this.sectionTitle('当前方案')
        Column() {
          PcLinkRow({ label: '方案', value: this.currentSchemaDisplay(), chevron: false, interactive: false })
          this.rowSep()
          PcLinkRow({ label: '词库模式', value: this.dictModeLabel(), chevron: false, interactive: false })
          this.rowSep()
          PcLinkRow({ label: '已应用词库', value: this.dictAppliedNames(), chevron: false, interactive: false })
          this.rowSep()
          PcRow({ label: '恢复默认词库', hint: this.dictMeta === null ? '当前已是默认' : '' }) {
            Button('恢复')
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .height(32)
              .enabled(this.dictMeta !== null && !this.deploying)
              .backgroundColor($r('sys.color.comp_background_tertiary'))
              .fontColor($r('sys.color.font_primary'))
              .onClick(() => { this.confirmRestoreDict(); })
          }
        }
        .width('100%')
        .cardShell()

        this.sectionTitle('已导入词库')
        if (this.importedDicts.length === 0) {
          Column({ space: 8 }) {
            Text('还没有导入词库，点右上角「导入基础词库」')
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding({ left: 16, right: 16, top: 16, bottom: 16 })
          .cardShell()
        } else {
          Column() {
            ForEach(this.importedDicts, (d: ImportedDict, i: number) => {
              if (i > 0) {
                this.rowSep()
              }
              Row({ space: $r('sys.float.padding_level2') }) {
                Column({ space: 2 }) {
                  Row({ space: $r('sys.float.padding_level2') }) {
                    Text(d.name)
                      .fontSize($r('sys.float.ohos_id_text_size_body2'))
                      .fontColor($r('sys.color.font_primary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    if (this.isDictApplied(d.name)) {
                      Text('已应用')
                        .fontSize($r('sys.float.ohos_id_text_size_caption'))
                        .fontColor($r('sys.color.font_on_primary'))
                        .backgroundColor($r('sys.color.comp_background_emphasize'))
                        .borderRadius($r('sys.float.corner_radius_level4'))
                        .padding({ left: 4, right: 4 })
                    }
                  }
                  Text(`${this.dictSizeLabel(d)} · ${d.file}`)
                    .fontSize($r('sys.float.ohos_id_text_size_caption'))
                    .fontColor($r('sys.color.font_secondary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                Button('合并')
                  .fontSize($r('sys.float.ohos_id_text_size_body2'))
                  .height(32)
                  .enabled(!this.deploying)
                  .onClick(() => { this.applyDict(d.file, 'merge'); })
                Button('替换')
                  .fontSize($r('sys.float.ohos_id_text_size_body2'))
                  .height(32)
                  .enabled(!this.deploying)
                  .backgroundColor($r('sys.color.comp_background_tertiary'))
                  .fontColor($r('sys.color.warning'))
                  .onClick(() => { this.confirmReplaceDict(d); })
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 8, bottom: 8 })
            }, (d: ImportedDict) => d.file)
          }
          .width('100%')
          .cardShell()
        }

        if (this.dictHint.length > 0) {
          Text(this.dictHint)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .maxLines(3)
        }
        Text('导入后首次编译约几秒；请确认你有权使用该词库。重复词条按靠前的词库优先。')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 子页：自定义短语

  @Builder phrasesPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        if (this.pendingDeploy || this.deployDone || this.deployError.length > 0) {
          this.pendingBanner()
        }
        if (countPhrases(this.phrasesText) === 0) {
          Column({ space: 2 }) {
            Text('还没有自定义短语')
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .fontColor($r('sys.color.font_primary'))
            Text('在下方新建')
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding($r('sys.float.padding_level3'))
          .cardShell()
        }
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
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .enabled(!this.deploying)
            .onClick(() => { this.savePhrasesNow(); })
          Button('重新载入')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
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
      .cardShell()
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 子页：辅助码

  @Builder auxTablesPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level4') }) {
        if (this.pendingDeploy || this.deployDone || this.deployError.length > 0) {
          this.pendingBanner()
        }
        Column() {
          PcRow({ label: '启用辅助码筛选', hint: '自然码 · ZRM_Aux-code_4.3' }) {
            Toggle({ type: ToggleType.Switch, isOn: this.auxCodeOn })
              .onChange((isOn: boolean) => {
                if (isOn === this.auxCodeOn) {
                  return;
                }
                this.setAuxCode(isOn);
              })
          }
          Text('打拼音后按 ; 筛选，;; 不学习')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .padding({ left: 16, right: 16, bottom: 10 })
        }
        .width('100%')
        .cardShell()

        Row({ space: 8 }) {
          Text('码表')
            .fontSize(20)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Button('导入码表')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .enabled(!this.deploying)
            .onClick(() => { this.importAuxTableFile(); })
        }
        .width('100%')
        this.sectionTitle('当前码表')
        Column() {
          PcLinkRow({ label: '码表', value: this.auxDictName, chevron: false, interactive: false })
          this.rowSep()
          Text('每行 字=码，UTF-8；修改后需重新部署。')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .padding({ left: 16, right: 16, top: 8, bottom: 10 })
        }
        .width('100%')
        .cardShell()

        this.sectionTitle('码表列表')
        Column() {
          if (this.auxTables.length === 0) {
            Column({ space: 8 }) {
              Text('没有找到码表，点右上角「导入码表」')
                .fontSize($r('sys.float.ohos_id_text_size_body2'))
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding({ left: 16, right: 16, top: 12, bottom: 12 })
          } else {
            ForEach(this.auxTables, (t: AuxTableInfo, i: number) => {
              if (i > 0) {
                this.rowSep()
              }
              Row({ space: 8 }) {
                Column({ space: 2 }) {
                  Text(t.name)
                    .fontSize($r('sys.float.ohos_id_text_size_body2'))
                    .fontColor($r('sys.color.font_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(`${t.entries} 条 · ${t.source === 'user' ? '用户' : '内置'}`)
                    .fontSize($r('sys.float.ohos_id_text_size_caption'))
                    .fontColor($r('sys.color.font_secondary'))
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                .onClick(() => { this.useAuxTable(t.name); })
                if (this.auxDictName === t.name) {
                  Text('使用中')
                    .fontSize($r('sys.float.ohos_id_text_size_caption'))
                    .fontColor($r('sys.color.font_on_primary'))
                    .backgroundColor($r('sys.color.comp_background_emphasize'))
                    .borderRadius($r('sys.float.corner_radius_level4'))
                    .padding({ left: 4, right: 4 })
                }
                Button('编辑')
                  .fontSize($r('sys.float.ohos_id_text_size_caption'))
                  .height(32)
                  .backgroundColor($r('sys.color.comp_background_tertiary'))
                  .fontColor($r('sys.color.font_primary'))
                  .onClick(() => { this.editAuxTable(t.name); })
                if (t.source === 'user') {
                  Button('删除')
                    .fontSize($r('sys.float.ohos_id_text_size_caption'))
                    .height(32)
                    .enabled(!this.deploying)
                    .backgroundColor($r('sys.color.comp_background_tertiary'))
                    .fontColor($r('sys.color.warning'))
                    .onClick(() => { this.deleteAux(t.name); })
                }
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
            }, (t: AuxTableInfo) => `${t.name}-${t.source}`)
          }
        }
        .width('100%')
        .cardShell()

        if (this.auxEditName.length > 0) {
          this.sectionTitle(`编辑：${this.auxEditName}`)
          Column({ space: 8 }) {
            TextArea({ text: this.auxEditText, placeholder: '字=码' })
              .width('100%')
              .height(240)
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .onChange((v: string) => { this.auxEditText = v; })
            Row({ space: 8 }) {
              Button('保存')
                .fontSize($r('sys.float.ohos_id_text_size_body2'))
                .height(32)
                .enabled(!this.deploying)
                .onClick(() => { this.saveAuxEdit(); })
              Button('取消')
                .fontSize($r('sys.float.ohos_id_text_size_body2'))
                .height(32)
                .backgroundColor($r('sys.color.comp_background_tertiary'))
                .fontColor($r('sys.color.font_primary'))
                .onClick(() => {
                  this.auxEditName = '';
                  this.auxEditText = '';
                })
            }
            .width('100%')
          }
          .width('100%')
          .padding(16)
          .cardShell()
        }

        Row({ space: 8 }) {
          Text(this.auxHint)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .layoutWeight(1)
            .maxLines(3)
        }
        .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 子页：模糊音

  @Builder fuzzyPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        if (this.pendingDeploy || this.deployDone || this.deployError.length > 0) {
          this.pendingBanner()
        }
        Column() {
          PcRow({ label: '预设', hint: this.fuzzyDeploying ? '部署中…' : '' }) {
            SegChips({
              labels: ['关闭', '常用', '全部'],
              selected: this.fuzzyPresetIndex(),
              onPick: (index: number) => { this.pickFuzzyPreset(index); }
            })
          }
          this.rowSep()
          PcRow({ label: this.fuzzyLabel('zh') }) {
            Toggle({ type: ToggleType.Switch, isOn: this.fuzzyHas('zh') })
              .enabled(!this.fuzzyDeploying)
              .onChange((isOn: boolean) => { this.setFuzzyGroup('zh', isOn); })
          }
          this.rowSep()
          PcRow({ label: this.fuzzyLabel('ch') }) {
            Toggle({ type: ToggleType.Switch, isOn: this.fuzzyHas('ch') })
              .enabled(!this.fuzzyDeploying)
              .onChange((isOn: boolean) => { this.setFuzzyGroup('ch', isOn); })
          }
          this.rowSep()
          PcRow({ label: this.fuzzyLabel('sh') }) {
            Toggle({ type: ToggleType.Switch, isOn: this.fuzzyHas('sh') })
              .enabled(!this.fuzzyDeploying)
              .onChange((isOn: boolean) => { this.setFuzzyGroup('sh', isOn); })
          }
          this.rowSep()
          PcRow({ label: this.fuzzyLabel('an') }) {
            Toggle({ type: ToggleType.Switch, isOn: this.fuzzyHas('an') })
              .enabled(!this.fuzzyDeploying)
              .onChange((isOn: boolean) => { this.setFuzzyGroup('an', isOn); })
          }
          PcRow({ label: this.fuzzyLabel('en') }) {
            Toggle({ type: ToggleType.Switch, isOn: this.fuzzyHas('en') })
              .enabled(!this.fuzzyDeploying)
              .onChange((isOn: boolean) => { this.setFuzzyGroup('en', isOn); })
          }
          PcRow({ label: this.fuzzyLabel('in') }) {
            Toggle({ type: ToggleType.Switch, isOn: this.fuzzyHas('in') })
              .enabled(!this.fuzzyDeploying)
              .onChange((isOn: boolean) => { this.setFuzzyGroup('in', isOn); })
          }
          PcRow({ label: this.fuzzyLabel('nl') }) {
            Toggle({ type: ToggleType.Switch, isOn: this.fuzzyHas('nl') })
              .enabled(!this.fuzzyDeploying)
              .onChange((isOn: boolean) => { this.setFuzzyGroup('nl', isOn); })
          }
          PcRow({ label: this.fuzzyLabel('fh') }) {
            Toggle({ type: ToggleType.Switch, isOn: this.fuzzyHas('fh') })
              .enabled(!this.fuzzyDeploying)
              .onChange((isOn: boolean) => { this.setFuzzyGroup('fh', isOn); })
          }
          PcRow({ label: this.fuzzyLabel('rl') }) {
            Toggle({ type: ToggleType.Switch, isOn: this.fuzzyHas('rl') })
              .enabled(!this.fuzzyDeploying)
              .onChange((isOn: boolean) => { this.setFuzzyGroup('rl', isOn); })
          }
        }
        .width('100%')
        .cardShell()
        Text('模糊音只放宽编码匹配，不改词库；用户自带 *.custom.yaml 时不会覆盖。')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
          .padding({ left: 12, right: 12, top: 12, bottom: 12 })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 子页：高级配置文件查看

  /** 顶部一行：文件名 · 共 N 行 / 已截断 */
  private customFileHeader(): string {
    if (this.selectedFile.length === 0) {
      return '高级配置';
    }
    const note: string = this.fileNote.length > 0 ? ' · ' + this.fileNote : '';
    return this.selectedFile + note;
  }

  @Builder customFileList() {
    List({ space: 2 }) {
      ForEach(this.customFiles, (f: string) => {
        ListItem() {
          Row() {
            Text(f)
              .fontFamily('monospace')
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .fontColor(f === this.selectedFile ? $r('sys.color.font_emphasize') : $r('sys.color.font_primary'))
          }
          .width('100%')
          .height(40)
          .padding({ left: $r('sys.float.padding_level4'), right: $r('sys.float.padding_level4') })
          .borderRadius($r('sys.float.corner_radius_level8'))
          .backgroundColor(f === this.selectedFile ? $r('sys.color.comp_background_tertiary') : $r('sys.color.comp_background_primary'))
          .onClick(() => { this.selectCustomFile(f); })
        }
      }, (f: string) => f)
    }
    .width(this.customPanelWidth >= 800 ? CUSTOM_LIST_W : '100%')
    .height(this.customPanelWidth >= 800 ? '100%' : CUSTOM_LIST_H)
    .padding($r('sys.float.padding_level1'))
    .borderRadius($r('sys.float.corner_radius_level12'))
    .backgroundColor($r('sys.color.comp_background_primary'))
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  @Builder customFileContentView() {
    Column() {
      if (this.fileErr.length > 0) {
        Text(this.fileErr)
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .width('100%')
          .padding(12)
      } else if (this.fileContent.length === 0) {
        Text(this.fileNote.length > 0 ? this.fileNote : '（空文件）')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
          .padding(12)
      } else {
        Scroll() {
          Text(this.fileContent)
            .fontFamily('monospace')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .width('100%')
            .padding(12)
        }
        .width('100%')
        .height('100%')
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .align(Alignment.TopStart)
      }
    }
    .layoutWeight(1)
    .height('100%')
    .borderRadius($r('sys.float.corner_radius_level12'))
    .backgroundColor($r('sys.color.comp_background_primary'))
    .clip(true)
  }

  /** 查看文件子页：宽窗口左右两栏（列表 260vp + 内容占满），窄窗口上下排 */
  @Builder customFilesPanel() {
    Column() {
      Column({ space: 8 }) {
        Row({ space: $r('sys.float.padding_level2') }) {
          Text(this.customDirView().length > 0 ? this.customDirView() : '高级配置目录未统一，请联系开发者')
            .fontFamily('monospace')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .layoutWeight(1)
            .maxLines(2)
            .wordBreak(WordBreak.BREAK_ALL)
          Button('复制')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.copyCustomDirPath(); })
        }
        .width('100%')
        Text('这里的 yaml 会直接覆盖默认配置，改错会导致候选异常；不确定就先「生成示例」再改。修改后需点「重新部署」才生效。')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Flex({ wrap: FlexWrap.Wrap }) {
          Button('打开')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .margin({ right: 8, bottom: 8 })
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.openCustomDirInFileManager(); })
          Button('生成示例')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .margin({ right: 8, bottom: 8 })
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.ensureCustomSamples(); })
          Button('查看文件')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .margin({ right: 8, bottom: 8 })
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.reloadCustomFileList(); })
          Button('导入 .custom.yaml')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .enabled(!this.deploying)
            .margin({ right: 8, bottom: 8 })
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.importCustomYaml(); })
          Button('导出')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .margin({ right: 8, bottom: 8 })
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            .onClick(() => { this.exportCustomZip(); })
          Button('重新部署')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .enabled(!this.deploying)
            .margin({ right: 8, bottom: 8 })
            .onClick(() => { this.maintain('redeploy'); })
        }
        .width('100%')
        if (this.hint.length > 0) {
          Text(this.hint)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .maxLines(3)
        }
      }
      .width('100%')
      .padding({ left: $r('sys.float.padding_level8'), right: $r('sys.float.padding_level8'), top: $r('sys.float.padding_level4'), bottom: $r('sys.float.padding_level2') })

      Row({ space: $r('sys.float.padding_level2') }) {
        Row() {
          // SDK 里没有可用的 BackButton 组件，用 SymbolGlyph 画返回箭头（与输入法面板一致）；实测 SymbolGlyph 的测量宽度只有 fontSize 的一半左右（px），所以必须显式给 .width()/.height()，否则上架检查判图标 <12vp
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(20)
            .fontColor([$r('sys.color.font_primary')])
            .width(20).height(20)
        }
        .width(40)
        .height(32)
        .justifyContent(FlexAlign.Center)
        .borderRadius($r('sys.float.corner_radius_level8'))
        .focusable(true)
        .backgroundColor(this.backHovered ? $r('sys.color.interactive_hover') : Color.Transparent)
        .border({
          width: this.backFocused ? 2 : 0,
          color: $r('sys.color.comp_background_emphasize'),
          radius: $r('sys.float.corner_radius_level8')
        })
        .onHover((isHover: boolean) => { this.backHovered = isHover; })
        .onFocus(() => { this.backFocused = true; })
        .onBlur(() => { this.backFocused = false; })
        .onClick(() => { this.pathStack.pop(); })
        .onKeyEvent((e: KeyEvent) => {
          if (e.type !== KeyType.Down) {
            return;
          }
          if (e.keyCode === KeyCode.KEYCODE_ENTER || e.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER ||
            e.keyCode === KeyCode.KEYCODE_SPACE) {
            e.stopPropagation();
            this.pathStack.pop();
          }
        })
        Text(this.customFileHeader())
          .fontSize(20)
          .fontWeight(FontWeight.Medium)
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Button('复制内容')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .height(32)
          .onClick(() => { this.copyCustomFileContent(); })
        Button('重新载入')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .height(32)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .fontColor($r('sys.color.font_primary'))
          .onClick(() => {
            this.loadCustomFile(this.selectedFile);
            this.toast('已重新载入');
          })
      }
      .width('100%')
      .height(56)
      .padding({ left: $r('sys.float.padding_level4'), right: $r('sys.float.padding_level8') })

      if (this.customPanelWidth >= 800) {
        Row({ space: $r('sys.float.padding_level2') }) {
          this.customFileList()
          this.customFileContentView()
        }
        .width('100%')
        .layoutWeight(1)
        .alignItems(VerticalAlign.Top)
        .padding({ left: $r('sys.float.padding_level8'), right: $r('sys.float.padding_level8'), bottom: $r('sys.float.padding_level8') })
      } else {
        Column({ space: $r('sys.float.padding_level2') }) {
          this.customFileList()
          this.customFileContentView()
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: $r('sys.float.padding_level8'), right: $r('sys.float.padding_level8'), bottom: $r('sys.float.padding_level8') })
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .onAreaChange((_old: Area, next: Area) => {
      const w: number = Number(next.width);
      if (!Number.isNaN(w) && w > 0) {
        this.customPanelWidth = w;
      }
    })
  }

  // ================================================================ 子页：许可 / 隐私 / 协议

  @Builder legalPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        Text(this.legalText.length > 0 ? this.legalText : '正在读取…')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .fontColor($r('sys.color.font_primary'))
          .width('100%')
          .lineHeight(24)
          .constraintSize({ maxWidth: 720 })
        Row({ space: $r('sys.float.padding_level2') }) {
          Button('重新读取')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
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
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .onClick(() => { this.openUrl(PRIVACY_URL); })
          Button('用户协议')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .fontColor($r('sys.color.font_primary'))
            // 应用内子页（可滚动 + 返回），不再跳系统浏览器
            .onClick(() => { this.openTerms(); })
        }.width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    // 边界反馈：Scroll 默认 EdgeEffect.None，显式给 Spring 才有回弹/越界动效
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  /**
   * 子页：《用户协议》（应用内页面，rawfile/legal/terms.txt）。
   * 正文允许选中复制（.copyOption），审核点协议时常会试复制；底部留外部托管的隐私政策入口。
   */
  @Builder termsPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        Text(this.termsText.length > 0 ? this.termsText : '正在读取…')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .fontColor($r('sys.color.font_primary'))
          .lineHeight(24)
          .width('100%')
          .constraintSize({ maxWidth: 720 })
          .copyOption(CopyOptions.LocalDevice)   // 允许选中复制，审核常点
        Button('查看隐私政策')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .height(32)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .fontColor($r('sys.color.font_primary'))
          .margin({ top: $r('sys.float.padding_level4') })
          .onClick(() => { this.openUrl(PRIVACY_URL); })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    // 边界反馈：Scroll 默认 EdgeEffect.None，显式给 Spring 才有回弹/越界动效
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 子页：启用与排障

  @Builder helpPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        this.sectionTitle('概念说明')
        Column() {
          ForEach(this.helpConcepts, (c: HelpConcept, i: number) => {
            if (i > 0) {
              this.rowSep()
            }
            Column({ space: 2 }) {
              Text(c.name)
                .fontSize($r('sys.float.ohos_id_text_size_body2'))
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
              Text(c.what)
                .fontSize($r('sys.float.ohos_id_text_size_caption'))
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
                .maxLines(2)
              Text(`在哪改：${c.where} · ${c.when}`)
                .fontSize($r('sys.float.ohos_id_text_size_caption'))
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
                .maxLines(2)
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start)
            .padding({ left: 16, right: 16, top: 10, bottom: 10 })
          }, (c: HelpConcept) => c.name)
        }
        .width('100%')
        .cardShell()

        this.sectionTitle('启用与排障')
        Column() {
          Text(GUIDE_STEPS)
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .fontColor($r('sys.color.font_primary'))
            .lineHeight(24)
            .width('100%')
            .padding(12)
            .copyOption(CopyOptions.LocalDevice)
        }
        .width('100%')
        .cardShell()

        this.sectionTitle('自检')
        Column() {
          PcRow({ label: '应用版本' }) {
            Text(this.appVersion)
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .fontColor($r('sys.color.font_secondary'))
          }
          this.rowSep()
          PcRow({ label: '输入法启用状态' }) {
            Text(this.imeEnabled)
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .fontColor($r('sys.color.font_secondary'))
          }
          this.rowSep()
          PcRow({ label: '当前输入法' }) {
            Text(this.currentIme)
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .fontColor($r('sys.color.font_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          this.rowSep()
          PcRow({ label: '数据版本' }) {
            Text(this.dataVersion)
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .fontColor($r('sys.color.font_secondary'))
          }
          this.rowSep()
          PcRow({ label: 'Lua 扩展' }) {
            Text(this.luaStatusText())
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .fontColor($r('sys.color.font_secondary'))
          }
          this.rowSep()
          PcRow({ label: '内置方案数' }) {
            Text(String(ENABLED_SCHEMAS.length))
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .fontColor($r('sys.color.font_secondary'))
          }
        }
        .width('100%')
        .cardShell()

        this.sectionTitle('操作')
        Column() {
          Row({ space: $r('sys.float.padding_level2') }) {
            Button('复制启用步骤')
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .height(32)
              .backgroundColor($r('sys.color.comp_background_tertiary'))
              .fontColor($r('sys.color.font_primary'))
              .onClick(() => { this.copyGuideSteps(); })
            Button('复制诊断信息')
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .height(32)
              .backgroundColor($r('sys.color.comp_background_tertiary'))
              .fontColor($r('sys.color.font_primary'))
              .onClick(() => { this.copyDiagnostics(); })
            Button('重新部署')
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .height(32)
              .onClick(() => {
                this.maintain('redeploy');
                this.guideHint = '已请求重新部署，稍候在候选窗看进度';
              })
          }
          .width('100%')
          .padding(12)
        }
        .width('100%')
        .cardShell()

        if (this.guideHint.length > 0) {
          Text(this.guideHint)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .padding({ left: 4, top: 4 })
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    // 边界反馈：Scroll 默认 EdgeEffect.None，显式给 Spring 才有回弹/越界动效
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 子页：管理方案（删除导入方案）

  @Builder schemaPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        Row({ space: 8 }) {
          Button('导入方案文件')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .enabled(!this.deploying)
            .onClick(() => { this.importSchemePackage(); })
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
        Text('内置 / 随包方案不可删除；只有「已导入」方案可删（只删方案文件，码表保留）。点一行切换/启用。')
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
        if (this.allSchemas.length === 0) {
          Text('暂无方案')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
        } else {
          ForEach(this.allSchemas, (sc: SchemaEntry) => {
            Row({ space: 8 }) {
              if (sc.id === this.activeSchemaId) {
                Row()
                  .width(3)
                  .height(24)
                  .borderRadius(2)
                  .backgroundColor($r('sys.color.comp_background_emphasize'))
              }
              Row({ space: 8 }) {
                Text(this.sourceTag(sc))
                  .fontSize($r('sys.float.ohos_id_text_size_caption'))
                  .fontColor($r('sys.color.font_secondary'))
                  .width(56)
                Text(sc.label)
                  .fontSize($r('sys.float.ohos_id_text_size_body1'))
                  .fontColor($r('sys.color.font_primary'))
                  .layoutWeight(1)
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(this.schemaStateText(sc))
                  .fontSize($r('sys.float.ohos_id_text_size_caption'))
                  .fontColor(sc.id === this.activeSchemaId
                    ? $r('sys.color.comp_background_emphasize') : $r('sys.color.font_secondary'))
                  .maxLines(1)
              }
              .layoutWeight(1)
              .height('100%')
              .onClick(() => { this.pickSchemaEntry(sc); })
              if (sc.source === 'imported' && sc.id !== this.activeSchemaId) {
                Button('删除')
                  .fontSize($r('sys.float.ohos_id_text_size_body2'))
                  .height(32)
                  .enabled(!this.deploying)
                  .backgroundColor($r('sys.color.comp_background_tertiary'))
                  .fontColor($r('sys.color.warning'))
                  .onClick(() => { this.confirmRemoveSchema(sc); })
              }
            }
            .width('100%')
            .height(48)
            .padding({ left: $r('sys.float.padding_level4'), right: $r('sys.float.padding_level4') })
            .borderRadius($r('sys.float.corner_radius_level8'))
            .backgroundColor(sc.id === this.activeSchemaId
              ? $r('sys.color.comp_background_primary')
              : (this.hoverSchemaId === sc.id ? $r('sys.color.interactive_hover') : $r('app.color.hm_page_bg')))
            .focusable(true)
            .border({
              width: this.focusSchemaId === sc.id ? 2 : 0,
              color: $r('sys.color.comp_background_emphasize'),
              radius: $r('sys.float.corner_radius_level8')
            })
            .onHover((isHover: boolean) => { this.hoverSchemaId = isHover ? sc.id : ''; })
            .onFocus(() => { this.focusSchemaId = sc.id; })
            .onBlur(() => { this.focusSchemaId = ''; })
            .onKeyEvent((e: KeyEvent) => {
              if (e.type !== KeyType.Down) {
                return;
              }
              if (e.keyCode === KeyCode.KEYCODE_ENTER || e.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER ||
                e.keyCode === KeyCode.KEYCODE_SPACE) {
                e.stopPropagation();
                this.pickSchemaEntry(sc);
              }
            })
          }, (sc: SchemaEntry) => sc.id)
        }
        if (this.importHint.length > 0) {
          Text(this.importHint)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .maxLines(3)
            .margin({ top: 8 })
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
      .padding($r('sys.float.padding_level8'))
      .cardShell()
    }
    .width('100%')
    .constraintSize({ maxWidth: 840 })
    .alignSelf(ItemAlign.Center)
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    // 边界反馈：Scroll 默认 EdgeEffect.None，显式给 Spring 才有回弹/越界动效
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 交互辅助

  private navOptions(): SelectOption[] {
    const out: SelectOption[] = [];
    for (const label of this.navLabels) {
      out.push({ value: label });
    }
    return out;
  }

  /** Esc 从子页返回分类页（侧栏点击不受影响；Ctrl+数字与系统快捷键冲突，已移除） */
  private handleKeyEvent(event: KeyEvent): void {
    if (event.keyCode === KeyCode.KEYCODE_ESCAPE && this.pathStack.size() > 1) {
      this.pathStack.pop();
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
