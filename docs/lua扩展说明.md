# lua 扩展说明（鸿蒙 Rime）

记录 lua 插件在真机上的接入结论，避免以后再踩同一串坑。

## 1. 引擎侧能力

- librime 1.18.0 的 lua 插件已编进 `librime.a`，引擎初始化后 `hasComponent('lua_translator')` / `hasComponent('lua_filter')` 均为 `true`
  （日志：`HmRime/Engine: lua plugin: translator=true filter=true`）。
- 插件把 `package.path` 设为 `<userDataDir>/lua/?.lua` 与 `<sharedDataDir>/lua/?.lua`，并在启动时尝试执行
  `<user>/rime.lua` 或 `<shared>/rime.lua`（都没有只打一条 INFO，不致命）。

## 2. 关键坑：`@name` 不会自动 require，必须写 `@*name`

读 `third_party/src/librime-1.18.0/plugins/lua/src/lua_gears.h`：

```cpp
T* Create(const Ticket &a) {
  Ticket t(a.engine, a.name_space, a.name_space);   // klass 被替换成 name_space
  return new T(t, lua_.get());
}
```

于是 `lua_translator@date` 在 `raw_init` 里走的是 `lua_getglobal(L, "date")`，
拿到 nil → 直接 `func type error expect function`，translator 构造失败且**不报错到面板**，
表现为「敲 date 一点反应都没有」。

`lua_gears.cc:93-97` 只有 `t.klass[0] == '*'` 时才 `require(...)`：

```cpp
std::vector<std::string> _vec_klass = (t.klass[0] == '*') ?
    split_string(t.klass.substr(1), "*") : split_string(t.klass, "*");
if (t.klass[0] == '*') {
  lua_getglobal(L, "require");
  lua_pushstring(L, _vec_klass.at(0).c_str());
  ...
```

**结论：方案里要写 `lua_translator@*date`、`lua_filter@*xxx`。**

## 3. 本项目的落地方式

- 脚本随包放在 `entry/src/main/resources/rawfile/rime/lua/`（`date.lua`、`time.lua`、`aux_code.lua`），
  部署时铺到 `<filesDir>/rime-shared/lua/`。
- **vendor 插件 `rime-lua-aux-code`（MIT）**：随包只保留 `lua/aux_code.lua` 与默认码表 `aux_code/ZRM_Aux-code_4.3.txt`，**不带**插件自带的网络更新器（`aux_code_user.lua` 等联网组件不随包）；其注入块由部署期按 `hmrime/aux_code` 开关生成（`lua_filter@*aux_code` + `aux_code/dictionary` + `;`/`;;` 触发 + `speller/alphabet` 补 `;`），关闭时整块撤回，原生 aux 方案（魔然·辅筛）跳过注入。码表来源 copperay/ZRM_Aux-code，许可说明见随包 NOTICE。
- 不改官方 schema（会被 `tools/update-rime-data.ps1` 覆盖），改用补丁：

```yaml
# entry/src/main/resources/rawfile/rime/double_pinyin.custom.yaml
patch:
  engine/translators/+:
    - lua_translator@*date
    - lua_translator@*time
```

- `double_pinyin` / `double_pinyin_fuzhu` / `luna_pinyin` 各一份 `.custom.yaml`，并写进 `MANIFEST.json.files`。
- 改 lua 脚本或补丁后必须推进 `MANIFEST.json.dataVersion` 与 `EngineData.ets` 的 `DATA_VERSION`，
  否则共享目录不会重铺、`build/` 里的编译产物仍是旧版。

## 4. 真机验证方法

- `hdc shell 'nohup sh -c "hilog | grep HmRime > /data/local/tmp/hm.log" &'`，`hdc file recv` 取回；
  用完 `pkill -f "grep HmRime"`（会残留多个跑几小时的 grep）。
- 读日志务必 `Get-Content -Encoding UTF8`，PowerShell 默认 GBK 会把中文读成乱码。
- 扩展与设置窗口的 `filesDir` 是同一份（`/data/storage/el2/base/haps/entry/files` 映射），
  但 hdc 直接读 `/data/storage/...` 是 `Permission denied`，要从 `/data/app/el2/100/base/...` 看。

## 5. 待做

- 用户自带 lua 脚本的导入入口（方案包里的 `lua/` 目录随包导入，已在方案导入里支持）。导入 zip 的 `lua/` 下非 `.lua` 资源（如 `.txt`/`.json`）也会落到 `rime-user/lua/`；`ProbeLua` 自检现含 processor/segmentor。
- `rime.lua` 全局函数注入（现在每个脚本各自 `return` 函数，没用 `rime.lua`）。