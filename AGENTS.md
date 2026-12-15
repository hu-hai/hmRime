# AGENTS.md — hmRime 协作与工作约束

鸿蒙（OpenHarmony/HarmonyOS PC）输入法：ArkTS 壳 + librime 引擎（NAPI）。HAP 包名 `org.hmrime.ime`。
状态看 `docs/当前状态.md`，待办看 `docs/待办清单.md`，兼容性证据看 `docs/兼容性矩阵.md`。**这三份之外的文档只作为专题资料，不要往里同步 hash/大小等易变数字。**

## 构建与设备

```powershell
# 构建（互斥锁，双方/多代理并行时必须用 serialized）
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-serialized.ps1 -Task assembleHap -Mode release
# 产物：entry\build\default\outputs\default\entry-default-signed.hap

# 设备（无线调试，地址会变，先 tconn）
& "$env:HDC" tconn 172.28.117.52:37579
& "$env:HDC" -t 172.28.117.52:37579 file send entry\build\default\outputs\default\entry-default-signed.hap /data/local/tmp/a.hap
& "$env:HDC" -t 172.28.117.52:37579 shell "bm uninstall -n org.hmrime.ime; bm install -p /data/local/tmp/a.hap; ime -s org.hmrime.ime"
```

- `scripts\device-smoke.ps1 -Case <名称>`：装包 → 设 IME → 启动载体 → 按序列注入按键 → 过滤日志 → 输出 PASS/FAIL 表。用例在 `scripts\device-smoke.cases.json`，新增载体只改 JSON。
- 输入注入统一走 `uitest uiInput`（`click x y` / `keyEvent <MMI 码>`），不要用 `uinput`。
- **别用 `bm uninstall` 抓日志**：它连 App 数据目录一起删（设置、用户词、导入方案全丢），2026-12-14 因此清过一次用户数据。要重装用 `bm install -p`（覆盖）或 `bm install -r`。
- 含中文的 `.ps1` 必须存成 **UTF-8 带 BOM**，且**行首 `#` 不能丢**：`powershell.exe`（5.1）按 ANSI 读脚本，无 BOM 会把中文注释解成乱码、连行、最后炸语法（2026-12-14 踩过：测试脚本中文注释吞掉了下一行 `const`；2026-12-15 又踩两次：加/修 BOM 时把首行 `# ` 吃掉，PS 把第一行当命令 → ParserError）。写完必须自检字节头 `EF BB BF 23 20`，并**先跑 `device-smoke.ps1 -List` 或 `-WhatIf` 类干跑、确认退出码 0，才允许上设备**；禁止「改一版脚本 → 立刻上设备 → 失败 → 再改」的循环。
- 日志只在设备端过滤后再回传：`hilog -x | Select-String '<关键字>' | Select-Object -Last 10`。

## 四条硬规则

1. **两次规则**：同一个问题真机连续 2 轮不过，停止盲试，回到代码/日志重新推理；第 3 轮必须先给出新的可证伪假设。
2. **取证瘦身**：任何回传的日志/dump 不超过 10 行，只留能判定结论的那几行；禁止整段 `dumpLayout`、整段 hilog。
3. **视觉问题直接问用户**：Web 正文、渲染效果这类无障碍树读不到的，一次性描述清楚请用户确认，不要用截图+推断反复替代。
4. **文档批处理**：一个批次（或一天）只提交一轮文档；commit、HAP 大小、SHA256 只写在 `dist/SHA256.txt` 与 `docs/当前状态.md` 一处，其余文档引用不抄写。

## 代理分工（按文件域，谁的文件谁改）

| 代理 | 可写域 | 做什么 |
| --- | --- | --- |
| `lead`（主代理） | 规则文档、一次性诊断代码（当天回滚） | **不写业务代码、不写脚本**：定位、拆任务、派发、审 diff、构建、跑测试、提交、整合、回用户 |
| `engine-data` | `entry/src/main/ets/common/**`、`entry/src/main/ets/inputmethod/**`、`entry/src/main/cpp/**`、`entry/src/main/resources/rawfile/**`、`tools/**` | `Skin.ets` 读写解析、`EngineData` 部署、`RimeConfigWriter`、NAPI、rime 配置、版本号 |
| `ui` | `entry/src/main/ets/pages/**`、`entry/src/main/ets/components/**` | 设置页、皮肤页、候选窗、状态栏、软键盘视图 |
| `device` | 只跑 `hdc`、只写 `.tmp/` | 装机、注入、日志取证（一次性，用完即弃） |
| `qa` | `scripts/**` | 测试脚本、smoke 用例与坐标、复现脚本、断言维护 |
| `scribe` | `docs/**`（代码零写权） | 文档批处理 |
| `editor` / `config` | 文案 / rime 配置与模糊音 | 按需 |

四条硬约束：

1. **一个任务只落一个代理**：跨域改动必须先拆成两单（例：皮肤保存不生效 → `ui` 表单回填 + `engine-data` 写盘），禁止主代理「顺手改一下」。
2. **主代理保留的写操作只有**：`git commit`、一次性诊断代码（当天回滚）。业务代码与测试脚本都永不直接改（脚本找 `qa`，代码找对应域代理）。
3. **代理交付必须带证据**：改了哪些文件 + 自己跑过的构建/测试输出行；主代理审完 diff 才允许提交。
4. **耗时熔断**：同一件事连续两轮不过，或单步超过约 20 分钟没有可验证的新进展，**立即停手**：写清当前可证伪的假设、换路线或换代理，不许「再试一版」硬耗（2026-12-15 一次 smoke 脚本返工耗掉约 20 分钟 + 4 次设备复跑，就是没及时熔断）。

## 提交

```powershell
git -c user.name=hmRime -c user.email=hmrime@local commit -m "<type>(<scope>): <subject>"
```

- 只提交源码与 docs，`dist/` 保持未跟踪（交付物另外打包）。
- 提交前必须：`build-serialized.ps1` 成功 + `scripts\test-candidate-paging.ps1` 全 PASS。
- 中文文档用中文提交信息（`docs:` 前缀），代码用英文 subject。