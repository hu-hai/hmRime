#!/usr/bin/env python3
"""把 essay.txt 的高频多字词合成进 luna_pinyin.dict.yaml（词组输入质量）。

背景（2026-12-10 实测）：
  上游 luna_pinyin.dict.yaml 只有 70,740 条，单字 48,965、多字 21,775，
  而多字词里几乎没有「你好/中国/我们/世界/工作」这类现代口语常用双字词
  （只有 中国内地/中国银行 之类的长词）。所以打 nihao 只剩单字候选。
  essay.txt 有 442,685 条带词频的词，正好补这一块：
  schema 里 use_preset_vocabulary: true 时 librime 也用 essay 做词频加成，
  但那只能给「词库里已有的词」加权，不会凭空造出词条——所以必须写进 dict。

做法：
  1. 从现有 dict 的单字条目取「字 -> 读音」（每字可能多音，按权重排序，
     每个字最多取 2 个读音）；
  2. essay 里出现次数 >= --min-freq 的词，按字拼出拼音（多音字组合全给，
     最多 8 种拼法，例如 了解 同时有 "le jie" 和 "liao jie"）；
  3. 已有的词条保持原样（不覆盖既有权重），新词写入后按拼音排序，
     文件头写明来源，便于 review 和复现。

用法：
  python tools/build-word-dict.py                 # 就地重写 luna_pinyin.dict.yaml
  python tools/build-word-dict.py --min-freq 2000 # 阈值调高，文件更小
  python tools/build-word-dict.py --dry-run       # 只打印统计，不写文件

注意：生成后的体积/部署耗时关系见 tools/verify-dict-weights.py 与
docs/配置兼容性审计.md 里的测量记录；改完必须重跑
`node tools/gen-manifest.js --bump`（prebuild 索引也需要重做）。
"""
import argparse
import collections
import itertools
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_BASE = os.path.join(ROOT, 'entry/src/main/resources/rawfile/rime/luna_pinyin.dict.yaml')
DEFAULT_ESSAY = os.path.join(ROOT, 'entry/src/main/resources/rawfile/rime/essay.txt')

MAX_READINGS_PER_CHAR = 2
MAX_SPELLINGS_PER_WORD = 8


def parse_weight(text):
    """权重既可能是整数，也可能是 '99.93%' 这种百分比（上游 dict 两种都出现过）。"""
    text = text.strip()
    if text.endswith('%'):
        try:
            return float(text[:-1])
        except ValueError:
            return 0.0
    try:
        return int(text)
    except ValueError:
        try:
            return float(text)
        except ValueError:
            return 0.0


def read_dict(path):
    """返回 (header_lines, entries[(word, spelling, weight_str)])。"""
    with open(path, encoding='utf-8') as f:
        lines = f.read().splitlines()
    try:
        sep = lines.index('...')
    except ValueError:
        sys.exit(f'{path}: 找不到元数据结束标记 "..."')
    header = lines[: sep + 1]
    entries = []
    for idx, line in enumerate(lines[sep + 1:], start=sep + 2):
        if not line.strip() or line.startswith('#'):
            continue
        parts = line.split('\t')
        if len(parts) < 2:
            print(f'{path}:{idx}: 跳过无法解析的行 {line!r}', file=sys.stderr)
            continue
        word, spelling = parts[0], parts[1]
        weight = parts[2] if len(parts) > 2 else '0'
        entries.append((word, spelling, weight))
    return header, entries


def build_char_readings(entries):
    """字 -> [读音...]，按字权重从高到低；只保留 len(word)==1 的条目。"""
    readings = collections.defaultdict(dict)  # char -> {spelling: best_weight}
    for word, spelling, weight in entries:
        if len(word) != 1:
            continue
        w = parse_weight(weight)
        cur = readings[word].get(spelling)
        if cur is None or w > cur:
            readings[word][spelling] = w
    out = {}
    for char, spellings in readings.items():
        ordered = sorted(spellings.items(), key=lambda kv: -kv[1])
        out[char] = [s for s, _ in ordered[:MAX_READINGS_PER_CHAR]]
    return out


def read_essay(path):
    words = {}
    with open(path, encoding='utf-8') as f:
        for line in f:
            line = line.rstrip('\n')
            if not line:
                continue
            parts = line.split('\t')
            if len(parts) < 2:
                continue
            word = parts[0].strip()
            try:
                freq = int(parts[1].strip())
            except ValueError:
                continue
            if word and freq > 0:
                words[word] = max(words.get(word, 0), freq)
    return words


