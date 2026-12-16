/**
 * 设置页的 PC 化基础行组件：hover 背景 + 键盘焦点描边。
 * 只负责视觉与焦点，业务回调由调用方传入。
 *
 * 2026-12-10 对齐系统设置：hover 高亮块在卡片内四周留 4vp 内缩（不再贴满卡片边缘），
 * 侧栏与行统一 6vp 圆角（无 6vp 的 token，按 40vp 高控件取小圆角），字号统一 14/16 两级。
 */

/** 行内容与卡片边缘的内缩量：hover 块不贴边 */
const ROW_INSET: number = 4;
const NAV_RADIUS: number = 6;

@Component
export struct SettingsNavItem {
  @Prop label: string = '';
  @Prop selected: boolean = false;
  @Prop badge: string = '';
  onTap: () => void = () => {};
  @State hovered: boolean = false;
  @State focused: boolean = false;

  build() {
    Row() {
      // 选中态左侧 3vp 强调条
      Column()
        .width(3)
        .height(20)
        .borderRadius(1.5)
        .backgroundColor(this.selected ? $r('sys.color.comp_background_emphasize') : Color.Transparent)
        .margin({ right: $r('sys.float.padding_level4') })
      Text(this.label)
        .fontSize($r('sys.float.ohos_id_text_size_body2'))
        .fontColor(this.selected ? $r('sys.color.font_primary') : $r('sys.color.font_secondary'))
        .fontWeight(this.selected ? FontWeight.Medium : FontWeight.Regular)
        .layoutWeight(1)
      if (this.badge.length > 0) {
        Text(this.badge)
          .fontSize($r('sys.float.ohos_id_text_size_caption'))
          .fontColor($r('sys.color.font_secondary'))
      }
    }
    .width('100%')
    .height(40)
    .padding({ left: $r('sys.float.padding_level4'), right: $r('sys.float.padding_level6') })
    .borderRadius(NAV_RADIUS)
    .backgroundColor(this.selected ? $r('sys.color.comp_background_primary') :
      (this.hovered ? $r('sys.color.interactive_hover') : Color.Transparent))
    .border({ width: this.focused ? 2 : 0, color: $r('sys.color.comp_background_emphasize'), radius: NAV_RADIUS })
    .margin({ left: ROW_INSET, right: ROW_INSET })
    .onHover((isHover: boolean) => { this.hovered = isHover; })
    .focusable(true)
    .onFocus(() => { this.focused = true; })
    .onBlur(() => { this.focused = false; })
    .onClick(() => { this.onTap(); })
  }
}

/** 一行「标题 + 右侧控件」，控件通过尾随 builder 传入 */
@Component
export struct PcRow {
  @Prop label: string = '';
  @Prop hint: string = '';
  @Prop danger: boolean = false;
  @State hovered: boolean = false;
  @State focused: boolean = false;
  @BuilderParam trailing: () => void;

  build() {
    // 外层只负责内缩留白，hover/焦点背景落在内层，形成"卡片里浮一条高亮"
    Row() {
      Row() {
        Text(this.label)
          .fontSize($r('sys.float.ohos_id_text_size_body1'))
          .fontColor(this.danger ? $r('sys.color.warning') : $r('sys.color.font_primary'))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.hint.length > 0) {
          Text(this.hint)
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .fontColor($r('sys.color.font_secondary'))
            .margin({ right: $r('sys.float.padding_level4') })
        }
        this.trailing()
      }
      .width('100%')
      .height(44)
      .padding({ left: $r('sys.float.padding_level6'), right: $r('sys.float.padding_level6') })
      .borderRadius($r('sys.float.corner_radius_level8'))
      .border({ width: this.focused ? 2 : 0, color: $r('sys.color.comp_background_emphasize'), radius: $r('sys.float.corner_radius_level8') })
      .focusable(true)
      .onFocus(() => { this.focused = true; })
      .onBlur(() => { this.focused = false; })
    }
    .width('100%')
    .height(48)
    .padding({ left: ROW_INSET, right: ROW_INSET, top: 2, bottom: 2 })
  }
}

