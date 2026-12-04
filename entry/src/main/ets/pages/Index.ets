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
  rimeVersion,
} from 'libhmrime.so';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { prepareRimeData } from '../common/EngineData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Index';

@Entry
@Component
struct Index {
  @State log: string = '点击「1 初始化」开始';
  @State inputText: string = ''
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
    this.autoRun();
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
