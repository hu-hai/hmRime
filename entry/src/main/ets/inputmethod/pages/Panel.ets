/**
 * 候选窗面板：从 LocalStorage（由扩展通过 setUiContent 传入）读 preedit / 候选，点击选词。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { RimeEngine, KEY_PREEDIT, KEY_CANDIDATES, KEY_HIGHLIGHTED } from '../../common/RimeEngine';

const DOMAIN = 0x0A21;
const TAG = 'HmRime/Panel';

@Entry
@Component
struct CandidatePanel {
  @LocalStorageLink(KEY_PREEDIT) preedit: string = '';
  @LocalStorageLink(KEY_CANDIDATES) candRaw: string = '[]';
  @LocalStorageLink(KEY_HIGHLIGHTED) highlighted: number = 0;

  private candidates(): string[] {
    if (this.candRaw.length === 0) {
      return [];
    }
    try {
      return JSON.parse(this.candRaw) as string[];
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'parse candidates failed');
      return [];
    }
  }

  private pick(idx: number): void {
    hilog.info(DOMAIN, TAG, 'pick %{public}d', idx);
    RimeEngine.selectFromPanel(idx);
  }

  build() {
    Column({ space: 2 }) {
      if (this.candidates().length === 0) {
        // 空态：让“面板是否活着”一眼可见，不至于和“渲染失败”混淆
        Text(this.preedit.length > 0 ? this.preedit : '鸿蒙 Rime · 就绪')
          .fontSize(this.preedit.length > 0 ? 16 : 11)
          .fontColor(this.preedit.length > 0 ? '#202124' : '#9AA0A6')
          .width('100%')
      } else {
        Row({ space: 10 }) {
          ForEach(this.candidates(), (text: string, idx: number) => {
            Row({ space: 3 }) {
              Text(`${idx + 1}`).fontSize(9).fontColor('#9AA0A6')
              Text(text).fontSize(17).fontColor('#202124')
            }
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(4)
            .backgroundColor(idx === this.highlighted ? '#E8F0FE' : Color.Transparent)
            .onClick(() => this.pick(idx))
          }, (text: string, idx: number) => `${idx}-${text}`)
        }
        .width('100%')
        .justifyContent(FlexAlign.Start)
      }
    }
    .width('100%')
    .height('100%')
    .padding(6)
    .alignItems(HorizontalAlign.Start)
    .justifyContent(FlexAlign.Center)
    .backgroundColor('#FFFFFF')
    .borderRadius(8)
  }
}