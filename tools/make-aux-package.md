# 为什么不再提供「辅码方案导入包」

2026-12-15 决定：**不再产出 `hmRime-aux-fuzhu.zip`**（`double_pinyin_fuzhu` 双拼辅码方案的手工导入包）。
原任务要求把它做成「用户从设置页导入」的 zip；核查导入链路后确认这样做与本项目当前设计自相矛盾，故关闭。

## 一、懒编译已经覆盖了它的用途

- `93eafc1`（`fix(engine): reconcile stale schema list and skip lazy-pending in deploy guard`）起，
  `double_pinyin_fuzhu` 从默认 `schema_list` 摘除（`entry/src/main/resources/rawfile/rime/default.yaml:16-20`）。
- 用户在设置页第一次选中该方案时，`RimeEngine` 会**懒登记 + 现场部署**（`ensureSchemaListed` → `scheduleLazySchemaDeploy`），
  首次编译约 15 秒，之后就是普通方案。用户不需要任何导入动作。
- 因此「安装 → 导入 zip → 再选中」比「直接选中」多一步，且没有任何额外收益。

## 二、方案文件必须继续随包，不能删

懒编译的前提是 shared 目录里有方案源码（`isLazyPending` 的判据之一就是「shared 有源、用户目录无源、未登记」），
所以下面两个文件是**运行时依赖**，不是可分发资产：

| 文件 | 大小 |
| --- | --- |
| `entry/src/main/resources/rawfile/rime/double_pinyin_fuzhu.schema.yaml` | 4,268 B |
| `entry/src/main/resources/rawfile/rime/double_pinyin_fuzhu.dict.yaml` | 338,517 B |

合计 342,785 B。把它们从包里拿掉（B 方案）会让 fuzhu 变成「不导入就没有」，还要同步推进
`MANIFEST.json` 的 `dataVersion` 与 `EngineData.ets` 的 `DATA_VERSION`，属于包体语义变更，本次不做。

## 三、本 App 的导入器会拒收同 id 方案

`entry/src/main/ets/common/SchemeImport.ets:997-1001`：解压时 `*.schema.yaml` 只要随包目录已有同名文件，
就**跳过不覆盖**并记入 `conflicts`；调用方据此返回 `ok=false`，界面提示「N 个方案与内置同名（…），已跳过不覆盖」
（同文件 `:1627`）。也就是说这个 zip 导入后什么都不会发生——被我们自己的代码拒收。

## 四、核对用证据行

```text
rawfile/rime/double_pinyin_fuzhu.schema.yaml  4268 B
rawfile/rime/double_pinyin_fuzhu.dict.yaml   338517 B
```
- 登记清单单点：`entry/src/main/ets/common/RimeConfigWriter.ets:52`
  `export const BUILTIN_SCHEMA_IDS: string[] = ['luna_pinyin', 'double_pinyin'];`（fuzhu 不在其中 = 不默认登记）
- 同名校验：`entry/src/main/ets/common/SchemeImport.ets:997-1001`（跳过并记 `conflicts`）、`:1627`（提示文案）

## 五、将来若确实要分发给桌面 rime

Weasel / 小狼毫等「本身不带该方案」的客户端可以把上面两个 yaml（zip 根目录平铺，`opencc/` 目录可选）
作为独立资产分发，README 需写明「仅用于不含该方案的输入法；hmRime 本体内直接选中即可」。
那属于另一项分发需求，需单独提单，不要混进本仓库的导入流程。