#!/usr/bin/env python3
"""方案包 zip 条目名分流的等价测试（不装设备、不依赖 ArkTS）。

对应实现：entry/src/main/ets/common/SchemeImport.ets 里的
  normRel / safeRel / safeLuaRel / isDeployInput / extractZip
这里按同样的规则重写一遍，喂「解压后磁盘上的条目名」进去，断言 lua 与方案文件各自落到哪。

为什么需要：Windows 的 System.IO.Compression.ZipFile.CreateFromDirectory 用 `\\` 当分隔符，
解压出来不是目录树，而是名字里带反斜杠的扁平文件（`lua\\hmtest.lua`）。
真机上曾经因此把脚本写成了 `rime-shared/lua\\hmtest.lua` 这种怪名字，整包失效。

用法: python scripts/check-scheme-zip-routing.py
"""

import re
import sys

# ---------------------------------------------------------------- 与 TS 同规则的移植


def norm_rel(rel):
    p = rel.replace("\\", "/")
    while p.startswith("./"):
        p = p[2:]
    p = re.sub(r"/{2,}", "/", p)
    while len(p) > 1 and p.endswith("/"):
        p = p[:-1]
    return p


def safe_rel(rel):
    p = norm_rel(rel)
    if len(p) == 0 or len(p) > 512:
        return ""
    if p.startswith("/") or re.match(r"^[A-Za-z]:", p):
        return ""
    for s in p.split("/"):
        if len(s) == 0 or s in (".", ".."):
            return ""
        if ":" in s or "\0" in s:
            return ""
    return p


def safe_lua_rel(rel):
    p = safe_rel(rel)
    if len(p) == 0 or not p.lower().endswith(".lua"):
        return ""
    return p


def is_deploy_input(rel):
    low = rel.lower()
    if low.startswith("opencc/"):
        return True
    if low.endswith(".yaml") or low.endswith(".yml"):
        return True
    return low.endswith(".dict.txt")


def is_doc_file(rel):
    """随包说明文件：不算部署输入，也不提示用户去部署。"""
    base = rel[rel.rfind("/") + 1:].lower()
    return re.match(
        r"^(readme|readme\.|license|licence|copying|changelog|changes|install|usage|说明|帮助|更新)",
        base,
    ) is not None


def message_for(files, lua):
    """复现 importSchemeFiles 结尾的文案分支，返回 (needDeploy, message)。"""
    deploy = any(is_deploy_input(f) for f in files)
    bare_txt = len([n for n in files if n.lower().endswith(".txt") and not is_doc_file(n)])
    txt_note = f"另有 {bare_txt} 个 .txt；若是码表请手动点「重新部署」。" if bare_txt > 0 and not deploy else ""
    if not deploy:
        if lua:
            msg = f"已导入 lua 脚本 {len(lua)} 个（不重建码表，无需部署）。若脚本与已加载的模块同名，重启输入法后生效。"
        else:
            msg = f"已导入 {len(files)} 个文件，没有需要部署的内容。"
        msg += txt_note
    else:
        msg = f"已导入 {len(files)} 个文件，已触发部署。"
    return deploy, msg


def extract_routing(raw_entries):
    """模拟 extractZip 的分流，返回 (files, lua)。raw_entries = 解压后磁盘上的名字。"""
    entries = [{"raw": r, "rel": norm_rel(r)} for r in raw_entries]

    tops = set()
    for e in entries:
        i = e["rel"].find("/")
        tops.add(e["rel"][:i] if i > 0 else "")
    strip = ""
    if len(tops) == 1 and "" not in tops:
        strip = next(iter(tops)) + "/"
    strip_is_lua = strip.lower() == "lua/"

    files, lua_files = [], []
    for e in entries:
        if not e["rel"].startswith(strip):
            continue
        rel_raw = e["rel"][len(strip):] if strip else e["rel"]
        if len(rel_raw) == 0:
            continue
        if strip_is_lua or rel_raw.lower().startswith("lua/"):
            child = rel_raw if strip_is_lua else rel_raw[len("lua/"):]
            lua_rel = safe_lua_rel(child)
            if len(lua_rel) == 0:
                continue
            if lua_rel not in lua_files:
                lua_files.append(lua_rel)
            continue
        rel = safe_rel(rel_raw)
        if len(rel) == 0:
            continue
        if rel not in files:
            files.append(rel)
    return files, lua_files


