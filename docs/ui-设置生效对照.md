# 设置页开关生效对照（只读审计）

审计对象：`entry/src/main/ets/pages/Settings.ets`（678 行）里每一个会写设置的开关。
审计方式：只读代码，不跑构建、不用 hdc。行号以本次审计的工作区为准。

**一句话结论**：字号/方案/明暗/排布/短语/用户词 六项是通的；**学习开关确认没生效**（只在初始化时设 option）；
**候选数**自 2026-12-11 起改为「引擎页 = 显示页」（每页候选数即 `menu/page_size`，翻页走引擎 `page_next/page_prev`），1–9 全生效，**改候选数会重新部署一次（1–3 秒，期间面板按新值截断显示）**；**皮肤在面板侧单向断链**（面板切了会被设置文件弹回）。

---

## 一、总表

| # | 设置项 | 写入哪里（settings 字段 / 引擎 option / 面板 key） | 谁消费 | 是否闭环 |
|---|--------|--------------------------------------------------|--------|----------|
| 1 | 候选数 1–9 | `hmrime/candidate_limit`（clamp 1–9、默认 5，`Settings.ets`），同时写 `menu/page_size`（同值，供 librime 编译）；面板 key `KEY_LIMIT='rimeLimit'` | `RimeEngine.setCandidateLimit` → `view()` 按本页候选推面板；`pageNext/pagePrev` 直接调引擎 NAPI `page_next/page_prev`（`RimeEngine.ets`），`selectFromDigit` 用引擎页内序号 + 本页条数校验；`Panel.visibleCandidates` 按 `rimeLimit` 兜底截断 | **闭环（2026-12-11 改）**。引擎页 = 显示页（`menu/page_size` 跟随 `candidate_limit`，上限常量 `MAX_PAGE_SIZE=9`），**改候选数会触发一次重新部署**：部署期 `syncDeployTimeSettings` 发现编译产物里的 `page_size` 与设置不一致就重写 `default.custom.yaml` 并重铺；这 1–3 秒内面板按新值截断、翻页等部署完成后才可用（旧引擎页的 `hasMore` 会误判，代码里用 `isLastPage` 兜住）。 |
| 2 | 字号 12–24 | `style/hmrime_font_point`（`Settings.ets:323`）；key `KEY_FONT='rimeFont'` | `RimeEngine.pushPanelKeys`（`RimeEngine.ets:1369`）→ `Panel.ets:136/147`；渲染 `Panel.ets:844/881`，行高 `Panel.ets:370`，宽度测量 `Panel.ets:308-313` | **闭环**（证据最完整）。注：`Skin.SkinColors.fontPoint`（`Skin.ets:140-154`）有值但面板字号不读它，字号只走 settings。 |
| 3 | 方案 | `hmrime/schema` | `RimeEngine.applyLiveSettings`（`RimeEngine.ets:1317-1366`，先查方案文件存在，切换失败回退 `luna_pinyin` 并回写 settings）；冷启动 `applySavedModes`（`RimeEngine.ets:1258`） | **闭环**。 |
| 4 | 明暗 auto/浅/深 | `style/hmrime_dark_mode`；key `KEY_DARK='rimeDark'` | `Panel.applyDarkMode`（`Panel.ets:174-184`）；`auto` 走 `refreshDark`（`Panel.ets:187-205`），每 8 个 tick 读一次系统 `colorMode`（`Panel.ets:120`） | **闭环**。`auto` 对系统主题切换最多一个 8-tick 周期延迟。 |
| 5 | 排布 横/竖 | `style/hmrime_layout`；key `KEY_LAYOUT='rimeLayout'` | `Panel.ets:340`（宽度）、`370`（高度）、`815`（flexDirection） | **闭环**。 |
| 6 | 注释显示 | `hmrime/comment` → `showComment`；key `KEY_SHOW_COMMENT='rimeShowComment'` | 只有 `RimeEngine.publish`（`RimeEngine.ets:1583-1614`）会发这个 key；`pushPanelKeys`（`1369-1375`）**不发**。`Panel.ets:157` 落 `showComment`，渲染 `848/882` | **有证据但半断链**：`applyLiveSettings` 末尾会调 `publish()`，所以从设置页改会立刻到；但走任何不经 `publish` 的路径（面板内切换/初始化重推）时，要等下一次按键才更新。低风险。 |
| 7 | 学习开关 | `hmrime/learn`；引擎 option `user_dict` | **仅** `applySavedModes`（`RimeEngine.ets:1265-1266`，`doInit` 里调用一次）。`applyLiveSettings`（`1317-1366`）全篇没有 `user_dict` | **确认没生效**：当次运行内切开关对引擎无影响，必须重启输入法（下一轮 `doInit`）才落到 `user_dict`。 |
| 8 | 皮肤 | 设置页格子写 `style/color_scheme`（`Settings.ets:545-549`）；key `KEY_SKIN='rimeSkin'`；面板自己另写 `skin.txt`（`Skin.ets:156-184`） | `pushPanelKeys`（`RimeEngine.ets:1371-1373`）→ `Panel.ets:118-126`（仅当非空且与当前不同才采用） | **设置页→面板闭环；面板→设置页断链**。`Panel.cycleSkin`（`Panel.ets:442-451`）只 `saveSkinId`，不写 settings；下一次任何 `pushPanelKeys` 都会用 settings 里的旧 skin 覆盖回面板 → 面板里切皮肤会被弹回。面板冷启动先用 `skin.txt`（`Panel.ets:73-86`），而设置页从不写 `skin.txt`。 |
| 9 | 自定义短语入口 | `rime-user/custom_phrase.txt`（`Phrases.ets` + `EngineData.prepareUserData`=`${context.filesDir}/rime-user`，`EngineData.ets:327-328`）+ `deploySeq+1`（`Settings.ets:343-350`） | 扩展 `runMaintenance`（`InputMethodExtAbility.ets:841`）→ `runRedeploy` → 部署时读 custom_phrase | **有证据（链路完整）**，前提是设置页与扩展的 `filesDir` 是同一份，见 §三。 |
| 10 | 用户词导入/导出 | `filesDir/userdict-request.json` 请求、`userdict-result.json` 结果（`UserDict.ets:40-54`，seq=时间戳） | 扩展 1500ms 轮询 `readRequest`→执行→`writeResult`；设置页 500ms 轮询 `readResult`，最多 24 次（`Settings.ets:148-189`） | **有证据**。风险：12s 超时对大词库导出偏短；`udSessionStarter` 隐藏输入框靠抢焦点唤会话，焦点被抢走就发不出请求。 |
| 附录A | 部署 / 重置并重装 / 清空学习 | `hmrime/deploy_seq` / `reset_seq` / `clear_seq`（`Settings.ets:191-213` `maintain`） | `runMaintenance`（`InputMethodExtAbility.ets:841-870`） | **闭环**，但 `842-847`：首次调用把“当时收到的 seq”当基线，如果用户在扩展**开机后第一次**收到设置事件之前就点了部署，这次请求会被当成基线吞掉。 |

