import {
  clearComposition,
  deployEngine,
  getCommit,
  getContext as rimeGetContext,
  initEngine,
  lastError,
  nativePing,
  openccProbe,
  processKey,
  getOption,
  selectSchema,
  rimeVersion,
} from 'libhmrime.so';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { prepareRimeData } from '../common/EngineData';
import { RimeEngine } from '../common/RimeEngine';
import {
  loadSettings, saveSettings, resetSettings, currentSettings, RimeSettings,
  DARK_AUTO, DARK_LIGHT, DARK_DARK
} from '../common/Settings';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Index';

@Entry
@Component
struct Index {
  @State log: string = '点击「1 初始化」开始';
  @State inputText: string = ''
  @State candidateLimit: number = 5;
  @State fontSize: number = 17;
  @State darkMode: string = DARK_AUTO;
  @State showComment: boolean = false;
  @State settingsHint: string = '';
  private settingsCtx: common.Context | undefined = undefined;
  private sharedDir: string = '';
  private userDir: string = '';

  aboutToAppear(): void {
    const context = getContext(this) as common.UIAbilityContext;
    try {
      this.sharedDir = prepareRimeData(context);
    } catch (e) {
      this.log = `数据铺盘失败: ${(e as BusinessError).message}`;
      return;
    }
    this.userDir = `${context.filesDir}/rime-user`;
    this.ensureDir(this.userDir);
    this.log = `NAPI=${nativePing()}  librime=${rimeVersion()}\nshared=${this.sharedDir}`;
    this.dumpRimeLog();
  }

  /** 读 librime 最新日志（扩展/应用同 userDir），把部署报错暴露到 hilog */
  private dumpRimeLog(): void {
    const dir = this.userDir + '/log';
    try {
      const names: string[] = fs.listFileSync(dir);
      names.sort((a: string, b: string) => (a < b ? 1 : (a > b ? -1 : 0)));
      console.info('HmRime/Index: log files=' + names.length);
      let shown: number = 0;
      for (const n of names) {
        if (n.indexOf('ERROR') < 0 && shown > 0) {
          continue;
        }
        const full = dir + '/' + n;
        let text: string = '';
        try {
          text = fs.readTextSync(full);
        } catch (e) {
          continue;
        }
        const lines: string[] = text.split('\n');
        const tail: string[] = lines.slice(Math.max(0, lines.length - 25));
        console.info('HmRime/Index: ===== ' + n);
        for (const ln of tail) {
          if (ln.trim().length > 0) {
            console.info('HmRime/RimeLog: ' + ln.trim());
          }
        }
        shown++;
        if (shown >= 2) {
          break;
        }
      }
    } catch (e) {
      console.error('HmRime/Index: dump log failed ' + (e as BusinessError).message);
    }
  }

  private dumpConfigs(): void {
    const targets: string[] = [
      `${this.sharedDir}/default.yaml`,
      `${this.sharedDir}/default.custom.yaml`,
      `${this.userDir}/default.yaml`,
      `${this.userDir}/build/default.yaml`
    ];
    for (const f of targets) {
      try {
        if (!fs.accessSync(f)) {
          this.append(`absent: ${f}`);
          continue;
        }
        const text: string = fs.readTextSync(f);
        const lines: string[] = text.split('\n');
        const hasList: boolean = text.indexOf('schema_list') >= 0;
        this.append(`file ${f} lines=${lines.length} schema_list=${hasList}`);
        if (hasList) {
          const at: number = lines.findIndex((l: string) => l.indexOf('schema_list') >= 0);
          this.append(`  -> ${lines.slice(at, at + 4).join(' | ')}`);
        }
      } catch (e) {
        this.append(`read ${f} failed: ${(e as BusinessError).message}`);
      }
    }
    try {
      const buildDir: string = `${this.userDir}/build`;
      if (fs.accessSync(buildDir)) {
        this.append(`user build: ${fs.listFileSync(buildDir).join(' ')}`);
      } else {
        this.append('user build: absent');
      }
      this.append(`user dir: ${fs.listFileSync(this.userDir).join(' ')}`);
    } catch (e) {
      this.append(`list user dir failed: ${(e as BusinessError).message}`);
    }
  }