# ---------------------------------------------------------------- 测试用例

CASES = []


def case(name, entries, files=None, lua=None, deploy=None, msg_not_contains=None):
    CASES.append({
        "name": name, "entries": entries, "files": files, "lua": lua, "deploy": deploy,
        "msg_not_contains": msg_not_contains or [],
    })


# ① 真机复现：Windows 打的包，lua\hmtest.lua + README.txt
case(
    "① windows zip: lua\\hmtest.lua + README.txt",
    ["lua\\hmtest.lua", "README.txt"],
    files=["README.txt"],
    lua=["hmtest.lua"],
    deploy=False,  # README.txt 不是部署输入 → 纯 lua 包不得触发部署
    msg_not_contains=["已触发部署", "重新部署"],
)

# ② 方案文件不能带反斜杠：唯一顶层目录被剥掉后落到 rime-shared 根下
case(
    "② windows zip: 单顶层目录里的方案/码表",
    ["hmrime\\double_pinyin.schema.yaml", "hmrime\\luna_pinyin.dict.yaml"],
    files=["double_pinyin.schema.yaml", "luna_pinyin.dict.yaml"],
    lua=[],
    deploy=True,
)

# ②b 顶层有多个条目（无唯一顶层目录）时，名字里也不能留反斜杠
case(
    "②b windows zip: 平铺方案文件",
    ["double_pinyin.schema.yaml", "opencc\\t2s.json"],
    files=["double_pinyin.schema.yaml", "opencc/t2s.json"],
    lua=[],
    deploy=True,
)

# ③ zip-slip 仍被拒
case(
    "③ zip-slip 被拒",
    ["..\\evil.lua", "lua\\..\\..\\evil.lua", "..\\..\\etc\\passwd"],
    files=[],
    lua=[],
    deploy=False,
)

# ④ 包顶层只有 lua/（strip 会把前缀吃掉）也要落 rime-user/lua
case(
    "④ 纯 lua 包（顶层只有 lua/）",
    ["lua\\hmtest.lua", "lua\\sub\\mod.lua"],
    files=[],
    lua=["hmtest.lua", "sub/mod.lua"],
    deploy=False,
)

# ⑤ 包被一层目录包着，里面既有 lua 又有方案
case(
    "⑤ 单顶层目录: pkg/lua + pkg/*.schema.yaml",
    ["pkg\\lua\\hmtest.lua", "pkg\\hmtest.schema.yaml"],
    files=["hmtest.schema.yaml"],
    lua=["hmtest.lua"],
    deploy=True,
)

# ⑥ 同一文件两种分隔符出现 → 去重
case(
    "⑥ 重复条目去重",
    ["lua\\dup.lua", "lua/dup.lua"],
    files=[],
    lua=["dup.lua"],
    deploy=False,
)


def main():
    failed = 0
    for c in CASES:
        files, lua = extract_routing(c["entries"])
        deploy, msg = message_for(files, lua)
        bad = []
        if c["files"] is not None and files != c["files"]:
            bad.append(f"files 期望 {c['files']} 实得 {files}")
        if c["lua"] is not None and lua != c["lua"]:
            bad.append(f"lua 期望 {c['lua']} 实得 {lua}")
        if c["deploy"] is not None and deploy != c["deploy"]:
            bad.append(f"deploy 期望 {c['deploy']} 实得 {deploy}")
        for frag in c["msg_not_contains"]:
            if frag in msg:
                bad.append(f"文案不该包含 {frag!r}: {msg}")
        for n in files + lua:
            if "\\" in n:
                bad.append(f"输出名里仍有反斜杠: {n!r}")
            if n.startswith("/") or ".." in n.split("/"):
                bad.append(f"输出名越界: {n!r}")
        status = "FAIL" if bad else "ok  "
        print(f"[{status}] {c['name']}")
        print(f"        files={files} lua={lua} deploy={deploy}")
        print(f"        msg={msg}")
        for b in bad:
            print(f"        ! {b}")
        if bad:
            failed += 1
    print()
    print(f"{len(CASES) - failed}/{len(CASES)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())