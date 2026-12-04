# hmRime —— 鸿蒙 PC 版 Rime 输入法移植

把 [rime/librime](https://github.com/rime/librime)（C++17 输入法引擎，BSD-3-Clause）移植到 **HarmonyOS PC（设备形态 `2in1`）**，做成一个可安装、可启用的第三方输入法。
> 当前状态：**M0 可行性验证已通过（真机跑通引擎链路）**；M1 起进入实现。引擎侧实机结果见 [docs/M0-验证报告.md](docs/M0-验证报告.md)。
> 当前状态：**需求分析与任务拆解（评审稿）**。按约定，本阶段不写实现代码。

## 一句话结论

技术上可行，主要工作量不在“编译 librime”（社区已有 xmake harmony 包与 OpenHarmony SIG 移植先例），而在**鸿蒙输入法框架的交互边界**（候选窗不能透明、编码需预上屏、物理键盘事件归属）和**工程化**（双 ABI 交叉编译、签名与 `data-group-id` 数据共享、首次部署耗时、性能）。

## 文档

| 文档 | 内容 |
| --- | --- |
| [docs/需求分析.md](docs/需求分析.md) | 背景、平台约束、场景、范围、FR/NFR、架构决策 D1–D8、风险登记、验收标准、开源策略、开放问题 |
| [docs/任务拆解.md](docs/任务拆解.md) | M0–M5 里程碑、逐任务 WBS（产出/依赖/估时/验证）、环境清单、测试计划、排期与 DoD |
| [docs/superpowers/specs/2026-12-04-harmonyos-pc-rime-ime-design.md](docs/superpowers/specs/2026-12-04-harmonyos-pc-rime-ime-design.md) | 设计说明与 ADR 记录 |
| [docs/superpowers/plans/2026-12-04-m0-poc.md](docs/superpowers/plans/2026-12-04-m0-poc.md) | **M0 实施计划**：9 个任务、逐步骤命令与代码，可直接照做 |

## 技术路线（概览）

```
InputMethodExtensionAbility（独立进程/沙箱）
├─ ArkTS：键事件管线 · 候选窗 Panel+ArkUI · 预上屏/上屏 · 诊断
└─ NAPI → libhmrime.so（静态链接 librime 1.17.0 + Boost/yaml-cpp/leveldb/marisa/OpenCC）
设置应用（独立 UIAbility） ⇄ data-group-id 共享目录 ⇄ 扩展
```

- 构建：xmake `harmony` 平台产出 arm64-v8a / x86_64 静态库；失败回退 OHOS NDK + CMake 脚本。
- 首要风险验证（M0）：物理键盘事件、候选窗定位、`setPreviewText` 支持矩阵、librime 交叉编译。

## 规模

| 范围 | 人日 | 双人并行 |
| --- | --- | --- |
| MVP（M0–M2，能打字） | 44.5 | 约 6–7 周 |
| V1.0（M0–M5，可发布） | 75 | 约 13 周（含缓冲） |

已确认：内测侧载（不上架）、仅朙月拼音简体、仅物理键盘、**开源（BSD-3-Clause）**、lua 插件默认关闭但提供 `ENABLE_LUA_PLUGIN` 可选编译。

## 下一步

1. **（已完成）** 工具链与真机：DevEco Studio + HarmonyOS SDK 6.1.1(24) + NDK、2in1 真机 `172.28.117.52:40299`、调试签名均已就绪。
2. **（已完成）** M0 Task 1–8：可编译 HAP → librime arm64 静态库 → NAPI 链入 → 真机部署 → 候选与简繁转换全链路通过。
3. **（下一步）** M1：把 NAPI 打磨成完整引擎接口（会话/选项/分页/用户词典落盘），并接上输入法扩展的 `inputStart`/物理键盘事件。

## 里程碑进度

| 里程碑 | 状态 | 说明 |
| --- | --- | --- |
| M0 可行性验证 | **通过** | 真机 `ni` → 你/拟/尼/泥/呢，简体转换与词频排序正确 |
| M1 引擎与数据 | 待开始 | NAPI 接口、线程模型、部署流水线、日志与降级 |
| M2 输入闭环 | 待开始 | 键盘映射、消费/透传、组合态、上屏、候选窗 |
| M3–M5 | 待开始 | 设置与数据管理、稳定性/性能、发布 |
