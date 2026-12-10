---
name: harmonyos-pc-ui
description: HarmonyOS PC / 2in1（笔记本、二合一、折叠电脑）应用的界面开发与评审规范。用于：为鸿蒙 PC 设备设计或改造界面、给 ArkTS 页面选布局骨架（通栏/双分栏/三分栏）、实现鼠标 hover 与键盘焦点、接系统状态栏（DeskTopExtensionKit）、做浮层/候选窗/设置页、或在提交前按 PC 体验标准自查。含官方设计规范要点、可编译代码片段、必过检查清单与实测坑位。
---

# 鸿蒙 PC（2in1）UI 设计与实现

适用基线：HarmonyOS 6.1.1 / API 24，DevEco 6.24.2，ArkTS + ArkUI。
完整规范正文见 `references/design-spec.md`（本技能自带，可离线用）。

## 铁律（违反即返工）

1. **键鼠优先**：每个功能必须可纯键盘完成；每个可点元素必须有 hover 态与焦点态。
2. **不要放大手机界面**：≥600vp 就用双分栏（侧边导航 240–280vp），只有窄窗口才退回单栏。
3. **不硬编码视觉**：颜色/圆角/间距/字号一律 `$r('sys.*')`。
4. **不自绘状态栏**：用 `@kit.DeskTopExtensionKit`，`@kit.StatusBarExtensionKit` 已废弃。
5. **不假设 DPI=1**：像素换算必须 `px2vp()/vp2px()`；1px 边框在 1.9 密度屏会消失，用 1vp。
6. **浮层必须钳制**：`setWindowLimits` + 移动时按 `display.getDefaultDisplaySync()` 可用区做边界钳制。

## 标准骨架（双分栏设置页）

```ts
Navigation(this.stack) {
  List() {
    ListItemGroup({ header: this.groupHeader('外观') }) {
      ListItem() { this.row('深色模式', this.darkMode) }
        .onClick(() => this.cycleDark())
        .focusable(true)
    }
  }
  .width('100%')
  .backgroundColor($r('sys.color.comp_background_primary'))
  .divider({ strokeWidth: 1, color: $r('sys.color.comp_divider'), startMargin: $r('sys.float.padding_level6') })
}
.mode(NavigationMode.Split)
.navBarWidth(240)
.title('设置')

@Builder row(label: string, value: string) {
  Row() {
    Text(label).fontSize($r('sys.float.ohos_id_text_size_body1')).layoutWeight(1)
    Text(value).fontColor($r('sys.color.font_secondary'))
      .fontSize($r('sys.float.ohos_id_text_size_body2'))
  }
  .height(48)
  .padding({ left: $r('sys.float.padding_level6'), right: $r('sys.float.padding_level6') })
  .borderRadius($r('sys.float.corner_radius_level8'))
  .onHover((h: boolean) => { /* 背景切 sys.color.interactive_hover */ })
}
```

## 接系统状态栏（最常用片段）

```ts
import { statusBarManager } from '@kit.DeskTopExtensionKit';

// 1) 注册（context 用 UIAbilityContext）
statusBarManager.addToStatusBar(ctx, {
  icons: { white: pxWhite, black: pxBlack },        // 20×20vp，两套图
  quickOperation: { /* 左键面板数据 */ },
  statusBarGroupMenu: [[{ title: '设置' }, { title: '退出' }]],
  hoverTips: '应用名 · 中文'
});

// 2) 状态变化
statusBarManager.updateStatusBarIcon(ctx, icons);           // 切中/英换图
statusBarManager.updateStatusBarHoverTips(ctx, '应用名 · 英文');

// 3) 事件
statusBarManager.on('statusBarIconClick', () => { /* 展开 */ });
statusBarManager.on('rightMenuClick', (d) => { /* 菜单 */ });

// 4) 退出
statusBarManager.removeFromStatusBar(ctx);
```

尺寸：图标 20×20vp、热区 34×34vp、悬停提示 ≤24 字符、面板标题 `Title_S`、面板最大高 = 可用高 − dock − 16vp。面板本体用 `StatusBarViewExtensionAbility`。

## 组合键判定（PC 快捷键正确写法）

```ts
// KeyEvent.modifierKey 位掩码：Shift=0x800|0x1000, Ctrl=0x1000|0x2000, Alt=0x400
const ctrl = (mod & 0x3000) !== 0;
const shift = (mod & 0x1800) !== 0;
const alt = (mod & 0x400) !== 0;
// 不要用 keyEvent.keyText 判断（Ctrl+A 的 keyText 是控制字符）
```

冲突原则：**客户端语义优先**——文本框内 `Ctrl+C/V/X/Z` 必须让给宿主应用。

## 交付前自查（逐条打勾）

- [ ] 窗口从最小尺寸拖到全屏无溢出、无截断
- [ ] `<600vp` 单栏 / `≥600vp` 双分栏切换正确
- [ ] 所有可点元素有 hover；Tab 可遍历，焦点框可见
- [ ] 所有功能可纯键盘完成；`Esc` 关闭浮层
- [ ] 深浅色无残留（无裸 `#RRGGBB`、无 `#1A000000` 硬编码）
- [ ] 浮层贴边被钳制、不压任务栏；多屏/高分屏尺寸正确
- [ ] 状态栏：20vp 图标 / 34vp 热区 / 两套图 / 退出时移除
- [ ] 长列表用 `LazyForEach`，1000+ 项滚动流畅

## 常踩的坑

| 坑 | 现象 | 修法 |
| --- | --- | --- |
| px/vp 混用 | 高度只有一半、图标糊 | 全部 vp，换算走 `px2vp` |
| 自绘状态栏悬浮窗 | 压住系统图标、无 hover | `DeskTopExtensionKit` |
| `keyText` 判组合键 | `Ctrl+A` 识别失败 | `KeyCode` + `modifierKey` |
| 面板固定宽度 | 长候选/长标题溢出 | `maxWidth` + `maxLines(1)` + `ellipsis` |
| 硬编码颜色 | 暗色下白底白字 | `sys.color.*` + dark 资源 |
| 大列表一次渲染 | 滚动卡顿 | `List` + `LazyForEach` |
| 浮层抢焦点 | 输入框失焦 | `WindowType.TYPE_FLOAT`，不设 focusable |
| `@kit.UIDesignKit` 找不到 | 报模块不存在 | 它在 `sdk/.../hms/ets/kits/`，确认 API ≥ 12 且用的是 `@kit.UIDesignKit` |

## 参考

- 规范正文：`references/design-spec.md`
- 官方：[电脑设计规范](https://developer.huawei.com/consumer/cn/doc/design-guides/2in1-0000001777531700)、[应用设计（布局骨架）](https://developer.huawei.com/consumer/cn/doc/design-guides/app-design-0000002353509845)、[应用接入状态栏](https://developer.huawei.com/consumer/cn/doc/design-guides/statusbar-0000002319710910)、[PC 最佳实践](https://developer.huawei.com/consumer/cn/doc/doccenter-multi-device/bpta-pc-guide)
- SDK：`sdk/default/hms/ets/kits/@kit.DeskTopExtensionKit.d.ts`、`@hms.pcService.statusBarManager.d.ts`