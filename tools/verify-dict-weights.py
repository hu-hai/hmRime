#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""校验 luna_pinyin.dict.yaml 的词频权重改动（tools/add-dict-weights.py 的配套验收）。

检查项：
  1. 结构：正文每行都是 3 列；第三列是 1..300000 的整数，或 `NN.NN%` 相对权重；
     yaml 头（到 `...` 为止）与 git HEAD 完全一致。
  2. 词条零增删：正文 (词, 码) 多重集合与 git HEAD 完全一致（只允许加第三列）。
  3. 排序断言（按 librime 的 by_weight 语义模拟）：给定时，模拟结果里
       你好(ni hao)、中国/中國(zhong guo)、谢谢/謝謝(xie xie)、我们/我們(wo men)
     必须排在前 2 位。
     模拟要点（与 third_party/src/librime-1.18.0/src/rime/dict/entry_collector.cc 一致）：
       - dict 行：第三列是数字 → 绝对权重；是 `pct%` → essay_freq * pct/100。
       - 预设词表：essay.txt 里未出现在 dict 的整词，在 Finish() 阶段补入，
         权重 = essay 词频；码由单字的拼音码拼出（本项目 dict 码用空格分音节）。
     注意：这 4 个词不是 dict.yaml 词条（词库是 CC-CEDICT 繁体为主，无「你好」
     这类简体常用词），它们只能来自 essay 预设词表，所以是「不改 dict 不加权重
     也应当在 1-2 位」的回归断言。
用法:
  python tools/verify-dict-weights.py [--dict PATH] [--ref-dict PATH]
