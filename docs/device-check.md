# 设备就绪检查 / 基线（2026-12-09 16:29–16:35）

> 执行：device 代理。只读设备 + 抓日志，未安装新包，未用 uitest 触碰任何窗口。
> 状态：**已按 lead 要求暂停**（16:35 lead 正在装含 lua 探针清理的新包）。

## 1. 连接与包

- `hdc list targets` → `172.28.117.52:37579`（hdc Ver 3.2.0d）。
- `bm dump -n org.hmrime.ime`：
  - versionName `0.1.0`，versionCode `1000000`，enabled `true`
  - installTime `2026-12-04 19:53:10`，updateTime `2026-12-09 16:17:05`
- 本地产物 `entry/build/default/outputs/default/entry-default-signed.hap`：`2026-12-09 16:16:36`，40,355,981 B。
  - 结论：检查时设备上的包就是这次构建（updateTime 比构建晚 29 秒），**无需重装**。

## 2. IME 状态

```
$ hdc -t 172.28.117.52:37579 shell ime -l
bundle: com.huawei.hmos.inputmethod
bundle: org.hmrime.ime, status: FULL_EXPERIENCE_MODE
```

- 当前默认/启用输入法具备完整能力模式，包 enabled。
- 运行态：主进程 `org.hmrime.ime` 在跑（16:30:18 拉起，pid 62420）；
  未看到扩展进程 `org.hmrime.ime:inputMethod`（没有输入框聚焦，属预期）。

## 3. 设备侧数据目录（/data/app/el2/100/base/org.hmrime.ime/haps/entry/files）

- `rime-shared/`、`rime-user/`、`custom/`、`export/` 均存在；
- `hmrime.custom.yaml`、`lua-probe.txt` 的 mtime 均为 2026-12-09 16:21；
- `lua-probe.txt` 内容：

```
translator=1 filter=1 engine=0
```

- 解读（对照 `entry/src/main/cpp/napi_init.cpp:665-691`）：`lua_translator`/`lua_filter`
  已注册成功；`engine=0` 表示探测时 `g_ready=false`，即探针跑在设置进程、没有先初始化引擎，
  属预期，不代表引擎失败。
- `rime-user/log/` 下 librime 自带日志最新只到 2026-12-08（今天未见新的 librime 会话日志）。

## 4. 日志基线（发现一个阻塞项）

执行（16:29:40–16:30:35，30s）：

```
hilog | grep HmRime > /data/local/tmp/hm.log &
aa force-stop org.hmrime.ime      # 16:29:42
# 6s 后 ps：主进程已不在；16:30:18 系统自动把它拉起
pkill -f "grep HmRime"；file recv /data/local/tmp/hm.log
```

结果：**0 字节**。进一步核查：

- `hilog -x`（缓冲从 11-30 起，跨度 12 天）全量 grep `hmrime`：只有
  sceneboard / AppMS / resource_schedule 等**系统侧**提到 bundle 的行，
  **没有任何 `HmRime/*` 或 `org.hmrime.ime/...` 的应用日志**。
- 实时 `hilog -e org.hmrime.ime` 能正常流出（8s 6 行，全是系统行），说明抓取通道正常。
- 其他应用（如文件管理器 `A0F666/com.huawei.hmos.filemanager`）的 app 类型日志存在，
  说明 hilog 本身没有整体关闭。

结论：当前设备上的构建**从未产出可被 hilog 看到的 `HmRime/*` 日志**，
因此无法用 hilog 证明「扩展进程启动 / 引擎初始化 / 部署 / lua plugin」这条链路。
`lua-probe.txt` 是唯一可读到的自检证据。此现象需 engine-data 判断：是日志域/级别被过滤，
还是 release 包把日志裁掉了。

抓日志过程中 `aa force-stop` 让输入法短暂消失约 40s（系统随后自动重启，`ime -l` 仍为
FULL_EXPERIENCE_MODE，未影响启用状态）。若用户当时正在打字会被打断，后续尽量少用 force-stop。

## 5. 未做 / 待办

- [ ] 未安装 lead 16:35 之后的新包（按要求暂停，等队列里的正式请求）。
- [ ] 扩展进程启动/引擎初始化只能靠「聚焦一个文本框」触发；设备上开着微信等真实窗口，
      未用 uitest 去点，需 lead 协调用户配合或提供可安全聚焦的自有页面。
- [ ] 需 engine-data 确认 HmRime hilog 缺失的原因（域 `0x0A21` 过滤/release 裁剪）。