/** 一行「标题 + 右侧值 + chevron」，点击进子页或执行动作 */
@Component
export struct PcLinkRow {
  @Prop label: string = '';
  @Prop value: string = '';
  @Prop danger: boolean = false;
  @Prop chevron: boolean = true;
  onTap: () => void = () => {};
  @State hovered: boolean = false;
  @State focused: boolean = false;

  build() {
    Row() {
      Row() {
        Text(this.label)
          .fontSize($r('sys.float.ohos_id_text_size_body1'))
          .fontColor(this.danger ? $r('sys.color.warning') : $r('sys.color.font_primary'))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.value.length > 0) {
          Text(this.value)
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .fontColor(this.danger ? $r('sys.color.warning') : $r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ left: $r('sys.float.padding_level4') })
        }
        if (this.chevron) {
          // 包一层 16vp 容器：SymbolGlyph 实际绘制尺寸小于等于 fontSize，华为包检按实际渲染边界判定，
          // 给容器 16vp 保证可达 ≥12vp 的图标最小尺寸要求（手机/折叠/平板最小 8vp、推荐 12vp）
          Row() {
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(16)
              .fontColor([$r('sys.color.font_tertiary')])
          }
          .width(16)
          .height(16)
          .justifyContent(FlexAlign.Center)
          .margin({ left: $r('sys.float.padding_level2') })
        }
      }
      .width('100%')
      .height(44)
      .padding({ left: $r('sys.float.padding_level6'), right: $r('sys.float.padding_level6') })
      .borderRadius($r('sys.float.corner_radius_level8'))
      .backgroundColor((this.hovered && this.chevron) ? $r('sys.color.interactive_hover') : Color.Transparent)
      .border({ width: this.focused ? 2 : 0, color: $r('sys.color.comp_background_emphasize'), radius: $r('sys.float.corner_radius_level8') })
      .onHover((isHover: boolean) => { this.hovered = isHover; })
      .focusable(true)
      .onFocus(() => { this.focused = true; })
      .onBlur(() => { this.focused = false; })
      .onClick(() => { this.onTap(); })
    }
    .width('100%')
    .height(48)
    .padding({ left: ROW_INSET, right: ROW_INSET, top: 2, bottom: 2 })
  }
}

/** 胶囊单选（明暗 / 排布 / 简繁 / 标点） */
@Component
export struct SegChips {
  @Prop labels: string[] = [];
  @Prop selected: number = 0;
  onPick: (index: number) => void = () => {};

  build() {
    Row({ space: 4 }) {
      ForEach(this.labels, (label: string, index: number) => {
        Chip({ label: label, on: index === this.selected, onTap: () => { this.onPick(index); } })
      }, (label: string) => label)
    }
  }
}

@Component
struct Chip {
  @Prop label: string = '';
  @Prop on: boolean = false;
  onTap: () => void = () => {};
  @State hovered: boolean = false;
  @State focused: boolean = false;

  build() {
    Text(this.label)
      .fontSize($r('sys.float.ohos_id_text_size_body2'))
      .fontColor(this.on ? $r('sys.color.font_on_primary') : $r('sys.color.font_secondary'))
      .height(28)
      .padding({ left: $r('sys.float.padding_level4'), right: $r('sys.float.padding_level4') })
      .borderRadius($r('sys.float.corner_radius_level4'))
      .textAlign(TextAlign.Center)
      .backgroundColor(this.on ? $r('sys.color.comp_background_emphasize') :
        (this.hovered ? $r('sys.color.interactive_hover') : Color.Transparent))
      .border({ width: this.focused ? 2 : 0, color: $r('sys.color.comp_background_emphasize'), radius: $r('sys.float.corner_radius_level4') })
      .onHover((isHover: boolean) => { this.hovered = isHover; })
      .focusable(true)
      .onFocus(() => { this.focused = true; })
      .onBlur(() => { this.focused = false; })
      .onClick(() => { this.onTap(); })
  }
}