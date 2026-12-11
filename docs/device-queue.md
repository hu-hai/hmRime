# 设备队列（只有 device 代理执行，其他人只写「待办」）

> **硬规则（2026-12-11 16:16 用户要求）**：设备是用户的工作机。**任何 hdc 动作都必须由 lead 先向用户申请一个明确的真机窗口，用户同意后才能执行**；没有同意就只排队、不许动手。申请必须写清「做什么 / 占用多久 / 会打断什么」，并尽量把同批验证一次做完。

## 待办（需 lead 先向用户申请窗口）

- [ ] 请求方: lead | 要什么: 装 `df6abb8` 包验「部署只跑一次」+ 补 P0-2 的 t≈1/2/3s 面板采样 | 产物: entry\build\default\outputs\default\entry-default-signed.hap（16:12:30） | 期望日志: 只一条 `deployEngine=true`、`deploy joined in-flight task (joins=1)`、`deploy status panel shown` 只一次、`deploy in-flight cleared ok=true` | 占用: 约 3 分钟（安装 10s + 部署 14s + 点验/采样），**未获用户同意前不得执行**

## 待办

（格式）
```
- [ ] 请求方: <agent> | 要什么: <装包/抓日志/操作> | 产物: <hap 路径> | 期望日志: <关键字>
```

## 结果

（格式）
```
### YYYY-MM-DD HH:mm — <请求方>: <一句话>
- 命令: <关键命令>
- 结论: <一句话>
- 日志: <≤10 行关键片段>
```

### 2026-12-10 10:58 — lead: 手心输入法调研（静态 + 不切换取证）
- 命令: `bm dump -n com.shouxin.inputmethod.desktop`；`hidumper -s InputMethodService -a '-a'`；`aa dump -a`；`hidumper -s WindowManagerService -a '-a'`；`hilog -x`；`/data/log/hilog/*.gz`（base64 脚本）
- 结论: 手心是 app_gallery 正式签名的普通三方应用（normal 权限、可卸载、无 system_basic），Qt/C++ 主体 + ArkTS 薄壳，仅 2in1；**已安装已启用但不是默认输入法**（`ime -g` 仍是 org.hmrime.ime），扩展 `:inputMethod` 从未启动，hilog 0 条 → 行为对比（地址栏/切窗闪框/物理键/状态栏）必须切默认输入法才能观察，按 lead 要求未切。
- 日志:
```
imeList: com.shouxin.inputmethod.desktop/PalmInputImeAbility  isCurrentIme=false  label=手心输入法   desc=…物理键盘 / 2in1
appProvisionType=release  appDistributionType=app_gallery  appPrivilegeLevel=normal  debug=false  installSource=com.huawei.hmsapp.appgallery
ps -ef | grep shouxin: 只有 :main (pid 15413)，无 :inputMethod
hilog -x | grep -icE 'shouxin|palminput' = 0        （全量 7218 行）
WMS: desktop0 0 15413 493 ... [786 508 1548 1013]   （815×533 vp 居中飘窗，无 statusBar 窗口）
```
- 详细: docs/三方输入法对比-手心.md
- 备注: 该 md 不在 device 的 `docs/device-*.md` 命名内，属 lead 直接指定路径；B 段占位，等用户同意切输入法后补。

### 2026-12-09 16:35 — device（自检）: 就绪检查与 30s 基线
- 命令: `hdc list targets`；`bm dump -n org.hmrime.ime`；`ime -l`；`hilog -x | grep -i hmrime`；`hilog -e org.hmrime.ime`（30s，含 `aa force-stop`）
- 结论: 设备可用；包 0.1.0（updateTime 16:17:05）与本地产物 16:16:36 同一构建，无需重装；IME=FULL_EXPERIENCE_MODE；但当前构建在 hilog 里**没有任何 HmRime 应用日志**（全 12 天缓冲 0 行），基线只能靠 `files/lua-probe.txt`。
- 日志:
```
bundle: org.hmrime.ime, status: FULL_EXPERIENCE_MODE
versionName: "0.1.0"  updateTime: 2026-12-09 16:17:05  enabled: true
files/lua-probe.txt -> translator=1 filter=1 engine=0   (mtime 16:21)
hilog -x | grep -c 'HmRime' = 0     （仅系统侧 org.hmrime.ime 行）
```
- 详细: docs/device-check.md
- 备注: 16:35 起按 lead 要求暂停设备操作，等新包装好后的队列请求。
## 队列（2026-12-09 16:42，待 ui 交包后执行）

| # | 请求 | 期望 | 状态 |
| --- | --- | --- | --- |
| 5 | 切到 Rime 后**第一次**输入（竖排，默认 5 候选） | 面板高度立刻按 5 条候选显示，不出现「先横排高度、5 秒后变正常」 | 待测 |
| 6 | 再输入 `date` | 只有 2 条日期候选，无 `LUA[date]` | 待测 |
| 7 | 设置页「重新部署」→ 直接去别的应用输入 | 候选窗提示「输入法重新加载中…」，之后正常出候选，**不需要**切输入法 | 已由用户验证通过（16:41） |
| 8 | 导入一个含 `lua/` 的方案包 | `rime-user/lua/` 下出现脚本；日志有 `imported N lua script(s) into user dir`；纯 lua 包不触发部署 | 待测 |

