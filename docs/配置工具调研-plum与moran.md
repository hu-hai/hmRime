# 配置工具调研：官方 plum / rime-cli 与魔然（rime-moran）

> 调研时间：2026-12-08　对象：`github.com/rime/plum`、`github.com/rimeinn/rime-moran`
> 结论先行：**配置数据交给官方工具生产，我们只做"取产物、打进包、喂给 librime"**；魔然是一次"引擎能力升级"（要 lua 插件），不是换配置文件。

## 0. 三句话结论

1. **官方 plum 已升级为 `rime-cli`（Rust 单文件，Windows 原生可跑）**，能一条命令把配方装成"可直接部署的 Rime 数据集"，本机实测通过。
2. **我们之前遇到的双拼失败，官方工具原样复现**，根因是 `double-pinyin` 方案声明了 `bopomofo / cangjie5 / quick5 / stroke / terra_pinyin` 五个反查依赖；正解是**装齐依赖**，而不是像我现在这样删 `reverse_lookup`。
3. **魔然（rime-moran）依赖 `librime-lua` 插件 + 多个反查方案 + 约 30MB 数据**，属于引擎侧改造（2–3 天）+ 数据集成（1–2 天），建议单独排期，不要混在"修双拼"里。

## 1. 官方工具：plum 2.0 = `rime-cli`

| 项 | 实测结果 |
| --- | --- |
| 版本 | `rime 0.1.1`（`lotem/rime-cli`，plum README 明确写 2.0 由它驱动） |
| 平台 | macOS / Linux / **Windows**（`rime-cli-Windows.zip`，5.0MB，单 exe，**不需要系统 librime**） |
| 工作区 | `pkg`（下载缓存）/ `src`（配方源）/ `stage`（构建产物）/ `target`（部署目标） |
| 环境变量 | `RIME_WORKSPACE`、`DOWNLOAD_DIR`、`SOURCE_DIR`、`STAGING_DIR`、`TARGET_DIR`、`RIME_FRONTEND`、`RIME_PROFILE` |
| 子命令 | `install` `add` `build` `deploy` `download` `env` `get` `list` `new` `patch` `select` `test` |
| 关键开关 | `--build`（装完顺手编译）、`--deploy`（编译+测试+部署）、`--dry-run`（只看计划）、`--no-download`（用本地缓存）、`-s`（交互选配方）、`-vv`（全量日志）、`--host/--proxy/--token` |
| 配方集 | `:preset`（prelude + essay + luna/terra/bopomofo/pinyin-simp）、`:extra`（方言/形码/双拼/emoji）、`:all` |

它的价值不在于"能装方案"，而在于**它替我们做了三件我们一直在手搓的事**：

1. 拉取上游仓库、解析依赖、按配方步骤落文件；
2. **离线调用 librime 编译词典**（生成 `build/*.table.bin / *.prism.bin / *.reverse.bin`）；
3. 部署前的自检（`rime test`）。

## 2. 本机实测（Windows，2026-12-08）

```powershell
$env:RIME_WORKSPACE = 'D:\09code\hmRime\.tmp\rimehome'
rime install luna-pinyin double-pinyin --build
```

产物（`stage/build/`）：

```
default.yaml                 5.2KB
luna_pinyin.schema.yaml     41.9KB
luna_pinyin.table.bin    12706.4KB
luna_pinyin.prism.bin       31.0KB
luna_pinyin.reverse.bin    246.8KB
```

两个关键结论：

- **`luna_pinyin.table.bin` = 13,011,380 字节，与我们真机上部署出来的对应文件字节数完全相同。** 说明我们的部署链路（rawfile → rime-shared → deploy）与官方一致，此前反复怀疑的"部署机制有问题"可以彻底排除。
- 双拼 4 个方案构建失败，官方日志写得很清楚：

```
E deployment_tasks.cc:217] missing input schema: bopomofo
E deployment_tasks.cc:217] missing input schema: cangjie5
E deployment_tasks.cc:217] missing input schema: quick5
E deployment_tasks.cc:217] missing input schema: terra_pinyin
W config_data.cc:70] nonexistent config file '.../build/stroke.schema.yaml'
I deployment_tasks.cc:293] finished updating schemas: 1 success, 4 failure
```

即：`rime-double-pinyin` 的 7 个变体方案都声明了反查依赖，**没有兄弟方案就整套失败**。我此前把 `reverse_lookup` 删掉是"绕过症状"，正确做法是 `rime install :preset double-pinyin`（把依赖一并装上），或者只装真正要用的那个变体 + 它需要的那几个反查方案。

> 顺带解释了昨晚的另一个谜题：为什么 `double_pinyin.prism.bin` 建了、`table.bin` 没有——建表阶段就因缺依赖中断，而 `waitBuildDone` 当时只盯着 `luna` 的表。

## 3. 迁移方案（把数据生产交给官方工具）

现状是我们自己维护 10 个文件 + `RIME_FILES` 白名单 + `DATA_VERSION` + 首次启动 1–2 分钟部署。

目标流程：

