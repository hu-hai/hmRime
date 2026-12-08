#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""候选排序基线（离线近似 librime 的打分）。

两个用途：
  1. 决定 essay.txt（5.8MB 词频表）要不要裁剪、裁到什么程度——它是包体最大的一块；
  2. 在真机验证前先有一个可重复的「候选质量」基线，避免靠手感争论。

背景事实（已核实）：
  · luna_pinyin.dict.yaml 是「单字 → 拼音码」的 TSV（70,740 条，无多字词）；
  · 多字词来自 essay.txt（schema 里 use_preset_vocabulary: true），librime 用单字表
    把词条拼成拼音码后参与匹配；
  · 因此本脚本先建单字拼音表，再把 essay 词条拼码建索引，最后按
    score = essay_freq（+ 同码单字的词库权重）排序，近似 table_translator 的效果。

用法：
  python scripts/candidate-baseline.py
  python scripts/candidate-baseline.py --essay-limit 200000
  python scripts/candidate-baseline.py --no-essay
"""

import argparse
import io
import os
import sys

BASE = os.path.join('entry', 'src', 'main', 'resources', 'rawfile', 'rime')
DICT = os.path.join(BASE, 'luna_pinyin.dict.yaml')
ESSAY = os.path.join(BASE, 'essay.txt')

QUERIES = ['nihao', 'zhongguo', 'woshi', 'shurufa', 'jintian', 'xiexie', 'gongzuo', 'beijing']


def load_dict(path):
    entries = []
    in_body = False
    with io.open(path, encoding='utf-8') as fh:
        for line in fh:
            line = line.rstrip('\n')
            if not in_body:
                if line.strip() == '...':
                    in_body = True
                continue
            if not line or line.startswith('#'):
                continue
            parts = line.split('\t')
            if len(parts) < 2:
                continue
            try:
                weight = float(parts[2]) if len(parts) > 2 else 0.0
            except ValueError:
                weight = 0.0
            entries.append((parts[0], parts[1], weight))
    return entries


def load_essay(path, limit=None):
    freq = {}
    with io.open(path, encoding='utf-8') as fh:
        for i, line in enumerate(fh):
            if limit is not None and i >= limit:
                break
            line = line.rstrip('\n')
            if not line:
                continue
            parts = line.split('\t')
            if len(parts) < 2:
                continue
            try:
                freq[parts[0]] = float(parts[1])
            except ValueError:
                continue
    return freq


def build_char_pinyin(entries):
    table = {}
    for text, code, _w in entries:
        if len(text) == 1 and text not in table:
            table[text] = code
    return table


def essay_index(freq, charpy, maxlen=5):
    index = {}
    for word, f in freq.items():
        if not (2 <= len(word) <= maxlen):
            continue
        parts = []
        ok = True
        for ch in word:
            code = charpy.get(ch)
            if not code:
                ok = False
                break
            parts.append(code)
        if not ok:
            continue
        index.setdefault(''.join(parts), []).append((word, f))
    return index


def rank(entries, freq, query, k=1.0, topn=5, index=None):
    hits = []
    if index is not None:
        for word, f in index.get(query, []):
            hits.append((f * k, len(word), word))
    for text, code, weight in entries:
        if code == query:
            hits.append((weight + freq.get(text, 0.0) * k, len(text), text))
    hits.sort(key=lambda x: (-x[0], -x[1], x[2]))
    out = []
    for _s, _l, w in hits:
        if w not in out:
            out.append(w)
    return out[:topn]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--essay-limit', type=int, default=None, help='只用 essay 前 N 行')
    ap.add_argument('--no-essay', action='store_true', help='完全不用 essay')
    ap.add_argument('--top', type=int, default=5)
    ap.add_argument('--out', default=None, help='把结果写成 UTF-8 文件（控制台编码不稳时用）')
    args = ap.parse_args()

    entries = load_dict(DICT)
    charpy = build_char_pinyin(entries)
    if args.no_essay:
        freq = {}
        index = {}
        label = '无 essay'
    else:
        freq = load_essay(ESSAY, args.essay_limit)
        index = essay_index(freq, charpy)
        label = 'essay 全量' if args.essay_limit is None else 'essay 前 %d 行' % args.essay_limit

    lines = ['词库条目 %d，词频条目 %d，可拼码词条 %d，模式：%s'
             % (len(entries), len(freq), len(index), label), '']
    for q in QUERIES:
        got = rank(entries, freq, q, topn=args.top, index=index)
        lines.append('%-10s -> %s' % (q, '  '.join(got) if got else '(无候选)'))
    text = '\n'.join(lines)
    if args.out:
        with io.open(args.out, 'w', encoding='utf-8') as fh:
            fh.write(text + '\n')
        print('written', args.out)
    else:
        print(text)
    return 0


if __name__ == '__main__':
    sys.exit(main())