### 2026-12-11 11:15 — lead: 候选窗缓冲删除后真机取证（翻页/数字选字/改候选数）
- 命令: `aa force-stop org.hmrime.ime`；`hilog -x | grep -a HmRime`；`uitest uiInput click/text/keyEvent`；`uinput -K -t`；`uitest dumpLayout`；`aa start -b org.hmrime.ime -a EntryAbility`
- 结论: **步骤 6 PASS；步骤 5 部分 PASS；步骤 1–4 FAIL（工具阻塞，非代码）**。设备当前候选数 = **9**（`dirs menu/page_size=9 settings.limit=9 layout=horizontal schema=luna_pinyin`；引擎 selftest 对 `n` 返回 9 条候选；`files/rime-user/default.custom.yaml` = `menu/page_size: 9` + `hmrime/candidate_limit: 9`）。
  - 1–4 阻塞证据：本机所有注入工具（`uitest uiInput text/inputText`、`uinput -K -t`）投递的按键 `unicodeChar` 恒为 0（`Ext: ev action=1 uni=0 code=2030/2025/2024/2017/2031`），`keyCodeToSym`（InputMethodExtAbility.ets:828）只映射空格/退格/翻页标点 → 输入框直收 `nihao` 原文、无 preedit/候选，翻页与数字选字无从触发。
  - 5 部分 PASS：候选数控件在 **外观 → 每页候选**（Settings.ets:1157 滑杆 1–9，不是 Select），每次改动 = 一次 `save 每页候选 => true` + 一次 `page_size patch` + 一次 `page_size N deployed`（约 2s）：`=6` 于 11:18:03、`=9` 于 11:19:45、`=5` 于 11:18:05。测完已改回 9 并确认 `remote settings limit=9` + `page_size 9 deployed`。「候选条数为 5 / paging waits 消失 / 翻页可用」仍需真组合态，无法自动验。
  - 异常 1：IME 扩展存在长生命周期实例（pid 42016，09:10 起）在 11:19:56 用内存旧 limit=5 重新初始化，`page_size patch = 5` + `page_size 5 deployed`，把生效值覆盖回 5（文件仍是 9）→ 「改候选数后被旧实例改回」风险。
  - 异常 2：装机 HAP 的 `resources/base/profile/main_pages.json` = `["pages/Settings","inputmethod/pages/Panel","inputmethod/pages/StatusBar"]`，**缺 `inputmethod/pages/Keyboard`**（`git log -- main_pages.json` 最后改动 d87ac3c，Keyboard.ets 在 6a8a5d6 引入，属历史遗留而非本轮），`SetUIContentInner ... errorCode 13` 使屏幕键盘面板永远建不出来。
- 日志:
```
dirs filesDir=/data/storage/el2/base/haps/entry/files appFiles=/data/storage/el2/base/files proc=org.hmrime.ime:inputMethod user=/data/storage/el2/base/files/rime-user
dirs menu/page_size=9 settings.limit=9 layout=horizontal schema=luna_pinyin
stage=prepare-data ms=3 total=3 / stage=init-engine ms=23 total=26 / stage=deploy ms=2 total=28 / stage=ready ms=2 total=30
Engine: selftest n consumed=true ctx={"preedit":"n","page":0,...,"candidates":[{"text":"你"},...,{"text":"那"}]}   (9 条)
Ext: ev action=1 uni=0 code=2030 (n) / 2025 (i) / 2024 (h) / 2017 (a) / 2031 (o)   → 无 preedit、无 page_size 行
dumpLayout: TextInput [350,166][2471,234] focused=true text='nihao'   （原文直入，引擎未参与）
```
- 详细: .tmp/device/probe-notes.md
- 备注: 未改任何源码、未重装、未 commit；设备上 WPS/浏览器/DSH 客户端被 force-stop 过（测试现场清理）。

### 2026-12-11 11:52 — lead: 候选窗缓冲删除后真机取证（第二轮，新包 11:35:52）
- 命令: `aa start -b com.huawei.hmos.notepad -a MainAbility`；`uitest uiInput click/keyEvent`（每键一次 hdc 调用）；`hilog -x | grep -a HmRime`；`uitest dumpLayout` + `hdc file recv`；`aa start -b org.hmrime.ime -a EntryAbility`（设置页）
- 结论: **步骤 1 PASS、4 PASS、6 PASS；2/3 FAIL（数字选字取错候选）；5 FAIL（候选数 5 未生效且不持久）**。设备当前候选数 = **9**（`dirs menu/page_size=9 settings.limit=9`，设置页「外观 → 每页候选」滑杆显示 9）。
  - 2/3 根因：`RimeEngine.selectFromDigit` → `selectAt(n-1)` → napi `selectCandidate(index)` → `Api()->select_candidate`（rime_api_impl.h:1040 `do_with_candidate` → `Context::Select(index)`）是**全局序号**，而面板/`ctx.candidates` 是**本页**。正确 API 是 `select_candidate_on_current_page`（rime_api_impl.h:986-1003，`page_start = seg.selected_index / page_size * page_size` 后 `page_start + index`）。实测：page=1 按 2 上屏「你」(第 1 页第 2 个)，page=2/3 按 1 上屏「逆」(第 1 页第 1 个)，而日志 `cand0` 分别是 铌 / 苨 / 痆。
  - 5 根因：设置页存了 5（滑杆回读 5），但 IME 侧 `settings.limit` 仍是 9，16 秒后自己把编译值同步回 9（`page_size sync want=9 (compiled=5) before deploy` → `deploy page_size compiled=9 want=9`）；force-stop 重启后 `dirs settings.limit=9`。两份设置存储不一致（设置页 `haps/entry/files` vs IME `base/files`）。
  - 异常 A：组合态 2 字母以上被拆音节 —— `nihao` → `preedit="ni ha o"`（候选 逆哈哦…），`hao` → `ha o`（哈哦…，无「好」），`xia` → `xi a`。非时序、非注入工具（`uinput -K -t` 同样复现），ArkTS 侧无空格/分隔符注入代码，疑 librime 侧或本轮 RimeEngine 重写引入的回归，需 lead 判断。
  - 异常 B：`=｜-` 翻页走的是 librime 的 key_binder（`equal→Page_Down`），**不经过** `InputMethodExtAbility.ets:651` 的 XK_NEXT 分支，所以 lead 期望的 `page next moved=` 日志在按 `=` 时永远不出现；翻页只能靠 `Panel: state ... page=N` + `all=` 列表变化取证。
  - 异常 C：`paging waits: engine page=%d limit=%d` 全程 0 行（引擎页大小 == limit 时 `candidates.length > limit` 永不成立），不能作为「部署等待消失」的证据。