退出码 0 = 全部通过。
"""

import argparse
import os
import re
import subprocess
import sys
from collections import Counter

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DICT_REL = "entry/src/main/resources/rawfile/rime/luna_pinyin.dict.yaml"
ESSAY = os.path.join(ROOT, "entry/src/main/resources/rawfile/rime/essay.txt")
MAX_WEIGHT = 300000
PCT_RE = re.compile(r"^\d+(?:\.\d+)?%$")

# (显示名, 码, 可接受的词形)
ASSERTS = [
    ("你好", "ni hao", ("你好",)),
    ("中国", "zhong guo", ("中国", "中國")),
    ("谢谢", "xie xie", ("谢谢", "謝謝")),
    ("我们", "wo men", ("我们", "我們")),
]


def split_dict(text):
    lines = text.split("\n")
    for i, line in enumerate(lines):
        if line.strip() == "...":
            return lines[: i + 1], lines[i + 1:]
    raise SystemExit("找不到 yaml 头结束标记 `...`")


def load_essay(path):
    freq = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            c = line.rstrip("\n").split("\t")
            if len(c) >= 2 and c[1].isdigit():
                freq[c[0]] = int(c[1])
    return freq


def parse_body(rows, where, require_weight=True):
    """-> (entry list [(word, code, weight_or_None, pct_or_None)], errors)"""
    entries = []
    errors = []
    for line in rows:
        if not line.strip() or line.startswith("#"):
            continue
        cols = line.split("\t")
        if require_weight and len(cols) != 3:
            errors.append(f"{where}: 列数 {len(cols)} != 3: {line[:60]!r}")
            continue
        if len(cols) == 2:
            # 对照 HEAD 时允许两列（未加权）；只比较 (词, 码)
            entries.append((cols[0], cols[1], None, None))
            continue
        if len(cols) != 3:
            errors.append(f"{where}: 列数 {len(cols)} 不是 2/3: {line[:60]!r}")
            continue
        word, code, w = cols
        if PCT_RE.match(w):
            entries.append((word, code, None, float(w[:-1])))
        else:
            try:
                v = int(w)
            except ValueError:
                errors.append(f"{where}: 权重不是整数: {line[:60]!r}")
                continue
            # 上限按 librime 习惯区间；下限允许 0：原始文件里本就有
            # `繰 zao 0` 这行绝对权重 0（不是本次改动引入的），
            # librime 允许 0，表示该读音概率为 0。
            if not (0 <= v <= MAX_WEIGHT):
                errors.append(f"{where}: 权重越界 {v}: {word}")
            entries.append((word, code, v, None))
    return entries, errors


def git_head_text(rel):
    out = subprocess.run(
        ["git", "-c", "safe.directory=" + ROOT.replace("\\", "/"), "show", "HEAD:" + rel],
        cwd=ROOT, capture_output=True, check=True)
    return out.stdout.decode("utf-8-sig")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dict", default=os.path.join(ROOT, DICT_REL))
    args = ap.parse_args()

    with open(args.dict, "rb") as f:
        raw = f.read()
    if raw.startswith(b"\xef\xbb\xbf"):
        raw = raw[3:]
    text = raw.decode("utf-8")
    head, body = split_dict(text)
    essay = load_essay(ESSAY)

    ref_head, ref_body = split_dict(git_head_text(DICT_REL))
    fail = 0

    # 1. 头一致
    if head != ref_head:
        print("[FAIL] yaml 头与 git HEAD 不一致")
        fail += 1
    else:
        print("[ok] yaml 头（含 sort/use_preset_vocabulary）与 git HEAD 一致")

    # 2. 结构
    entries, errors = parse_body(body, "dict")
    ref_entries, ref_errors = parse_body(ref_body, "HEAD:dict", require_weight=False)
    if ref_errors:
        print("[FAIL] HEAD 版本解析异常:", ref_errors[:3])
        fail += 1
    for e in errors[:10]:
        print("[FAIL]", e)
    if errors:
        fail += len(errors)
    pct_rows = sum(1 for e in entries if e[3] is not None)
    print(f"[ok] 正文 {len(entries)} 行均可解析（绝对权重 {len(entries) - pct_rows}，"
          f"`%` 相对权重 {pct_rows}）" if not errors else "[FAIL] 正文解析有错")

    # 3. 词条零增删
    got = Counter((w, code) for w, code, _, _ in entries)
    want = Counter((w, code) for w, code, _, _ in ref_entries)
    if got != want:
        added = list((got - want).elements())[:5]
        removed = list((want - got).elements())[:5]
        print(f"[FAIL] 词条集合变了：+{added} -{removed}")
        fail += 1
    else:
        print(f"[ok] 词条零增删 / 拼音码零改动（{len(got)} 个不同 (词,码)）")

    # 4. 排序断言
    # 单字 -> 码：取该字权重最高的读音（pct 行按 essay*pct 折算）
    char_code = {}
    char_best = {}
    for w, code, abs_w, pct in entries:
        if len(w) != 1:
            continue
        eff = abs_w if abs_w is not None else essay.get(w, 0) * (pct or 0) / 100.0
        if eff >= char_best.get(w, -1):
            char_best[w] = eff
            char_code[w] = code

    by_code = {}
    for w, code, abs_w, pct in entries:
        by_code.setdefault(code, []).append(w)
    dict_words = {w for w, _, _, _ in entries}
    # 预设词表补入：essay 里未出现在 dict 的整词
    preset = {}
    for w, f in essay.items():
        if w in dict_words or len(w) < 2 or len(w) > 4:
            continue
        codes = [char_code.get(ch) for ch in w]
        if any(c is None for c in codes):
            continue
        preset.setdefault(" ".join(codes), []).append((w, f))

    for name, code, forms in ASSERTS:
        cands = []
        for w, c, abs_w, pct in entries:
            if c != code:
                continue
            if abs_w is not None:
                cands.append((abs_w, w))
            else:
                cands.append((essay.get(w, 0) * (pct or 0) / 100.0, w))
        for w, f in preset.get(code, []):
            cands.append((f, w))
        cands.sort(key=lambda x: -x[0])  # 稳定排序：同分保持 dict 顺序
        top = [w for _, w in cands[:5]]
        hit = next((i for i, w in enumerate(top[:2]) if w in forms), None)
        if hit is None:
            print(f"[FAIL] {name} ({code}) 不在前 2：{top}")
            fail += 1
        else:
            print(f"[ok] {name} ({code}) 第 {hit + 1} 位，前 5：{' '.join(top)}")
        if not cands:
            print(f"[FAIL] {name} ({code}) 没有任何候选")
            fail += 1

    # 5. 统计
    ws = [e[2] for e in entries if e[2] is not None]
    floor = sum(1 for w in ws if w == 1)
    print(f"[info] 绝对权重条目 {len(ws)}：区间 {min(ws)}..{max(ws)}，"
          f"=1（无词频信号）{floor} 条 = {100.0 * floor / len(ws):.1f}%")
    print(f"[info] dict.yaml {len(raw)} 字节")
    print("RESULT:", "PASS" if fail == 0 else f"FAIL ({fail})")
    return 0 if fail == 0 else 1


if __name__ == "__main__":
    sys.exit(main())