**唯一写入口**：`Settings.ets:215` `apply(next,…)` = `saveSettings(ctx,next)` + 回填全部 `@State`；`next()`（`270-285`）拼全字段，
所以任何一个开关落盘都会把其余字段按“当前内存值”一起写回——这正是“面板改了、设置页不知道”时会互相覆盖的根因。

---

## 二、跨进程链路（为什么很多项只能靠事件）

- 设置窗口和扩展是两个进程。设置页写文件后 `saveSettings` 带广播（`Settings.ets:292-294`），扩展 `subscribeSettings`
  （`InputMethodExtAbility.ets:119-140`）收到后 `applyLiveSettings` → `persistSettings`（不广播，避免自环）→ `runMaintenance` → `publish`。
- 扩展侧**已经不再轮询**设置文件了（`InputMethodExtAbility.ets:813-822`，注释明说“轮询会把设置窗口刚推送的值覆盖回旧值”）。
  于是**所有 live 生效都押在公共事件送达上**；事件丢一次，就要等下一次输入会话（`inputStart` 里重新 `loadSettings`+`reconcilePageSize`）。
- 设置页打开时走反向：`subscribeSettingsRequest` → `publishSnapshot(loadSettings)`，页面 `adoptSettings`+`reload`
  （`Settings.ets:68-86`）。`Settings.ets:458-459` 的注释（“跨进程不靠这个事件…文件才是唯一通道”）与 `405-408` 的注释口径相反，
  实际代码两者都用了——这类注释冲突建议统一。

---

## 三、沙箱与“两个 filesDir”（2026-12-10 已统一）

- **真机实测（2026-12-10）**：扩展进程的 `context.filesDir` 是 `/data/storage/el2/base/haps/entry/files`，
  `getApplicationContext().filesDir` 是 `/data/storage/el2/base/files` —— 差一层 `haps/entry`，**不是同一个物理目录**。
  `docs/agent-ownership.md` 里“扩展的 filesDir 与 app 共享”的说法按实测是错的，已改正。
- **现在全应用只有一个 rime 数据根**：`RimeConfigWriter.rimeFilesRoot(context)`（优先应用级 filesDir，拿不到退回模块级）。
  `rimeUserDir` / `rimeSharedDir` / `Skin` / `Phrases` / `UserDict` / `Backup` / `Settings` / `EngineData` / `SchemeImport`，
  以及扩展的部署戳（`.deployed`）与诊断目录全部从它派生；设置页（App 进程）与输入法（扩展进程）读写同一份
  `rime-user/default.custom.yaml`、同一份 build 与用户词库。
