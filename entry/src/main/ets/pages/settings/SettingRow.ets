/**
 * 设置页的 PC 化基础行组件：hover 背景 + 键盘焦点描边。
 * 只负责视觉与焦点，业务回调由调用方传入。
 *
 * 2026-12-10 对齐系统设置：hover 高亮块在卡片内四周留 4vp 内缩（不再贴满卡片边缘），
 * 侧栏与行统一 6vp 圆角（无 6vp 的 token，按 40vp 高控件取小圆角），字号统一 14/16 两级。
 */

import { KeyCode } from '@kit.InputKit';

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
    .onKeyEvent((e: KeyEvent) => {
      if (e.type !== KeyType.Down) {
        return;
      }
      if (e.keyCode === KeyCode.KEYCODE_ENTER || e.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER ||
        e.keyCode === KeyCode.KEYCODE_SPACE) {
        e.stopPropagation();
        this.onTap();
      }
    })
  }
}

/** 一行「标题 + 右侧控件」，控件通过尾随 builder 传入 */
@Component
export struct PcRow {
  @Prop label: string = '';
  @Prop hint: string = '';
  @Prop desc: string = '';
  @Prop danger: boolean = false;
  /** 纯展示行保持 false，不占 Tab；含控件的行由控件自己接焦点 */
  @Prop rowFocusable: boolean = false;
  @State hovered: boolean = false;
  @State focused: boolean = false;
  @BuilderParam trailing: () => void;

  build() {
    // 外层只负责内缩留白，hover/焦点背景落在内层，形成"卡片里浮一条高亮"
    Row() {
      Row() {
        Column({ space: 2 }) {
          Text(this.label)
            .fontSize($r('sys.float.ohos_id_text_size_body1'))
            .fontColor(this.danger ? $r('sys.color.warning') : $r('sys.color.font_primary'))
            .width('100%')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.desc.length > 0) {
            Text(this.desc)
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        if (this.hint.length > 0) {
          Text(this.hint)
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .fontColor($r('sys.color.font_secondary'))
            .margin({ right: $r('sys.float.padding_level4') })
        }
        this.trailing()
      }
      .width('100%')
      .constraintSize({ minHeight: this.desc.length > 0 ? 56 : 44 })
      .padding({
        left: $r('sys.float.padding_level6'),
        right: $r('sys.float.padding_level6'),
        top: this.desc.length > 0 ? 8 : 0,
        bottom: this.desc.length > 0 ? 8 : 0
      })
      .borderRadius($r('sys.float.corner_radius_level8'))
      .backgroundColor(this.hovered && this.rowFocusable ? $r('sys.color.interactive_hover') : Color.Transparent)
      .border({ width: this.focused ? 2 : 0, color: $r('sys.color.comp_background_emphasize'), radius: $r('sys.float.corner_radius_level8') })
      .onHover((isHover: boolean) => { this.hovered = this.rowFocusable ? isHover : false; })
      .focusable(this.rowFocusable)
      .onFocus(() => { this.focused = true; })
      .onBlur(() => { this.focused = false; })
    }
    .width('100%')
    .constraintSize({ minHeight: this.desc.length > 0 ? 60 : 48 })
    .padding({ left: ROW_INSET, right: ROW_INSET, top: 2, bottom: 2 })
  }
}

/** 一行「标题 + 右侧值 + chevron」，点击进子页或执行动作 */
@Component
export struct PcLinkRow {
  @Prop label: string = '';
  @Prop value: string = '';
  @Prop desc: string = '';
  @Prop danger: boolean = false;
  @Prop chevron: boolean = true;
  /** false = 只读展示行：不聚焦、不 hover、不响应点击 */
  @Prop interactive: boolean = true;
  onTap: () => void = () => {};
  @State hovered: boolean = false;
  @State focused: boolean = false;

  build() {
    Row() {
      Row() {
        Column({ space: 2 }) {
          Text(this.label)
            .fontSize($r('sys.float.ohos_id_text_size_body1'))
            .fontColor(this.danger ? $r('sys.color.warning') : $r('sys.color.font_primary'))
            .width('100%')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (this.desc.length > 0) {
            Text(this.desc)
              .fontSize($r('sys.float.ohos_id_text_size_caption'))
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        if (this.value.length > 0) {
          Text(this.value)
            .fontSize($r('sys.float.ohos_id_text_size_body2'))
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ left: $r('sys.float.padding_level4') })
        }
        if (this.chevron) {
          // 实测 SymbolGlyph 的测量宽度≈fontSize（16px→8vp），外层 16vp 容器包不住，达不到包检 12vp；
          // 改用系统 media 箭头图标，Image 的 width/height 直接决定渲染边界
          Image($r('sys.media.ohos_ic_public_arrow_right'))
            .width(16)
            .height(16)
            .objectFit(ImageFit.Contain)
            .fillColor($r('sys.color.font_tertiary'))
            .margin({ left: $r('sys.float.padding_level2') })
        }
      }
      .width('100%')
      .constraintSize({ minHeight: this.desc.length > 0 ? 56 : 44 })
      .padding({
        left: $r('sys.float.padding_level6'),
        right: $r('sys.float.padding_level6'),
        top: this.desc.length > 0 ? 8 : 0,
        bottom: this.desc.length > 0 ? 8 : 0
      })
      .borderRadius($r('sys.float.corner_radius_level8'))
      .backgroundColor(this.hovered && this.interactive ? $r('sys.color.interactive_hover') : Color.Transparent)
      .border({ width: this.focused ? 2 : 0, color: $r('sys.color.comp_background_emphasize'), radius: $r('sys.float.corner_radius_level8') })
      .onHover((isHover: boolean) => { this.hovered = this.interactive ? isHover : false; })
      .focusable(this.interactive)
      .onFocus(() => { this.focused = true; })
      .onBlur(() => { this.focused = false; })
      .onClick(() => { if (this.interactive) { this.onTap(); } })
      .onKeyEvent((e: KeyEvent) => {
        if (!this.interactive || e.type !== KeyType.Down) {
          return;
        }
        if (e.keyCode === KeyCode.KEYCODE_ENTER || e.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER ||
          e.keyCode === KeyCode.KEYCODE_SPACE) {
          e.stopPropagation();
          this.onTap();
        }
      })
    }
    .width('100%')
    .constraintSize({ minHeight: this.desc.length > 0 ? 60 : 48 })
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
      .height(32)
      .padding({ left: $r('sys.float.padding_level4'), right: $r('sys.float.padding_level4') })
      // 视觉 32vp，命中区扩到 40vp（上下各 -4）不改变行布局
      .responseRegion({ x: 0, y: -4, width: '100%', height: 40 })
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
      .onKeyEvent((e: KeyEvent) => {
        if (e.type !== KeyType.Down) {
          return;
        }
        if (e.keyCode === KeyCode.KEYCODE_ENTER || e.keyCode === KeyCode.KEYCODE_NUMPAD_ENTER ||
          e.keyCode === KeyCode.KEYCODE_SPACE) {
          e.stopPropagation();
          this.onTap();
        }
      })
  }
}