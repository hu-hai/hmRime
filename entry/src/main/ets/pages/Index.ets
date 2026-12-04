import {
  clearComposition,
  deployEngine,
  getCommit,
  getContext,
  initEngine,
  lastError,
  nativePing,
  processKey,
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
          this.append(`context=${getContext()}`);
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