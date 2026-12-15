# 辅助方案包：自然码双拼·辅码（`dist/hmRime-aux-fuzhu.zip`）

2026-12-15 起「自然码双拼·辅码」（`double_pinyin_fuzhu`）**不再随安装包发布**：它的
98MB 预编译表要现场编译约 27 秒，默认包只保留明月拼音与自然码双拼，首装不为所有人付这笔钱。
需要的用户从本仓库产出的 `dist/hmRime-aux-fuzhu.zip` 导入（`dist/` 不进 git，交付物另存）。

## 1. 这个包里有什么

zip **根目录平铺**三个文件，不要再套一层目录（`SchemeImport.extractZip` 认平铺，也会剥唯一顶层目录）：

| 文件 | 字节 | 作用 |
| --- | --- | --- |
| `double_pinyin_fuzhu.schema.yaml` | 4,268 | 方案定义（`dependencies: - stroke`，reverse_lookup 借笔画词典） |
| `double_pinyin_fuzhu.dict.yaml` | 338,517 | 码表 + 33,818 条词条 |
| `README.txt` | 621 | 给用户看的导入说明（UTF-8 BOM，librime 不读） |

导入器 `extractZip`（`SchemeImport.ets:912-1016`）会把包内文件写到 `<filesDir>/rime-user/` 根下；
`README.txt` 不是部署输入，只跟着落盘、不影响部署（`isDeployInput` 只认 yaml/opencc/老式 dict.txt）。

## 2. 怎么生成（可复现）

两个 yaml 已从仓库 `rawfile/rime/` 移除，源在 git 历史里（随包移除前的最后一个提交：
`ea9ce68`）。用 `git checkout` 取出来是**字节精确**的，不要用 `git show | Set-Content`——
PowerShell 管道会按 UTF-8 重编码、丢行尾，实测 schema.yaml 4,268→4,125 B、dict.yaml 338,517→304,690 B。

```powershell
# 1) 取源（字节精确），拷出，再恢复工作区删除状态
git checkout ea9ce68 -- entry/src/main/resources/rawfile/rime/double_pinyin_fuzhu.schema.yaml `
    entry/src/main/resources/rawfile/rime/double_pinyin_fuzhu.dict.yaml
New-Item -ItemType Directory -Force .tmp\aux-fuzhu | Out-Null
Copy-Item entry\src\main\resources\rawfile\rime\double_pinyin_fuzhu.*.yaml .tmp\aux-fuzhu\
Remove-Item entry\src\main\resources\rawfile\rime\double_pinyin_fuzhu.*.yaml -Force   # 别把它们留回仓库

# 2) README.txt（中文必须 UTF-8 带 BOM，否则 Windows 记事本乱码）
#    内容六行：这是什么 / 怎么导入 / 导入后去哪选 / 导入后首次使用要编译 / 不用了怎么退

# 3) 打平铺 zip
Compress-Archive -Path .tmp\aux-fuzhu\double_pinyin_fuzhu.schema.yaml,`
    .tmp\aux-fuzhu\double_pinyin_fuzhu.dict.yaml,.tmp\aux-fuzhu\README.txt `
    -DestinationPath dist\hmRime-aux-fuzhu.zip -CompressionLevel Optimal

# 4) 记 hash（追加到 dist/SHA256.txt，格式与其它交付物一致）
Get-FileHash dist\hmRime-aux-fuzhu.zip -Algorithm SHA256   # 6E2FF29E…（138,438 B）
```

当前产物：`dist/hmRime-aux-fuzhu.zip` 138,415 B，
SHA256 `0C43DB640D3456D94FD227C2EAD60297A15A1309E1EFEB2BC7CA81034301F663`。

## 3. 导入后会发生什么

1. 选择 zip → 解压到临时目录 → 三个文件写进 `<filesDir>/rime-user/`（用户目录优先于随包目录）。
2. `validateSchemas` 校验依赖：`dictionary: double_pinyin_fuzhu` 与 `dependencies: stroke`
   都能在 user/shared 找到（stroke 随包，含预编译表），于是 `missing=[]`。
3. `registerSchemas` 把 `double_pinyin_fuzhu` 追加进 **`rime-user/default.custom.yaml` 的 `schema_list`**
   （合并式写，不动其它键；已存在则跳过），日志 `schema_list now=[luna_pinyin,double_pinyin,double_pinyin_fuzhu] added=1`。
4. 因为本次写了部署输入（yaml），`requestRedeploy` 把 `deploySeq+1` 存进设置 →
   扩展进程收到设置事件后**立刻重部署一次**，这一次就把 33,818 条词条与约 98MB 的表编出来（约 27 秒）。
5. 用户回到「当前方案」选中它即可用，**不需要重启**（2026-12-15 15:10 修，见下）；表落在 `rime-user/build/`，想省空间可删（下次选中会重编）。

> **已修（`c66fa53`，2026-12-15）**：设置页选中方案时，引擎侧门禁原先只查
> `rime-shared/<id>.schema.yaml`（旧 `RimeEngine.ets:2620`），而导入方案的源在 `rime-user/`
> → 命中 `schema <id> not deployed, keep <cur>`，得重启才生效。现在改为三选一放行：
> shared 有源 / user 有源 / `schemaArtifactPresent(userDir, id)` 已有产物，日志
> `applyLiveSettings: schema <id> source=user`；三者都没有才拦。用户视角：导入 → 列表里
> 就有它 → 选中当即切换（首次要等约 30 秒编译完，日志 `lazy schema <id> ready`）。

## 4. 为什么不再走「随包 + 懒登记」

- `93eafc1` 起 fuzhu 从默认 `schema_list` 摘除、改为首次选中懒登记 + 现场部署；
  但 `a2` 回退后 stroke 依赖与随包数据都在，99% 用户用不到辅码，白背 0.34MB 源表 + 首装编译风险。
- 随包 + 导入包并存会撞同名校验：包内 `*.schema.yaml` 与随包同名即被跳过
  （`SchemeImport.ets:997-1001`，提示见 `:1633`），导入了也不生效——所以只能二选一。
- 独立包还有个好处：词库（33,818 条）与方案可以单独迭代，不必跟安装包版本号绑在一起。

## 5. 复验清单（真机）

```
# 导入后
hilog | Select-String 'schema_list now=|deploy schema list effective:'
#   → schema_list now=[luna_pinyin,double_pinyin,double_pinyin_fuzhu]
#   → deploy schema list effective=[luna_pinyin,double_pinyin,double_pinyin_fuzhu]
# 30 秒后再看 user patch：三行 `- schema:` 仍在（不再被写回 2 项）
# 选中辅码：candidates 出「本/体」这类辅码词即为方案生效
```