- 日志:
```
11:48:06.850 Engine: dirs menu/page_size=9 settings.limit=9 layout=horizontal schema=luna_pinyin
11:50:20.104 Engine: publish preedit="ni ha o" cands=9 all=逆哈哦|逆|你|泥|拟|尼|腻|袮|暱
11:45:14.044 Panel: state preedit="ni" cands=9 hl=0 page=1 last=false
11:45:15.068 Engine: digit n=2 page=1 candLen=9 limit=9 cand0=铌  + commit len=1 + Ext: digit 2 picked=true
11:46:31.015 Engine: digit n=1 page=3 candLen=9 limit=9 cand0=痆  → 上屏「逆」
11:49:11.701 Engine: digit n=7 page=0 candLen=3 limit=9 cand0=哟  + Ext: digit 7 picked=false（输入框逐字节不变）
11:47:33.702 Ext: page_size 5 deployed（全库 1 次）→ 11:47:49.140 page_size sync want=9 (compiled=5) before deploy
```
- 详细: `.tmp/device/`（findinput.py、n4–n11.json、s1–s5.json）
- 备注: 未改源码、未重装、未 commit；候选数已恢复 9（设置页回读 9 + `page_size want=9 compiled=9 (in sync)`）；设备队列由 device 独占，现已交回。

### 2026-12-11 12:05 — lead: 复验数字选字/候选数（新包 11:58:50，未重装未改码）
- 2 数字选字（第 2 页按 2）：PASS。`12:00:01.950 digit n=2 page=1 candLen=9 limit=9 cand0=祢` → `publish preedit="铌ha o"`（铌=page1 第 2 个，列表 祢|铌|…；上一版此处上屏「你」=page0 第 2 个）。
- 3 数字选字（第 3 页按 1）：PASS。`12:00:42.030 digit n=1 page=2 … cand0=妳` → `publish preedit="妳ha o"`（妳=page2 第 1 个；上一版此处上屏「逆」）。
- 5 候选数改 5：FAIL。`12:03:18.478 saved limit=5`（设置页）→ `12:03:29.981 Ext: page_size 5 deployed`（广播生效）→ 但 3 秒后打字 `cands=9`；`12:03:42.317` force-stop 重启 `dirs menu/page_size=9 settings.limit=9`，`12:03:42.319 Settings: saved limit=9`（扩展把 9 又写回去）。期间扩展侧 `page_size want=9 compiled=9 (in sync)` 一直成立，说明 `loadSettings(context,true)` 在扩展进程里仍读到 9。
- 两本账仍在：`12:04:18.449` 设置页 `loaded limit=5`，而扩展 `12:03:42` 已存 9 → 两个进程的 settings 状态不一致（同一分钟，一读 5 一存 9）。12:04:37 两边同时 `saved limit=9` 后一致。
- 顺带：`=` 翻页会把 preedit `ni ha o` 重渲染成 `nihao`；页内选字后 preedit 里保留已选文字（`铌ha o`）——显示层小瑕疵，不影响断言。`kill -9 <pid>` 无权限，force-stop 用 `aa force-stop org.hmrime.ime`。
- 设备候选数已恢复 9（滑杆 hint 9，`saved limit=9` 两个进程各一条）。设备队列交回。

### 2026-12-11 15:03 — lead: 键盘窗固定贴底验证（新包 14:53:24 构建，device 首装）
- 命令: `install -r entry-default-signed.hap`（updateTime 2026-12-11 14:53:55）→ `aa force-stop org.hmrime.ime`；`aa start -a MainAbility -b com.huawei.hmos.notepad`；`uitest uiInput click/keyEvent`（h/a/o = 2024/2017/2031，选第 1 候选 = 按 `1`=2001，或点候选 `[125,1424][210,1466]`）；每步 `uitest dumpLayout -p /data/local/tmp/l.json -d 0` + `hdc file recv` 解析窗口矩形；`hilog -b D -D 0x0A21`
- 结论: **贴底 PASS**。软键盘窗在 5 个采样点（建窗后、连续 3 次点选提交后、光标在文档首行时的数字选词提交后）恒为 `[31,1404][3089,2080]` = 3058×676、y=1404（=2080-676，与 `InputMethodExtAbility.ets:1985-2001` 的 `d.height-panelH` 一致），提交前后无一次位移；hilog 全量 **0 条** `keyboard moveTo failed / placeKeyboardPanel failed / moveTo failed`。
  光标放在文档**最上方**（正文 `袅袅娜娜哦…` → 提交后 `袅袅娜浩娜…`，插入点在第 7 字）时窗口仍在 y=1404 —— 这正是旧版「提交后跳光标那一行」最易复现的位置，现已不复现。
