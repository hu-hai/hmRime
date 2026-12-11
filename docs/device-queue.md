# 设备队列（只有 device 代理执行，其他人只写「待办」）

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
