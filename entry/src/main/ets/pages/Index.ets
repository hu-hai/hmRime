import { nativePing, rimeVersion } from 'libhmrime.so';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Index';

@Entry
@Component
struct Index {
  @State pingResult: string = '未调用';
  @State versionResult: string = '未调用';

  build() {
    Column({ space: 12 }) {
      Text('hmRime M0 PoC').fontSize(24).fontWeight(FontWeight.Bold)

      Row({ space: 8 }) {
        Button('NAPI ping')
          .onClick(() => {
            try {
              this.pingResult = nativePing();
              hilog.info(DOMAIN, TAG, 'nativePing => %{public}s', this.pingResult);
            } catch (e) {
              this.pingResult = `error: ${(e as Error).message}`;
              hilog.error(DOMAIN, TAG, 'nativePing failed: %{public}s', (e as Error).message);
            }
          })
        Text(this.pingResult).fontSize(14)
      }

      Row({ space: 8 }) {
        Button('librime 版本')
          .onClick(() => {
            try {
              this.versionResult = rimeVersion();
              hilog.info(DOMAIN, TAG, 'rimeVersion => %{public}s', this.versionResult);
            } catch (e) {
              this.versionResult = `error: ${(e as Error).message}`;
              hilog.error(DOMAIN, TAG, 'rimeVersion failed: %{public}s', (e as Error).message);
            }
          })
        Text(this.versionResult).fontSize(14)
      }
    }
    .width('100%')
    .height('100%')
    .padding(24)
    .alignItems(HorizontalAlign.Start)
    .justifyContent(FlexAlign.Center)
  }
}