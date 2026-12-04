# hmRime —— 鸿蒙 PC 版 Rime 输入法移植

把 [rime/librime](https://github.com/rime/librime)（C++17 输入法引擎，BSD-3-Clause）移植到 **HarmonyOS PC（设备形态 `2in1`）**，做成一个可安装、可启用的第三方输入法。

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

1. **装工具链**（M0 Task 0，需人工）：DevEco Studio + HarmonyOS SDK（API 20+，含 NDK/Full SDK）+ 连接 2in1 真机 + 调试签名。本机当前没有 hdc/DevEco/ohpm/xmake。
2. 按 [M0 实施计划](docs/superpowers/plans/2026-12-04-m0-poc.md) 执行 Task 1–9：先跑 PoC-A（纯 ArkTS 骨架 → 键事件 → 候选窗 → 预上屏矩阵），再跑 PoC-B（librime 交叉编译 → NAPI → 端到端）。
3. 产出 `docs/Go-NoGo-报告.md`，据实测回写需求文档并决定是否进入 M1。

## 许可

本项目代码以 **BSD-3-Clause** 开源（见 [LICENSE](LICENSE)），与 librime 一致；第三方依赖与输入方案许可见需求分析 §12 §15。

## 参考

- [rime/librime](https://github.com/rime/librime) · [librime xmake 包（含 harmony）](https://packages.xmake.io/packages/librime/)
- [OpenHarmony SIG 移植版 + OHOS 交叉编译脚本](https://gitcode.com/ohos_port/applications_inputmethod)
- [实现一个输入法应用（OpenHarmony 文档）](https://gitee.com/openharmony/docs/blob/master/zh-cn/application-dev/inputmethod/inputmethod-application-guide.md) · [KikaInput 样例](https://gitcode.com/openharmony/applications_app_samples/tree/master/code/Solutions/InputMethod/KikaInput)
- 既有鸿蒙 Rime 移植：[曦码鸿蒙版（ximeharmony）](https://ime.ximei.me/harmony/install) · [水杉输入法 msime](https://github.com/metasequoiaime/msime) · [简学输入法（鸿蒙 PC）](https://gitcode.com/Harmony_DEV/jianxue-ime)