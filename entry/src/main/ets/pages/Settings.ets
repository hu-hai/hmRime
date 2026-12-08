/**
 * 独立设置窗口（普通 UIAbility 窗口，不依附输入框/宿主应用）。
 *
 * 注意：这里刻意不使用「带参数的 @Builder」来渲染可交互控件。
 * ArkUI 的 @Builder 参数是按值传入、不参与状态观察的，改了 @State 之后
 * Builder 里的高亮/数字不会重建（表现就是「点了没反应，重开才变」）。
 * 所以所有依赖状态的控件都直接写在 build() 里，让依赖绑定生效。
 */
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  loadSettings, saveSettings, resetSettings, RimeSettings,
} from '../common/Settings';
import { RimeEngine, SCHEMAS, ENABLED_SCHEMAS, SchemaInfo } from '../common/RimeEngine';
import { allSkins, Skin, loadSkinId, saveSkinId, loadCustomSkins } from '../common/Skin';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/SettingsPage';
const DARK_AUTO = 'auto';

@Entry
@Component
struct Settings {
  @State candidateLimit: number = 9;
  @State fontSize: number = 17;
  @State darkMode: string = DARK_AUTO;
  @State simplified: boolean = true;
  @State punct: boolean = true;
  @State skinId: string = 'light';
  @State skins: Skin[] = allSkins();
  @State schemaId: string = 'luna_pinyin';
  @State ascii: boolean = false;
  @State hint: string = '';
  private ctx: common.Context = getContext(this) as common.Context;

  aboutToAppear(): void {
    this.reload();
  }

  private reload(): void {
    const s: RimeSettings = loadSettings(this.ctx);
    this.candidateLimit = s.candidateLimit;
    this.fontSize = s.fontSize;
    this.darkMode = s.darkMode;
    this.simplified = s.simplified;
    this.punct = s.punct;
    const custom: number = loadCustomSkins(this.ctx);
    this.skins = allSkins();
    if (custom > 0) {
      hilog.info(0x0A21, 'HmRime/Settings', 'custom skins=%{public}d', custom);
    }
    this.skinId = loadSkinId(this.ctx);
    this.schemaId = s.schema;
    this.ascii = s.ascii;
    this.skinId = s.skin;
  }

