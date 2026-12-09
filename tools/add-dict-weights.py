#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""给 luna_pinyin.dict.yaml 的每个词条补第三列权重（词频）。

背景（librime-1.18.0/src/rime/dict/entry_collector.cc:234-268 的实现）：
  - dict 行没有第三列时，若 `use_preset_vocabulary: true`，权重取 preset 词表
    （essay.txt，word\\tfreq）里的 freq；essay 里没有就是 0.0。
  - 第三列带 `%` 时是「相对权重」：weight = essay_freq * pct/100（多音字概率用）。
    这类行原样保留，不动。
  - 第三列是数字时是绝对权重，直接使用，不再查 essay。

所以本脚本只处理「两列行」：按词频补一个绝对权重，让 0 权重的词条（约 1/3，
essay 未覆盖的冷僻字/词组）不再统一沉底，且常见词排在冷僻词前面。

词频来源（许可干净，均为可再分发的 MIT/项目自带数据）：
  1. jieba dict.txt（MIT，https://github.com/fxsjy/jieba）——主源
  2. 本包自带的 essay.txt（Rime 官方 essay 词表，见 NOTICE 第 2 条）——补盲
  3. 两者都没有 → 权重 1（不给 0，0 在 librime 里等于「未知/最末」）

权重换算：weight = clamp(round(100 * sqrt(freq)), 1, 300000)
  - sqrt 压缩：词频跨 6 个数量级，压缩后仍严格单调（保序），且不会让高频词
    把长尾词按真实比例碾成 0；
  - 量级落在 librime 常见区间（实测 1..~22 万），与 preset 词表 0..480 万并置时
    不会出现某个来源系统性压过另一个来源的极端偏差。

用法:
  python tools/add-dict-weights.py [--jieba .tmp/freq/jieba-dict.txt] [--dry-run]
