@Entry
@Component
struct Index {
  build() {
    Column() {
      Text('hmRime PoC').fontSize(24).fontWeight(FontWeight.Bold)
      Text('M0 骨架工程').fontSize(14).fontColor('#666').margin({ top: 8 })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }
}