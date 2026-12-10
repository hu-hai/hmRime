# 鸿蒙 PC（HarmonyOS 2in1）应用 UI 设计规范

> 版本基线：HarmonyOS 6.1.1 / API 24（`compileSdkVersion 24`）、DevEco Studio 6.24.2、hvigor 6.24.2
> 适用：面向 HarmonyOS PC / 2in1 设备（笔记本、二合一、折叠电脑）的 ArkTS 应用
> 来源：华为官方设计规范「电脑」章节 + 官方最佳实践 + 本项目真机实践（2026-12 在 MateBook 真机逐条验证）
> 本文件是规范正文；配套可执行技能见 `skills/harmonyos-pc-ui/SKILL.md`

---

## 1. 设计原则（四条，按优先级）

| # | 原则 | 落地要求 |
| --- | --- | --- |
| 1 | **键鼠 / 触控板是最优先交互手段**，触屏是补充 | 所有功能必须可纯键盘完成；所有可点元素必须有 hover 态与焦点态 |
| 2 | **大屏优先展示信息密度，而不是放大手机界面** | 能用双分栏就不要用单列长列表；能用表格/多列就不用卡片流 |
| 3 | **窗口是自由窗口**，用户会改大小 | 布局在 `最小宽×最小高` 到全屏之间都要可用；不允许固定像素假设 |
| 4 | **与系统一致** | 用系统状态栏、系统圆角/间距/颜色 token、系统材质；不自绘状态栏、不自造按钮样式 |