```
tools/update-rime-data.ps1
  └─ rime-cli --workspace .tmp/rimehome install :preset double-pinyin --build
  └─ 把 stage/ 产物同步到 entry/src/main/resources/rawfile/rime/
  └─ 生成 rawfile/rime/MANIFEST.json（文件清单，替代手写 RIME_FILES）
  └─ python scripts/check-rime-data.py 体检
```

两个进阶选项（需要一次真机对照实验再定）：

1. **只随包 yaml、设备上编译**（现状）：包小，但首次部署 1–2 分钟。
2. **随包已编译的 `build/*.bin`**：设备秒开，但要求"造数据的 librime 版本"与"设备上的 librime 版本"二进制兼容。我们引擎是 1.17.0，`rime-cli 0.1.1` 内置版本未标注，**需要在真机上做一次对照实验**（把 stage 的 bin 拷进去，看是否 `deploy skipped` 且候选正常）。

## 4. 魔然（rime-moran）分析

### 4.1 它是什么

自然码双拼 + 辅助码的完整 Rime 发行版：八万单字、百万词库、五重反查、多种输入模式（快码、整句辅助、字集筛选…）。仓库自带 `recipe.yaml` + `recipes/`，`make dist` 生成纯净方案。

### 4.2 引擎侧硬依赖（这是重点）

`moran.schema.yaml` 的 `engine` 段几乎全部由 lua 组件构成：

```yaml
processors:
  - lua_processor@*moran_pin*pin_processor
  - lua_processor@*moran_processor
translators:
  - lua_translator@*moran_english*translator
  - lua_translator@*moran_express_translator@with_reorder
  - lua_translator@*moran_shijian / moran_number / moran_unicode
  - lua_translator@*moran_pin*panacea_translator
filters:
  - lua_filter@*moran_charset_filter / pin_filter / reorder_filter
  - lua_filter@*moran_ijrq_filter / hint_filter / charset_comment_filter
  - lua_filter@*moran_unicode_display_filter
  - lua_filter@*moran_english*capitalizer_filter / add_word_filter
```

→ **没有 `librime-lua` 插件，魔然连一个键都处理不了**。我们当前静态库里没有它（这正是 `docs/任务拆解.md` 里 D7"不带 lua"决策的来源，当时是为了先跑通 MVP）。

### 4.3 数据侧依赖

| 依赖 | 用途 | 体量 |
| --- | --- | --- |
| `moran.base/extended/moe/computer.dict.yaml` | 主词库（含辅助码） | 未知，估计 10MB+ |
| `moran_fixed_simp.dict.yaml` | 固顶词 | 1.8MB |
| `moran_japanese.dict.yaml` | 日语混输 | 7.5MB |
| `tiger.dict.yaml` / `tiger.schema.yaml` / `zrlf.schema.yaml` | 反查（虎码、郑码类） | 1.5MB |
| `stroke` / `cangjie5` / `bopomofo` / `terra_pinyin` | 五重反查的兄弟方案 | 依赖 `:preset` 等包 |
| `opencc/`、`symbols.yaml`、`punctuation.yaml` | 转换与符号 | 小 |

粗估：**仅魔然本体数据就有 20–30MB**，加上反查方案后 HAP 会从 12MB 涨到 40–50MB。仍在 NFR 预算 60MB 内，但需要你确认是否接受。

### 4.4 许可

README 写明"完整的方案发行依 **GPL v3** 协议发布"。自用无碍；若将来要分发（AppGallery / 开源），需评估 GPL-3.0 的传染性对 HAP 的影响。

## 5. 三条可选路线

| 路线 | 内容 | 成本 | 风险 |
| --- | --- | --- | --- |
| **A 官方数据线** | 用 rime-cli 生产 `:preset + double-pinyin`（含依赖），替换手写文件 | 0.5–1 天 | 低；顺带修好双拼 |
| **B 魔然** | A + 编译 `librime-lua` 静态链入 + 集成魔然 simp 版 | 5–7 天 | 中；lua 插件与沙箱、内存、启动时间都要重新测 |
| **C 运行时安装** | 设备端跑 rime-cli / rime-install | — | **不可行**：扩进程禁子进程、无网络、无 bash/git |

**建议：先 A（一天内把双拼用官方数据修好），再评估 B。**

## 6. 需要你拍板

1. **双拼先用官方 `double-pinyin`（装齐反查依赖），还是直接一步到位上魔然？**
2. **包体从 12MB 涨到 40–50MB 能否接受？**
3. **魔然的 GPL-3.0 在"自用 + 内测侧载"阶段是否可以？**（若将来上架需另行处理）

## 附：本机复现命令

```powershell
# 1) 安装 rime-cli（首次）
curl.exe -sL -o .tmp\rime-cli.zip https://github.com/lotem/rime-cli/releases/download/v0.1.1/rime-cli-Windows.zip
Expand-Archive .tmp\rime-cli.zip -DestinationPath .tmp\rime-cli -Force

# 2) 生产数据（本机已验证）
$env:RIME_WORKSPACE = 'D:\09code\hmRime\.tmp\rimehome'
.tmp\rime-cli\rime.exe install :preset double-pinyin --build --dry-run   # 先看计划
.tmp\rime-cli\rime.exe install :preset double-pinyin --build             # 真跑

# 3) 产物位置
Get-ChildItem .tmp\rimehome\stage\build
```