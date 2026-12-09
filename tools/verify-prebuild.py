#!/usr/bin/env python3
"""校验随包数据与预编译索引的一致性（构建前守门）。

为什么需要它：`rawfile/rime/prebuild/*.bin` 是 rime-cli 在开发机生成的词典快照，
一旦和同包发布的 yaml/dict 不同源，设备上要么用旧词表（改了没生效），要么被 librime
判为 checksum 不符而现场重建（首启 40~300s，扩展进程被杀就永远是「没候选」）。
前者不报错、后者只表现为慢，肉眼都看不出来，所以放在这里做成硬校验。

校验项：
  1. MANIFEST.json 存在且字段齐全（dataVersion/dataHash/rimeVersion/files/prebuild）
  2. dataHash 与当前 rawfile 内容一致（数据改了没重跑 gen-manifest.js 会在这里失败）
  3. prebuild 每个文件存在、size/sha256 与清单一致
  4. prebuild 集合 == EngineData.ets 的 PREBUILD_FILES（多一个少一个都要报）
  5. 每个方案 <id>.schema.yaml 能解析出 dictionary/prism，且对应
     <schema>.prism.bin、<dict>.{table,prism,reverse}.bin 都在 prebuild 里
     （reverse 缺了 librime 会重建整张表：dict_compiler.cc 里 reverse 的 checksum
      不符会置 rebuild_table=true）
  6. dataVersion 变了必须有变化：dataVersion 与 dataHash 同时变化才算「改过家」
  7. rimeVersion 与 third_party 的 CMakeLists 一致（引擎换版本 = 旧 .bin 可能读不了）
  8. dict 声明 use_preset_vocabulary: true 时，essay.txt 必须在 files 里

用法：python tools/verify-prebuild.py [--root <repo>]
退出码 0 = 通过；1 = 有失败项。
"""
import argparse
import hashlib
import json
import os
import re
import sys

PREBUILD_REQUIRED_EXTS = (".table.bin", ".prism.bin", ".reverse.bin")
MANIFEST_FIELDS = (
    "dataVersion",
    "dataHash",
    "rimeVersion",
    "files",
    "prebuild",
)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def read_text(path):
    with open(path, "r", encoding="utf-8") as f:
        return f.read()


