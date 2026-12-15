# 子代理协作约定（ownership / 锁 / 交接口径）

> 目的：并行推进时不互相踩。开工前先读本文件，确认自己只能改哪些路径。

## 1. 目录所有权（写权限）

| 代理 | 可写路径 | 不可写 |
| --- | --- | --- |
| **engine-data** | `entry/src/main/cpp/**`、`entry/src/main/ets/common/**`（`RimeEngine`/`EngineData`/`Settings`/`Phrases`/`SchemeImport`/`Skin`/`RimeConfigWriter`/`CandidateArrangement`）、`entry/src/main/ets/inputmethod/InputMethodExtAbility.ets`（引擎接线部分）、`entry/src/main/resources/rawfile/**`、`tools/**`、`third_party/**` | `pages/**`、`components/**`、`docs/**`（除自己的报告） |
| **ui** | `entry/src/main/ets/pages/**`、`entry/src/main/ets/components/**`、`entry/src/main/ets/inputmethod/pages/**`、`entry/src/main/resources/base/profile/pages.json` | `cpp/**`、`common/**`、`inputmethod/InputMethodExtAbility.ets`、`rawfile/**` |
| **device** | 不写源码；只写 `docs/device-queue.md`、`.tmp/**` | 全部源码 |
| **reviewer（临时 fork）** | 只读 | 全部 |

交叉需求走“请求”而不是改别人文件：需要对方改，就在自己的报告里写清「文件:行 + 期望行为」，由 lead 派给 owner。**lead 不写业务代码**（只保留 git 提交、`scripts/` 断言、当天回滚的一次性诊断），任何业务改动必须派给上面的 owner。

## 2. 全局单点（只有 owner 能改）

- `entry/src/main/resources/rawfile/rime/MANIFEST.json` 的 `dataVersion`
- `entry/src/main/ets/common/EngineData.ets` 的 `DATA_VERSION`

**规则：两者必须同时推进，只有 engine-data 能改。** ui 若要“改完要重新部署”，向 engine-data 提需求。

## 3. 构建锁（同一时刻只跑一个构建）

`entry/build` 是共享目录，并发构建会互相覆盖产物。所有构建统一走：

```powershell
powershell -ExecutionPolicy Bypass -File scripts\build-serialized.ps1
```

它用 `.tmp/build.lock` 做互斥（拿不到锁就等，最多等 15 分钟），内部再调 `scripts\build-hap.ps1`。
**不要直接调 `build-hap.ps1`**，除非你确认没有别人在构建。

## 4. 设备队列（device 独占）

- 只有 `device` 代理可以执行 `hdc`。
- **设备是用户的工作机：任何 hdc 动作（装包/卸载/force-stop/点击/抓日志/截图）必须由 lead 先向用户申请一个明确的「真机窗口」，用户同意后才执行**；未经用户同意，device 只能保持空闲，不得做任何设备动作（包括"顺手看一眼日志"）。
- 申请时说清三件事：**要做什么、占用多久（真机秒数/分钟数）、会打断什么**（例如"会卸载重装并抢焦点约 3 分钟"）；禁止用含糊的"一分钟"。
- 一次窗口内把同批验证做齐（装包 + 部署 + 点验 + 采样），不要为每件小事反复申请。
- 完成后立刻 `aa force-stop`、收起面板、把设备还给用户，并在回报里注明"设备已交还"。
- 需要装包/抓日志/操作设备，写到 `docs/device-queue.md` 的「待办」区，格式：

```
- [ ] 请求方: engine-data | 要什么: 装新包并确认 lua 导入生效 | 产物: entry/build/.../entry-default-signed.hap | 期望日志: HmRime/Ext 里出现 lua import
```

- `device` 按顺序执行，把结论写回「结果」区，并附日志片段（`Get-Content -Encoding UTF8`）。

## 5. 设备事实（当前）

- 目标：`172.28.117.52:37579`
- hdc：`D:\Program Files\Huawei\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe`
- 包名：`org.hmrime.ime`；扩展进程：`org.hmrime.ime:inputMethod`
- 启用：`hdc -t <dev> shell ime -e org.hmrime.ime -f`
- 安装：`hdc -t <dev> install -r <hap>`
- 设备侧抓日志：`hdc shell 'nohup sh -c "hilog | grep HmRime > /data/local/tmp/hm.log" &'`，取回用 `hdc file recv`，用完 `pkill -f "grep HmRime"`。
- 读日志必须 `Get-Content -Encoding UTF8`（默认 GBK 会乱码）。
- 扩展与 App 的 `context.filesDir` **不是同一份**（实测：扩展 `/data/storage/el2/base/haps/entry/files`，App `/data/storage/el2/base/files`）。
  2026-12-10 起 rime 数据统一以 `RimeConfigWriter.rimeFilesRoot(context)`（= 应用级 `filesDir`）为根，
  所有模块不得再用各自的 `context.filesDir` 拼 `rime-user` / `rime-shared`；首次调用会一次性把扩展那份迁进共享根。
  hdc 只能从 `/data/app/el2/100/base/org.hmrime.ime/...` 读。

## 6. 交接口径（每人回报格式）

```
结论: <一句话>
改动: <文件:行 列表，或「无」>
验证: <跑了什么命令、看到什么>
风险/待办: <交给谁>
```

不要贴长篇日志，只贴关键行（≤10 行）。