/**
 * 候选窗面板（PoC 阶段：静态假数据）。
 * Task 8 接入 Rime 后改为从 LocalStorage 读取真实 preedit / candidates。
 */
@Entry
@Component
struct CandidatePanel {
  @State candidates: string[] = ['你好', '你', '拟好', '尼', '泥'];
  @State preedit: string = 'nihao';

  build() {
    Column({ space: 4 }) {
      Row({ space: 12 }) {
        ForEach(this.candidates, (text: string, idx: number) => {
          Row({ space: 4 }) {
            Text(`${idx + 1}`).fontSize(10).fontColor('#888888')
            Text(text).fontSize(18).fontColor('#222222')
          }
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .borderRadius(4)
          .backgroundColor(idx === 0 ? '#E8F0FE' : Color.Transparent)
        }, (text: string) => text)
      }
      .width('100%')
      .justifyContent(FlexAlign.Start)

      if (this.preedit.length > 0) {
        Text(this.preedit).fontSize(11).fontColor('#999999').width('100%')
      }
    }
    .width('100%')
    .height('100%')
    .padding(6)
    .alignItems(HorizontalAlign.Start)
    .justifyContent(FlexAlign.Center)
    .backgroundColor('#FFFFFF')
    .borderRadius(8)
    .border({ width: 1, color: '#DDDDDD' })
  }
}