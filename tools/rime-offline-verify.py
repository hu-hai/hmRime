#!/usr/bin/env python3
"""离线用 rime.dll（librime 1.18.0，与 third_party 同版本）验证候选并测量部署耗时。

为什么能在 PC 上做：
  `.tmp/rime-cli/rime.dll` 里的 librime 版本串是 1.18.0，和仓库
  `third_party/src/librime-1.18.0` 完全一致；table/prism 的二进制格式只跟
  librime 版本、page_size 有关，与 CPU/OS 无关，所以这里部署出来的
  `*.table.bin/*.prism.bin` 可以直接当设备预置索引（tools/gen-manifest.js 会登记）。

用法：
  # 1) 用源数据部署一次并计时（写 <work>/stage/build）
  python tools/rime-offline-verify.py deploy --work .tmp/rimework --shared <src> --page-size 9

  # 2) 打一串拼音，打印前 N 个候选
  python tools/rime-offline-verify.py query --work .tmp/rimework --page-size 9 \
      nihao zhongguo women shijie gongzuo

  # 3) 一步到位：拿 rawfile 数据重建工作区、部署、查询
  python tools/rime-offline-verify.py all --work .tmp/rimework --queries nihao,zhongguo

注意：
  - 查询时会话必须能自己完成一次部署；所以 query 之前要么先跑 deploy，要么用 all。
  - page_size 必须与设置写入的 menu/page_size 一致（跟随候选数 1–9、默认 5，上限
    MAX_PAGE_SIZE=9），否则 table.bin 的 page_size 字段对不上，设备会判定索引失效并重建。
"""
import argparse
import ctypes
import ctypes.wintypes as wt
import os
import shutil
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DLL = os.path.join(ROOT, '.tmp/rime-cli/rime.dll')
RIME_EXE = os.path.join(ROOT, '.tmp/rime-cli/rime.exe')
RAWFILE = os.path.join(ROOT, 'entry/src/main/resources/rawfile/rime')

# 验收用的「词 -> 期望候选词」对照。注意必须是整词命中：
# librime 会把单字音节拼成「你哈哦」这种伪多字候选，光看 len>1 会被它骗过去。
EXPECT = {
    'nihao': ['你好', '妳好'],
    'zhongguo': ['中國', '中国'],
    'women': ['我們', '我们'],
    'shijie': ['世界'],
    'gongzuo': ['工作'],
}

RIMESESSIONID = ctypes.c_uint64
Bool = ctypes.c_int
RIME_STRUCT_INIT = lambda t: t(data_size=ctypes.sizeof(t) - ctypes.sizeof(ctypes.c_int))


class RimeTraits(ctypes.Structure):
    _fields_ = [
        ('data_size', ctypes.c_int),
        ('shared_data_dir', ctypes.c_char_p),
        ('user_data_dir', ctypes.c_char_p),
        ('distribution_name', ctypes.c_char_p),
        ('distribution_code_name', ctypes.c_char_p),
        ('distribution_version', ctypes.c_char_p),
        ('app_name', ctypes.c_char_p),
        ('modules', ctypes.POINTER(ctypes.c_char_p)),
        ('min_log_level', ctypes.c_int),
        ('log_dir', ctypes.c_char_p),
        ('prebuilt_data_dir', ctypes.c_char_p),
        ('staging_dir', ctypes.c_char_p),
    ]


class RimeComposition(ctypes.Structure):
    _fields_ = [
        ('length', ctypes.c_int), ('cursor_pos', ctypes.c_int),
        ('sel_start', ctypes.c_int), ('sel_end', ctypes.c_int),
        ('preedit', ctypes.c_char_p),
    ]


class RimeCandidate(ctypes.Structure):
    _fields_ = [('text', ctypes.c_char_p), ('comment', ctypes.c_char_p), ('reserved', ctypes.c_void_p)]


class RimeMenu(ctypes.Structure):
    _fields_ = [
        ('page_size', ctypes.c_int), ('page_no', ctypes.c_int), ('is_last_page', Bool),
        ('highlighted_candidate_index', ctypes.c_int), ('num_candidates', ctypes.c_int),
        ('candidates', ctypes.POINTER(RimeCandidate)), ('select_keys', ctypes.c_char_p),
    ]


class RimeContext(ctypes.Structure):
    _fields_ = [
        ('data_size', ctypes.c_int),
        ('composition', RimeComposition),
        ('menu', RimeMenu),
        ('commit_text_preview', ctypes.c_char_p),
        ('select_labels', ctypes.POINTER(ctypes.c_char_p)),
    ]