def spellings_for(word, char_readings, max_len):
    if not (2 <= len(word) <= max_len):
        return []
    options = []
    for ch in word:
        rs = char_readings.get(ch)
        if not rs:
            return []
        options.append(rs)
    out = []
    for combo in itertools.islice(itertools.product(*options), MAX_SPELLINGS_PER_WORD):
        out.append(' '.join(combo))
    return out


HEADER_MARK = '# ==== 由 tools/build-word-dict.py 合成 ===='


def strip_previous_generated(header):
    """重复运行时，去掉上一轮生成说明，避免文件头越堆越长。"""
    out = []
    skipping = False
    for line in header:
        if line.startswith(HEADER_MARK):
            skipping = True
            continue
        if skipping and line.startswith('#') and line.strip() == '#':
            skipping = False
        if not skipping:
            out.append(line)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--base', default=DEFAULT_BASE)
    ap.add_argument('--essay', default=DEFAULT_ESSAY)
    ap.add_argument('--min-freq', type=int, default=1000)
    ap.add_argument('--max-len', type=int, default=6)
    ap.add_argument('--dry-run', action='store_true')
    args = ap.parse_args()

    header, entries = read_dict(args.base)
    char_readings = build_char_readings(entries)
    essay = read_essay(args.essay)

    existing_spellings = set()
    existing_words = set()
    for word, spelling, _ in entries:
        existing_words.add(word)
        existing_spellings.add((word, spelling))

    added = []
    skipped_no_reading = 0
    for word, freq in essay.items():
        if freq < args.min_freq:
            continue
        if word in existing_words:
            continue
        spellings = spellings_for(word, char_readings, args.max_len)
        if not spellings:
            skipped_no_reading += 1
            continue
        for spelling in spellings:
            if (word, spelling) in existing_spellings:
                continue
            existing_spellings.add((word, spelling))
            added.append((word, spelling, str(freq)))

    added.sort(key=lambda e: (e[1], e[0]))

    multi_words = sum(1 for w, _, _ in entries if len(w) > 1) + len(added)
    print(f'原词条 {len(entries)}（多字 {sum(1 for w, _, _ in entries if len(w) > 1)}），'
          f'新增 {len(added)}（多字词 {len({w for w, _, _ in added})} 个），'
          f'合计 {len(entries) + len(added)}（多字 {multi_words}）；'
          f'essay 中无读音而跳过 {skipped_no_reading} 词')
    if args.dry_run:
        for sample in ('你好', '中国', '我们', '世界', '工作'):
            hits = [(w, s) for w, s, _ in added if w == sample]
            print(f'  {sample}: {hits[:3] if hits else "（原本已有或未生成）"}')
        return 0

    note = [
        HEADER_MARK,
        f'# 由 tools/build-word-dict.py 从 essay.txt 合成多字词：',
        f'#   基础词库 {os.path.basename(args.base)} + essay.txt（出现次数 >= {args.min_freq}）',
        f'#   词条 {len(entries)} -> {len(entries) + len(added)}，新增 {len(added)} 条',
        f'#   字音取自基础词库单字条目（每字最多 {MAX_READINGS_PER_CHAR} 个读音，',
        f'#   多音字按拼法展开，单词最多 {MAX_SPELLINGS_PER_WORD} 种），权重=essay 词频。',
        '#   限制：字音是「按字查」，不是「按词查」，个别词的多音字可能不准；',
        '#   调整阈值或重新生成后，必须重跑 node tools/gen-manifest.js --bump。',
        '#',
    ]
    header = strip_previous_generated(header)
    # 说明放在元数据之前（元数据必须以 --- 开头、... 结尾，中间不能插注释块太大）。
    first_meta = header.index('---')
    new_header = header[:first_meta] + note + header[first_meta:]

    lines = list(new_header)
    for word, spelling, weight in entries:
        lines.append(f'{word}\t{spelling}\t{weight}')
    for word, spelling, weight in added:
        lines.append(f'{word}\t{spelling}\t{weight}')
    with open(args.base, 'w', encoding='utf-8', newline='\n') as f:
        f.write('\n'.join(lines) + '\n')
    print(f'已写入 {args.base}')
    return 0


if __name__ == '__main__':
    sys.exit(main())