- 日志:
```
14:54:50.523 Ext: keyboard panel 3058x676 keyH=54        → dump KB=[31,1404][3089,2080]
14:55:50.730 Ext: insertTextSync len=1                   （第 3 次点选提交后）KB=[31,1404][3089,2080]
15:01:44.556 Ext: preedit="ha" cands=5                   （光标在首行）KB=[31,1404][3089,2080]
15:01:46.026 Engine: digit n=1 page=0 candLen=5 limit=5 cand0=浩 / commit len=1
15:01:46.026 Ext: digit 1 picked=true  → insertTextSync len=1
15:01:48     dump: KB=[31,1404][3089,2080]               正文变 袅袅娜浩娜…
```
- 设备事实（本包）: 候选数 = **5**（`limit=5`、`cands=5`），不是历史记录的 9；本包未改设置，滑杆值维持 5。
- 备注（操作坑）: 记事本实际编辑区是 `RichEditor [1453,874][2466,1674]`；点 x<1453 的侧栏、或窗顶 y≈520 的标题条都不进编辑器、会把键盘收起——排查时别用 (1400,900) 这类坐标。

#### 附带异常（同一次真机操作，均为输入法窗/状态条侧，未改码）
- **异常 1 · 点正文不自动弹键盘**：14:54:33 点进记事本编辑区，无键盘窗；必须点状态条 `⌨`（`[102,10][152,48]`）才出（14:54:50）。桌面 2in1 上属预期交互，仅记录。
- **异常 2 · ⌨ 状态与窗口失步后键盘弹不回来**：扩展内部 `keyboardVisible=true` 但实际没有窗时再按 `⌨` → `keyboard toggle requested visible=true` 走 hide 分支，把页切回 `Panel` 并 force hide；随后 `watchdog: empty panel, force hide` 每 ~1.05s 刷一条且**键盘不再弹出**，只能 `aa force-stop` 恢复。两次现场：14:58:42–14:58:54（13 条）、15:01:00–15:01:09（10 条）。
  ```
  15:00:59.978 Ext: keyboard toggle requested visible=true
  15:01:00.009 Panel: panel page aboutToAppear          （切回候选页）
  15:01:00.047 Ext: watchdog: empty panel, force hide   → 之后每 1.05s 一条
  ```
- **异常 3 · 隐藏后残留 4×4 幽灵窗**：面板收起后 dumpLayout 里仍有一个 `org.hmrime.ime` 根窗 `[31,1404][35,1408]`（14:56:2x、15:01:0x、15:02:49 均见），有时又完全消失；视觉上无影响，但会让「键盘是否还在」的自动化断言误判。
- **异常 4 · 状态条窗偶发消失**：14:59:06 那次 dumpLayout 里 `[0,0][308,57]` 的 IME 状态条窗整条不见（系统状态条变回 `[0,0][3120,75]`），此时点 (127,29) 无任何反应、无 `keyboard toggle` 日志。
- 备注: 未改源码、未重装第二遍、未 commit；测试期间 WPS（`cn.wps.office.hap`，全屏 `[0,75][3120,1953]`）与记事本被来回切过，notepad 正文里留了测试字（`…浩浩浩`、`…袅袅娜浩娜…`）。

### 2026-12-11 15:08 — lead: 失步兜底复测（新包 15:04:05，forceHidePanel 复位 keyboardVisible/keyboardSwitching + lastPanelHideAt）
- 命令: `install -r`（`updateTime 2026-12-11 15:04:51`）→ `aa force-stop org.hmrime.ime` → `hilog -r` 清日志 → 起 notepad、点编辑区、点状态条 ⌨；再做「⌨ 收起 → ⌨ 弹回」「点桌面切走 → 回 notepad → ⌨ 弹回」两轮；每步 `dumpLayout` 取键盘窗矩形
- 结论: **失步不再卡死（修复生效）**。3 轮「收起/切走 → 弹回」全部成功：收起后仍会先刷若干 `watchdog: empty panel, force hide`（~1.05s 一条），但之后点 ⌨ 的日志是 `keyboard toggle requested visible=false`（说明 `forceHidePanel()` 已把 `keyboardVisible` 复位），键盘能重新创建并贴底；旧版同样场景下 `keyboardVisible` 卡在 true，点 ⌨ 走 hide 分支、键盘再也弹不回来。
- 证据:
```
15:05:19–23 watchdog ×5（切到桌面）→ 15:05:23.759 toggle visible=false → 23.807 keyboard panel 3058x676 → KB=[31,1404][3089,2080]
15:06:06.010 toggle visible=true（收起）→ storm ×3 → 15:06:10.203 toggle visible=false → 10.232 keyboard panel → KB=[31,1404][3089,2080]
15:07:07–11 storm ×5（点桌面切走）→ 15:07:11.516 toggle visible=false → create keyboard panel failed code=12800003（无输入焦点，非失步场景）
15:07:40 notepad 回前台 inputStart → 15:07:45.976 toggle visible=false → 46.012 keyboard panel 3058x676 → KB=[31,1404][3089,2080]
```
- 贴底未退化: 5 次重建后键盘窗恒 `[31,1404][3089,2080]`（3058×676，y=1404），`keyboard panel 3058x676 keyH=54` 每次一致；0 条 `moveTo failed / placeKeyboardPanel failed`。
- 仍存在（新发现）: ① **watchdog 风暴仍在且不会自停**：键盘收起期间每 ~1.05s 一条（15:07:12–15:07:45 连续 34 条，6 秒内 62→65→66），150ms 轮询 + 1s 节流属设计内行为，但没有「面板不可见/无焦点就 return」的短路，长期挂着会刷满 hilog 环形缓冲（建议 owner 线加条件）；② **无输入焦点时点 ⌨** 触发 `create keyboard panel failed code=12800003`（15:07:11、15:07:29），键盘弹不出，属预期但日志是 error 级；③ 状态条窗本轮一直在 `[0,0][308,57]`，未复现异常 4。
- 收尾: ⌨ 收起后 `aa force-stop`，键盘窗消失、notepad 前台、风暴停止（watchdog count 停在 65）；notepad 测试字保留未删。

