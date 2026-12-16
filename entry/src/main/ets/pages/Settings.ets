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
  RimeSettings, LAYOUT_HORIZONTAL, LAYOUT_VERTICAL } from '../common/Settings';
import { RimeEngine, SCHEMAS, ENABLED_SCHEMAS, SchemaInfo } from '../common/RimeEngine';
import { allSkins, Skin, loadSkinId, saveSkinId, loadCustomSkins, skinById, colorsOf,
  parseSkinText, missingSkinFields, saveCustomSkin, copyAsCustom, skinText, saveSkinText,
  SkinTextResult, rememberSkinColors, deleteCustomSkin, renameCustomSkin, saveSkinForm,
  SkinColors } from '../common/Skin';
import { loadPhrases, savePhrases, countPhrases } from '../common/Phrases';
import { exportUserDict } from '../common/Backup';
import { UserDictRequest, UserDictResult, writeRequest, readResult, saveImportText } from '../common/UserDict';
import { scanSchemas, pickSchemeFiles, importSchemeFiles, ImportReport, SchemaEntry, removeSchema,
  friendlyImportError, pickConfigFile, importConfigFile, fileNameFromUri, ConfigImportResult,
  bundledSchemas, BundledSchema, BUILTIN_SCHEMA_IDS } from '../common/SchemeImport';
