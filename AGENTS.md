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
- 含中文的 `.ps1` 必须存成 **UTF-8 带 BOM**：`powershell.exe`（5.1）按 ANSI 读脚本，无 BOM 会把中文注释解成乱码、连行、最后炸语法（2026-12-14 踩过：测试脚本中文注释吞掉了下一行 `const`）。
- 日志只在设备端过滤后再回传：`hilog -x | Select-String '<关键字>' | Select-Object -Last 10`。

## 四条硬规则

1. **两次规则**：同一个问题真机连续 2 轮不过，停止盲试，回到代码/日志重新推理；第 3 轮必须先给出新的可证伪假设。
2. **取证瘦身**：任何回传的日志/dump 不超过 10 行，只留能判定结论的那几行；禁止整段 `dumpLayout`、整段 hilog。
3. **视觉问题直接问用户**：Web 正文、渲染效果这类无障碍树读不到的，一次性描述清楚请用户确认，不要用截图+推断反复替代。
4. **文档批处理**：一个批次（或一天）只提交一轮文档；commit、HAP 大小、SHA256 只写在 `dist/SHA256.txt` 与 `docs/当前状态.md` 一处，其余文档引用不抄写。

## 代理分工

- `engine-data`：引擎/数据/部署/NAPI/配置文件。
- `ui`：候选窗、状态栏、软键盘、设置页。
- `device`：一次性真机验证（用完即弃的任务型代理）。
- `scribe`：只写 docs，不碰代码。
- `editor` / `config`：文案/文档校对、rime 配置与模糊音。
- 主代理负责：定位、改码、跑测试、提交、整合；不要让子代理互相等。

## 提交

```powershell
git -c user.name=hmRime -c user.email=hmrime@local commit -m "<type>(<scope>): <subject>"
```

- 只提交源码与 docs，`dist/` 保持未跟踪（交付物另外打包）。
- 提交前必须：`build-serialized.ps1` 成功 + `scripts\test-candidate-paging.ps1` 全 PASS。
- 中文文档用中文提交信息（`docs:` 前缀），代码用英文 subject。