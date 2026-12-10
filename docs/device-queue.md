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
| 5 | 切到 Rime 后**第一次**输入（竖排，默认 9 候选） | 面板高度立刻按 9 条候选显示，不出现「先横排高度、5 秒后变正常」 | 待测 |
| 6 | 再输入 `date` | 只有 2 条日期候选，无 `LUA[date]` | 待测 |
| 7 | 设置页「重新部署」→ 直接去别的应用输入 | 候选窗提示「输入法重新加载中…」，之后正常出候选，**不需要**切输入法 | 已由用户验证通过（16:41） |
| 8 | 导入一个含 `lua/` 的方案包 | `rime-user/lua/` 下出现脚本；日志有 `imported N lua script(s) into user dir`；纯 lua 包不触发部署 | 待测 |
