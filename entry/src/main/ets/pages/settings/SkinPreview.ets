/**
 * 皮肤预览：设置页「外观」右侧展示选中皮肤的候选条样张。
 *
 * 只画静态示意（拼音行 + 5 个候选 + 页码），颜色全部来自 Skin.colorsOf()，
 * 与真实候选窗同一套配色语义，因此这里看到的深浅、对比、圆角就是打字时的样子。
 */
import { SkinColors } from '../../common/Skin';

/** 预览里的候选文案：取常见单字/词，长短混排更能看出字距与截断 */
const PREVIEW_PREEDIT: string = 'nihao';
const PREVIEW_CANDIDATES: string[] = ['你好', '拟好', '泥', '妮', '尼'];

@Component
export struct SkinPreview {
  @Prop colors: SkinColors;
  /** 纵向排布时翻页键竖排在右侧，这里只做示意差异 */
  @Prop vertical: boolean = false;
  /** 鼠标悬停的候选下标；-1 表示没有。只影响视觉，不影响真实候选窗 */
  @State hoveredIndex: number = -1;

  build() {
    Column({ space: 6 }) {
      // 编码行：拼音 + 光标
      Row({ space: 2 }) {
        Text(PREVIEW_PREEDIT)
          .fontSize(this.fontSize())
          .fontColor(this.colors.accent)
        Text('|')
          .fontSize(this.fontSize())
          .fontColor(this.colors.accent)
      }
      .width('100%')

      // 候选行：第一个是选中态（高亮底 + 高亮字），其余普通
      Scroll() {
        Row({ space: 4 }) {
          ForEach(PREVIEW_CANDIDATES, (text: string, index: number) => {
            Row({ space: 2 }) {
              Text(`${index + 1}.`)
                .fontSize(this.fontSize() - 1)
                .fontColor(index === 0 ? this.colors.accent : this.colors.label)
              Text(text)
                .fontSize(this.fontSize())
                .fontColor(index === 0 ? this.colors.accent : this.colors.text)
            }
            .padding({ left: 4, right: 4, top: 2, bottom: 2 })
            .borderRadius(4)
            // 选中态用皮肤 hilite；hover 态用分隔线色提亮 + 强调色细边框，
            // 与候选窗的配色语义一致（都是该皮肤自己的颜色，不引入系统色）
            .backgroundColor(index === 0 ? this.colors.hilite :
              (this.hoveredIndex === index ? this.colors.divider : Color.Transparent))
            .border({
              width: (index !== 0 && this.hoveredIndex === index) ? 1 : 0,
              color: this.colors.accent,
              radius: 4
            })
            .onHover((isHover: boolean) => {
              if (isHover) {
                this.hoveredIndex = index;
              } else if (this.hoveredIndex === index) {
                this.hoveredIndex = -1;
              }
            })
          }, (text: string) => text)
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      // 边界反馈：横向 Scroll 默认 EdgeEffect.None，给 Spring 后左右到界有回弹
      .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      .width('100%')

      // 页码行
      Row() {
        Text('‹')
          .fontSize(this.fontSize() - 1)
          .fontColor(this.colors.comment)
          .margin({ right: 6 })
        Text('1/3')
          .fontSize(this.fontSize() - 2)
          .fontColor(this.colors.comment)
          .margin({ right: 6 })
        Text('›')
          .fontSize(this.fontSize() - 1)
          .fontColor(this.colors.comment)
        Blank()
        Text(this.vertical ? '竖排' : '横排')
          .fontSize(this.fontSize() - 3)
          .fontColor(this.colors.comment)
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .backgroundColor(this.colors.back)
    .borderRadius(this.colors.radius)
    .border({ width: 1, color: this.colors.divider })
  }

  /** 候选字号：fontPoint 是「磅」，这里按 0.8 折成 vp，避免预览里过小或过大 */
  private fontSize(): number {
    const vp: number = Math.round(this.colors.fontPoint * 0.8);
    return vp < 11 ? 11 : (vp > 28 ? 28 : vp);
  }
}