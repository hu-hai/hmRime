/**
 * 皮肤预览：设置页「外观」右侧展示选中皮肤的候选条样张。
 *
 * 只画静态示意（拼音行 + 5 个候选 + 页码），颜色全部来自 Skin.colorsOf()，
 * 与真实候选窗同一套配色语义，因此这里看到的深浅、对比、圆角就是打字时的样子。
 * 扩展色同理：编码区文字/底色、首选注释、面板外框都走 SkinColors 的解析结果，
 * 深色预览时 colorsOf(id, true) 已经取到 dark* 字段，这里不再区分明暗。
 */
import { SkinColors, DEFAULT_BORDER_WIDTH } from '../../common/Skin';

/** 预览里的候选文案：取常见单字/词，长短混排更能看出字距与截断 */
const PREVIEW_PREEDIT: string = 'nihao';
const PREVIEW_CANDIDATES: string[] = ['你好', '拟好', '泥', '妮', '尼'];
/** 首选候选的示例注释（真实候选窗里是 rime 的 comment），用来展示 hilited_comment 色 */
const PREVIEW_HILITED_COMMENT: string = 'ni hao';

@Component
export struct SkinPreview {
  @Prop colors: SkinColors;
  /** 纵向排布时翻页键竖排在右侧，这里只做示意差异 */
  @Prop vertical: boolean = false;
  /** 鼠标悬停的候选下标；-1 表示没有。只影响视觉，不影响真实候选窗 */
  @State hoveredIndex: number = -1;

  build() {
    Column({ space: 6 }) {
      // 编码区：文字色 codeText（缺省回退 accent）；皮肤配了 codeBack 才画一层内缩圆角底
      Column() {
        Row({ space: 2 }) {
          Text(PREVIEW_PREEDIT)
            .fontSize(this.fontSize())
            .fontColor(this.codeTextColor())
          Text('|')
            .fontSize(this.fontSize())
            .fontColor(this.codeTextColor())
        }
        .width('100%')
      }
      .width('100%')
      // 内缩 4vp：与面板外框留出距离，避免底色和外框描边黏在一起
      .padding(this.hasCodeBack() ? 4 : 0)
      .backgroundColor(this.hasCodeBack() ? this.codeBackColor() : Color.Transparent)
      .borderRadius(this.hasCodeBack() ? this.codeBackRadius() : 0)

      // 候选行：第一个是选中态（高亮底 + 高亮字 + 首选注释色），其余普通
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
              // 首选候选的注释用 hilited_comment_text_color（缺省回退 comment）；
              // 其余候选不画注释，避免和真实候选窗「只标首选」的观感不一致
              if (index === 0) {
                Text(PREVIEW_HILITED_COMMENT)
                  .fontSize(Math.max(9, this.fontSize() - 6))
                  .fontColor(this.hilitedCommentColor())
                  .maxLines(1)
                  .margin({ left: 2 })
              }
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
    // 外框描边：颜色 panelBorder（缺省回退 shadow = 上一版观感），
    // 宽度按 border_width 语义：undefined 用默认 1.5vp，0 则不画
    .border({ width: this.panelBorderWidth(), color: this.panelBorderColor() })
  }

  /** 编码区文字色：codeText，缺省回退 accent（= 扩展前表现） */
  private codeTextColor(): string {
    const c: string = this.colors.codeText ?? '';
    return c.length > 0 ? c : this.colors.accent;
  }

  /** 编码区底色：'' = 不画（默认，老皮肤外观不变） */
  private codeBackColor(): string {
    return this.colors.codeBack ?? '';
  }

  private hasCodeBack(): boolean {
    return this.codeBackColor().length > 0;
  }

  /** 编码区底色圆角：取面板圆角的一半左右（最小 2vp）；皮肤没配圆角时给 4vp */
  private codeBackRadius(): number {
    const r: number = this.colors.radius;
    const half: number = r > 0 ? Math.round(r / 2) : 4;
    return half < 2 ? 2 : half;
  }

  /** 首选候选注释色：hilitedComment，缺省回退 comment */
  private hilitedCommentColor(): string {
    const c: string = this.colors.hilitedComment ?? '';
    return c.length > 0 ? c : this.colors.comment;
  }

  /** 面板外框描边色：panelBorder，缺省回退 shadow（= 扩展前内缘描边观感） */
  private panelBorderColor(): string {
    const c: string = this.colors.panelBorder ?? '';
    if (c.length > 0) {
      return c;
    }
    const shadow: string = this.colors.shadow ?? '';
    return shadow.length > 0 ? shadow : this.colors.hilite;
  }

  /** 面板外框宽度：皮肤没写 border_width 时用默认 1.5vp（旧观感），写了 0 则不画 */
  private panelBorderWidth(): number {
    const w: number | undefined = this.colors.borderWidth;
    return w === undefined ? DEFAULT_BORDER_WIDTH : w;
  }

  /** 候选字号：fontPoint 是「磅」，这里按 0.8 折成 vp，避免预览里过小或过大 */
  private fontSize(): number {
    const vp: number = Math.round(this.colors.fontPoint * 0.8);
    return vp < 11 ? 11 : (vp > 28 ? 28 : vp);
  }
}