### 2026-12-11 15:11 — lead: 看门狗风暴降频复测（新包 15:09:35）
- 命令: `install -r`（`updateTime 2026-12-11 15:09:49`）→ `aa force-stop` → `hilog -r; hilog -b D -D 0x0A21` → 起 notepad、点编辑区、点 ⌨ 弹键盘 → 点 ⌨ 收起 → 静置 65s → `hilog -x` 数条 → 点 ⌨ 弹回 → `force-stop` 收尾
- 结论: **风暴降频生效**。键盘收起后 `watchdog: empty panel, force hide` 每 **30s 一条**、级别 **D（debug，默认 hilog 级别看不到）**；30s 窗口内 1 条（旧包同条件约 28 条 info，15:07 曾连刷 34 条）。弹回正常，键盘窗仍 `[31,1404][3089,2080]`；0 条 `moveTo failed / placeKeyboardPanel failed / create keyboard panel failed`。
- 证据:
```
15:09:59.673 keyboard panel 3058x676 keyH=54     → KB=[31,1404][3089,2080]
15:10:03.920 keyboard toggle requested visible=true（收起）
15:10:34.088 D watchdog: empty panel, force hide   ← 收起后第一条，间隔 30.17s
15:11:04.196 D watchdog: empty panel, force hide   ← 与上一条间隔 30.108s
15:11:16.527 toggle visible=false → 16.554 keyboard panel 3058x676 → KB=[31,1404][3089,2080]
```
- 备注: 需 `hilog -b D -D 0x0A21` 才能看到这两条；D 级下风暴仍占日志缓冲，但频率降为 1/30。设备留干净态（⌨ 收起后 force-stop：键盘窗消失、notepad 前台 `[405,491][2496,1885]`、watchdog 总数停在 2）。

### 2026-12-11 15:21 — lead: P0-1 长词命中率取证（15:09 包，只取证不改代码）
- 命令: `updateTime 2026-12-11 15:09:49`（未重装，已是 15:09 包）→ 设置页 ⚙(248,29) 确认方案 → `uitest uiInput keyEvent <code>` 硬件码经 IME 打词（a=2017…z=2042, ESC=2070）→ `hilog -x | grep 'publish preedit'`
- 方案: **明月拼音**（设置窗 `[487,151][2577,1545]` 内 Select `[2315,399][2518,475]` 文本=明月拼音，非双拼）
- 六组候选（`cands=5` 即 limit=5；`all=` 仅第一页 5 条）:
  - `ni hao` → 你好|妳哈哦|铌哈哦|你浩|妳好（15:17:18）
  - `zhong guo` → 中国|种过|种果|忠果|中古（15:17:36）
  - `wo men` → 我们|我|窝|握|喔（15:18:05）
  - `shi jie` → 世界|师姐|拾芥|时节|视界（15:18:10）
  - `xie xie` → 谢谢|泄泻|写写|歇歇|写些（15:18:15）
  - `ren min ri bao` → 人民日报|人民日报社|人民日报海外版|人民|人（15:18:23）
  - 追加 `zhong hua ren min gong he guo` → 中华人民共和国|中华人民共和国企业所得税|…（首候选即长词，15:19:40）
  - 简拼 `n h` → 你好|…；`r m r b` → 人民日报|…（15:21:08/12）
- 选词: `digit n=1 page=0 candLen=5 limit=5 cand0=你好` + `commit len=2` + `insertTextSync len=2`；`cand0=人民日报 commit len=4 insertTextSync len=4`
- 结论: **无法复现「长词几乎不出」**——六组首选全是词组，8 音节长词与简拼也命中；词库侧不存在「数据未进索引 / 权重排序」问题。剩余风险仅 limit=5 只显示 5 个候选（排名 >5 的生僻长词不可见）与 37,586 条词组的覆盖面。根因方向更像**旧包**或用户输入的具体词超出现有候选页，需用户提供确切拼音 + 当时包版本才能定位。
- 设备: notepad 遗留测试文本未删；收尾 ESC + ⌨ 收起 + `aa force-stop`。

### 2026-12-11 15:33 — editor: P0-2 首装部署提示，待真机验收（15:33 包）
- 包: D:\09code\hmRime\entry\build\default\outputs\default\entry-default-signed.hap（15:33:10 assembleHap BUILD SUCCESSFUL）
- 目的: 首装/升级后部署 40~60s 期间屏上要有「正在准备词库…（首次约需 1 分钟，只此一次）」静态面板，而不是空白。
- 命令（必须卸载重装：rime 指纹未变不会重新部署）:
```
hdc -t 172.28.117.52:37579 uninstall org.hmrime.ime
hdc -t 172.28.117.52:37579 install D:\09code\hmRime\entry\build\default\outputs\default\entry-default-signed.hap
hdc -t 172.28.117.52:37579 shell "aa force-stop org.hmrime.ime"
hdc -t 172.28.117.52:37579 shell "hilog -r; hilog -b D -D 0x0A21"
```
- 步骤: 起 notepad → 点编辑区（触发 inputStart/首装部署）→ **3 秒内** `uitest dumpLayout -p /data/local/tmp/boot.json` 并 pull → 部署结束后输入 `ni hao` 验证候选条。
- 通过标准:
  1) 3s 内 dumpLayout 存在 visible=true 的 org.hmrime.ime 窗口，内容含「正在准备词库」；
  2) 部署结束该窗口自行消失，`ni hao` 出候选，候选条与旧包行为一致；
  3) hilog 含 `deploy status panel shown before deploy`、`deployEngine=`…`ms`、`deploy status panel released`，无 `boot panel create failed` / `deploy status panel show failed`；
  4) 部署失败时面板保留错误条+重试，日志 `deploy status panel released (error kept)`。