import { util } from '@kit.ArkTS';
import { readTextOrEmpty } from '../common/RimeConfigWriter';
import fs from '@ohos.file.fs';
import { picker } from '@kit.CoreFileKit';
// promptAction：轻提示。注：CopyOptions 是 ArkUI 全局枚举，不能从 @kit.ArkUI import
import { promptAction } from '@kit.ArkUI';
import libhmrime from 'libhmrime.so';
// 首启隐私弹窗：同意状态只在 filesDir 里记一个版本号，不碰引擎/用户数据
import {
  PrivacyGate, privacyAcknowledged, savePrivacyAck, openExternalUrl
} from './PrivacyGate';
// 合规链接统一在 common/Links.ets 里维护（华为要求：不得指向 GitHub/博客/云笔记）
// 用户协议已改应用内页（rawfile/legal/terms.txt），这里只留外部托管的隐私政策
import { PRIVACY_URL } from '../common/Links';
// 鸿蒙 PC 规范：键盘事件判定用 KeyCode（Esc 返回子页），不用 keyText
import { KeyCode } from '@kit.InputKit';
// 设置页的行组件（hover + focusable + 焦点描边；危险操作红字）在 pages/settings/ 下
import { PcRow, PcLinkRow, SegChips, SettingsNavItem } from './settings/SettingRow';
import { SkinPreview } from './settings/SkinPreview';
// 定制目录的界面 API（engine-data，22eedf2）：路径只能是扩展进程视角，设置页不自己拼
import {
  customDirView as customDirViewApi,
  listCustomFiles as listCustomFilesApi,
  ensureCustomSamples as ensureCustomSamplesApi,
  exportCustomZip as exportCustomZipApi,
  exportCustomDirToDownload
} from '../common/CustomDir';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/SettingsPage';
const DARK_AUTO = 'auto';
/** 版本号展示的兜底值：正常从 bundleManager 读，读不到时用它 */
const APP_VERSION_FALLBACK = '1.0.0';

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
  /** 表单：7 个颜色（底/文字/强调/分隔/选中/标签/注释）+ 圆角 + 字号 + 横排 */
  @State formBack: string = '';
  @State formText: string = '';
  @State formAccent: string = '';
  @State formDivider: string = '';
  @State formHilite: string = '';
  @State formLabel: string = '';
  @State formComment: string = '';
  @State formRadius: number = 6;
  @State formFont: number = 0;
  @State formHorizontal: boolean = true;
  /** 重命名：展开输入框的标记与草稿 */
  @State renameOpen: boolean = false;
  @State renameDraft: string = '';
  /** 候选排布：horizontal 横排 / vertical 竖排 */
  @State layout: string = LAYOUT_HORIZONTAL;
  @State schemaId: string = 'luna_pinyin';
  @State ascii: boolean = false;
  @State hint: string = '';
  /** 定制目录子页：文件清单 / 当前文件 / 只读内容（改 yaml 后点「重新载入」刷新） */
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
  /** 自定义短语文本（内容来自 rime-user/custom_phrase.txt） */
  @State phrasesText: string = '';
  @State phrasesHint: string = '';
  private ctx: common.Context = getContext(this) as common.Context;
  /** 用户词典互导：用户粘贴的官方文本 + 最近一次结果 */
  @State importText: string = '';
  @State userDictHint: string = '';
  /** 输入方案列表（含导入的外部方案；空则回落到内置 SCHEMAS） */
  @State schemas: SchemaEntry[] = [];
  /**
   * 随包但还没部署的方案（rawfile 里有、部署目录里没有，scanSchemas 扫不到）。
   * 例如「笔画」：设置页在扩展进程之外，看不到扩展进程的部署目录，只能靠 engine-data
   * 的 bundledSchemas() 提供清单。选中它走和已部署方案完全相同的切换路径。
   */
  @State bundled: BundledSchema[] = [];
  /** 「随包方案」卡片行的 hover / 焦点 id（复用皮肤行的电脑端交互样式） */
  @State hoverBundledId: string = '';
  @State focusedBundledId: string = '';
  /** 外部方案导入结果 */
  @State importHint: string = '';
  /** Rime 配置文件导入结果（default.custom.yaml / weasel.custom.yaml 等） */
  @State configHint: string = '';
  /** 「关于」页的许可文本（rawfile/legal 下随包分发） */
  @State legalText: string = '';
  /** 《用户协议》正文（rawfile/legal/terms.txt，应用内页展示，不再跳浏览器） */
  @State termsText: string = '';
  /** 首启弹窗期间点《用户协议》：在弹窗层里叠一个可返回的协议页（未同意前不进设置页） */
  @State gateTermsVisible: boolean = false;
  /** terms.txt 是否已成功读过（失败时保持 false，下次进页面重试） */
  private termsLoaded: boolean = false;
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
      // 与许可正文同一时机预读协议正文：进「用户协议」子页立刻有内容
      this.loadTerms();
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

  /**
   * 定制目录（扩展进程视角）绝对路径：统一由 common/CustomDir.customDirView() 给出，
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

  /** 打开「用户协议」子页（应用内页面，可滚动 + 系统返回）；先确保正文已读 */
  private openTerms(): void {
    this.loadTerms();
    this.pathStack.pushPath({ name: 'terms' });
  }

  /**
   * 首启弹窗里点《用户协议》：先关掉弹窗（把 PrivacyGate 卡片从树上摘掉），
   * 再显示应用内协议页。不写同意记录、不进设置页 —— 未同意前 Navigation 里的
   * 设置内容一屏都不给看；「返回」把弹窗原样放回来。
   */
  private openGateTerms(): void {
    this.loadTerms();
    this.gateTermsVisible = true;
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
      promptAction.showToast({ message: '首次使用该方案需编译，约 15 秒' });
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
    rememberSkinColors(this.ctx, next.skin);
    this.hint = ok ? '已请求输入法进程执行，稍候在候选窗看进度' : '保存失败';
    hilog.info(DOMAIN, TAG, 'maintain %{public}s deploy=%{public}d reset=%{public}d clear=%{public}d',
      kind, next.deploySeq ?? 0, next.resetSeq ?? 0, next.clearSeq ?? 0);
  }

  private apply(next: RimeSettings, msg: string): void {
    const ok: boolean = saveSettings(this.ctx, next);
    rememberSkinColors(this.ctx, next.skin);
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
    this.refreshSkinText();
  }

  /** 把当前选中皮肤序列化成 YAML 填进右侧编辑区（格式与写盘、与 Weasel 一致） */
  private refreshSkinText(): void {
    if (skinById(this.skinId) === undefined) {
      return;
    }
    this.skinYaml = skinText(this.ctx, this.skinId);
    this.yamlError = '';
    const s: Skin = skinById(this.skinId);
    this.formBack = s.back;
    this.formText = s.text;
    this.formAccent = s.accent;
    this.formDivider = s.divider;
    this.formHilite = s.hilite;
    this.formLabel = s.labelColor;
    this.formComment = s.commentColor;
    this.formRadius = s.radius;
    this.formFont = s.fontPoint;
    this.formHorizontal = s.horizontal;
    this.renameOpen = false;
    this.renameDraft = '';
  }

  /** 表单保存：7 色 + 圆角 + 字号 + 横排写回自定义皮肤并立即应用 */
  private saveSkinForm(): void {
    if (!this.isCustomSkin()) {
      this.skinHint = '内置皮肤只读，先「复制为自定义」';
      return;
    }
    const colors: SkinColors = {
      back: this.formBack, text: this.formText, accent: this.formAccent,
      divider: this.formDivider, hilite: this.formHilite, label: this.formLabel,
      comment: this.formComment, radius: this.formRadius, fontPoint: this.formFont,
      horizontal: this.formHorizontal
    };
    const id: string = saveSkinForm(this.ctx, this.skinId, colors);
    if (id.length === 0) {
      this.skinHint = '保存失败：颜色格式不对（用 0xBBGGRR 或 #RRGGBB）';
      return;
    }
    this.reloadSkins();
    this.apply(this.curSkin(id), '皮肤 ' + skinById(id).label);
    this.refreshSkinText();
    this.skinHint = `已保存样式：${skinById(id).label}`;
  }

  /** 一键套用内置配色到表单（不落盘，需再点保存） */
  private fillForm(fromId: string): void {
    const s: Skin = skinById(fromId);
    this.formBack = s.back;
    this.formText = s.text;
    this.formAccent = s.accent;
    this.formDivider = s.divider;
    this.formHilite = s.hilite;
    this.formLabel = s.labelColor;
    this.formComment = s.commentColor;
    this.formRadius = s.radius;
    this.formFont = s.fontPoint;
    this.formHorizontal = s.horizontal;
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
   * 打开定制目录：沙箱目录文件管理器进不去，所以由 CustomDir 自动把 yaml/txt 导出到
   * `Download/<包名>/`（不再弹目录选择器），拿到该目录 uri 后拉起文件管理器定位过去。
   * 用户在那里改完，回本页点「导入」把文件搬回定制目录，再点「重新部署」生效。
   */
  private async openCustomDirInFileManager(): Promise<void> {
    try {
      const dirUri: string = await exportCustomDirToDownload();
      if (!dirUri) {
        this.hint = '导出定制目录失败，稍后再试';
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
      this.hint = '已导出到「下载/hmRime」并打开；改完点「导入」把文件搬回定制目录，再点「重新部署」才生效';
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

  /** 查看定制目录下的文件：弹窗列表，点文件名只读预览内容（.yaml/.txt，名称升序） */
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
        promptAction.showToast({ message: '已复制到剪贴板' });
      }).catch((e: Error) => {
        this.hint = '复制失败：' + e.message;
      });
    } catch (e) {
      this.hint = '复制失败：' + (e as Error).message;
    }
  }

  /** 导入：复用文档选择器，把 .yaml/.yml/.json 复制进定制目录（同名直接覆盖） */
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
      this.hint = copied > 0 ? `已导入 ${copied} 个文件到定制目录，点「重新部署」生效` : '导入失败：文件没读进来';
    }).catch((e: Error) => {
      this.hint = '导入失败：' + e.message;
    });
  }

  /**
   * 导出：先由扩展进程把定制目录打成 zip（沙箱内），再用保存选择器让用户选位置并拷贝。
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
      this.hint = msg.indexOf('empty') >= 0 ? '定制目录为空，没有可导出的内容' : '导出失败：' + msg;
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

  /** 保存右侧 YAML 文本：校验通过才落盘，成功后立刻应用到候选窗并刷新预览 */
  private saveSkinYaml(): void {
    const result: SkinTextResult = saveSkinText(this.ctx, this.skinYaml, this.skinId);
    if (result.error.length > 0) {
      this.yamlError = result.error;
      this.skinHint = '未保存：' + result.error;
      return;
    }
    this.yamlError = '';
    this.reloadSkins();
    const saved: Skin = skinById(result.id);
    this.skinId = result.id;
    this.apply(this.curSkin(result.id), '皮肤 ' + saved.label);
    this.refreshSkinText();
    this.skinHint = `已保存 ${saved.label}（${saved.id}），候选窗下次显示即生效`;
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
    if (BUILTIN_SCHEMA_IDS.indexOf(sc.id) >= 0) {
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
      if (BUILTIN_SCHEMA_IDS.indexOf(sc.id) < 0) {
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
    if (!this.privacyAcked) {
      // 首启/政策更新：整页只显示弹窗，背景里没有任何设置控件可点
      // 弹窗里点《用户协议》：换成本地协议页（未同意前不能进设置页，故不 push 子页）
      if (this.gateTermsVisible) {
        this.gateTermsPanel()
      } else {
        PrivacyGate({
          onAgree: () => { this.acceptPrivacy(); },
          onReject: () => { this.rejectPrivacy(); },
          onOpenTerms: () => { this.openGateTerms(); }
        })
      }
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
    .backgroundColor($r('app.color.hm_page_bg'))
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
      // 边界反馈：侧栏项少时一屏装得下，需要 alwaysEnabled 才有回弹
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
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
    } else if (name === 'terms') {
      NavDestination() {
        this.termsPanel()
      }
      .title('用户协议')
    } else if (name === 'schema') {
      NavDestination() {
        this.schemaPanel()
      }
      .title('管理方案')
    } else if (name === 'customdir') {
      NavDestination() {
        this.customFilesPanel()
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
      .margin({ top: 12, bottom: 6 })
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

  @Builder catPlan() {
    List() {
      ListItem() {
        this.sectionTitle('方案')
      }
      ListItem() {
        Column() {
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
          this.rowSep()
          PcLinkRow({
            label: '导入方案',
            value: 'zip / yaml / txt',
            onTap: () => { this.importSchemes(); }
          })
          this.rowSep()
          PcLinkRow({
            label: '管理方案',
            value: '删除导入方案',
            onTap: () => {
              this.showSchemaManage = true;
              this.openSub('schema');
            }
          })
          if (this.importHint.length > 0) {
            this.rowSep()
            Text(this.importHint)
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
              .maxLines(3)
              .padding({ left: 12, right: 12, top: 8, bottom: 8 })
          }
        }
        .width('100%')
        .cardShell()
      }
      if (this.bundledUndeployed().length > 0) {
        ListItem() {
          this.sectionTitle('随包方案')
        }
        ListItem() {
          Column() {
            // 主文案=方案名；pendingCompile（还没编出产物）时第二行给次级色副标题提示耗时。
            // 行高保持 46vp 不变；hover/focus 复用皮肤行那套（interactive_hover + 2vp 描边）。
            ForEach(this.bundledUndeployed(), (b: BundledSchema, index: number) => {
              if (index > 0) {
                this.rowSep()
              }
              Row({ space: 8 }) {
                Column({ space: 2 }) {
                  Text(this.bundledLabel(b))
                    .fontSize($r('sys.float.ohos_id_text_size_body1'))
                    .fontColor($r('sys.color.font_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  if (b.pendingCompile) {
                    Text(this.bundledSubtitle(b))
                      .fontSize($r('sys.float.ohos_id_text_size_caption'))
                      .fontColor($r('sys.color.font_secondary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                  }
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                // 实测 SymbolGlyph 测量宽度≈fontSize（8vp），外面套 16vp 容器包不住；改用系统 media 箭头 + Image 显式 16vp
                Image($r('sys.media.ohos_ic_public_arrow_right'))
                  .width(16)
                  .height(16)
                  .objectFit(ImageFit.Contain)
                  .fillColor($r('sys.color.font_tertiary'))
              }
              .width('100%')
              .height(46)
              .padding({ left: 8, right: 8 })
              .borderRadius($r('sys.float.corner_radius_level8'))
              .backgroundColor(this.hoverBundledId === b.id ? $r('sys.color.interactive_hover') : Color.Transparent)
              .border({
                width: this.focusedBundledId === b.id ? 2 : 0,
                color: $r('sys.color.comp_background_emphasize'),
                radius: $r('sys.float.corner_radius_level8')
              })
              .onHover((isHover: boolean) => {
                if (isHover) {
                  this.hoverBundledId = b.id;
                } else if (this.hoverBundledId === b.id) {
                  this.hoverBundledId = '';
                }
              })
              .focusable(true)
              .onFocus(() => { this.focusedBundledId = b.id; })
              .onBlur(() => {
                if (this.focusedBundledId === b.id) {
                  this.focusedBundledId = '';
                }
              })
              .onKeyEvent((event: KeyEvent) => {
                if (event.type === KeyType.Down &&
                  (event.keyCode === KeyCode.KEYCODE_ENTER || event.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER ||
                    event.keyCode === KeyCode.KEYCODE_SPACE)) {
                  this.pickBundledSchema(b);
                  event.stopPropagation();
                }
              })
              .onClick(() => { this.pickBundledSchema(b); })
            }, (b: BundledSchema) => b.id)
          }
          .width('100%')
          .cardShell()
        }
      }
      ListItem() {
        this.sectionTitle('词库')
      }
      ListItem() {
        Column() {
          PcLinkRow({
            label: '用户词典',
            value: '导出 / 互导',
            onTap: () => { this.openSub('dict'); }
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
        }
        .width('100%')
        .cardShell()
      }
      ListItem() {
        this.sectionTitle('输入行为')
      }
      ListItem() {
        Column() {
          PcRow({ label: '显示注释' }) {
            Toggle({ type: ToggleType.Switch, isOn: this.commentOn })
              .onChange((isOn: boolean) => {
                if (isOn === this.commentOn) {
                  return;
                }
                this.apply(this.next(5, isOn ? 1 : 0), isOn ? '显示注释' : '隐藏注释');
              })
          }
          this.rowSep()
          PcRow({ label: '学习' }) {
            Toggle({ type: ToggleType.Switch, isOn: this.learnOn })
              .onChange((isOn: boolean) => {
                if (isOn === this.learnOn) {
                  return;
                }
                this.apply(this.next(6, isOn ? 1 : 0), isOn ? '已开启学习' : '已关闭学习');
              })
          }
          this.rowSep()
          PcLinkRow({
            label: '导入 Rime 配置',
            value: '.custom.yaml',
            onTap: () => { this.importRimeConfig(); }
          })
          if (this.configHint.length > 0) {
            this.rowSep()
            Text(this.configHint)
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
              .maxLines(3)
              .padding({ left: 12, right: 12, top: 8, bottom: 8 })
          }
        }
        .width('100%')
        .cardShell()
      }
    }
    .width('100%')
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
        this.sectionTitle('窗口与排版')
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
          this.rowSep()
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
          PcRow({ label: '每页候选', hint: String(this.candidateLimit) }) {
            Slider({ value: this.candidateLimit, min: 1, max: 9, step: 1, style: SliderStyle.OutSet })
              .width(160)
              .onChange((value: number, mode: SliderChangeMode) => {
                if (mode === SliderChangeMode.End) {
                  this.apply(this.next(0, Math.round(value)), '每页候选');
                }
              })
          }
          this.rowSep()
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
        .width('100%')
        .cardShell()
      }
    }
    .width('100%')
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
      ListItem() {
        this.sectionTitle('数据')
      }
      ListItem() {
        Column() {
          PcLinkRow({
            label: '导出整库目录',
            value: 'rime-user',
            onTap: () => {
              const dir: string = exportUserDict(this.ctx);
              this.hint = dir.length > 0 ? `已导出到 ${dir}` : '还没有学习记录（没有 .userdb）';
            }
          })
          this.rowSep()
          PcLinkRow({
            label: '重新部署',
            value: '编译词库',
            onTap: () => { this.maintain('redeploy'); }
          })
        }
        .width('100%')
        .cardShell()
      }
      ListItem() {
        this.sectionTitle('定制目录')
      }
      ListItem() {
        Column() {
          // 路径只读显示 + 打开：路径必须来自 extension 视角（engine-data 的 customDirView()），
          // 未统一时显示提示，不自己拼 /data/storage/... 的绝对路径
          // 「打开」不直接把沙箱路径交给文件管理器（它进不去沙箱）：自动导出到 Download/<包名>/ 再定位过去
          Row({ space: 8 }) {
            Text(this.customDirView().length > 0 ? this.customDirView() : '自定义目录未统一，请联系开发者')
              .fontFamily('monospace')
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .layoutWeight(1)
              .maxLines(2)
              .wordBreak(WordBreak.BREAK_ALL)
            Button('打开')
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .height(28)
              .onClick(() => { this.openCustomDirInFileManager(); })
          }
          .width('100%')
          .padding({ left: $r('sys.float.padding_level6'), right: $r('sys.float.padding_level6'), top: 10, bottom: 4 })
          Text('这里的 yaml 会直接覆盖默认配置，改错会导致候选异常；不确定就先「生成示例」再改。修改后需点「重新部署」才生效。')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .padding({ left: $r('sys.float.padding_level6'), right: $r('sys.float.padding_level6'), bottom: 10 })
          this.rowSep()
          // 四个动作同一行、同尺寸、默认按钮样式
          Row({ space: 8 }) {
            Button('生成示例')
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .height(32)
              .layoutWeight(1)
              .onClick(() => { this.ensureCustomSamples(); })
            Button('查看文件')
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .height(32)
              .layoutWeight(1)
              .onClick(() => { this.viewCustomFiles(); })
            Button('导入')
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .height(32)
              .layoutWeight(1)
              .onClick(() => { this.importCustomYaml(); })
            Button('导出')
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .height(32)
              .layoutWeight(1)
              .onClick(() => { this.exportCustomZip(); })
          }
          .width('100%')
          .padding({ left: $r('sys.float.padding_level6'), right: $r('sys.float.padding_level6'), top: 10, bottom: 10 })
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
            value: '不可恢复',
            danger: true,
            onTap: () => { this.confirmMaintain('clear', '清空学习记录'); }
          })
          this.rowSep()
          PcLinkRow({
            label: '重置并重装数据',
            value: '重新拷贝随包词库',
            danger: true,
            onTap: () => { this.confirmMaintain('reset', '重置并重装数据'); }
          })
          this.rowSep()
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
        this.sectionTitle('关于')
      }
      ListItem() {
        Column() {
          PcRow({ label: '版本' }) {
            Text(this.appVersion)
              .fontSize($r('sys.float.ohos_id_text_size_body2'))
              .fontColor($r('sys.color.font_secondary'))
          }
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
          this.rowSep()
          PcRow({ label: 'Lua 插件自检' }) {
            Text(this.luaProbe)
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .width('100%')
        .cardShell()
      }
    }
    .width('100%')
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
          .onClick(() => { this.copyCurrentSkin(); })
        Button('重命名')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .layoutWeight(1)
          .height(32)
          .onClick(() => { this.startRename(); })
        Button('删除')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .layoutWeight(1)
          .height(32)
          .onClick(() => { this.removeSkin(); })
      }
      .width('100%')

      // 重命名输入行：点「重命名」后展开；「确定」即二次确认，取消退出不改名
      if (this.renameOpen) {
        Row({ space: 6 }) {
          TextInput({ text: this.renameDraft, placeholder: '新名称' })
            .layoutWeight(1)
            .height(30)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .onChange((v: string) => { this.renameDraft = v; })
            .onSubmit(() => { this.finishRename(); })
          Button('确定')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(30)
            .onClick(() => { this.finishRename(); })
          Button('取消')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .height(30)
            .onClick(() => { this.renameOpen = false; })
        }
        .width('100%')
      }
      if (this.isCustomSkin()) {
        Row({ space: 6 }) {
          Text('套用：')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
          ForEach(['light', 'dark', 'ink', 'sepia'], (sid: string) => {
            Button(skinById(sid).label)
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .height(28)
              .backgroundColor(colorsOf(sid, false).back)
              .fontColor(colorsOf(sid, false).text)
              .onClick(() => { this.fillForm(sid); })
          }, (sid: string) => sid)
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('底色')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width(64)
          TextInput({ text: this.formBack, placeholder: '0xBBGGRR' })
            .layoutWeight(1)
            .height(30)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .onChange((v: string) => { this.formBack = v; })
          Column()
            .width(20)
            .height(20)
            .borderRadius(4)
            .border({ width: 1, color: $r('sys.color.comp_divider') })
            .backgroundColor(this.formBack.length > 0 ? this.formBack : Color.Transparent)
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('文字')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width(64)
          TextInput({ text: this.formText, placeholder: '0xBBGGRR' })
            .layoutWeight(1)
            .height(30)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .onChange((v: string) => { this.formText = v; })
          Column()
            .width(20)
            .height(20)
            .borderRadius(4)
            .border({ width: 1, color: $r('sys.color.comp_divider') })
            .backgroundColor(this.formText.length > 0 ? this.formText : Color.Transparent)
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('强调')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width(64)
          TextInput({ text: this.formAccent, placeholder: '0xBBGGRR' })
            .layoutWeight(1)
            .height(30)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .onChange((v: string) => { this.formAccent = v; })
          Column()
            .width(20)
            .height(20)
            .borderRadius(4)
            .border({ width: 1, color: $r('sys.color.comp_divider') })
            .backgroundColor(this.formAccent.length > 0 ? this.formAccent : Color.Transparent)
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('分隔线')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width(64)
          TextInput({ text: this.formDivider, placeholder: '0xBBGGRR' })
            .layoutWeight(1)
            .height(30)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .onChange((v: string) => { this.formDivider = v; })
          Column()
            .width(20)
            .height(20)
            .borderRadius(4)
            .border({ width: 1, color: $r('sys.color.comp_divider') })
            .backgroundColor(this.formDivider.length > 0 ? this.formDivider : Color.Transparent)
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('选中背景')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width(64)
          TextInput({ text: this.formHilite, placeholder: '0xBBGGRR' })
            .layoutWeight(1)
            .height(30)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .onChange((v: string) => { this.formHilite = v; })
          Column()
            .width(20)
            .height(20)
            .borderRadius(4)
            .border({ width: 1, color: $r('sys.color.comp_divider') })
            .backgroundColor(this.formHilite.length > 0 ? this.formHilite : Color.Transparent)
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('标签')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width(64)
          TextInput({ text: this.formLabel, placeholder: '0xBBGGRR' })
            .layoutWeight(1)
            .height(30)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .onChange((v: string) => { this.formLabel = v; })
          Column()
            .width(20)
            .height(20)
            .borderRadius(4)
            .border({ width: 1, color: $r('sys.color.comp_divider') })
            .backgroundColor(this.formLabel.length > 0 ? this.formLabel : Color.Transparent)
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('注释')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width(64)
          TextInput({ text: this.formComment, placeholder: '0xBBGGRR' })
            .layoutWeight(1)
            .height(30)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .onChange((v: string) => { this.formComment = v; })
          Column()
            .width(20)
            .height(20)
            .borderRadius(4)
            .border({ width: 1, color: $r('sys.color.comp_divider') })
            .backgroundColor(this.formComment.length > 0 ? this.formComment : Color.Transparent)
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('圆角')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width(64)
          Slider({ value: this.formRadius, min: 0, max: 24, step: 1 })
            .layoutWeight(1)
            .onChange((v: number) => { this.formRadius = v; })
          Text(`${this.formRadius}`)
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .width(24)
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('字号')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
            .width(64)
          Slider({ value: this.formFont, min: 0, max: 26, step: 1 })
            .layoutWeight(1)
            .onChange((v: number) => { this.formFont = v; })
          Text(this.formFont > 0 ? `${this.formFont}` : '默认')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .width(32)
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('横排候选')
            .fontSize($r('sys.float.ohos_id_text_size_caption'))
            .fontColor($r('sys.color.font_secondary'))
          Toggle({ type: ToggleType.Switch, isOn: this.formHorizontal })
            .onChange((on: boolean) => { this.formHorizontal = on; })
          Blank()
          Button('保存表单')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
            .onClick(() => { this.saveSkinForm(); })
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

  // ================================================================ 子页：用户词典

  @Builder dictPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        Row({ space: $r('sys.float.padding_level2') }) {
          Button('导出官方文本')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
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
          .height(36)
          .onChange((v: string) => { this.importText = v; })
        Row({ space: $r('sys.float.padding_level2') }) {
          Button('导入（合并）')
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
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
    .backgroundColor($r('app.color.hm_page_bg'))
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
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
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .height(32)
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
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  // ================================================================ 子页：定制目录文件查看

  /** 顶部一行：文件名 · 共 N 行 / 已截断 */
  private customFileHeader(): string {
    if (this.selectedFile.length === 0) {
      return '定制目录文件';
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
              .fontSize(14)
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .fontColor(f === this.selectedFile ? $r('sys.color.font_emphasize') : $r('sys.color.font_primary'))
          }
          .width('100%')
          .height(40)
          .padding({ left: 12, right: 12 })
          .borderRadius($r('sys.float.corner_radius_level8'))
          .backgroundColor(f === this.selectedFile ? $r('sys.color.comp_background_tertiary') : $r('sys.color.comp_background_primary'))
          .onClick(() => { this.selectCustomFile(f); })
        }
      }, (f: string) => f)
    }
    .width(this.customPanelWidth >= 800 ? 260 : '100%')
    .height(this.customPanelWidth >= 800 ? '100%' : 168)
    .padding(4)
    .borderRadius($r('sys.float.corner_radius_level12'))
    .backgroundColor($r('sys.color.comp_background_primary'))
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  @Builder customFileContentView() {
    Column() {
      if (this.fileErr.length > 0) {
        Text(this.fileErr)
          .fontSize(14)
          .width('100%')
          .padding(12)
      } else if (this.fileContent.length === 0) {
        Text(this.fileNote.length > 0 ? this.fileNote : '（空文件）')
          .fontSize(14)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
          .padding(12)
      } else {
        Scroll() {
          Text(this.fileContent)
            .fontFamily('monospace')
            .fontSize(14)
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
      Row({ space: $r('sys.float.padding_level2') }) {
        Row() {
          // SDK 里没有可用的 BackButton 组件，用 SymbolGlyph 画返回箭头（与输入法面板一致）；实测 SymbolGlyph 的测量宽度只有 fontSize 的一半左右（px），所以必须显式给 .width()/.height()，否则上架检查判图标 <12vp
          SymbolGlyph($r('sys.symbol.chevron_left'))
            .fontSize(20)
            .fontColor([$r('sys.color.font_primary')])
            .width(20).height(20)
        }
        .width(40)
        .height(36)
        .justifyContent(FlexAlign.Center)
        .borderRadius($r('sys.float.corner_radius_level8'))
        .onClick(() => { this.pathStack.pop(); })
        Text(this.customFileHeader())
          .fontSize($r('sys.float.ohos_id_text_size_body1'))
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
            promptAction.showToast({ message: '已重新载入' });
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
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
          .lineHeight(20)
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
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
    .scrollBar(BarState.Auto)
    // 边界反馈：Scroll 默认 EdgeEffect.None，显式给 Spring 才有回弹/越界动效
    .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
  }

  /**
   * 首启弹窗期间的《用户协议》：未同意前不能进设置页（Navigation 里就是设置内容），
   * 所以不 push 子页，而是在弹窗层里叠同一份正文 + 一个「返回」把弹窗放回来。
   */
  @Builder gateTermsPanel() {
    Column() {
      Row() {
        Button('返回')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
          .height(32)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .fontColor($r('sys.color.font_primary'))
          .onClick(() => { this.gateTermsVisible = false; })
        Text('用户协议')
          .fontSize($r('sys.float.ohos_id_text_size_body1'))
          .fontColor($r('sys.color.font_primary'))
          .margin({ left: $r('sys.float.padding_level4') })
      }
      .width('100%')
      .height(52)
      .padding({ left: $r('sys.float.padding_level6'), right: $r('sys.float.padding_level6') })
      Column() {
        this.termsPanel()
      }
      .layoutWeight(1)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.hm_page_bg'))
  }

  // ================================================================ 子页：管理方案（删除导入方案）

  @Builder schemaPanel() {
    Scroll() {
      Column({ space: $r('sys.float.padding_level2') }) {
        Text('从「方案与词库 → 管理方案」进入。内置方案不可删除；删除只删方案文件，码表保留。')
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
            .padding({ left: 12, right: 12 })
            .borderRadius($r('sys.float.corner_radius_level8'))
            .backgroundColor($r('app.color.hm_page_bg'))
            .focusable(true)
            .onClick(() => { this.confirmRemoveSchema(sc); })
          }, (sc: SchemaEntry) => sc.id)
        }
        Button('导入方案')
          .fontSize($r('sys.float.ohos_id_text_size_body2'))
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
