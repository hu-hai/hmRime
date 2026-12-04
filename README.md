# hmRime —— 鸿蒙 PC 版 Rime 输入法移植

把 [rime/librime](https://github.com/rime/librime)（C++17 输入法引擎，BSD-3-Clause）移植到 **HarmonyOS PC（设备形态 `2in1`）**，做成一个可安装、可启用的第三方输入法。

> 当前状态：**需求分析与任务拆解（评审稿）**。按约定，本阶段不写实现代码。

## 一句话结论

技术上可行，主要工作量不在“编译 librime”（社区已有 xmake harmony 包与 OpenHarmony SIG 移植先例），而在**鸿蒙输入法框架的交互边界**（候选窗不能透明、编码需预上屏、物理键盘事件归属）和**工程化**（双 ABI 交叉编译、签名与 `data-group-id` 数据共享、首次部署耗时、性能）。

## 文档

| 文档 | 内容 |
| --- | --- |
| [docs/需求分析.md](docs/需求分析.md) | 背景、平台约束、场景、范围、FR/NFR、架构决策 D1–D8、风险登记、验收标准、开放问题 |
| [docs/任务拆解.md](docs/任务拆解.md) | M0–M5 里程碑、逐任务 WBS（产出/依赖/估时/验证）、环境清单、测试计划、排期与 DoD |
| [docs/superpowers/specs/2026-12-04-harmonyos-pc-rime-ime-design.md](docs/superpowers/specs/2026-12-04-harmonyos-pc-rime-ime-design.md) | 设计说明与 ADR 记录 |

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
| MVP（M0–M2，能打字） | 41.5 | 约 5–6 周 |
| V1.0（M0–M5，可发布） | 72 | 约 12 周（含缓冲） |

## 下一步

1. 确认 [需求分析 §14](docs/需求分析.md#14-开放问题需产品技术负责人确认) 的 Q1–Q7（交付目标、首版范围、软键盘、lua 插件、设备基线、人力、开源）。
2. 确认后进入 M0：先做 T0.2（IME 骨架）与 T0.4（librime 交叉编译）两个 PoC，用真机数据验证 R1/R2/R3/R5。
3. 若 M0 出现 No-Go，按决策表落的兜底方案（固定候选条 / 编码条降级 / CMake 通道）调整后再进入实现。

## 参考

- [rime/librime](https://github.com/rime/librime) · [librime xmake 包（含 harmony）](https://packages.xmake.io/packages/librime/)
- [OpenHarmony SIG 移植版 + OHOS 交叉编译脚本](https://gitcode.com/ohos_port/applications_inputmethod)
- [实现一个输入法应用（OpenHarmony 文档）](https://gitee.com/openharmony/docs/blob/master/zh-cn/application-dev/inputmethod/inputmethod-application-guide.md) · [KikaInput 样例](https://gitcode.com/openharmony/applications_app_samples/tree/master/code/Solutions/InputMethod/KikaInput)
- 既有鸿蒙 Rime 移植：[曦码鸿蒙版（ximeharmony）](https://ime.ximei.me/harmony/install) · [水杉输入法 msime](https://github.com/metasequoiaime/msime) · [简学输入法（鸿蒙 PC）](https://gitcode.com/Harmony_DEV/jianxue-ime)