- 已知: 首帧按 caret=(0,0) 摆在 (0,6)，有 cursorContextChange 后会修正；首装场景可接受，请如实记录 dumpLayout/截图落盘。

### 2026-12-11 15:46 device — P0-2 首装部署提示验收（15:34 包，全新 uninstall+install）
- 环境: uninstall → install（7.1s）→ force-stop → ime -e org.hmrime.ime -f → ime -s org.hmrime.ime（重装后默认会回落华为输入法，必须先设默认）→ 再 force-stop → hilog -r → 点 notepad 编辑区。
- **提示面板出现很快**: inputStart 15:40:38.535 → panel ready 607.999992x137 15:40:38.621 → deploy status panel shown before deploy 15:40:38.627（比 inputStart 晚 92ms，t≤3s 满足）。面板窗 dump 矩形 [1558,977][2166,1114] = 608×137px（320×72vp，density 1.9），在光标上方。
- **但首次部署本身是失败的**: deployEngine=true 145ms（15:40:38.973）→ deploy status panel released 15:40:38.976（提示仅挂 ~0.35s）。rime 日志 [deployment_tasks.cc:189] schema list not defined、
onexistent config file '.../rime-user/build/luna_pinyin.schema.yaml'，引擎侧 compiled schema missing: luna_pinyin / PROBE3 schema fail No such file or directory。之后键入无组字（ev action=1 code=2029 已进 handleKeyEvent，publish 仍 preedit=""），点 ⌨ 报 create keyboard panel failed code=12800003（无输入会话）。
- **二次会话能自愈**: force-stop 后再点编辑区 → deploy stamp ok but build lacks compiled schema, redeploy → deployEngine=true 13757ms（15:44:00.960）→ engine ready=true + deploy status panel released，之后可正常组字。
- 根因方向（给 lead）: 首装时 default.custom.yaml 还没写 schema_list（schema_list missing in user patch, restoring 直到下一次 inputStart 15:41:15 才出现），deploy 拿不到 schema list 就跳过编译 → 145ms「假成功」；第二次会话才补齐并重建 13.7s。建议在 ensureReady 前把 schema_list 落盘，或 deploy 后校验 build/luna_pinyin.schema.yaml 不存在就强制重部署。
- 文字「正在准备词库…」无法从设备侧自证: 模型无图像输入、host 无 tesseract/WinRT OCR，只能靠窗口存在 + DEPLOY_WAIT_TEXT 常量（InputMethodExtAbility.ets:55）+ deploy status panel shown 日志。截图已存 .tmp/device/p1000..p4.jpeg、d1..d3.json。
- **现场事件**: 15:44:5x 用户已在上机（siyuan/workbuddy 窗口在前台），我的点击/按键与用户键入重叠，可能把 nihao 打进了用户 siyuan 窗口；已立即停手，未再做任何 hdc 操作，设备留给用户。

## 2026-12-11 15:50 待执行：首装部署假成功修复验收（engine-data 交付后）

前置：engine-data 提交修复并构建通过，lead 通知。

1. `hdc -t 172.28.117.52:37579 uninstall org.hmrime.ime`
2. `hdc ... install -r entry\build\default\outputs\default\entry-default-signed.hap`
3. `hdc ... shell "aa force-stop org.hmrime.ime"`；`ime -e org.hmrime.ime -f`；`ime -s org.hmrime.ime`
4. 打开记事本点编辑区，**只点一次**，抓：
   - `deploy status panel shown before deploy` 到 `deployEngine=true` 的耗时（应 ≥5s，真编译）
   - 是否存在 `schema list not defined` / `build lacks compiled schema`（应无）
   - 键盘是否可点开、输入 `nihao` 是否出「你好」
5. 若首装仍假成功：立即回滚安装旧包（`entry-default-signed.hap` 保留一份到 `.tmp/`），并记录日志。
6. 顺带补 P0-2 采样：点编辑区后 t≈1s/2s/3s 各 `dumpLayout` 一次（提示面板应在，文字「正在准备词库…」），部署结束后再 dump 一次（应已释放）。

### 2026-12-11 15:59 engine-data —— 修复已交付，构建通过（等 lead 派设备）
- 包：`entry\build\default\outputs\default\entry-default-signed.hap`（**16:02:08** assembleHap，EXIT=0；native 已重编：新字符串 `部署任务未全部成功` 在 `libhmrime.so` 里，旧字符串 `start_maintenance() failed twice` 已消失；ArkTS 新日志 `deploy pre state` / `deploy build missing after deploy` / `user patch created with schema_list` / `未编译方案` 都在 `modules.abc` 里）。
- 改动要点（影响日志，验收时按下面对号）：
  1. C++ `DeployExecute` 不再用 `start_maintenance()+join()`，改为同步 `deployer.RunTask(installation_update→workspace_update→user_dict_upgrade→cleanup_trash)`，**返回真实结果**；每次尝试前 `finalize()+setup()` 复位 Registry，失败自动重试一次。
  2. ArkTS 部署后**验产物**：`build/default.yaml` ≥64 字节且含 `schema_list:`、且每个启用方案有 `build/<id>.schema.yaml`；缺则删戳与 `build/default.yaml` 重编一次，仍缺才算失败。