  private async autoRun(): Promise<void> {
    try {
      this.append(`initEngine => ${initEngine({ sharedDataDir: this.sharedDir, userDataDir: this.userDir, logDir: '' })}`);
      this.append(`probe => ${openccProbe(`${this.sharedDir}/opencc/t2s.json`)}`);
      this.append(`deployEngine => ${await deployEngine()}  err=${lastError()}`);
      this.dumpConfigs();
      this.append(`options default: zh_hans=${getOption('zh_hans')} ascii=${getOption('ascii_mode')}`);
      this.append(`type ni => ${processKey(110, 0)}/${processKey(105, 0)}`);
      this.append(`context=${rimeGetContext()}`);
      try {
        const ctx = JSON.parse(rimeGetContext()) as Record<string, Object>;
        const cands = ctx['candidates'] as Array<Record<string, string>>;
        const hexes: string[] = [];
        for (const c of cands) {
          const chars: number[] = [];
          for (let i = 0; i < c.text.length; i++) {
            chars.push(c.text.charCodeAt(i));
          }
          hexes.push(chars.map((v: number) => v.toString(16)).join(','));
        }
        this.append(`cand hex: ${hexes.join(' / ')}`);
      } catch (e) {
        this.append(`hex dump failed: ${(e as BusinessError).message}`);
      }
      this.append(`space => ${processKey(32, 0)} commit="${getCommit()}"`);
    } catch (e) {
      this.append(`autoRun failed: ${(e as BusinessError).message}`);
    }
  }

  /** 把存储里的设置读进页面状态（进页/重置后调用） */
  private syncSettingsFromStore(): void {
    if (this.settingsCtx === undefined) {
      return;
    }
    const s: RimeSettings = loadSettings(this.settingsCtx);
    this.candidateLimit = s.candidateLimit;
    this.fontSize = s.fontSize;
    this.darkMode = s.darkMode;
    this.showComment = s.showComment;
  }

  private async clearLearning(): Promise<void> {
    try {
      this.append('清空学习记录 ...');
      const ok: boolean = await RimeEngine.resetUserData(getContext(this) as common.Context);
      this.append('清空学习记录 => ' + ok);
    } catch (e) {
      this.append('清空学习记录失败: ' + (e as BusinessError).message);
    }
  }

  private persistSettings(): void {
    if (this.settingsCtx === undefined) {
      return;
    }
    const cur: RimeSettings = currentSettings();
    const next: RimeSettings = {
      candidateLimit: this.candidateLimit,
      fontSize: this.fontSize,
      darkMode: this.darkMode,
      showComment: this.showComment,
      ascii: cur.ascii,
      simplified: cur.simplified,
      punct: cur.punct,
      schema: cur.schema
    };
    this.settingsHint = saveSettings(this.settingsCtx, next) ? '已保存 · 下次唤出键盘生效' : '保存失败';
    hilog.info(DOMAIN, TAG, 'settings saved limit=%{public}d size=%{public}d dark=%{public}s',
      next.candidateLimit, next.fontSize, next.darkMode);
  }

  private ensureDir(path: string): void {
    try {
      if (!fs.accessSync(path)) {
        fs.mkdirSync(path);
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'mkdir %{public}s failed: %{public}s', path, (e as BusinessError).message);
    }
  }

  private append(line: string): void {
    this.log = `${this.log}\n${line}`;
    hilog.info(DOMAIN, TAG, '%{public}s', line);
  }