"""

import argparse
import math
import os
import statistics
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DICT = os.path.join(ROOT, "entry/src/main/resources/rawfile/rime/luna_pinyin.dict.yaml")
ESSAY = os.path.join(ROOT, "entry/src/main/resources/rawfile/rime/essay.txt")
JIEBA_DEFAULT = os.path.join(ROOT, ".tmp/freq/jieba-dict.txt")

MAX_WEIGHT = 300000
# 未收录词组的「组成字词频几何均值」相对真实词频系统性偏大：实测 337,292 个
# jieba 词组，真实词频 / 几何均值的中位数约 0.001（长词尤其明显），
# 故折价 1/1000 后再进 sqrt 映射，保证近似词排在「直接有词频」的词之后。
CHAR_DISCOUNT = 0.001
MIN_WEIGHT = 1
SCALE = 100.0


def load_jieba(path):
    freq = {}
    if not os.path.exists(path):
        return freq
    with open(path, encoding="utf-8") as f:
        for line in f:
            c = line.split()
            if len(c) >= 2:
                try:
                    freq[c[0]] = int(c[1])
                except ValueError:
                    pass
    return freq


def load_essay(path):
    freq = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            c = line.rstrip("\n").split("\t")
            if len(c) >= 2 and c[1].isdigit():
                freq[c[0]] = int(c[1])
    return freq


def weight_of(freq):
    if freq <= 0:
        return MIN_WEIGHT
    w = int(round(SCALE * math.sqrt(freq)))
    return max(MIN_WEIGHT, min(MAX_WEIGHT, w))


def build_char_freq(jieba, essay):
    """单字词频表（jieba 与 essay 取 max），供未收录词做组成字近似。"""
    cf = {}
    for w, f in essay.items():
        if len(w) == 1 and f > 0:
            cf[w] = max(cf.get(w, 0), f)
    for w, f in jieba.items():
        if len(w) == 1 and f > 0:
            cf[w] = max(cf.get(w, 0), f)
    return cf


def lookup(word, jieba, essay, char_freq):
    """返回 (freq, 来源)。顺序：直接词频 > 组成字词频几何均值 > 无。

    注意 jieba dict.txt 里有 freq=0 的占位条目（如部分专名），不能当作命中，
    否则会遮住 essay/字频近似，让该词拿 floor 权重。
    """
    f = jieba.get(word, 0)
    if f > 0:
        return f, "jieba"
    f = essay.get(word, 0)
    if f > 0:
        return f, "essay"
    if len(word) > 1 and all(char_freq.get(ch, 0) > 0 for ch in word):
        # 未收录词（多为冷僻词组）：用各组成字词频的几何均值近似，
        # 保证「每个字都常见」的词组优于「含生僻字」的词组，且量级仍与直接词频可比
        gm = math.exp(sum(math.log(char_freq[ch]) for ch in word) / len(word))
        return gm * CHAR_DISCOUNT, "char"
    return 0, "floor"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--jieba", default=JIEBA_DEFAULT)
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    jieba = load_jieba(args.jieba)
    essay = load_essay(ESSAY)
    if not jieba:
        print(f"! 没找到 jieba 词频表（{args.jieba}），只用 essay.txt 兜底。", file=sys.stderr)

    with open(DICT, "rb") as f:
        raw = f.read()
    had_bom = raw.startswith(b"\xef\xbb\xbf")
    text = raw.decode("utf-8-sig")
    lines = text.split("\n")
    # yaml 头 = 到单独一行 `...` 为止
    head_end = 0
    for i, line in enumerate(lines):
        if line.strip() == "...":
            head_end = i + 1
            break
    if head_end == 0:
        raise SystemExit("dict.yaml 里找不到 yaml 头结束标记 `...`")

    stats = {"jieba": 0, "essay": 0, "char": 0, "floor": 0, "pct": 0, "comment": 0, "blank": 0}
    weights = []
    char_freq = build_char_freq(jieba, essay)
    out = list(lines[:head_end])
    for line in lines[head_end:]:
        if not line.strip():
            stats["blank"] += 1
            out.append(line)
            continue
        if line.startswith("#"):
            stats["comment"] += 1
            out.append(line)
            continue
        cols = line.split("\t")
        if len(cols) >= 3:
            # 已是 `%` 相对权重（多音字概率），按 librime 语义原样保留
            stats["pct"] += 1
            out.append(line)
            continue
        if len(cols) != 2:
            out.append(line)
            continue
        word = cols[0]
        f, src = lookup(word, jieba, essay, char_freq)
        stats[src] += 1
        w = weight_of(f)
        weights.append(w)
        out.append(f"{word}\t{cols[1]}\t{w}")

    new_text = "\n".join(out)
    if had_bom:
        new_text = "\ufeff" + new_text
    total = stats["jieba"] + stats["essay"] + stats["char"] + stats["floor"]
    print(f"条目 {total + stats['pct']}：补权重 {total}（jieba {stats['jieba']}, "
          f"essay {stats['essay']}, 字频近似 {stats['char']}, floor {stats['floor']}）"
          f"+ 保留 pct {stats['pct']}")
    cov = 100.0 * (total - stats["floor"]) / max(1, total)
    print(f"覆盖率 {cov:.1f}%（jieba {100.0 * stats['jieba'] / max(1, total):.1f}%）")
    if weights:
        s = sorted(weights)
        print(f"权重区间 {s[0]}..{s[-1]}，中位 {statistics.median(s):.0f}，"
              f"p10 {s[len(s)//10]}，p90 {s[9*len(s)//10]}，"
              f"=1 的 {sum(1 for w in weights if w == 1)} 条")
    old_bytes = len(raw)
    new_bytes = len(new_text.encode("utf-8"))
    print(f"体积 {old_bytes} -> {new_bytes} 字节（{new_bytes - old_bytes:+d}, "
          f"{100.0 * (new_bytes - old_bytes) / old_bytes:+.1f}%）")
    if args.dry_run:
        print("--dry-run，未写盘")
        return 0
    with open(DICT, "wb") as f:
        f.write(new_text.encode("utf-8"))
    print(f"已写入 {DICT}")
    return 0


if __name__ == "__main__":
    sys.exit(main())