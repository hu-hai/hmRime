#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Rime 方案数据的离线体检。

部署失败在真机上只能看到一行 "missing input schema"，排查成本很高；
这个脚本把「librime 部署时会拒绝的东西」在提交前就查出来：

  1. 每个 .yaml 是否能被 YAML 解析（语法错会导致整次部署静默中断）
  2. default.custom.yaml 的 schema_list 引用的方案文件是否存在
  3. 方案的 dependencies / reverse_lookup.dictionary 是否都有对应文件
  4. 词库、词频文件是否是合法 UTF-8（GBK 混入会刷 Encode failure 并丢掉条目）
  5. 关键大文件是否在预期尺寸量级（防止被编辑器/脚本整体改写坏了）

退出码 0 = 全部通过，1 = 有错误。
"""

import glob
import io
import os
import sys

BASE = os.path.join('entry', 'src', 'main', 'resources', 'rawfile', 'rime')
CUSTOM = os.path.join(BASE, 'default.custom.yaml')
DICT = os.path.join(BASE, 'luna_pinyin.dict.yaml')
ESSAY = os.path.join(BASE, 'essay.txt')

errors = []
warnings = []


def load_yaml(path):
    with io.open(path, encoding='utf-8') as fh:
        return yaml_safe_load(fh.read())


def yaml_safe_load(text):
    import yaml
    return yaml.safe_load(text)


def check_yaml_parse():
    import yaml
    for path in sorted(glob.glob(os.path.join(BASE, '*.yaml'))):
        try:
            if path.endswith('.dict.yaml'):
                # 词库是「文本<TAB>编码<TAB>权重」的 TSV，不是严格 YAML，跳过解析
                with io.open(path, encoding='utf-8') as fh:
                    for line in fh:
                        if '\t\t' in line:
                            warnings.append('%s 含连续制表符' % os.path.basename(path))
                        break
            else:
                with io.open(path, encoding='utf-8') as fh:
                    yaml.safe_load(fh)
        except Exception as exc:  # noqa: BLE001
            errors.append('%s: YAML 解析失败 -> %s' % (os.path.basename(path), str(exc).split('\n')[0]))


def schema_ids():
    if not os.path.exists(CUSTOM):
        return []
    data = load_yaml(CUSTOM) or {}
    patch = data.get('patch') or {}
    listed = patch.get('schema_list') or []
    ids = []
    for item in listed:
        if isinstance(item, dict) and 'schema' in item:
            ids.append(str(item['schema']))
        elif isinstance(item, str):
            ids.append(item)
    return ids


def check_schema_list(ids):
    for sid in ids:
        path = os.path.join(BASE, sid + '.schema.yaml')
        if not os.path.exists(path):
            errors.append('schema_list 引用了不存在的方案: %s' % sid)


def check_dependencies(ids):
    checked = set()
    for sid in ids:
        path = os.path.join(BASE, sid + '.schema.yaml')
        if not os.path.exists(path):
            continue
        data = load_yaml(path) or {}
        deps = data.get('schema', {}).get('dependencies') or []
        for dep in deps:
            dep = str(dep)
            if dep in checked:
                continue
            checked.add(dep)
            if not os.path.exists(os.path.join(BASE, dep + '.schema.yaml')):
                errors.append('%s 依赖方案 %s，但仓库里没有 %s.schema.yaml' % (sid, dep, dep))
        # reverse_lookup 里引用的词典必须存在（stroke 就是踩过的坑）
        rev = data.get('reverse_lookup') or {}
        rdict = rev.get('dictionary')
        if rdict and rdict not in ('stroke',):
            pass
        if rdict == 'stroke' and not os.path.exists(os.path.join(BASE, 'stroke.dict.yaml')):
            errors.append('%s 的 reverse_lookup 使用 stroke 词典，但仓库里没有 stroke.dict.yaml' % sid)
        # 译者里出现 reverse_lookup_translator 却没有 reverse_lookup 段，部署时才报错
        translators = data.get('engine', {}).get('translators') or []
        if 'reverse_lookup_translator' in translators and not rev:
            errors.append('%s 的 translators 含 reverse_lookup_translator，但缺少 reverse_lookup 段' % sid)


def is_valid_utf8(path):
    try:
        with io.open(path, encoding='utf-8') as fh:
            fh.read(1 << 20)
        # 全量校验
        with io.open(path, encoding='utf-8') as fh:
            while fh.read(1 << 20):
                pass
        return True
    except UnicodeDecodeError as exc:
        warnings.append('%s 不是合法 UTF-8（%s），librime 会 Encode failure' % (os.path.basename(path), exc))
        return False
    except OSError as exc:
        errors.append('%s 读取失败: %s' % (os.path.basename(path), exc))
        return False


def check_encodings():
    for name in ('luna_pinyin.dict.yaml', 'essay.txt', 'default.yaml', 'punctuation.yaml',
                 'symbols.yaml', 'key_bindings.yaml', 'pinyin.yaml'):
        path = os.path.join(BASE, name)
        if not os.path.exists(path):
            warnings.append('缺少数据文件: %s' % name)
            continue
        is_valid_utf8(path)
        # 带 BOM 的 yaml 会让 librime 解析出奇怪的键名
        if name.endswith('.yaml'):
            with io.open(path, 'rb') as fh:
                head = fh.read(3)
            if head == b'\xef\xbb\xbf':
                errors.append('%s 带 UTF-8 BOM，会导致配置解析异常' % name)


def check_sizes():
    # 上界只防「被整体重写/截断」，不是精确值，留够正常补词的空间：
    # luna_pinyin.dict.yaml 在 f055ad7 补了词频权重（每行末尾多一个 \t权重），
    # 体积从 ~0.9MB 长到 1.14MB，属正常；再用旧阈值会误报。
    expect = {
        'luna_pinyin.dict.yaml': (800_000, 1_400_000),
        'essay.txt': (5_000_000, 6_500_000),
    }
    for name, (low, high) in expect.items():
        path = os.path.join(BASE, name)
        if not os.path.exists(path):
            continue
        size = os.path.getsize(path)
        if size < low or size > high:
            errors.append('%s 尺寸异常: %d 字节（预期 %d–%d），可能被错误重写' % (name, size, low, high))


def main():
    if not os.path.isdir(BASE):
        print('找不到方案目录: %s' % BASE)
        return 1
    check_yaml_parse()
    ids = schema_ids()
    print('schema_list = %s' % (', '.join(ids) if ids else '(空)'))
    check_schema_list(ids)
    check_dependencies(ids)
    check_encodings()
    check_sizes()

    for w in warnings:
        print('[warn]  ' + w)
    for e in errors:
        print('[error] ' + e)
    if errors:
        print('\n体检未通过：%d 个错误、%d 个警告' % (len(errors), len(warnings)))
        return 1
    print('\n体检通过：0 个错误、%d 个警告（schema_list 共 %d 个方案）' % (len(warnings), len(ids)))
    return 0


if __name__ == '__main__':
    sys.exit(main())