  build() {
    Column({ space: 10 }) {
      Text('hmRime 引擎自测').fontSize(22).fontWeight(FontWeight.Bold)

      Row({ space: 8 }) {
        Button('1 初始化').onClick(() => {
          try {
            const ok: boolean = initEngine({
              sharedDataDir: this.sharedDir,
              userDataDir: this.userDir,
              logDir: ''
            });
            this.append(`initEngine => ${ok}  err=${lastError()}`);
          } catch (e) {
            this.append(`initEngine threw: ${(e as BusinessError).message}`);
          }
        })
        Button('2 部署').onClick(async () => {
          try {
            this.append('deployEngine ...');
            const ok: boolean = await deployEngine();
            this.append(`deployEngine => ${ok}  err=${lastError()}`);
          } catch (e) {
            this.append(`deployEngine failed: ${(e as BusinessError).message}`);
          }
        })
      }

      Row({ space: 8 }) {
        Button('3 键入 ni').onClick(() => {
          const consumedN: boolean = processKey(110, 0); // 'n'
          const consumedI: boolean = processKey(105, 0); // 'i'
          this.append(`processKey n=${consumedN} i=${consumedI}`);
          this.append(`context=${rimeGetContext()}`);
          this.append(`schema=${selectSchema('luna_pinyin')}`);
        })
        Button('4 空格上屏').onClick(() => {
          const consumed: boolean = processKey(32, 0); // space
          const text: string = getCommit();
          this.append(`space= commit="${text}"`);
        })
        Button('清空').onClick(() => {
          this.append(`clear=${clearComposition()}`);
        })
      }

      Row({ space: 8 }) {
        Button('3b 键入 nihao').onClick(() => {
          const k: number[] = [110, 105, 104, 97, 111]; // n i h a o
          let s: string = '';
          for (let i = 0; i < k.length; i++) {
            s += String(processKey(k[i], 0)) + ',';
          }
          this.append(`nihao consumed=${s}`);
          this.append(`context=${rimeGetContext()}`);
        })
      }

      TextInput({ text: this.inputText, placeholder: '在这里敲 ni / nihao 试试输入法' })
        .id('probeInput')
        .width('100%')
        .height(48)
        .fontSize(16)
        .backgroundColor('#FFFFFF')
        .borderRadius(6)
        .border({ width: 1, color: '#DDDDDD' })
        .onChange((v: string) => {
          this.inputText = v;
        })
        .onAppear(() => {
          focusControl.requestFocus('probeInput');
        })

      Text('首次使用（3 步）').fontSize(13).fontWeight(FontWeight.Medium)
      Text('1. 设置 → 输入法与语言 → 输入法管理，启用「鸿蒙 Rime」并设为默认；\n'
        + '2. 任意编辑框点一下，底部出现候选条即可打拼音；\n'
        + '3. 候选条上：中/英 切换、简/繁 切换、逗号切中英标点、‹ › 翻页。\n'
        + '提示：若输入法被限制为「基础访问模式」，网络/剪贴板相关能力不可用，打字不受影响；'
        + '调试时可执行 hdc shell ime -e org.hmrime.ime -f 打开完整体验模式。')
        .fontSize(11)
        .fontColor('#666666')
        .lineHeight(17)

      Row({ space: 6 }) {
        Text('候选数 ' + this.candidateLimit).fontSize(12)
        Slider({ value: this.candidateLimit, min: 3, max: 9, step: 1, style: SliderStyle.OutSet })
          .layoutWeight(1)
          .onChange((v: number) => {
            this.candidateLimit = Math.round(v);
            this.persistSettings();
          })
      }

      Row({ space: 6 }) {
        Text('候选字号 ' + this.fontSize).fontSize(12)
        Slider({ value: this.fontSize, min: 12, max: 24, step: 1, style: SliderStyle.OutSet })
          .layoutWeight(1)
          .onChange((v: number) => {
            this.fontSize = Math.round(v);
            this.persistSettings();
          })
      }

      Row({ space: 6 }) {
        Text('外观').fontSize(12)
        Button('跟随系统').fontSize(11).height(30)
          .type(this.darkMode === DARK_AUTO ? ButtonType.Capsule : ButtonType.Normal)
          .onClick(() => {
            this.darkMode = DARK_AUTO;
            this.persistSettings();
          })
        Button('浅色').fontSize(11).height(30)
          .type(this.darkMode === DARK_LIGHT ? ButtonType.Capsule : ButtonType.Normal)
          .onClick(() => {
            this.darkMode = DARK_LIGHT;
            this.persistSettings();
          })
        Button('深色').fontSize(11).height(30)
          .type(this.darkMode === DARK_DARK ? ButtonType.Capsule : ButtonType.Normal)
          .onClick(() => {
            this.darkMode = DARK_DARK;
            this.persistSettings();
          })
        Blank()
        Button('恢复默认').fontSize(11).height(30).backgroundColor('#EEEEEE').fontColor('#333333')
          .onClick(() => {
            if (this.settingsCtx !== undefined) {
              resetSettings(this.settingsCtx);
              this.syncSettingsFromStore();
              this.settingsHint = '已恢复默认';
            }
          })
      }

      Row({ space: 6 }) {
        Text('显示候选注释').fontSize(12)
        Toggle({ type: ToggleType.Switch, isOn: this.showComment })
          .onChange((on: boolean) => {
            this.showComment = on;
            this.persistSettings();
          })
        Text(this.settingsHint).fontSize(10).fontColor('#888888')
      }

      Row({ space: 6 }) {
        Text('用户词库').fontSize(12)
        Button('清空学习记录').fontSize(11).height(30).backgroundColor('#FDECEA').fontColor('#C5221F')
          .onClick(() => {
            this.clearLearning();
          })
        Text('（删除 userdb 与部署缓存后重新部署）').fontSize(10).fontColor('#888888')
      }

      Scroll() {
        Text(this.log)
          .fontSize(12)
          .fontFamily('monospace')
          .width('100%')
          .textAlign(TextAlign.Start)
      }
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.TopStart)
      .backgroundColor('#F2F2F2')
      .borderRadius(6)
      .padding(8)
    }
    .width('100%')
    .height('100%')
    .padding(16)
    .alignItems(HorizontalAlign.Start)
  }
}
