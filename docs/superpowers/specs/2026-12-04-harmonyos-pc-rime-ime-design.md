# 设计说明：鸿蒙 PC 版 Rime 输入法移植

- 日期：2026-12-04
- 状态：**待用户评审**（本阶段只做需求与设计，不含实现代码）
- 配套文档：[需求分析](../../需求分析.md) · [任务拆解](../../任务拆解.md)

## 1. 要解决的问题

把 [librime](https://github.com/rime/librime)（C++17，BSD-3）移植到 HarmonyOS PC（`2in1`），交付一个可安装、可启用的第三方输入法：Rime 的输入方案与词库原样可用，宿主部分按鸿蒙输入法框架重写。

## 2. 约束（来自平台，非可选项）

1. 必须是 `InputMethodExtensionAbility`，运行在独立进程/沙箱；**基础访问模式禁网络、禁剪贴板、禁子进程** → 引擎只能同进程内运行。
2. 面板窗口**不能透明** → 无法做悬浮编码气泡；候选窗是带背景的矩形面板。
3. 编码显示依赖 `InputClient.setPreviewText` 预上屏，编辑器可能不支持（错误码 12800011）→ 必须有降级。
4. 设置页与扩展跨进程 → 数据共享依赖签名 Profile 的 `data-group-id`。
5. 物理键盘事件通过 `KeyboardDelegate.on('keyDown'|'keyUp')`，回调返回值决定消费/透传。
6. 交叉编译：librime 1.17.0 + Boost/yaml-cpp/leveldb/marisa/OpenCC，OHOS(musl) 需 patch、静态库需 `-fPIC`、OpenCC 需 host 工具生成 `.ocd2`。

## 3. 选定方案

```
ArkTS 宿主（Extension 内）：InputSession / 键事件管线 / 候选窗 Panel+ArkUI / 预上屏 / 诊断
        │  NAPI：按键同步、部署与导入异步（threadsafe function）
libhmrime.so：静态链接 librime 1.17.0，主锁串行化，日志桥 hilog
        │
设置应用（独立 UIAbility） ⇄ data-group-id 共享目录 / preferences
```

构建：xmake `harmony` 包预构建双 ABI（arm64-v8a / x86_64）静态库；失败则回退 OHOS NDK + `build_rime_ohos.sh`。

## 4. 决策记录（ADR）

| # | 决策 | 备选 | 结论 | 理由 |
| --- | --- | --- | --- | --- |
| D1 | 引擎静态链入扩展 `.so` | 动态 `.so`；独立引擎进程 | 采纳 | 基础模式禁子进程；IPC 复杂度无收益 |
| D2 | xmake 构建，CMake 脚本兜底 | 仅 CMake；Conan 自研 | 采纳 | 版本自动解析、可重现；产物同为 `.a` 可替换 |
| D3 | 按键同步 + 长任务异步 | 全异步；独立 native 线程 | 采纳（可演进到 C） | Rime 单会话非线程安全；1–3 ms 可接受；先简单后按 profile 升级 |
| D4 | `setPreviewText` 优先 + 降级到候选窗编码条 | 只画编码条；自行 insert/delete 模拟 | 采纳 | 兼顾体验与兼容；模拟组合会污染撤销栈 |
| D5 | 浮动小面板，仅组字时显示 | 底部固定条；混合 | 采纳，B 兜底 | 符合 PC 习惯；若定位/背景限制不可接受则退回固定条 |
| D6 | `data-group-id` 共享设置数据 | 设置内嵌；公共事件同步 | 采纳 | 官方路径；内嵌限制入口，事件同步脆弱 |
| D7 | lua 插件**默认关闭、可选编译**（`ENABLE_LUA_PLUGIN`） | 默认不带；默认带 lua | 采纳（C，2026-12-04 改定） | 默认产物保持体积与安全面最优；需要万象等方案时用开关编出 lua 版；octagram/predict 仍排除 |
| D8 | 随包精简词库 + 用户学习 | 全量词库；首次下载 | 采纳 | 包体/部署耗时可控；基础模式无网络 |

## 5. 关键流程

**按键流**：`keyDown` → 安全模式/热键过滤 → KeyCode→Rime keysym → `RimeProcessKey` → 读 context/commit → `setPreviewText` 或 `insertText` → 候选窗 `show/hide/adjustPanelRect` → 返回消费/透传。

**部署流**：首启 → 复制 `rawfile/rime/`（按 manifest 哈希）→ `RimeDeployAll`（异步 + 进度）→ 通知刷新 → 失败保留旧部署并提示。

**会话流**：`inputStart` → `createSession` + 记录 InputClient；`inputStop` → 提交或取消组合（默认提交）→ `destroySession`。

## 6. 验证路径（对应 M0）

| 假设 | 验证方式 | 失败兜底 |
| --- | --- | --- |
| 物理键盘事件可被输入法全量消费 | T0.2 最小 Extension 打点 | 调整消费策略/子类型 |
| 候选窗可定位到光标附近 | `adjustPanelRect` + `cursorContextChange` 实测 | D5-B 固定候选条 |
| 预上屏在主流编辑器可用 | T0.3 能力矩阵 | 候选窗内编码条 |
| librime 可交叉编译并出候选 | T0.4 最小 NAPI | CMake 通道 + 产物入库 |

## 7. 本轮不做什么

不写实现代码；不搭 CI；不导入词库资源；不签名发布。以上均在 M0 之后按《任务拆解》推进。

## 8. 待确认

已确认：交付目标=内测侧载、首版方案=仅朙月拼音简体、无触屏软键盘、有 2in1 真机、lua 可选编译、开源（BSD-3-Clause）。剩余待定：具体机型与 API 基线（T0.1 记录）。