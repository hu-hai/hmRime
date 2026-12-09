# lua 插件（librime-lua）接入

> 结论：**引擎侧支持是真的**。lua_translator / lua_filter 都能注册，问题只剩「脚本从哪儿来、怎么写进方案」。

## 1. 引擎是否带 lua —— 实测结论

之前两次判断都不对，先纠正：

| 判断 | 依据 | 结论 |
| --- | --- | --- |
| 一开始以为没编进去 | 只看到 `hdc file send` 失败、日志空 | 错 |
| 后来以为注册失败 | 探针打在 `EntryAbility.onCreate`，那时 `RimeSetup` 还没跑 | 错 |
| **实测** | `probeLua()` 里 `setup()` + `LoadModules(kDefaultModules)` 后查 registry | **translator=1 filter=1** |

`probeLua()`（`entry/src/main/cpp/napi_init.cpp`）只做模块注册，不起会话、不部署，毫秒级返回：

```
lua-probe.txt 内容：translator=1 filter=1 engine=0
```

同时 `libhmrime.so` 里能扫到 `lua_filter` / `LuaTranslator` / `rime_require_module_lua`，`librime.a` 的 `RIME_EXTRA_MODULES=(lua)` 也确认合并进来了。

**注意**：`setup()` 只做日志/路径准备，模块注册发生在 `LoadModules()`（`RimeInitialize` 内部也调它），所以探针必须显式调 `rime::LoadModules(rime::kDefaultModules)`。

## 2. 脚本目录

librime-lua 在 **`<shared_data_dir>/lua/`** 下找 `*.lua`（我们 = `<filesDir>/rime-shared/lua/`）。

- 随包脚本：`rawfile/rime/lua/*.lua` → `prepareRimeData` 按 `MANIFEST.json` 铺到 `rime-shared/lua/`。
- 用户脚本：`<filesDir>/custom/lua/*.lua` → `prepareCustomData` 覆盖到同一个目录（已有实现）。
- 方案包导入：`SchemeImport` 的 zip 里带 `lua/` 也会落进 `rime-shared/lua/`。

## 3. 方案里怎么挂

```yaml
engine:
  translators:
    - ...
    - lua_translator@date    # 对应 lua/date.lua
    - lua_translator@time    # 对应 lua/time.lua
  filters:
    - lua_filter@<name>      # 对应 lua/<name>.lua 里的 filter
```

`@` 后面是**文件名（不含 .lua）**。脚本约定：

- translator：`return function(input, seg, env) ... yield(Candidate(type, start, _end, text, comment)) end`
- filter：`return function(input, env) ... end`

## 4. 现状

已随包两个示例（`plugins/lua/sample/lua/date.lua`、`time.lua`）：

| 输入 | 期望候选 |
| --- | --- |
| `date` | 2026年12月9日 |
| `time` | 14:43:00 |

两个方案（`double_pinyin` / `double_pinyin_fuzhu`）的 `engine/translators` 都加了这两行。
`tools/update-rime-data.ps1` 会把 `rawfile/rime/lua/*.lua` 一并写进 `MANIFEST.json`（所以数据指纹会变，触发一次重部署）。

## 5. 待办

- [ ] 真机验证 `date` / `time` 出候选（需要一次完整部署）
- [ ] 若用户导入的 lua 脚本报错，部署会在 `build` 阶段中断 —— 需要在 `checkSchemaList` / 部署错误提示里把 lua 语法错误也显示出来
- [ ] `librime.lua`（lua 的 rime API 库，`lua_filter@*xxx` 里 `rime_api` 用）目前没随包；示例脚本不依赖它，用到时再补