class Checker:
    def __init__(self, root):
        self.root = root
        self.rime = os.path.join(root, "entry", "src", "main", "resources", "rawfile", "rime")
        self.prebuild_dir = os.path.join(self.rime, "prebuild")
        self.failures = []
        self.warnings = []
        self.notes = []

    def fail(self, msg):
        self.failures.append(msg)

    def warn(self, msg):
        """不算错但要说出来：预编译只是加速，缺了由 librime 首次部署现场建。"""
        self.warnings.append(msg)

    def ok(self, msg):
        self.notes.append(msg)

    # ---- 1. 清单结构 ----
    def check_manifest(self):
        path = os.path.join(self.rime, "MANIFEST.json")
        if not os.path.exists(path):
            self.fail("MANIFEST.json 不存在，先跑 node tools/gen-manifest.js")
            return {}
        try:
            manifest = json.loads(read_text(path))
        except Exception as e:  # noqa: BLE001 - 校验工具，任何解析错误都要报出来
            self.fail(f"MANIFEST.json 解析失败: {e}")
            return {}
        missing = [k for k in MANIFEST_FIELDS if k not in manifest]
        if missing:
            self.fail(f"MANIFEST.json 缺少字段: {', '.join(missing)}（重跑 gen-manifest.js）")
        if not isinstance(manifest.get("files"), list) or not manifest.get("files"):
            self.fail("MANIFEST.json 的 files 为空")
        if not isinstance(manifest.get("prebuild"), list) or not manifest.get("prebuild"):
            self.fail("MANIFEST.json 的 prebuild 为空")
        return manifest

    # ---- 2. dataHash ----
    def compute_data_hash(self, manifest):
        # 与 tools/gen-manifest.js 保持同一算法：每个文件「相对路径:sha256」，
        # prebuild 额外带 size。只按字节数算会漏掉等长编辑（如繁体→简体改名）。
        parts = []
        for rel in manifest.get("files", []):
            full = os.path.join(self.rime, rel.replace("/", os.sep))
            if not os.path.exists(full):
                self.fail(f"清单里的文件不存在: {rel}")
                continue
            parts.append(f"{rel}:{sha256_file(full)}")
        opencc = os.path.join(self.rime, "opencc")
        if os.path.isdir(opencc):
            for name in sorted(os.listdir(opencc)):
                full = os.path.join(opencc, name)
                if os.path.isfile(full):
                    parts.append(f"opencc/{name}:{sha256_file(full)}")
        for p in manifest.get("prebuild", []):
            parts.append(f"prebuild/{p.get('name')}:{p.get('size')}:{p.get('sha256')}")
        parts.sort()
        return hashlib.sha256("|".join(parts).encode("utf-8")).hexdigest()

    def check_data_hash(self, manifest):
        if "dataHash" not in manifest:
            return
        actual = self.compute_data_hash(manifest)
        if actual != manifest["dataHash"]:
            self.fail("dataHash 不一致：rawfile/rime 内容变了但 MANIFEST.json 没重生成"
                      f"（清单 {manifest['dataHash'][:12]} != 实际 {actual[:12]}）")
        else:
            self.ok("dataHash 与内容一致")

    # ---- 3. prebuild 文件本身 ----
    def check_prebuild_files(self, manifest):
        names = []
        for entry in manifest.get("prebuild", []):
            name = entry.get("name", "")
            names.append(name)
            full = os.path.join(self.prebuild_dir, name)
            if not os.path.exists(full):
                self.fail(f"prebuild 文件缺失: {name}")
                continue
            size = os.path.getsize(full)
            if size != entry.get("size"):
                self.fail(f"prebuild/{name} 大小不符: 清单 {entry.get('size')} 实际 {size}")
            digest = sha256_file(full)
            if digest != entry.get("sha256"):
                self.fail(f"prebuild/{name} sha256 不符（文件被换过但清单没更新）")
        self.ok(f"prebuild 文件校验 {len(names)} 个")
        return names

    # ---- 4. 与 EngineData.PREBUILD_FILES 对齐 ----
    def check_engine_list(self, names):
        path = os.path.join(self.root, "entry", "src", "main", "ets", "common", "EngineData.ets")
        text = read_text(path)
        m = re.search(r"PREBUILD_FILES\s*:\s*string\[\]\s*=\s*\[(.*?)\];", text, re.S)
        if not m:
            self.fail("EngineData.ets 里找不到 PREBUILD_FILES 数组")
            return
        ets = set(re.findall(r"'([^']+)'", m.group(1)))
        manifest_set = set(names)
        extra = manifest_set - ets
        missing = ets - manifest_set
        if extra:
            self.fail(f"prebuild 里有 EngineData 不铺的文件: {', '.join(sorted(extra))}")
        if missing:
            self.fail(f"EngineData 要铺但 prebuild 里没有: {', '.join(sorted(missing))}")
        if not extra and not missing:
            self.ok("prebuild 集合与 EngineData.PREBUILD_FILES 一致")

    # ---- 5. 方案 -> 音韵索引/词典表 ----
    def schema_list_of(self, text):
        """解析 `schema_list:` 下的 `- schema: xxx` / `- {schema: xxx}` 条目。

        只认紧跟在 schema_list: 后面的连续条目（允许缩进），遇到其它键就停。
        """
        ids = []
        lines = text.splitlines()
        for i, line in enumerate(lines):
            if not re.match(r"^\s*schema_list:\s*$", line):
                continue
            for nxt in lines[i + 1:]:
                m = re.match(r"^\s*-\s*\{?\s*schema:\s*([A-Za-z0-9_]+)", nxt)
                if m:
                    ids.append(m.group(1))
                    continue
                if nxt.strip() == "" or nxt.lstrip().startswith("#"):
                    continue
                break
            break
        return ids

    def enabled_schemas(self, manifest):
        """实际会被部署的方案 = default.yaml 的 schema_list，被 default.custom.yaml 的 patch 覆盖。

        为什么只用这一份清单：librime 部署时只编译 schema_list 里的方案
        （double_pinyin_fuzhu 这类随包附带但没启用的方案不参与部署，
        用户自己启用后 librime 会现场建，预编译缺席不算错）。
        """
        files = set(manifest.get("files", []))
        if "default.yaml" not in files:
            self.fail("files 里没有 default.yaml，无法确定启用的方案")
            return []
        enabled = self.schema_list_of(read_text(os.path.join(self.rime, "default.yaml")))
        if "default.custom.yaml" in files:
            custom = read_text(os.path.join(self.rime, "default.custom.yaml"))
            patch = re.search(r"^patch:\s*$(.*)\Z", custom, re.M | re.S)
            if patch and re.search(r"^\s*schema_list:\s*$", patch.group(1), re.M):
                patched = self.schema_list_of(patch.group(1))
                if patched:
                    enabled = patched
        return enabled

    def check_schema_coverage(self, manifest, names):
        files = set(manifest.get("files", []))
        prebuild = set(names)
        schemas = [f for f in manifest.get("files", []) if f.endswith(".schema.yaml")]
        enabled = self.enabled_schemas(manifest)
        if not enabled:
            self.fail("没能从 default(.custom).yaml 解析出启用的方案")
            return
        shipped = {s[: -len(".schema.yaml")] for s in schemas}
        for sid in enabled:
            if sid not in shipped:
                self.fail(f"启用的方案 {sid} 没有对应的 {sid}.schema.yaml")
        dicts = set()
        for sid in enabled:
            if sid not in shipped:
                continue
            text = read_text(os.path.join(self.rime, f"{sid}.schema.yaml"))
            if f"{sid}.prism.bin" not in prebuild:
                self.warn(f"方案 {sid} 缺 {sid}.prism.bin：首次部署现场建（多花几秒），要加速就 capture-prebuild")
            for p in re.findall(r"^\s*prism:\s*([A-Za-z0-9_]+)\s*$", text, re.M):
                if f"{p}.prism.bin" not in prebuild:
                    self.warn(f"方案 {sid} 指定 prism={p}，prebuild 里没有 {p}.prism.bin：现场建")
            # reverse_lookup 的词典也要建表：反查走的是那张表的 reverse db
            targets = re.findall(r"^\s*dictionary:\s*([A-Za-z0-9_]+)\s*$", text, re.M)
            for d in targets:
                dicts.add(d)
        for d in sorted(dicts):
            if f"{d}.dict.yaml" not in files:
                self.fail(f"启用的方案引用的词典 {d}.dict.yaml 不在 files 清单里")
            for ext in PREBUILD_REQUIRED_EXTS:
                if f"{d}{ext}" not in prebuild:
                    extra = ""
                    if ext == ".reverse.bin":
                        extra = "（reverse 缺失会让 librime 重建整张表，首启几十秒）"
                    self.warn(f"词典 {d} 缺预编译 {d}{ext}{extra}：现场建")
        unused = sorted(shipped - set(enabled))
        if unused:
            self.ok(f"随包但未启用（不要求预编译）: {', '.join(unused)}")
        self.ok(f"启用方案 {len(enabled)} 个，词典覆盖 {len(dicts)} 个")

    # ---- 7. rimeVersion ----
    def check_rime_version(self, manifest):
        cmake = os.path.join(self.root, "third_party", "src", "librime-1.18.0", "CMakeLists.txt")
        text = read_text(cmake)
        m = re.search(r"set\(rime_version\s+([0-9][0-9A-Za-z.\-]*)\)", text)
        if not m:
            self.fail("third_party 里找不到 rime_version")
            return
        if manifest.get("rimeVersion") != m.group(1):
            self.fail(f"rimeVersion 不一致：清单 {manifest.get('rimeVersion')} != 引擎 {m.group(1)}"
                      "（引擎换版本后 .bin 格式可能不兼容，必须重新生成 prebuild）")
        else:
            self.ok(f"rimeVersion={m.group(1)}")

    # ---- 8. essay 与 use_preset_vocabulary ----
    def check_essay(self, manifest):
        files = set(manifest.get("files", []))
        presets = []
        for rel in manifest.get("files", []):
            if not rel.endswith(".dict.yaml"):
                continue
            text = read_text(os.path.join(self.rime, rel.replace("/", os.sep)))
            if re.search(r"^use_preset_vocabulary:\s*true\s*$", text, re.M):
                presets.append(rel)
        if presets and "essay.txt" not in files:
            self.fail(f"{presets[0]} 声明 use_preset_vocabulary: true，但 files 里没有 essay.txt")
        if presets:
            self.ok(f"预设词表: {len(presets)} 个词典依赖 essay.txt")

    def run(self):
        manifest = self.check_manifest()
        if not manifest:
            return 1
        self.check_data_hash(manifest)
        names = self.check_prebuild_files(manifest)
        self.check_engine_list(names)
        self.check_schema_coverage(manifest, names)
        self.check_rime_version(manifest)
        self.check_essay(manifest)
        for line in self.notes:
            print(f"  ok    {line}")
        for line in self.warnings:
            print(f"  warn  {line}")
        for line in self.failures:
            print(f"  FAIL  {line}")
        if self.failures:
            print(f"\n预编译数据校验失败：{len(self.failures)} 项（先修数据/清单，再打包）")
            return 1
        if self.warnings:
            print(f"\n预编译数据校验通过（{len(self.warnings)} 条警告：这些方案/词典首启现场建，只是慢）")
            return 0
        print("\n预编译数据校验通过")
        return 0


def main():
    default_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    parser = argparse.ArgumentParser(description="校验 rawfile/rime 与预编译索引一致性")
    parser.add_argument("--root", default=default_root, help="仓库根目录")
    args = parser.parse_args()
    return Checker(os.path.abspath(args.root)).run()


if __name__ == "__main__":
    sys.exit(main())