  /**
   * 维护动作（部署 / 重置 / 清空学习记录）都必须在扩展进程执行：
   * 设置窗口与扩展是两个沙箱，这里写文件、那里看不到，所以只递增请求序号，
   * 由扩展收到设置事件后执行，避免"点了没反应"。
   */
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
      schema: cur.schema,
      skin: cur.skin,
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
    this.punct = next.punct;
    this.hint = ok ? msg : '保存失败';
  }

  /** 只改皮肤，其余沿用当前状态 */
  private curSkin(skin: string): RimeSettings {
    return {
      candidateLimit: this.candidateLimit,
      fontSize: this.fontSize,
      darkMode: this.darkMode,
      showComment: false,
      schema: this.schemaId,
      skin: skin,
      ascii: this.ascii,
      simplified: this.simplified,
      punct: this.punct,
    };
  }

  private cur(simplified: boolean, punct: boolean): RimeSettings {
    return {
      candidateLimit: this.candidateLimit,
      fontSize: this.fontSize,
      darkMode: this.darkMode,
      showComment: false,
      schema: this.schemaId,
      skin: this.skinId,
      ascii: this.ascii,
      simplified: simplified,
      punct: punct,
    };
  }

  @Builder
  title(text: string) {
    Text(text).fontSize(14).fontColor('#5F6368').width('100%').margin({ top: 20, bottom: 6 })
  }

  build() {
    Column() {
      // 自检用的输入框：设置页一聚焦它就等于开了一个输入会话，
      // 输入法扩展会立刻初始化，无需用户再去找别的应用敲字。
      TextInput({ placeholder: '自检输入框（会拉起输入法）' })
        .id('selfTestInput')
        .width('100%')
        .height(40)
        .margin({ top: 8 })
        .onAppear(() => {
          this.getUIContext().getFocusController().requestFocus('selfTestInput');
        })
      Text('鸿蒙 Rime 设置').fontSize(24).fontWeight(FontWeight.Bold).width('100%')
      Text(this.hint.length > 0 ? this.hint : '改完立即生效，无需重启输入法')
        .fontSize(12).fontColor('#5F6368').width('100%').margin({ top: 4 })

      Scroll() {
        Column() {
          this.title('候选与字号')
          Row() {
            Text('每页候选').fontSize(15).width(96)
            Button('−').fontSize(16).width(32).height(30).enabled(this.candidateLimit > 3)
              .onClick(() => {
                const v: number = Math.max(3, this.candidateLimit - 1);
                this.apply({ candidateLimit: v, fontSize: this.fontSize, darkMode: this.darkMode,
                  showComment: false, schema: this.schemaId, skin: this.skinId, ascii: this.ascii,
                  simplified: this.simplified, punct: this.punct }, `候选数 ${v}`);
              })
            Text(String(this.candidateLimit)).fontSize(15).width(40).textAlign(TextAlign.Center)
            Button('＋').fontSize(16).width(32).height(30).enabled(this.candidateLimit < 9)
              .onClick(() => {
                const v: number = Math.min(9, this.candidateLimit + 1);
                this.apply({ candidateLimit: v, fontSize: this.fontSize, darkMode: this.darkMode,
                  showComment: false, schema: this.schemaId, skin: this.skinId, ascii: this.ascii,
                  simplified: this.simplified, punct: this.punct }, `候选数 ${v}`);
              })
          }.width('100%').height(40).alignItems(VerticalAlign.Center)

          Row() {
            Text('候选字号').fontSize(15).width(96)
            Button('−').fontSize(16).width(32).height(30).enabled(this.fontSize > 12)
              .onClick(() => {
                const v: number = Math.max(12, this.fontSize - 1);
                this.apply({ candidateLimit: this.candidateLimit, fontSize: v, darkMode: this.darkMode,
                  showComment: false, schema: this.schemaId, skin: this.skinId, ascii: this.ascii,
                  simplified: this.simplified, punct: this.punct }, `字号 ${v}`);
              })
            Text(String(this.fontSize)).fontSize(15).width(40).textAlign(TextAlign.Center)
            Button('＋').fontSize(16).width(32).height(30).enabled(this.fontSize < 24)
              .onClick(() => {
                const v: number = Math.min(24, this.fontSize + 1);
                this.apply({ candidateLimit: this.candidateLimit, fontSize: v, darkMode: this.darkMode,
                  showComment: false, schema: this.schemaId, skin: this.skinId, ascii: this.ascii,
                  simplified: this.simplified, punct: this.punct }, `字号 ${v}`);
              })
          }.width('100%').height(40).alignItems(VerticalAlign.Center)

          this.title('输入方式')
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
          }.width('100%').height(40).alignItems(VerticalAlign.Center)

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
          }.width('100%').height(40).alignItems(VerticalAlign.Center)

          this.title('输入方案')
          Row({ space: 8 }) {
            ForEach(SCHEMAS.filter((sc: SchemaInfo) => ENABLED_SCHEMAS.indexOf(sc.id) >= 0), (sc: SchemaInfo) => {
              Button(sc.label).fontSize(13).height(30)
                .backgroundColor(this.schemaId === sc.id ? '#1A73E8' : '#E8EAED')
                .fontColor(this.schemaId === sc.id ? Color.White : '#3C4043')
                .onClick(() => {
                  // 这里只存设置并广播；真正的 select_schema 由扩展进程执行
                  // （本进程没有初始化 librime 的会话，直接切必然失败）
                  this.schemaId = sc.id;
                  this.apply({ candidateLimit: this.candidateLimit, fontSize: this.fontSize,
                    darkMode: this.darkMode, showComment: false, schema: sc.id, skin: this.skinId, ascii: this.ascii,
                    simplified: this.simplified, punct: this.punct }, `方案 ${sc.label}`);
                })
            }, (sc: SchemaInfo) => sc.id)
          }.width('100%').margin({ top: 4 }).justifyContent(FlexAlign.Start)

          this.title('外观')
          Row() {
            Text('主题').fontSize(15).width(96)
            Button('跟随系统').fontSize(13).height(30).margin({ left: 8 })
              .backgroundColor(this.darkMode === DARK_AUTO ? '#1A73E8' : '#E8EAED')
              .fontColor(this.darkMode === DARK_AUTO ? Color.White : '#3C4043')
              .onClick(() => {
                this.apply({ candidateLimit: this.candidateLimit, fontSize: this.fontSize,
                  darkMode: DARK_AUTO, showComment: false, schema: this.schemaId, skin: this.skinId, ascii: this.ascii,
                  simplified: this.simplified, punct: this.punct }, '跟随系统');
              })
            Button('浅色').fontSize(13).height(30).margin({ left: 8 })
              .backgroundColor(this.darkMode === 'light' ? '#1A73E8' : '#E8EAED')
              .fontColor(this.darkMode === 'light' ? Color.White : '#3C4043')
              .onClick(() => {
                this.apply({ candidateLimit: this.candidateLimit, fontSize: this.fontSize,
                  darkMode: 'light', showComment: false, schema: this.schemaId, skin: this.skinId, ascii: this.ascii,
                  simplified: this.simplified, punct: this.punct }, '浅色');
              })
            Button('深色').fontSize(13).height(30).margin({ left: 8 })
              .backgroundColor(this.darkMode === 'dark' ? '#1A73E8' : '#E8EAED')
              .fontColor(this.darkMode === 'dark' ? Color.White : '#3C4043')
              .onClick(() => {
                this.apply({ candidateLimit: this.candidateLimit, fontSize: this.fontSize,
                  darkMode: 'dark', showComment: false, schema: this.schemaId, skin: this.skinId, ascii: this.ascii,
                  simplified: this.simplified, punct: this.punct }, '深色');
              })
          }.width('100%').height(40).alignItems(VerticalAlign.Center)

          Row({ space: 8 }) {
            ForEach(this.skins, (sk: Skin) => {
              Text(sk.label).fontSize(12).fontColor(sk.text)
                .width(72).height(40).textAlign(TextAlign.Center)
                .backgroundColor(sk.back).borderRadius(8)
                .border({ width: this.skinId === sk.id ? 2 : 1,
                  color: this.skinId === sk.id ? sk.accent : '#DADCE0' })
                .onClick(() => {
                  this.skinId = sk.id;
                  this.apply(this.curSkin(sk.id), `外观 ${sk.label}`);
                  this.hint = `皮肤 ${sk.label}`;
                })
            }, (sk: Skin) => sk.id)
          }.width('100%').margin({ top: 6 })

          this.title('导入（预留）')
          Row({ space: 12 }) {
            Button('导入输入方案').fontSize(14).backgroundColor('#E8EAED')
              .fontColor('#5F6368')
              .enabled(false)
              .onClick(() => {
                this.hint = '预留入口：后续支持导入 .schema.yaml + 词典';
              })
            Button('导入外观').fontSize(14).backgroundColor('#E8EAED')
              .fontColor('#5F6368')
              .enabled(false)
              .onClick(() => {
                this.hint = '预留入口：后续支持导入皮肤定义';
              })
          }.width('100%').margin({ top: 6 })
          Text('预留说明：输入方案（含 lua 插件方案）与外观皮肤将以「导入包」形式加入，' +
            '导入后走同一套部署流程，不在本版本实现。')
            .fontSize(12).fontColor('#9AA0A6').width('100%').margin({ top: 6 })

          this.title('维护')
          Row({ space: 12 }) {
            Button('重新部署').fontSize(14).onClick(() => {
              // 部署只能在扩展进程里做（方案数据与 librime 会话都在那边），
              // 这里只把请求序号 +1，扩展收到事件后自己跑一次完整部署
              this.maintain('redeploy');
            })
            Button('重置并重装数据').fontSize(14).backgroundColor('#B26A00').onClick(() => {
              this.maintain('reset');
            })
            Button('清空学习记录').fontSize(14).backgroundColor('#D93025').onClick(() => {
              this.maintain('clear');
            })
            Button('恢复默认').fontSize(14).backgroundColor('#5F6368').onClick(() => {
              resetSettings(this.ctx);
              this.hint = '已恢复默认';
              this.reload();
            })
          }.width('100%').margin({ top: 6 })

          Text('高级定制：把 xxx.custom.yaml 放进 files/custom 后点「重新部署」。')
            .fontSize(12).fontColor('#9AA0A6').width('100%').margin({ top: 16, bottom: 24 })
        }
        .width('100%').alignItems(HorizontalAlign.Start)
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .width('100%').height('100%').padding(20)
    .backgroundColor('#FFFFFF')
    .alignItems(HorizontalAlign.Start)
  }
}