# RimeApi 主体是 data_size + 100 个函数指针；按索引取用（顺序见 rime_api.h 的 rime_api_t）。
API_FIELDS = [
    'setup', 'set_notification_handler', 'initialize', 'finalize', 'start_maintenance',
    'is_maintenance_mode', 'join_maintenance_thread', 'deployer_initialize', 'prebuild',
    'deploy', 'deploy_schema', 'deploy_config_file', 'sync_user_data', 'create_session',
    'find_session', 'destroy_session', 'cleanup_stale_sessions', 'cleanup_all_sessions',
    'process_key', 'commit_composition', 'clear_composition', 'get_commit', 'free_commit',
    'get_context', 'free_context', 'get_status', 'free_status', 'set_option', 'get_option',
    'set_property', 'get_property', 'get_schema_list', 'free_schema_list', 'get_current_schema',
    'select_schema',
]
TOTAL_API_FIELDS = 100  # rime_api_t 里 data_size 之后的函数指针个数（1.18.0）


class RimeApi(ctypes.Structure):
    _fields_ = [('data_size', ctypes.c_int)] + [(n, ctypes.c_void_p) for n in API_FIELDS] + \
               [(f'reserved_{i}', ctypes.c_void_p) for i in range(TOTAL_API_FIELDS - len(API_FIELDS))]


def load_api():
    dll = ctypes.CDLL(DLL)
    dll.rime_get_api.restype = ctypes.POINTER(RimeApi)
    ptr = dll.rime_get_api()
    api = ptr.contents
    expect = TOTAL_API_FIELDS * ctypes.sizeof(ctypes.c_void_p)
    if api.data_size != expect:
        print(f'WARN: RimeApi data_size={api.data_size}, 期望 {expect}（librime 版本不同？）', file=sys.stderr)
    return dll, api


def fn(api, name, restype, argtypes):
    f = ctypes.CFUNCTYPE(restype, *argtypes)(api.__getattribute__(name))
    return f


class Engine:
    def __init__(self, shared, user, page_size=9, log_level=2, schema='luna_pinyin'):
        self.dll, self.api = load_api()
        self.traits = RIME_STRUCT_INIT(RimeTraits)
        self.traits.shared_data_dir = str(shared).encode()
        self.traits.user_data_dir = str(user).encode()
        self.traits.distribution_name = b'Rime'
        self.traits.distribution_code_name = b'hmrime-offline'
        self.traits.distribution_version = b'1.18.0'
        self.traits.app_name = b'rime.hmrime'
        self.traits.min_log_level = log_level
        self.traits.log_dir = b''
        self.setup = fn(self.api, 'setup', None, [ctypes.POINTER(RimeTraits)])
        self.initialize = fn(self.api, 'initialize', None, [ctypes.POINTER(RimeTraits)])
        self.finalize = fn(self.api, 'finalize', None, [])
        self.create_session = fn(self.api, 'create_session', RIMESESSIONID, [])
        self.destroy_session = fn(self.api, 'destroy_session', Bool, [RIMESESSIONID])
        self.process_key = fn(self.api, 'process_key', Bool, [RIMESESSIONID, ctypes.c_int, ctypes.c_int])
        self.get_context = fn(self.api, 'get_context', Bool,
                              [RIMESESSIONID, ctypes.POINTER(RimeContext)])
        self.free_context = fn(self.api, 'free_context', Bool, [ctypes.POINTER(RimeContext)])
        self.start_maintenance = fn(self.api, 'start_maintenance', Bool, [Bool])
        self.join_maintenance_thread = fn(self.api, 'join_maintenance_thread', None, [])
        self.select_schema = fn(self.api, 'select_schema', Bool, [RIMESESSIONID, ctypes.c_char_p])
        self.get_current_schema = fn(self.api, 'get_current_schema', Bool,
                                     [RIMESESSIONID, ctypes.c_char_p, ctypes.c_size_t])

        t = ctypes.pointer(self.traits)
        self.setup(t)
        self.initialize(t)
        self.session = self.create_session()
        self.current = ''
        if schema and schema != 'none':
            # 指定方案时显式切换：默认方案由随包 default.custom.yaml 的 schema_list
            # 顺序决定（2026-12-10 起 luna_pinyin 在前，双拼第二），全拼查询也可以
            # 用 `--schema none` 走「不切换」路径验证真实默认方案。
            self.select_schema(self.session, schema.encode())
            self.current = schema
        else:
            buf = ctypes.create_string_buffer(64)
            if self.get_current_schema(self.session, buf, 64):
                self.current = buf.value.decode('utf-8', 'replace')

    def deploy(self):
        started = time.monotonic()
        ok = self.start_maintenance(1)
        self.join_maintenance_thread()
        ms = int((time.monotonic() - started) * 1000)
        return bool(ok), ms

    def candidates(self, keys, limit=5):
        for ch in keys:
            if not self.process_key(self.session, ord(ch), 0):
                return []
        ctx = RIME_STRUCT_INIT(RimeContext)
        if not self.get_context(self.session, ctypes.byref(ctx)):
            return []
        out = [ctx.menu.candidates[i].text.decode('utf-8', 'replace')
               for i in range(min(limit, ctx.menu.num_candidates))]
        self.free_context(ctypes.byref(ctx))
        self.process_key(self.session, 0xFF1B, 0)  # ESC 清掉这次输入
        return out

    def close(self):
        if getattr(self, 'session', None):
            self.destroy_session(self.session)
        self.finalize()