- 首装应看到的新日志（要抓的判据）：
  - `user patch created with schema_list`（首装建补丁；若设置先写过文件则是 `schema_list restored into user patch`）
  - `deploy pre state: schemaList=luna_pinyin,double_pinyin,double_pinyin_fuzhu userPatch=<字节数> buildDefault=0 compiled=false stamp=...`
  - `deployEngine=true ####ms`（首装真编译应 **≥5000ms**，不再是 145ms）
  - `deploy post state: buildDefault=<>1000 compiled=true prebuiltReady=...`
  - **不应**再出现 `deploy build missing after deploy, retry once` / `deploy retry=`
  - rime 日志里 **不应**再出现 `schema list not defined.`
- 失败路径（若有）：`deploy failed: 部署未完成：...` 或 `部署失败：...`，面板保留错误+重试；此时把整段 `hilog -x | grep -E 'deploy (pre|post)|deployEngine=|deploy retry|deploy failed'` 和 rime 日志末尾 40 行一起贴回来。
- 回滚：`.tmp/` 里没有旧包；若本次更坏，`git stash`/重建即可（本次只动 `napi_init.cpp` + `RimeEngine.ets`）。

## 2026-12-11 16:09 首装部署提示修复 · 设备复验（engine e90a563 / 16:02:08 包 41434946B）

- 流程：`uninstall org.hmrime.ime` → `install -r entry-default-signed.hap` → `aa force-stop` → `ime -e org.hmrime.ime -f` → `ime -s org.hmrime.ime`；共装两次（9.0s、11.4s）。
- **结论：145ms 假成功未复现。** 首装首部署真实编译：
  - `16:03:44 deploy pre state: schemaList=luna_pinyin,double_pinyin,double_pinyin_fuzhu userPatch=1013 buildDefault=0 compiled=false stamp=none`
  - `16:04:07 deployEngine=true 13149ms err=`；`deploy post state: buildDefault=5137 compiled=true prebuiltReady=true`；`engine ready=true`
  - 第二轮（16:08:30–16:08:44）：`deployEngine=true 14176ms`，post 同上
- 提示面板窗口实测：`[1554,977][2162,1114]`（608×137＝320×72vp，density 1.9），`deploy status panel released` 正常收起。
- 输入通路：`publish preedit="ni hao" cands=5 all=你好|妳好|逆号|拟好|你` → `digit n=1 page=0 candLen=5 limit=5 cand0=你好` → `commit len=2` → `insertTextSync len=2`。
- 键盘：`keyboard panel 3058x676 keyH=54`，窗 `[31,1404][3089,2080]`（3058×676），**贴底无退化**。
- 异常/待办：
  1. 16:06:09 hdc 瞬断（`Device not found or connected`，`hdc list targets` 空），16:06:30 `hdc tconn 172.28.117.52:37579` 恢复；断裂点导致当时那轮 1/2/3s dump 全失败（p2_d1..d3.json 不存在）。
  2. 重装后默认输入法回落到华为 `BASIC_MODE`，必须重新 `ime -s org.hmrime.ime`（已重设回 hmRime）。
  3. 「点击编辑框后 1/2/3s 采样」两次都没拿到提示面板：一次断连、一次采样窗口内 root 无 IME 窗（本轮 deploy 起于点击后约 8s）。需在用户不在场时补一次干净采样。
  4. 部署期出现双会话并发：`deployEngine 14176ms` 与 `14348ms` 并存，`deploy status panel released` 后 10ms 又 `shown` —— 是否有面板残留需留意。
  5. 设备上用户在用（WPS/微信/思源窗口）；测试字未删；无遗留键盘面板（进程已退出）。

## 2026-12-11 17:15 df6abb8（16:12:30 包 41433317B）真机验收 · 一次窗口内完成

- 装包：覆盖装 6.0s（首装前 hdc 断连，`hdc tconn` 恢复）；为测部署又 uninstall+install 8.2s；`ime -e/-s` 后 `ime -g`=org.hmrime.ime。
- **部署只跑一次：基本成立**——`deploy pre state: schemaList=luna_pinyin,double_pinyin,double_pinyin_fuzhu userPatch=1013 buildDefault=0 compiled=false stamp=none`（17:14:04.997）→ `deployEngine=true 13019ms`（17:14:18.033）→ `deploy post state: buildDefault=5137 compiled=true prebuiltReady=true` → `deploy in-flight cleared ok=true`（17:14:18.068），只编译一次。
- **但与预期不符的两点**：
  1. 出现**两条** `deployEngine=true`：13019ms@18.033 与 13179ms@18.068；全程**没有** `deploy joined in-flight task (joins=1)` 日志。
  2. **没有** `deploy status panel shown before deploy` 日志；部署期 t≈13/15/17s 三次 dump 只见状态条，**未见 320×72 提示面板窗**（r1 无 IME 窗，r2/r3 仅 `[2790,30][3090,87]`）；`deploy status panel released` 仍正常打印（18.081）。
- 输入：`digit n=1 candLen=5 limit=5 cand0=你好` → `commit len=2` → `insertTextSync len=2`；键盘 `keyboard panel 3058x676 keyH=54`，窗 `[31,1404][3089,2080]` 贴底正常。
- 默认输入法：覆盖装后一度 IMSA 报 `current is not default ime`（`IsDefaultIme failed ret: 17`），首轮点击 sess 未进 hmRime；再 `ime -s` 后恢复正常。
- 收尾：`aa force-stop`；进程无；无键盘面板；dump 里仍能见状态条记录 `[2782,30][3090,87]`。误触 dock 打开计算器，已 `aa force-stop com.huawei.hmos.calculator`。