官方原文：「电脑设备天然具有更大的屏幕尺寸，建议充分利用大屏优势……适配电脑时**建议优先选择侧边导航栏**」（[应用设计](https://developer.huawei.com/consumer/cn/doc/design-guides/app-design-0000002353509845)）

---

## 2. 布局体系

### 2.1 三种布局骨架（官方定义）

| 骨架 | 结构 | 适用 |
| --- | --- | --- |
| 通栏（单栏） | 标题栏 + 内容区 | 阅读类、单任务、内容 < 3 类 |
| **双分栏** | 侧边导航（240–280vp）+ 内容区 | **效率类应用默认选择**；手机底部 tab 迁到大屏就改成侧边导航 |
| 三分栏 | 导航 + 列表 + 详情 | 邮件、文件管理、聊天 |

> 折叠电脑：折叠态按双屏协同设计，展开态回到三分栏。

### 2.2 断点与栅格

- 断点沿用 ArkUI `GridRow` 的 `xs/sm/md/lg/xl`（默认 `320/600/840/1440`vp）。
- PC 全屏一般落在 `lg/xl`，**双分栏从 `md(≥600vp)` 起启用**；`< 600vp`（窗口被拖窄）退回单栏 + 抽屉导航。
- 内容区最大行宽建议 ≤ 1200vp，避免超宽表格拉散。

### 2.3 最小窗口

- 普通应用建议 `minWidth 480vp`、`minHeight 360vp`。
- 输入法候选窗、状态栏面板这类浮层：宽度按内容自适应，**必须给 `maxWidth`**，否则长候选会撑出屏幕。

---

## 3. 导航

### 3.1 侧边导航（首选）

```ts
Navigation(this.pathStack) {
  // 内容
}
  .mode(NavigationMode.Split)      // 大屏左右分栏
  .navBarWidth(240)                 // 侧边栏宽度（vp）
  .hideNavBar(false)
  .title('设置')
```

- 分组不要超过 7 项；用 `NavDestination` 承载二级页，配 `NavigationMode.Split` 实现列表-详情。
- 官方示例（`sample_in_harmonyos` 的 `features/mine/src/main/ets/view/MineSettingView.ets`）用 `Navigation(Mini)` + `List` + `ListItemGroup`，可直接参考。

### 3.2 标题栏

- 沉浸式（`setWindowLayoutFullScreen(true)`）时自行留出状态栏高度，用 `AppStorage` 读 `windowAvoidArea.topRect.height`。
- 标题文案层级用 `ohos_id_text_size_headline`（≈24vp）或 `Title_S` 语义（状态栏面板内）。

---

## 4. 组件与 Design Token

**优先使用系统资源，禁止硬编码颜色/圆角/间距**：

| 类别 | 用法 | 说明 |
| --- | --- | --- |
| 颜色 | `$r('sys.color.comp_background_primary')`、`sys.color.font_primary/secondary/tertiary`、`sys.color.comp_divider` | 自动适配深浅色 |
| 圆角 | `$r('sys.float.corner_radius_level4/8/12/16')` | 见下方「圆角档位」表 |
| 间距 | `$r('sys.float.padding_level4/6/8/12')`（4/8/12/16vp） | 4 的倍数栅格 |
| 字号 | `$r('sys.float.ohos_id_text_size_body1/body2/subtitle/caption')` | 正文 16vp、辅助 14vp、说明 12vp |
| 字体 | 系统默认 HarmonyOS Sans | 不要引入自定义字体做正文 |

### 圆角档位（官方《圆角参数》2026 版）

| 数值 | token | 官方适用场景 |
| --- | --- | --- |
| 4vp | `corner_radius_level4` | 标签、角标、迷你图标背景、小型状态标识 |
| 8vp | `corner_radius_level8` | 图片、图标、基础控件、列表项选中/悬停底色 |
| 12vp | `corner_radius_level12` | 卡片与内容容器（控件规范里的"卡片 12vp"） |
| 16vp | `corner_radius_level16` | 通知卡片、大内容容器 |
| 20vp | — | 按钮、菜单 |
| 32vp | — | 半模态、弹出框 |

两条原则：**同层统一**（同层级同类控件必须同半径）、**层级正相关**（层级越高圆角越大，弹窗 > 卡片 > 标签）。

> 经验：官方 PC 示例仓库里 `corner_radius_level8` 出现 44 次、`level4` 27 次、`level12` 仅 7 次 —— 因为大量元素是列表行/按钮，不是卡片。
> 常见错误：给 36–40vp 高的导航项用 12vp+ 圆角，视觉上会变成"药丸"；应压到 8vp。

**可用官方 UI Kit 组件**（`@kit.UIDesignKit`，随 SDK 提供，无需安装）：

```ts
import { HdsListItemCard, HdsNavigation, HdsTabs, HdsSideBar, HdsActionBar, HdsSnackBar } from '@kit.UIDesignKit';
```

- 首次使用先在 `EntryAbility.onCreate` 里引用一次做探针，确认真机加载成功（本项目实测：编译通过、进程存活）。
- 注意：`@kit.UIDesignKit` 在 `sdk/default/hms/ets/kits/` 下，不在 `openharmony/` 下，搜路径别搜错。

**控件选择（PC 特化）**：

| 场景 | 用 | 不用 |
| --- | --- | --- |
| 列表项 | `ListItem` + hover 背景 | 大圆角卡片堆叠 |
| 右键 | `bindContextMenu(responseType: ResponseType.RightClick)` | 长按菜单 |
| 悬停说明 | `bindPopup` 或 `hoverEffect` + tooltip | 无提示图标 |
| 分段选择 | `SegmentButton` | 一排 Checkbox |
| 数值调节 | `Slider` + 数值文本 | 只有 +/- 按钮 |

---

## 5. 交互规范

### 5.1 Hover 与焦点（PC 硬要求）

- 每个可交互元素必须有：`onHover((isHover) => ...)` 视觉反馈（背景 `sys.color.interactive_hover`）。
- 键盘焦点：`focusable(true)` + `onFocus/onBlur` 描边（2vp，`sys.color.primary`），且 Tab 顺序与视觉顺序一致。
- 官方 UX 体验标准把「键盘焦点导航 + 获焦视觉」列为必过项。

### 5.2 快捷键

- 全局快捷键走 `window.on('keyboardShortcut')` 或应用内 `onKeyEvent`（`KeyCode` + `KeyEvent.modifierKey`）。
- 组合键判定：`Ctrl = 0x1000 | 0x2000`（左手/右手），`Shift = 0x800 | 0x1000`，`Alt = 0x400`。**不要用 `keyEvent.keyText` 判断组合键**，`Ctrl+A` 的 keyText 可能是控制字符。
- 常见规范：`Ctrl+S` 保存、`Esc` 取消、`F1`/`?` 帮助、`Ctrl+,` 设置。
- 冲突时**优先系统/客户端语义**（例如输入框内 `Ctrl+C/V/X/Z` 必须留给宿主，输入法不要抢占）。

### 5.3 右键菜单与拖拽

```ts
.bindContextMenu(this.MenuBuilder, { responseType: ResponseType.RightClick })
```
- 拖拽：`draggable(true)` + `onDragStart`（`DragItemInfo`）+ `onDrop`。

### 5.4 剪贴板

- `@ohos.pasteboard`：粘贴用 `getSystemPasteboard().getDataSync()` 前**判断是否是本应用写入**（`hasData` + `getData` 的 `mimeType`），避免自己粘自己。

---

## 6. 窗口

- 自由窗口：`windowStage.createSubWindow` 或 `window.getLastWindow` + `resize`。
- 悬浮窗（如输入法候选窗、状态栏面板）：`window.createWindow({ windowType: WindowType.TYPE_FLOAT })`，并设置：
  - `setWindowLimits({ maxWidth, maxHeight, minWidth, minHeight })`
  - `setWindowBackgroundColor('#00000000')` + 页面根用半透明容器
  - `moveWindowTo` 时**必须做屏幕边界钳制**（`display.getDefaultDisplaySync()` 拿可用区域，含 taskbar 高度）
- 沉浸式：`setWindowLayoutFullScreen(true)` 后自行预留安全区。
- **不要假设 DPI=1**：`display.getDefaultDisplaySync().densityPixels` 可能为 1.9（2550×1600 屏），所有 px/vp 换算必须走 `px2vp()/vp2px()`。本项目踩过：候选窗高度按 px 算导致矮一半。

---

## 7. 应用接入状态栏（PC 专有，官方 Kit）

**错误做法**：自绘一个 always-on-top 悬浮窗冒充状态栏图标（会遮挡、不跟随状态栏、无 hover/右键、深浅色不自适应）。

**正确做法**：`@kit.DeskTopExtensionKit`（`@kit.StatusBarExtensionKit` 自 6.0.0(20) 起废弃）

```ts
import { statusBarManager, StatusBarViewExtensionAbility } from '@kit.DeskTopExtensionKit';

statusBarManager.addToStatusBar(context, {
  icons: { white: pxWhite, black: pxBlack },        // 两套 PixelMap，随系统深浅色切换
  quickOperation: { /* 左键弹出的详情面板数据 */ },
  statusBarGroupMenu: [[
    { title: '打开设置', menuAction: { abilityName: 'EntryAbility', moduleName: 'entry' } },
    { title: '退出' }
  ]],
  hoverTips: '应用名 · 状态'                          // 悬停气泡
});

statusBarManager.on('statusBarIconClick', () => { /* 左键：展开面板 */ });
statusBarManager.on('rightMenuClick', (data) => { /* 右键菜单项 */ });
statusBarManager.updateStatusBarIcon(context, icons);      // 状态变化换图标
statusBarManager.updateStatusBarHoverTips(context, '…');   // 同步悬停文案
statusBarManager.removeFromStatusBar(context);             // 退出时移除
```

**尺寸规范（官方）**：图标 `20×20vp`（提供 40×40px @2x），热区 `34×34vp`，悬停气泡单行 ≤ 24 字符，左键详情面板标题用 `Title_S`，面板最大高度 = 桌面可用高 − dock 高 − 16vp。

**状态栏面板**用 `StatusBarViewExtensionAbility`（`@hms.pcService.StatusBarViewExtensionAbility`）实现，`onSessionCreate` 里返回面板根组件；`quickBarManager` 用于「快捷栏」场景。

---

## 8. 深浅色与材质

- 全部颜色走 `sys.color.*`；自定义色必须准备 `resources/base` 与 `resources/dark` 两套。
- 不要用 `backdrop-filter` 毛玻璃：ArkUI 无此属性。用 `backgroundBlurStyle(BlurStyle.Thin)` + 半透明色近似。
- 暗色下文字对比度 ≥ 4.5:1；边框色用 `sys.color.comp_divider` 不要写死 `#1A000000`。

---

## 9. 必须通过的检查清单

**布局**
- [ ] 窗口从最小尺寸拖到全屏，无溢出、无横向滚动条、无文字截断
- [ ] 断点切换（`< 600vp` 单栏 / `≥ 600vp` 双分栏）正确
- [ ] 长文本、空数据、超长列表（1000+ 项）表现正常

**交互**
- [ ] 所有可点元素有 hover 态
- [ ] Tab 键可遍历所有可交互元素，焦点框可见且不与视觉冲突
- [ ] 所有功能可纯键盘完成
- [ ] 右键菜单在列表项、空白区都有合理行为
- [ ] `Esc` 关闭当前浮层/对话框

**视觉**
- [ ] 深浅色切换无硬编码颜色残留
- [ ] 颜色/圆角/间距全部来自 `sys.*` 或设计 token，无裸 `#RRGGBB`
- [ ] 图标提供 white/black 两套（状态栏、暗色底）

**窗口**
- [ ] 浮层贴边时被钳制在可用区内，不压任务栏
- [ ] 多屏（不同 DPI）移动窗口后尺寸正确（px/vp 换算走 `px2vp`）
- [ ] 高分屏（density 1.9+）下 1px 边框不消失（用 1vp）

**状态栏（若接入）**
- [ ] 图标 20vp、热区 34vp、深浅色两套图
- [ ] 左键面板、右键菜单、悬停提示均可用
- [ ] 应用退出时 `removeFromStatusBar`

---

## 10. 常见坑（本项目实测）

| 坑 | 现象 | 正确做法 |
| --- | --- | --- |
| px/vp 混用 | 候选窗高度只有一半、图标糊 | 一律 vp；像素值经 `px2vp()` |
| 自绘状态栏 | 悬浮窗压住系统图标、不随深浅色 | 用 `DeskTopExtensionKit` |
| `keyText` 判组合键 | `Ctrl+A` 识别成 `\u0001` | 用 `KeyCode` + `modifierKey` 位掩码 |
| 固定宽度面板 | 长候选/长标题溢出屏幕 | `maxWidth` + 文本 `maxLines(1)` + `ellipsis` |
| 硬编码颜色 | 暗色模式白底白字 | `sys.color.*` + dark 资源 |
| 大列表一次性渲染 | 滚动卡顿 | `List` + `LazyForEach` |
| 窗口尺寸写死 | 用户拖窄后布局崩 | 响应式断点 + 最小尺寸 |
| 浮层抢焦点 | 输入框失焦、输入法收起 | `WindowType.TYPE_FLOAT` + 不 `setFocusable` |

---

## 11. 与系统设置对齐（实测校准）

拿系统「设置」逐条对比后确认的四条，属于**最容易做反**的地方，直接照抄：

### 11.1 底色与卡片是反的（高频错误）

| 层级 | 正确 token | 说明 |
| --- | --- | --- |
| 窗口/页面底色 | `sys.color.comp_background_secondary` | 浅色下是灰（约 `#F1F3F5`），深色下近黑 |
| 分区卡片 | `sys.color.comp_background_primary` | 浅色下是白，深色下 `#1C1C1E` 一档 |
| 侧栏选中项 | `comp_background_primary` + 3vp 强调条 | 灰底上白块才跳出来 |

我们第一版把这两个 token 用反（白底灰卡），肉眼第一反应是"这不像系统应用"。**灰底白卡**才是系统设置的样子。

### 11.2 行内 hover 必须内缩，不能铺满卡片

系统的高亮块是"卡片里浮着一条"，四周有留白：

```
外层 Row: width 100%, height 48, padding { left: 4, right: 4, top: 2, bottom: 2 }
内层 Row: height 44, borderRadius 8, backgroundColor(interactive_hover)
          border { width: focused ? 2 : 0, radius: 8 }
```

铺满卡片的效果是"整块卡片变色"，跟系统差得很明显。

### 11.3 圆角档位（40vp 高的行取 6–8vp）

| 元素 | 值 |
| --- | --- |
| 卡片 | 12vp（`corner_radius_level12`） |
| 行内 hover 块 / 侧栏项（40–44vp 高） | 6–8vp（**不要 12**，会成"药丸"） |
| chips / 小控件 | 4vp（`corner_radius_level4`） |
| 弹窗 | 32vp |

### 11.4 字号只有四级，别混用

| 角色 | 字号 token |
| --- | --- |
| 页头标题、行标题 | `ohos_id_text_size_body1`（16） |
| 行右侧值、行内按钮、分区标题 | `ohos_id_text_size_body2`（14） |
| 说明小字（"zip / yaml / txt" 这类提示） | `ohos_id_text_size_caption`（12） |
| 侧栏分组标题 | `ohos_id_text_size_caption`（12） |

最常见的错误：**按钮用 caption(12)、值用 body2(14)** → 同一行里两种字号；分区标题用 caption 则显得比正文弱。

### 11.5 卡片不要用 `width('100%') + margin` —— 会横向溢出被裁

ArkUI 的 `margin` 不减少 `width('100%')`：卡片 `Column().width('100%').margin({left:12,right:12})` 会向右多出 12vp，
外层再 `clip(true)` 就把卡片右侧内容裁掉（实测：卡片右缘 2605 vs ListItem 右缘 2598，溢出 22px）。

正确做法：**留白交给 List 的 padding，卡片自身不加左右 margin**。

```typescript
List() {
  ListItem() { /* 卡片 */ Column().width('100%').cardShell() }
}
.padding({ left: 16, right: 16, bottom: 16 })   // 左右留白在这一层

@Styles cardShell() {
  .backgroundColor($r('app.color.hm_card_bg'))
  .borderRadius($r('sys.float.corner_radius_level12'))
  .clip(true)                                   // 不加 margin
}
```

自检方法：`uitest dumpLayout` 后比对「卡片右缘」与「窗口右缘」的差值，应≈16vp×密度；内层 Row 右缘不得大于卡片右缘。

### 11.6 hover 只给「能进二级页/能点开」的行

系统设置里只有带 chevron 的项才有 hover 高亮；纯展示行（开关、分段控件、只读值）不响应 hover，
否则整页到处都会亮，反而看不出哪里能点。

```typescript
// 可导航行：hover 高亮
.backgroundColor((this.hovered && this.chevron) ? $r('sys.color.interactive_hover') : Color.Transparent)
// 纯展示行：不要 hover，只留键盘焦点环
.border({ width: this.focused ? 2 : 0, color: $r('sys.color.comp_background_emphasize') })
```

另外：**页面底色要足够浅**。`comp_background_secondary` 在浅色下约 `#F1F3F5`，用于整页会比系统设置偏深；
建议自定义 `hm_page_bg`（浅 `#F7F8FA` / 深 `#0E0F12`）与 `hm_card_bg`（浅 `#FFFFFF` / 深 `#1B1C1F`），
并在 `resources/dark/element/color.json` 里给同名的深色值。

---

## 12. 参考来源

- [电脑 · HarmonyOS 设计规范（总入口）](https://developer.huawei.com/consumer/cn/doc/design-guides/2in1-0000001777531700)
- [设计概述（键鼠优先）](https://developer.huawei.com/consumer/cn/doc/design-guides/concept-0000002353669657)
- [应用设计（通栏/双分栏/三分栏、侧边导航）](https://developer.huawei.com/consumer/cn/doc/design-guides/app-design-0000002353509845)
- [应用接入状态栏（图标尺寸、面板、右键菜单）](https://developer.huawei.com/consumer/cn/doc/design-guides/statusbar-0000002319710910)
- [状态栏扩展 Kit 开发指南](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/status-bar-extension-kit-guide)
- [电脑应用开发 · 最佳实践（焦点导航）](https://developer.huawei.com/consumer/cn/doc/doccenter-multi-device/bpta-pc-guide)
- [Codelab：电脑设备社交通讯应用（三栏布局/键鼠/拖拽/剪贴板）](https://developer.huawei.com/consumer/cn/codelabsPortal/carddetails/tutorials_Conmmunication)
- 本地 SDK：`D:\Program Files\Huawei\DevEco Studio\sdk\default\hms\ets\kits\@kit.DeskTopExtensionKit.d.ts`、`@kit.UIDesignKit.d.ts`