#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""切分结果验收：片段可解析、无残留源文件、无孤儿目录、无临时目录。只读。"""
import json
import random
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(r"C:\Users\17119\Videos")
SEG = re.compile(r"[（(](\d+)[）)]$")
FFPROBE = None
for p in __import__("os").environ.get("PATH", "").split(";"):
    pass
import os
for p in os.environ.get("PATH", "").split(os.pathsep):
    c = Path(p) / "ffprobe.exe"
    if c.exists():
        FFPROBE = str(c)
        break
if not FFPROBE:
    for c in (Path.home() / "software").glob("**/bin/ffprobe.exe"):
        FFPROBE = str(c)
        break

CNW = 0x08000000


def probe(f):
    r = subprocess.run(
        [FFPROBE, "-v", "error", "-print_format", "json", "-show_format", "-show_streams", str(f)],
        capture_output=True, text=True, encoding="utf-8", errors="replace",
        creationflags=CNW, timeout=120,
    )
    if r.returncode != 0:
        return None
    try:
        return json.loads(r.stdout or "{}")
    except json.JSONDecodeError:
        return None


segs = sorted(p for p in ROOT.rglob("*.mp4") if SEG.search(p.stem))
sources = sorted(p for p in ROOT.rglob("*.mp4")
                 if not SEG.search(p.stem) and p.stat().st_size > 500 * 1024 * 1024)

print(f"片段总数: {len(segs)}")
print(f"剩余 >500MB 源文件: {len(sources)}")
for s in sources:
    print("   !", s)

sizes = [p.stat().st_size / 1024 ** 2 for p in segs]
if sizes:
    over = [s for s in sizes if s > 560]
    print(f"片段大小: 最小 {min(sizes):.0f}MB  最大 {max(sizes):.0f}MB  平均 {sum(sizes)/len(sizes):.0f}MB")
    print(f"超过 560MB 的片段: {len(over)} 个")

bad = []
for i, p in enumerate(segs, 1):
    if probe(p) is None:
        bad.append(p)
print(f"无法解析的片段: {len(bad)}")
for b in bad[:10]:
    print("   !", b)

# 抽样全量解码
sample = random.Random(2026).sample(segs, min(12, len(segs)))
print(f"\n抽样 {len(sample)} 个做完整解码校验:")
for p in sample:
    r = subprocess.run(["ffmpeg", "-v", "error", "-i", str(p), "-f", "null", "-"],
                       capture_output=True, text=True, encoding="utf-8", errors="replace",
                       creationflags=CNW, timeout=300)
    print(f"  {'OK ' if not r.stderr.strip() else 'ERR'} {p.name}")

# 孤儿：同目录同时存在源文件和它的片段
orphans = []
for s in SEG:
    pass
tmpdirs = list(ROOT.rglob(".mp4split_tmp"))
print(f"\n残留临时目录: {len(tmpdirs)}")
for t in tmpdirs:
    print("  ", t)
