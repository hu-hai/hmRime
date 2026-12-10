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
  @State candidateLimit: number = 9;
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
      let text: string = '';
      try {
        const file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
        try {
          const stat = fs.statSync(file.fd);
          const buf = new ArrayBuffer(stat.size);
          const read: number = fs.readSync(file.fd, buf);
          text = util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buf, 0, read));
        } finally {
          fs.closeSync(file.fd);
        }
      } catch (e) {
        lastError = '文件读不出来（' + (e as Error).message + '）';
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
        fontColor: '#D93025',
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

  @Builder
  title(text: string) {
    Text(text).fontSize(14).fontColor('#5F6368').width('100%').margin({ top: 20, bottom: 6 })
  }

  build() {
    Column() {
      if (this.privacyAcked) {
        Column() {
      Row() {
        Text('鸿蒙 Rime 设置').fontSize(20).fontWeight(FontWeight.Bold).layoutWeight(1)
        Text(this.hint).fontSize(12).fontColor('#5F6368').maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .margin({ top: 6, bottom: 4 })
      .alignItems(VerticalAlign.Center)

      // 诊断行：lua 插件是否注册进引擎（只读，不影响任何行为）
      Text(`lua插件: ${this.luaProbe}`).fontSize(11).fontColor('#9AA0A6').width('100%')

      Tabs({ barPosition: BarPosition.Start }) {
        TabContent() {
          Scroll() {
            Column() {
              Row() {
                Text('每页候选').fontSize(15).width(96)
                Button('−').fontSize(16).width(32).height(30).enabled(this.candidateLimit > 3)
                  .onClick(() => { this.apply(this.next(0, Math.max(3, this.candidateLimit - 1)), '每页候选'); })
                Text(String(this.candidateLimit)).fontSize(15).width(40).textAlign(TextAlign.Center)
                Button('＋').fontSize(16).width(32).height(30).enabled(this.candidateLimit < 9)
                  .onClick(() => { this.apply(this.next(0, Math.min(9, this.candidateLimit + 1)), '每页候选'); })
              }.width('100%').height(42).alignItems(VerticalAlign.Center)

              Row() {
                Text('候选字号').fontSize(15).width(96)
                Button('−').fontSize(16).width(32).height(30).enabled(this.fontSize > 12)
                  .onClick(() => { this.apply(this.next(1, Math.max(12, this.fontSize - 1)), '候选字号'); })
                Text(String(this.fontSize)).fontSize(15).width(40).textAlign(TextAlign.Center)
                Button('＋').fontSize(16).width(32).height(30).enabled(this.fontSize < 24)
                  .onClick(() => { this.apply(this.next(1, Math.min(24, this.fontSize + 1)), '候选字号'); })
              }.width('100%').height(42).alignItems(VerticalAlign.Center)

              Row() {
                Text('字形').fontSize(15).width(96)
                Button('简体').fontSize(13).height(30).margin({ left: 8 })
                  .backgroundColor(this.simplified ? '#1A73E8' : '#E8EAED')
                  .fontColor(this.simplified ? Color.White : '#3C4043')
                  .onClick(() => { this.apply(this.cur(true, this.punct), '简体'); })
                Button('繁体').fontSize(13).height(30).margin({ left: 8 })
                  .backgroundColor(this.simplified ? '#E8EAED' : '#1A73E8')
                  .fontColor(this.simplified ? '#3C4043' : Color.White)
                  .onClick(() => { this.apply(this.cur(false, this.punct), '繁体'); })
              }.width('100%').height(42).alignItems(VerticalAlign.Center)

              Row() {
                Text('标点').fontSize(15).width(96)
                Button('中文标点').fontSize(13).height(30).margin({ left: 8 })
                  .backgroundColor(this.punct ? '#1A73E8' : '#E8EAED')
                  .fontColor(this.punct ? Color.White : '#3C4043')
                  .onClick(() => { this.apply(this.cur(this.simplified, true), '中文标点'); })
                Button('英文标点').fontSize(13).height(30).margin({ left: 8 })
                  .backgroundColor(this.punct ? '#E8EAED' : '#1A73E8')
                  .fontColor(this.punct ? '#3C4043' : Color.White)
                  .onClick(() => { this.apply(this.cur(this.simplified, false), '英文标点'); })
              }.width('100%').height(42).alignItems(VerticalAlign.Center)

              Row() {
                Text('注释').fontSize(15).width(96)
                Button('显示').fontSize(13).height(30).margin({ left: 8 })
                  .backgroundColor(this.commentOn ? '#1A73E8' : '#E8EAED')
                  .fontColor(this.commentOn ? Color.White : '#3C4043')
                  .onClick(() => { this.apply(this.next(5, 1), '显示注释'); })
                Button('隐藏').fontSize(13).height(30).margin({ left: 8 })
                  .backgroundColor(!this.commentOn ? '#1A73E8' : '#E8EAED')
                  .fontColor(!this.commentOn ? Color.White : '#3C4043')
                  .onClick(() => { this.apply(this.next(5, 0), '隐藏注释'); })
                Text('辅助码方案里显示候选编码').fontSize(11).fontColor('#5F6368').margin({ left: 8 })
              }.width('100%').height(42).alignItems(VerticalAlign.Center)

              Row() {
                Text('学习').fontSize(15).width(96)
                Button('开启').fontSize(13).height(30).margin({ left: 8 })
                  .backgroundColor(this.learnOn ? '#1A73E8' : '#E8EAED')
                  .fontColor(this.learnOn ? Color.White : '#3C4043')
                  .onClick(() => { this.apply(this.next(6, 1), '已开启学习'); })
                Button('关闭').fontSize(13).height(30).margin({ left: 8 })
                  .backgroundColor(!this.learnOn ? '#1A73E8' : '#E8EAED')
                  .fontColor(!this.learnOn ? Color.White : '#3C4043')
                  .onClick(() => { this.apply(this.next(6, 0), '已关闭学习'); })
                Text('关闭后选过的字不再自动记住').fontSize(11).fontColor('#5F6368').margin({ left: 8 })
              }.width('100%').height(42).alignItems(VerticalAlign.Center)

              Text('输入方案').fontSize(13).fontColor('#5F6368').width('100%').margin({ top: 12, bottom: 4 })
              Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                ForEach(this.schemas,
                  (sc: SchemaEntry) => {
                    Button(sc.label).fontSize(13).height(30)
                      .backgroundColor(this.schemaId === sc.id ? '#1A73E8' : '#E8EAED')
                      .fontColor(this.schemaId === sc.id ? Color.White : '#3C4043')
                      .onClick(() => {
                        // 只存设置并广播：真正的 select_schema 由扩展进程执行
                        this.schemaId = sc.id;
                        this.apply(this.next(2, 0, sc.id), '方案 ' + sc.label);
                      })
                      .gesture(LongPressGesture({ duration: 600 })
                        .onAction(() => { this.confirmRemoveSchema(sc); }))
                  }, (sc: SchemaEntry) => sc.id)
              }.width('100%').margin({ bottom: 4 })

              Row({ space: 8 }) {
                Button('导入方案…').fontSize(13).height(30)
                  .backgroundColor('#E8EAED').fontColor('#3C4043')
                  .onClick(() => { this.importSchemes(); })
                Text('选 .yaml/.txt 或官方 .zip 方案包；长按方案可删除').fontSize(11).fontColor('#70757A')
              }.width('100%').margin({ top: 8 })
              Text(this.importHint).fontSize(11).fontColor('#5F6368').width('100%')

              Row({ space: 8 }) {
                Button('导入 Rime 配置（.custom.yaml）').fontSize(13).height(30)
                  .backgroundColor('#E8EAED').fontColor('#3C4043')
                  .onClick(() => { this.importRimeConfig(); })
                Text('default.custom.yaml 等补丁；weasel/squirrel.custom.yaml 归皮肤')
                  .fontSize(11).fontColor('#70757A').layoutWeight(1)
              }.width('100%').margin({ top: 8 })
              if (this.configHint.length > 0) {
                Text(this.configHint).fontSize(11).fontColor('#5F6368').width('100%')
              }

              Text('自定义短语').fontSize(13).fontColor('#5F6368').width('100%').margin({ top: 16, bottom: 4 })
              Text('每行一条：文字<Tab>编码[<Tab>权重]。例如「谢谢<Tab>shsh」；改完点下面按钮重新部署。')
                .fontSize(11).fontColor('#70757A').width('100%').margin({ bottom: 6 })
              TextArea({ text: this.phrasesText, placeholder: '谢谢	shsh' })
                .width('100%')
                .height(120)
                .fontSize(13)
                .onChange((value: string) => { this.phrasesText = value; })
              Row({ space: 8 }) {
                Button('保存并重新部署').fontSize(13).height(30)
                  .backgroundColor('#1A73E8').fontColor(Color.White)
                  .onClick(() => this.savePhrasesNow())
                Button('重新载入').fontSize(13).height(30)
                  .backgroundColor('#E8EAED').fontColor('#3C4043')
                  .onClick(() => {
                    this.reloadPhrases();
                    this.phrasesHint = '已重新载入';
                  })
                Text(this.phrasesHint).fontSize(11).fontColor('#5F6368')
              }.width('100%').margin({ top: 8 })
            }
            .width('100%')
            .padding({ left: 4, right: 4, bottom: 24 })
            .alignItems(HorizontalAlign.Start)
          }
          .scrollBar(BarState.Auto)
        }.tabBar('输入')

        TabContent() {
          Scroll() {
            Column() {
              Row() {
                Text('明暗').fontSize(15).width(60)
                Button('跟随系统').fontSize(13).height(30).margin({ left: 8 })
                  .backgroundColor(this.darkMode === DARK_AUTO ? '#1A73E8' : '#E8EAED')
                  .fontColor(this.darkMode === DARK_AUTO ? Color.White : '#3C4043')
                  .onClick(() => { this.apply(this.next(3, 0, '', DARK_AUTO), '跟随系统'); })
                Button('浅色').fontSize(13).height(30).margin({ left: 8 })
                  .backgroundColor(this.darkMode === 'light' ? '#1A73E8' : '#E8EAED')
                  .fontColor(this.darkMode === 'light' ? Color.White : '#3C4043')
                  .onClick(() => { this.apply(this.next(3, 0, '', 'light'), '浅色'); })
                Button('深色').fontSize(13).height(30).margin({ left: 8 })
                  .backgroundColor(this.darkMode === 'dark' ? '#1A73E8' : '#E8EAED')
                  .fontColor(this.darkMode === 'dark' ? Color.White : '#3C4043')
                  .onClick(() => { this.apply(this.next(3, 0, '', 'dark'), '深色'); })
              }.width('100%').height(42).alignItems(VerticalAlign.Center)

              Text('排布').fontSize(15).width(60)
              Row({ space: 8 }) {
                Button('横排').fontSize(13).height(30)
                  .backgroundColor(this.layout === 'horizontal' ? '#1A73E8' : '#E8EAED')
                  .fontColor(this.layout === 'horizontal' ? Color.White : '#3C4043')
                  .onClick(() => { this.apply(this.next(4, 0, '', undefined, 'horizontal'), '横排'); })
                Button('竖排').fontSize(13).height(30)
                  .backgroundColor(this.layout === 'vertical' ? '#1A73E8' : '#E8EAED')
                  .fontColor(this.layout === 'vertical' ? Color.White : '#3C4043')
                  .onClick(() => { this.apply(this.next(4, 0, '', undefined, 'vertical'), '竖排'); })
              }.width('100%').height(42).alignItems(VerticalAlign.Center)

              Text('皮肤（预览即实际配色，点一下立即应用）')
                .fontSize(13).fontColor('#5F6368').width('100%').margin({ top: 12, bottom: 8 })
              Grid() {
                ForEach(this.skins, (sk: Skin) => {
                  GridItem() {
                    Column() {
                      Text(sk.label).fontSize(13).fontColor(sk.text)
                      Text(sk.id).fontSize(10).fontColor('#9AA0A6').margin({ top: 2 })
                    }
                    .width('100%')
                    .height(56)
                    .justifyContent(FlexAlign.Center)
                    .backgroundColor(sk.back)
                    .borderRadius(8)
                    .border({
                      width: this.skinId === sk.id ? 2 : 1,
                      color: this.skinId === sk.id ? sk.accent : '#DADCE0'
                    })
                    .onClick(() => {
                      this.skinId = sk.id;
                      this.selectSkin(sk.id);
                      this.hint = '皮肤 ' + sk.label;
                    })
                  }
                }, (sk: Skin) => sk.id)
              }
              .columnsTemplate('1fr 1fr 1fr')
              .columnsGap(8)
              .rowsGap(8)
              .width('100%')
              .height(160)

              Text('内置皮肤：浅色 / 棕褐 / 深色 / 墨黑 + 小狼毫 Apathy / Aqua / Lost Temple。导入的皮肤存到 files/rime-user/skin/。')
                .fontSize(12).fontColor('#9AA0A6').width('100%').margin({ top: 12 })
              Row({ space: 12 }) {
                Button('导入皮肤').fontSize(13).onClick(() => { this.importSkin(); })
                Button('复制为自定义').fontSize(13).backgroundColor('#E8EAED')
                  .fontColor('#5F6368').onClick(() => { this.copyCurrentSkin(); })
              }.width('100%').margin({ top: 8 })
              if (this.isCustomSkin()) {
                Column({ space: 8 }) {
                  Text('改色（#RRGGBB，保存后立即生效）').fontSize(12).fontColor('#5F6368').width('100%')
                  Row({ space: 8 }) {
                    Text('背景').fontSize(13).width(56)
                    TextInput({ text: this.editBack, placeholder: '#RRGGBB' }).layoutWeight(1)
                      .onChange((v: string) => { this.editBack = v; })
                  }.width('100%')
                  Row({ space: 8 }) {
                    Text('文字').fontSize(13).width(56)
                    TextInput({ text: this.editText, placeholder: '#RRGGBB' }).layoutWeight(1)
                      .onChange((v: string) => { this.editText = v; })
                  }.width('100%')
                  Row({ space: 8 }) {
                    Text('高亮字').fontSize(13).width(56)
                    TextInput({ text: this.editAccent, placeholder: '#RRGGBB' }).layoutWeight(1)
                      .onChange((v: string) => { this.editAccent = v; })
                  }.width('100%')
                  Row({ space: 8 }) {
                    Text('高亮底').fontSize(13).width(56)
                    TextInput({ text: this.editHilite, placeholder: '#RRGGBB' }).layoutWeight(1)
                      .onChange((v: string) => { this.editHilite = v; })
                  }.width('100%')
                  Button('保存颜色').fontSize(13).onClick(() => { this.saveSkinEdit(); })
                }
                .width('100%').alignItems(HorizontalAlign.Start).margin({ top: 10 })
              }
              if (this.skinHint.length > 0) {
                Text(this.skinHint).fontSize(12).fontColor('#B26A00').width('100%').margin({ top: 6 })
              }
            }
            .width('100%')
            .padding({ left: 4, right: 4, bottom: 24 })
            .alignItems(HorizontalAlign.Start)
          }
          .scrollBar(BarState.Auto)
        }.tabBar('外观')

        TabContent() {
          Scroll() {
            Column() {
              Text('数据与部署').fontSize(13).fontColor('#5F6368').width('100%').margin({ top: 6, bottom: 6 })
              Row({ space: 8 }) {
                Button('重新部署').fontSize(13).onClick(() => { this.maintain('redeploy'); })
                Button('重置并重装数据').fontSize(13).backgroundColor('#B26A00')
                  .onClick(() => { this.maintain('reset'); })
              }.width('100%').margin({ bottom: 8 })
              Row({ space: 8 }) {
                Button('清空学习记录').fontSize(13).backgroundColor('#D93025')
                  .onClick(() => { this.maintain('clear'); })
                Button('恢复默认设置').fontSize(13).backgroundColor('#5F6368')
                  .onClick(() => {
                    resetSettings(this.ctx);
                    this.hint = '已恢复默认';
                    this.reload();
                  })

              Row({ space: 8 }) {
                Button('导出整库目录').fontSize(13).backgroundColor('#1A73E8').fontColor(Color.White)
                  .onClick(() => {
                    const dir: string = exportUserDict(this.ctx);
                    this.hint = dir.length > 0 ? `已导出到 ${dir}` : '还没有学习记录（没有 .userdb）';
                  })
                Text(this.hint).fontSize(11).fontColor('#5F6368').maxLines(2).layoutWeight(1)
              }.width('100%').margin({ top: 4 })              }.width('100%')

              // 隐藏的会话唤起器：点导出/导入后聚焦它，系统会拉起输入法扩展进程执行请求
              TextInput({ text: '' }).id('udSessionStarter')
                .width(1).height(1).opacity(0)
              Text('用户词典互导（与桌面 rime 同格式）').fontSize(13).fontColor('#5F6368')
                .width('100%').margin({ top: 16, bottom: 6 })
              Row({ space: 8 }) {
                Button('导出官方文本').fontSize(13).backgroundColor('#1A73E8').fontColor(Color.White)
                  .onClick(() => { this.requestUserDict('export'); })
                Button('备份快照').fontSize(13).backgroundColor('#E8EAED').fontColor('#3C4043')
                  .onClick(() => { this.requestUserDict('backup'); })
              }.width('100%')
              TextArea({ placeholder: '粘贴 *.userdb.txt 内容（文字\\t编码\\t权重\\t次数），每行一条' })
                .height(88).fontSize(12).width('100%').margin({ top: 8 })
                .onChange((v: string) => { this.importText = v; })
              Row({ space: 8 }) {
                Button('导入（合并）').fontSize(13).backgroundColor('#3C4043').fontColor(Color.White)
                  .onClick(() => { this.requestUserDict('import'); })
                Text(this.userDictHint).fontSize(11).fontColor('#5F6368').maxLines(3).layoutWeight(1)
              }.width('100%').margin({ top: 8 })
              Text('导出产物在 files/export/ 下，可拷到电脑用 rime_dict_manager -i 导入；反之亦然。')
                .fontSize(12).fontColor('#9AA0A6').width('100%').margin({ top: 6 })
              Text('高级定制：把 xxx.custom.yaml 放进 files/custom 后点「重新部署」。')
                .fontSize(12).fontColor('#9AA0A6').width('100%').margin({ top: 6 })
            }
            .width('100%')
            .padding({ left: 4, right: 4, bottom: 24 })
            .alignItems(HorizontalAlign.Start)
          }
          .scrollBar(BarState.Auto)
        }.tabBar('维护')

        TabContent() {
          Scroll() {
            Column() {
              Text('橙子Rime输入法').fontSize(17).fontWeight(FontWeight.Bold).width('100%')
              Text('基于 librime 的鸿蒙 PC 输入法（个人开发者作品，非 Rime 官方产品）')
                .fontSize(12).fontColor('#5F6368').width('100%').margin({ bottom: 12 })

              Row() {
                Text('版本').fontSize(14).width(88)
                Text(this.appVersion).fontSize(14).fontColor('#3C4043')
              }.width('100%').height(34)

              Row() {
                Text('开源许可').fontSize(14).width(88)
                Text('详见应用内 NOTICE 文件与下方第三方声明').fontSize(13).fontColor('#3C4043').layoutWeight(1)
              }.width('100%').height(34)

              Row() {
                Text('联系方式').fontSize(14).width(88)
                Text('请填写联系邮箱').fontSize(13).fontColor('#3C4043').layoutWeight(1)
              }.width('100%').height(34)

              Text('法律条款').fontSize(13).fontColor('#5F6368').width('100%').margin({ top: 8, bottom: 6 })
              Row({ space: 16 }) {
                Text('《隐私政策》').fontSize(14).fontColor('#C25A00')
                  .decoration({ type: TextDecorationType.Underline })
                  .onClick(() => { this.openUrl(PRIVACY_URL); })
                Text('《用户协议》').fontSize(14).fontColor('#C25A00')
                  .decoration({ type: TextDecorationType.Underline })
                  .onClick(() => { this.openUrl(TERMS_URL); })
              }.width('100%')

              Row() {
                Text('Lua 组件').fontSize(14).width(88)
                Text(this.luaProbe).fontSize(13).fontColor('#3C4043').layoutWeight(1)
              }.width('100%').height(34)

              Text('许可与第三方声明').fontSize(13).fontColor('#5F6368').width('100%')
                .margin({ top: 12, bottom: 6 })
              Text(this.legalText.length > 0 ? this.legalText : '正在读取…')
                .fontSize(11).fontColor('#3C4043').width('100%')
                .lineHeight(16)

              Row({ space: 8 }) {
                Button('重新读取').fontSize(13).backgroundColor('#E8EAED').fontColor('#3C4043')
                  .onClick(() => { this.legalText = ''; this.loadLegal(); this.aboutHint = '已重新读取'; })
                Text(this.aboutHint).fontSize(11).fontColor('#5F6368')
              }.width('100%').margin({ top: 12 })
              Text('本项目代码 BSD-3-Clause；引擎 librime BSD-3-Clause；随包方案/词库来自 rime 官方仓库，' +
                '辅助码码表来自 rime-zrm（GPL-3.0，仅作数据文件分发）。')
                .fontSize(11).fontColor('#9AA0A6').width('100%').margin({ top: 12 })
            }
            .width('100%')
            .padding({ left: 4, right: 4, bottom: 24 })
            .alignItems(HorizontalAlign.Start)
          }
          .scrollBar(BarState.Auto)
        }.tabBar('关于')
      }
      .layoutWeight(1)
      .barMode(BarMode.Fixed)
        }
        .width('100%')
        .height('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      } else {
        // 首启/政策更新：整页只显示弹窗，背景里没有任何设置控件可点
        PrivacyGate({
          onAgree: () => { this.acceptPrivacy(); },
          onReject: () => { this.rejectPrivacy(); }
        })
      }
    }
    .width('100%')
    .height('100%')
  }
}