def prepare_workspace(work, shared_src, page_size):
    src = os.path.join(work, 'src')
    target = os.path.join(work, 'target')
    for d in (src, target):
        if os.path.isdir(d):
            shutil.rmtree(d)
        os.makedirs(d)
    for name in os.listdir(shared_src):
        p = os.path.join(shared_src, name)
        if os.path.isfile(p) and name != 'MANIFEST.json':
            shutil.copy2(p, os.path.join(src, name))
    user = os.path.join(src, 'user.yaml')
    with open(user, 'w', encoding='utf-8', newline='\n') as f:
        f.write('var:\n  last_build_time: 0\n')
    # 部署时 page_size 由设置注入 default.custom.yaml（跟随候选数 1–9、默认 5，上限 MAX_PAGE_SIZE=9），不是引擎常量。
    # schema_list 不自己写死：直接继承随包的 default.custom.yaml（真实首装时用户目录
    # 没有这个文件，生效的就是随包那份；引擎 ensureUserSchemaList 也只是把它追加进用户补丁），
    # 这样「默认方案」的验证结果才和设备一致。
    with open(os.path.join(src, 'default.custom.yaml'), encoding='utf-8') as f:
        shared_patch = f.read().rstrip('\n')
    with open(os.path.join(src, 'default.custom.yaml'), 'w', encoding='utf-8', newline='\n') as f:
        f.write(f'{shared_patch}\n  menu/page_size: %d\n' % page_size)
    return src, target


def run_cli_build(work):
    started = time.monotonic()
    proc = subprocess.run([RIME_EXE, 'build', '-q', '--workspace', work],
                          capture_output=True, text=True, encoding='utf-8', errors='replace')
    ms = int((time.monotonic() - started) * 1000)
    if proc.returncode != 0:
        print(proc.stdout[-3000:])
        print(proc.stderr[-3000:])
        sys.exit(f'rime.exe build 失败 rc={proc.returncode}')
    return ms


def cmd_deploy(args):
    src, _ = prepare_workspace(args.work, args.shared, args.page_size)
    ms = run_cli_build(args.work)
    build = os.path.join(args.work, 'stage', 'build')
    bins = sorted(n for n in os.listdir(build) if n.endswith('.bin'))
    print(f'部署完成 {ms}ms（PC，librime 1.18.0）：{len(bins)} 个索引')
    for n in bins:
        print(f'  {n} {os.path.getsize(os.path.join(build, n))}B')
    return 0


def check(eng, queries, limit, schema):
    bad = 0
    for q in queries:
        cands = eng.candidates(q.replace(' ', ''), limit)
        expect = EXPECT.get(q)
        if expect:
            hit = [c for c in cands if c in expect]
        else:
            hit = [c for c in cands if len(c) > 1]
        ok = bool(hit)
        if not ok:
            bad += 1
        mark = f'✓{hit[0]}' if hit else '✗'
        print(f'{"OK " if ok else "BAD"} {mark:4s} {q:12s} [{schema}] -> '
              f'{" | ".join(cands) if cands else "(空)"}')
    return bad


def cmd_query(args):
    stage = os.path.join(args.work, 'stage')
    if not os.path.isdir(os.path.join(stage, 'build')):
        sys.exit(f'{stage}/build 不存在，先跑 deploy')
    eng = Engine(os.path.join(args.work, 'src'), stage, args.page_size, schema=args.schema)
    try:
        print(f'当前方案 = {eng.current}')
        bad = check(eng, args.queries, args.limit, args.schema)
        return 0 if bad == 0 else 2
    finally:
        eng.close()


def cmd_all(args):
    src = args.shared or RAWFILE
    prepare_workspace(args.work, src, args.page_size)
    ms = run_cli_build(args.work)
    stage = os.path.join(args.work, 'stage')
    eng = Engine(os.path.join(args.work, 'src'), stage, args.page_size, schema=args.schema)
    try:
        print(f'部署 {ms}ms（PC，不含 rime.exe 进程启动开销）')
        print(f'当前方案 = {eng.current}')
        bad = check(eng, args.queries, args.limit, args.schema)
        return 0 if bad == 0 else 2
    finally:
        eng.close()


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest='cmd', required=True)
    for name in ('deploy', 'query', 'all'):
        p = sub.add_parser(name)
        p.add_argument('--work', default=os.path.join(ROOT, '.tmp/rimework'))
        p.add_argument('--shared', default=RAWFILE)
        p.add_argument('--page-size', type=int, default=9)
        p.add_argument('--limit', type=int, default=5)
        p.add_argument('--schema', default='luna_pinyin')
        if name != 'deploy':
            p.add_argument('queries', nargs='*', default=[
                'nihao', 'zhongguo', 'women', 'shijie', 'gongzuo'])
    args = ap.parse_args()
    return {'deploy': cmd_deploy, 'query': cmd_query, 'all': cmd_all}[args.cmd](args)


if __name__ == '__main__':
    sys.exit(main())