- **一次性迁移**（`unifySandbox`，每进程首次解析根目录时执行，标记文件 `.sandbox-unified`）：以扩展那份为准，
  `rime-shared` / `rime-user` / `custom` 整树 `rename` 进共享根；搬不动（跨设备/权限）就逐文件合并 —— 缺的补上，
  两边都有取 mtime 新的（`*.userdb` 因此整份保留较新那份）。迁完写标记，之后不再搬。
- `rime-user/.deployed` 戳现在两边同源，设置页点「重新部署」后扩展 `reloadIfRebuilt` 能正确发现 build 变化。
- 面板 key 重推这个已知坑**已修**：`RimeEngine.ets:371-375`，`doInit` 里 `ready=true` 后立刻 `pushPanelKeys(loadSettings(context))`。
  但 `pushPanelKeys` 只推 limit/font/dark/skin/layout，**不推 `KEY_SHOW_COMMENT`**，面板初始 `showComment=false` 与设置里的 `true` 会不一致，直到第一次 `publish`。

---

## 四、最该修的 3 个点

1. **学习开关没有 live 路径** —— `entry/src/main/ets/common/RimeEngine.ets:1317-1366`（`applyLiveSettings` 缺 `setOption('user_dict', s.learn)`），
   可照抄 `1265-1266` 的写法。改完设置页切学习即时生效，不必重启。（该文件属 board，请 board 动手。）
2. **皮肤面板侧单向断链** —— `entry/src/main/ets/inputmethod/pages/Panel.ets:442-451`：`cycleSkin` 只写 `skin.txt`，不写 settings；
   任意后续 `pushPanelKeys` 会用 settings 旧值把面板皮肤弹回。建议面板切皮肤时也 `saveSettings(nextSettings(...))`。（ui 可自改。）
3. ~~候选数 UI 不闭环~~ → 2026-12-11 已改：候选数改为引擎页 = 显示页（`menu/page_size` 跟随 `candidate_limit`，翻页直接走引擎 `page_next/page_prev`），`Panel.visibleCandidates` 按 `rimeLimit` 兜底截、数字键走 `selectFromDigit` 按引擎本页序号选。12-10 的「显示层截断 + 缓冲分页（引擎页恒 9）」已删除（窗口页码与引擎页码不同步，翻页后数字选字落回第一页）。

顺带（低优先）：`InputMethodExtAbility.ets:842-847` 的 seq 基线 seed 会吞掉开机后第一次维护请求。

---

## 五、待办（交 device 代理，需真机日志）

1. ~~设置页保存短语后判定扩展读哪一份 `rime-user`~~ → 2026-12-10 已统一为共享根（见 §三），此项作废；
   改为验证：设置改候选数 1/5/9 后直接切回输入框，候选条立刻按新值截断；引擎页 = 显示页，改候选数会触发一次 1–3 秒重部署，部署完成前翻页等待（`pageSynced` 返回 null），不要按「无需部署」验收。
2. 切学习开关，抓扩展日志里 `user_dict` option 的 readback，确认“当次不生效、重启生效”。
3. 改候选数：抓 `publish limit=N` 与面板实际条数；再抓部署日志 `deploy page_size compiled=N want=M`，两者相等才算部署到位。翻页应真实移动引擎页（`page_next/page_prev`），第 10 条起不再有「滑窗」概念。
4. 面板内切皮肤后观察是否被下一次按键弹回（复现 §四-2）。
5. 导出一份大词库，确认 12s（24×500ms）轮询是否超时。
---

## 修复记录（2026-12-09 16:53，提交 6289755）

| 审计项 | 结论 | 处理 |
| --- | --- | --- |
| 学习开关只 init 设 `user_dict` | 不闭环 | ✅ `applyLiveSettings` 后调 `setOption('user_dict')` |
| 候选数只改 page_size、面板不裁 | 不闭环 | ✅ 2026-12-11 改为引擎页 = 显示页（`menu/page_size` 跟随 `candidate_limit`，翻页走引擎 `page_next/page_prev`，不再做窗口缓冲）；改候选数会重新部署一次 |
| 皮肤面板侧单向断链 | 不闭环 | ✅ `cycleSkin` 同时 `saveSettings` |
| 首次切输入法首帧高度错误 | 额外发现 | ✅ 统一 `panelVpHeight`，`aboutToAppear` 先读设置种值 |

用户真机复测（16:53）：首帧高度正常、候选数按设置显示（5 条），确认通过。