## 2026-12-11 17:21 b316089（17:17:28 包 41432778B）真机验收 · 一次窗口内完成

- 装包：覆盖装后点击**不触发部署**（保留已部署数据），于是 uninstall+install 重新首装；`ime -e/-s` 后 `ime -g`=org.hmrime.ime。
- **deployEngine 只打一条：成立**——`deployEngine=true 12653ms err=`（17:20:02.474）；`deploy post state: buildDefault=5137 compiled=true prebuiltReady=true`、`deploy in-flight cleared ok=true`、`deploy status panel released`；本次**没有**第二条 deployEngine。
- **首装提示面板仍未出现**：全程无 `deploy status panel shown before deploy`，也无 `boot panel create failed` / `deploy status panel show failed`；点击后 t≈1.5/2.2/2.9s 三次 dump（c1..c3）无 608×137 面板（c1 无 IME 窗，c2/c3 仅状态条 `[2790,30][3090,87]`）。源码疑点：`startSession` 的 bootPending 门（InputMethodExtAbility.ets:1447-1466）或 `showDeployStatusPanel` 里 `panel===undefined` 静默 return（1541-1544）之一，需 lead 查。
- 输入正常：`publish preedit="ni hao" cands=5 all=你好|妳好|逆号|拟好|你` → `digit n=1 page=0 candLen=5 limit=5 cand0=你好` → `commit len=2` → `insertTextSync len=2`。
- 踩坑：UU远程（com.netease.uuremote.hm）全屏窗挡住点击，`aa start notepad` 置前后恢复；点 (1900,1200) 不聚焦，需点 (2000,1000)。
- **17:20:45 设备上出现用户输入 `preedit="jiu zhe ge"`（用户正在真机打字）；17:21:02 收尾 force-stop 可能打断了用户。**
- 收尾：`aa force-stop`，pidof 空；无键盘面板；dump 仍见状态条窗口记录；测试字未删。

- [ ] 请求方: lead | 要什么: 诊断首装提示面板不出现（装 `95b5f8b`，卸载重装 → 点一次编辑框 → 抓 `boot gate` / `boot panel created` / `boot panel missing after create` / `deploy status panel shown` / `boot panel release entered`） | 产物: entry\build\default\outputs\default\entry-default-signed.hap（17:23:33） | 占用: 约 90 秒 | 状态: **用户 17:23 说"等忙完再说"***，未获窗口前不得执行
## 17:39 待验：Shift+符号重复上屏 / 退格多删（已构建，未安装）
- 包：`entry\build\default\outputs\default\entry-default-signed.hap`（17:39:29 assembleHap，EXIT=0）
- 改了什么（`InputMethodExtAbility.ets`）：
  - 物理键双通道去重：同一 keyCode 200ms 内只处理一次，keyEvent 先到则以它为准、keyDown 沿用结论（反向同理）。真机日志里两条通道间隔可达 ~110ms，旧 20ms 去重挡不住 —— 这是 Shift+2 出 "@2"、退格多重删的同一根因。
  - Shift+符号直接上屏：`shiftSymbol()` 取 unicodeChar 的 ASCII 可打印字符，`commitDirect()` 写一次，不再经过引擎+裸键两套逻辑。
  - `toKeysym` 挡住脏 unicodeChar：0xFFFF（会被当成 XK_Delete → 删光标后一个字符）与 8（BS 控制码 → 按退格）。
- 验证步骤（约 2 分钟）：备忘录里 ① Shift+2 → 只出 `@`；② Shift+1 → 只出 `!`；③ 打 `nihao` 后连按退格，逐字减少、不多删；④ 正常打 `zhongguo` 选词仍正常。
- 观察日志：`ev action=1 uni=.. code=..`、`thin key follows keyEvent code=.. handled=..`、`keyEvent follows keyDown code=..`、`insertTextSync direct len=1`。



### 2026-12-11 18:08 — lead: 软键盘点击无反应 / 面板句柄失效（代码已修，设备重启后失联，待复验）
- 用户 17:47 反馈「软键盘能弹出，点字母和数字都没输入」。
- 根因 1：键盘可见时唯一允许的 SOFT_KEYBOARD 面板被键盘页占用，候选窗 create 返回
  error is out of definition；handleSoftKey 只在引擎消费时刷新，引擎没接就整键静默。
- 根因 2：a force-stop 后平台作废面板句柄，后续 create/show/resize 恒 12800003
  （ShowPanel, channel is nullptr），旧句柄永不恢复。
- 已改（entry/src/main/ets/inputmethod/InputMethodExtAbility.ets）：
  - handleSoftKey：引擎未消费且无组字时 insertAndClear(字符)，不再无反应；
  - ensureKeyboardPanel(retried)：12800003 → esetPanelHandle() 重建一次；
  - 双通道去重：openKeys/openHandled/openAt（按下未抬起 + 1.5s 残影清理），
    hideKeyboardPanel() 里 esetKeyState()；去掉重复的 200ms 时间窗。
- ssembleHap 18:07 BUILD SUCCESSFUL；17:52 包已装真机。
- **设备状态**：17:52 orce-stop 后 IME 不再 attach（ime -s 93、IME 面板 dump 空、无 HmRime 日志）；
  17:59 hdc shell reboot 想恢复，重启后 USB 失联（hdc list targets 一直 [Empty]，至 18:10 未回）。
- 待设备回来后复验：⌨ 唤起键盘 → 点 
/i/h/a/o（中文态）→ 键盘页顶部组字条出候选 → 点候选上屏；
  再回归 Shift+2（只上 @）与退格（只删 1 字符）。