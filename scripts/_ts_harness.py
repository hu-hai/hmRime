#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Shared helper for the offline .ets-slice tests (HarmonyOS/python port).

Each test slices pure logic out of a .ets file, concatenates it with an in-memory
fs/hilog stub + node assertions, writes a temp .ts and runs it with
`node --experimental-strip-types` (node v22+). Mirrors the PowerShell harness.
"""
import os
import subprocess

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def read(rel):
    with open(os.path.join(ROOT, rel), encoding='utf-8') as f:
        return f.read()


def run_ts(tmp_name, content, marker):
    tmpdir = os.path.join(ROOT, 'scripts', '.tmp')
    os.makedirs(tmpdir, exist_ok=True)
    tmp = os.path.join(tmpdir, tmp_name)
    with open(tmp, 'w', encoding='utf-8') as f:
        f.write(content)
    try:
        r = subprocess.run(
            ['node', '--experimental-strip-types', '--no-warnings', tmp],
            cwd=ROOT, capture_output=True, text=True)
        out = (r.stdout or '') + (r.stderr or '')
        if r.returncode != 0 or marker not in out:
            print(out.strip()[:3000])
            raise SystemExit('FAILED: %s (exit %d)' % (tmp_name, r.returncode))
        print(out.strip().splitlines()[-1])
    finally:
        try:
            os.remove(tmp)
        except OSError:
            pass
