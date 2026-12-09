# hmRime —— 鸿蒙 PC 版 Rime 输入法移植

把 [rime/librime](https://github.com/rime/librime)（C++17 输入法引擎，BSD-3-Clause）移植到 **HarmonyOS PC（设备形态 `2in1`）**，做成一个可安装、可启用的第三方输入法。
> 当前状态（2026-12-09）：**M0–M3 通过、M4 收尾、M5 上架准备中**——真机上已能打字（候选/翻页/中英文标点/中英切换/跟随光标/设置实时生效/多套皮肤），三方案（朙月拼音 / 自然碼雙拼 / 自然碼雙拼·輔碼）可用，正在准备华为应用市场提交材料。上架路径见 [docs/上架提交手册.md](docs/上架提交手册.md)、差距见 [docs/上架准备.md](docs/上架准备.md)；故障排查见 [docs/部署故障手册.md](docs/部署故障手册.md)。

## 一句话结论

技术上可行，主要工作量不在“编译 librime”（社区已有 xmake harmony 包与 OpenHarmony SIG 移植先例），而在**鸿蒙输入法框架的交互边界**（候选窗不能透明、编码需预上屏、物理键盘事件归属）和**工程化**（双 ABI 交叉编译、签名与 `data-group-id` 数据共享、首次部署耗时、性能）。

## 文档

**上架与合规**

| 文档 | 内容 |
| --- | --- |
| [docs/上架提交手册.md](docs/上架提交手册.md) | **照着一步步做**：AGC 建应用、`.app` 出包、材料/截图清单、隐私 URL、备案选项、审核备注模板、自检清单 |
| [docs/上架准备.md](docs/上架准备.md) | 上架差距表、责任分工、倒排时间线、高概率驳回点、已确认的四个前提 |
| [docs/APP备案指南.md](docs/APP备案指南.md) | 是否需要 APP 备案的判定逻辑（本项目属「单机 APP」）与官方依据 |
| [docs/privacy-policy.md](docs/privacy-policy.md) · [docs/privacy-policy.html](docs/privacy-policy.html) | 隐私政策正文与可直接托管的静态页 |
| [docs/user-agreement.html](docs/user-agreement.html) | 用户协议静态页（与隐私政策同托管） |
| [CHANGELOG.md](CHANGELOG.md) | 版本记录（当前 1.0.0） |

**设计与机制**

| 文档 | 内容 |
| --- | --- |
| [docs/需求分析.md](docs/需求分析.md) | 背景、平台约束、场景、范围、FR/NFR、架构决策 D1–D8、风险登记、验收标准、开源策略、开放问题 |
| [docs/任务拆解.md](docs/任务拆解.md) | M0–M5 里程碑、逐任务 WBS（产出/依赖/估时/验证）、环境清单、测试计划、排期与 DoD |
| [docs/superpowers/specs/2026-12-04-harmonyos-pc-rime-ime-design.md](docs/superpowers/specs/2026-12-04-harmonyos-pc-rime-ime-design.md) | 设计说明与 ADR 记录 |
| [docs/superpowers/plans/2026-12-04-m0-poc.md](docs/superpowers/plans/2026-12-04-m0-poc.md) | **M0 实施计划**：9 个任务、逐步骤命令与代码，可直接照做 |
| [docs/候选窗生命周期.md](docs/候选窗生命周期.md) | 候选窗显隐原则、状态机、四层空框修复、平台重亮窗口行为、日志取证方法 |
| [docs/竖排候选设计.md](docs/竖排候选设计.md) | 竖排候选的排版、高度上报与定位 |
| [docs/外部方案导入.md](docs/外部方案导入.md) | 导入外部 YAML/zip 方案、缺依赖校验、方案列表动态化、lua 限制 |
| [docs/辅助码方案设计.md](docs/辅助码方案设计.md) | 自然碼雙拼·輔碼的方案结构、码表与词库 |
| [docs/皮肤与外观定制.md](docs/皮肤与外观定制.md) | 内置皮肤、`.custom.yaml` 自定义皮肤、明暗模式 |
| [docs/用户词典互导.md](docs/用户词典互导.md) | 用户词导出/备份/导入的格式与流程 |

**运维、调试与调研**

| 文档 | 内容 |
| --- | --- |
| [docs/部署故障手册.md](docs/部署故障手册.md) | 部署失败/白屏/无候选的排查与处置 |
| [docs/部署问题排查.md](docs/部署问题排查.md) | 更细的部署问题日志与修复记录 |
| [docs/兼容性矩阵.md](docs/兼容性矩阵.md) | 各宿主应用的输入兼容性（地址栏等已知限制证据） |
| [docs/性能基线.md](docs/性能基线.md) | 启动/首键/翻页延迟基线 |
| [docs/状态栏图标调研.md](docs/状态栏图标调研.md) | 鸿蒙 PC 状态栏/托盘黑白单色小图标机制（StatusBarIcon 双图），与输入法面板无关 |
| [docs/配置工具调研-plum与moran.md](docs/配置工具调研-plum与moran.md) | 方案/词库配置工具调研 |
| [docs/环境搭建.md](docs/环境搭建.md) · [docs/交叉编译环境.md](docs/交叉编译环境.md) | DevEco/NDK/交叉编译环境 |
| [docs/lua插件.md](docs/lua插件.md) · [docs/lua扩展说明.md](docs/lua扩展说明.md) | lua 插件编译开关与扩展说明 |
| [docs/agent-ownership.md](docs/agent-ownership.md) | 多代理并行时的文件所有权与构建锁 |
| [docs/device-check.md](docs/device-check.md) · [docs/device-queue.md](docs/device-queue.md) | 真机连接自检与设备占用队列 |

**现状与交接**

| 文档 | 内容 |
| --- | --- |
| [docs/当前状态.md](docs/当前状态.md) · [docs/进度看板.md](docs/进度看板.md) | 当前进度与看板 |
| [docs/交接摘要.md](docs/交接摘要.md) | 交接说明（含平台已知限制） |
| [docs/下一步工作.md](docs/下一步工作.md) · [docs/今晚任务清单.md](docs/今晚任务清单.md) | 后续任务清单 |
| [docs/M0-验证报告.md](docs/M0-验证报告.md) · [docs/M4-验收报告.md](docs/M4-验收报告.md) | 里程碑验证/验收记录 |
| [docs/ui-设置生效对照.md](docs/ui-设置生效对照.md) | 设置项 → 存储 → 消费方 → 是否闭环的对照表 |

## 技术路线（概览）

```
InputMethodExtensionAbility（独立进程/沙箱）
├─ ArkTS：键事件管线 · 候选窗 Panel+ArkUI · 预上屏/上屏 · 诊断
└─ NAPI → libhmrime.so（静态链接 librime 1.17.0 + Boost/yaml-cpp/leveldb/marisa/OpenCC）
设置应用（独立 UIAbility） ⇄ data-group-id 共享目录 ⇄ 扩展
```

- 构建：DevEco 自带 CMake + Ninja + `ohos.toolchain.cmake` 交叉编译依赖与 librime（Windows 宿主即可，脚本 `scripts/build-rime-deps.ps1`）；xmake `harmony` 路线已验证可编但包管理在本机不可用，仅作后备。
- 首要风险验证（M0）：物理键盘事件、候选窗定位、`setPreviewText` 支持矩阵、librime 交叉编译。

## 规模

| 范围 | 人日 | 双人并行 |
| --- | --- | --- |
| MVP（M0–M2，能打字） | 44.5 | 约 6–7 周 |
| V1.0（M0–M5，可发布） | 75 | 约 13 周（含缓冲） |

已确认：**上架华为应用市场**（原定仅内测侧载，已改为提交审核）、三方案（朙月拼音 / 自然碼雙拼 / 自然碼雙拼·輔碼）、仅物理键盘（PC/2in1）、**开源（BSD-3-Clause）**、lua 插件默认关闭但提供 `ENABLE_LUA_PLUGIN` 可选编译。

## 下一步

1. **（已完成）** 工具链与真机：DevEco Studio + HarmonyOS SDK 6.1.1(24) + NDK、2in1 真机 `172.28.117.52:40299`、调试签名均已就绪。
2. **（已完成）** M0 Task 1–8：可编译 HAP → librime arm64 静态库 → NAPI 链入 → 真机部署 → 候选与简繁转换全链路通过。
3. **（下一步）** M1：把 NAPI 打磨成完整引擎接口（会话/选项/分页/用户词典落盘），并接上输入法扩展的 `inputStart`/物理键盘事件。

## 里程碑进度

| 里程碑 | 状态 | 说明 |
| --- | --- | --- |
| M0 可行性验证 | **通过** | 真机 `ni` → 你/拟/尼/泥/呢，简体转换与词频排序正确 |
| M1 引擎与数据 | **通过** | NAPI 引擎接口、按键同步、部署流水线（增量/完整性/失败重试）、日志与降级 |
| M2 输入闭环 | **通过** | 物理键盘映射、消费/透传、组合态、上屏、候选窗（横向/竖排、翻页、皮肤、跟随光标） |
| M3 设置与数据 | **通过** | 设置窗（复用输入法面板）、皮肤选择、方案切换、重新部署、重置学习、YAML 单一真相源 |
| M4 稳定性与性能 | **进行中** | T4.1 性能基线达标；T4.2 长跑内存采样中；T4.3 故障手册完成；T4.4 场景覆盖收尾 |
| M5 发布 | **进行中** | 上架材料准备：图标 1024 无 alpha ✅、首启隐私弹窗 ✅、关于页 ✅、版本 1.0.0 ✅；待软著/备案/发布签名/截图 |

## 已知限制（平台行为，非缺陷）

- **浏览器地址栏等"chrome 级"宿主不完整走输入法通道**：回车只上报 keyUp、导航在 keyUp 之前发生、
  且 `insertTextSync` 写入静默无效。因此地址栏无法做到"拼音上屏且回车不跳转"。
  需要输入网址时请用 **Shift 切英文**（英文直通不经过组合态）。证据与时间线见
  [docs/兼容性矩阵.md](docs/兼容性矩阵.md)。
- **行内预上屏**（拼音直接写在输入框里）在部分应用失效（`deleteBackward` 静默空操作），
  已统一改为"组合态只显示在候选窗"，与本机系统输入法观感一致。
- **空闲时扩展进程会被系统回收**，因此长跑内存只能在"有输入会话"时采样，空闲无样本属正常。

## 图标

| 用途 | 文件 | 规格 |
| --- | --- | --- |
| 桌面/应用市场/输入法列表 | `AppScope/resources/base/media/app_icon.png`、`entry/.../app_icon.png` | 1024×1024 **RGB 无 alpha**，#12343B 满版 + 白线稿，图像 bbox≈89% |
| 桌面启动图/不透明版 | `app_icon_opaque.png`（AppScope 与 entry 各一份） | 同上 |
| 输入方案（subtype）列表 | `entry/.../media/ic_ime_symbol.png` | 96×96 RGBA **透明模板**（线稿 alpha 连续），由系统按主题染色 |
| 状态栏小图标 | 见 [docs/状态栏图标调研.md](docs/状态栏图标调研.md) | 黑白双图 24vp，尚未启用 |

> 改图标统一改 `.tmp/make_ime_icons.py` 后重跑，再构建，别手改 PNG。
