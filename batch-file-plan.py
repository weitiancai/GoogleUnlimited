#!/usr/bin/env python3
"""batch-file-plan.py — 算出「切完之后到底哪些文件该进监控目录」。

为什么单独抽一个文件
--------------------
mp4split 对**小于目标大小**的文件会跳过、不改名（输出「跳过：未超过目标 500.0 MB」），
原文件就以原名留在源目录里。而 import-batch.sh 的移动步骤只搬 `原名（N）.mp4`
这种切出来的片段——于是**所有小于分段阈值的文件永远传不上去**。

实测踩到过：单文件 7.7 MB 的批次，登记进库了、切分跳过了、移动搬了 0 个文件，
台账 0 行，结果这个文件在云端根本不存在。

判定"待上传清单"的口径
-----------------------
切分之后源目录里剩下的视频文件分三类：

| 类别 | 特征 | 是否进监控目录 |
|---|---|---|
| **片段** | 文件名以 `（N）` / `(N)` 结尾 | ✅ 进 |
| **未切分的小文件** | 不是片段，且**没有**同名片段系列 | ✅ 进（它自己就是最终交付物） |
| **被保留的原件** | 不是片段，但**有**同名片段系列（`X.mp4` ↔ `X（1）.mp4`） | ❌ 不进（`--keep-source` 模式下留在原地） |

「有没有同名片段系列」是判断后两者的关键：切过的原件必然留下 `X（1）.mp4`，
而跳过的���文件没有任何片段。

子命令
------
    plan     <src>              逐行输出待上传清单（绝对路径）
    counts   <src>              输出 SEG= / LEFT= / SMALL= / TMP= 计数
    manifest <src> <out.csv>    写台账（片段 + 未切分的小文件）
    move     <src> <dst>        把待上传清单搬进 dst（同名冲突即停，不覆盖）
"""

import csv
import hashlib
import os
import re
import shutil
import sys
import time

SEG = re.compile(r"[（(]\d+[）)]$")
VID = (".mp4", ".mkv", ".avi", ".wmv", ".mov", ".ts", ".m4v", ".mpg")


def classify(src):
    """返回 (segments, small_files, kept_originals, has_tmp)"""
    segments, others = [], []
    has_tmp = False
    for dp, dn, fn in os.walk(src):
        if ".mp4split_tmp" in dp:
            has_tmp = True
            continue
        for n in fn:
            p = os.path.join(dp, n)
            if not n.lower().endswith(VID):
                continue
            if SEG.search(os.path.splitext(n)[0]):
                segments.append(p)
            else:
                others.append(p)
    # 有同名片段系列 ⇒ 是被切过的原件（--keep-source 保留在原地）
    split_stems = set()
    for p in segments:
        base = os.path.splitext(os.path.basename(p))[0]
        split_stems.add(SEG.sub("", base))
    small, kept = [], []
    for p in others:
        stem = os.path.splitext(os.path.basename(p))[0]
        (kept if stem in split_stems else small).append(p)
    return sorted(segments), sorted(small), sorted(kept), has_tmp


def upload_plan(src):
    """待上传清单 = 片段 + 未切分的小文件。"""
    segments, small, kept, tmp = classify(src)
    return segments + small, segments, small, kept, tmp


def cmd_plan(src):
    plan, *_ = upload_plan(src)
    for p in plan:
        print(p)
    return 0


def cmd_counts(src):
    plan, segments, small, kept, tmp = upload_plan(src)
    print("SEG=%d" % len(segments))
    print("SMALL=%d" % len(small))
    print("KEPT=%d" % len(kept))
    print("UPLOAD=%d" % len(plan))
    print("BYTES=%d" % sum(os.path.getsize(p) for p in plan))
    print("TMP=%d" % (1 if tmp else 0))
    return 0


def cmd_manifest(src, out):
    plan, *_ = upload_plan(src)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    rows = []
    t0 = time.time()
    for p in plan:
        h = hashlib.sha1()
        with open(p, "rb") as f:
            for c in iter(lambda: f.read(8 * 1024 * 1024), b""):
                h.update(c)
        rows.append((os.path.basename(p), os.path.getsize(p), h.hexdigest(),
                     os.path.relpath(p, src)))
    with open(out, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f)
        w.writerow(["name", "size", "sha1", "relpath"])
        w.writerows(rows)
    print("  台账: %s | 待上传 %d 个 | 耗时 %.1f 秒" % (out, len(rows), time.time() - t0))
    return 0


def cmd_move(src, dst):
    plan, *_ = upload_plan(src)
    clash = [p for p in plan if os.path.exists(os.path.join(dst, os.path.basename(p)))]
    if clash:
        print("[STOP] 目标已存在同名文件，先人工确认: %d" % len(clash))
        for x in clash[:10]:
            print("  ", x)
        return 3
    os.makedirs(dst, exist_ok=True)
    for p in plan:
        shutil.move(p, os.path.join(dst, os.path.basename(p)))
    print("移入 %d 个文件 -> %s" % (len(plan), dst))
    return 0


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 2
    cmd = sys.argv[1]
    src = sys.argv[2]
    if cmd == "plan":
        return cmd_plan(src)
    if cmd == "counts":
        return cmd_counts(src)
    if cmd == "manifest":
        if len(sys.argv) < 4:
            print("需要输出路径")
            return 2
        return cmd_manifest(src, sys.argv[3])
    if cmd == "move":
        if len(sys.argv) < 4:
            print("需要目标目录")
            return 2
        return cmd_move(src, sys.argv[3])
    print("未知子命令: %s" % cmd)
    return 2


if __name__ == "__main__":
    sys.exit(main())
