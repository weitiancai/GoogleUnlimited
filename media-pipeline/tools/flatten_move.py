#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
flatten_move — 把源目录里已切好的视频片段「拍平」搬进监控目录

为什么要拍平：
  源目录里每个视频各占一个子目录，监控目录只保留一个批次目录，
  所有片段平铺进去，避免深层目录给上传引擎带来路径问题。

安全约束：
  - 只搬「已经切完」的视频片段：同一目录下 base 视频的 .mp4 原件
    不存在，才认为这个视频切完了。原件还在 = 切分中或还在校验，
    绝不碰，否则 split_folder 的校验会失败并删掉片段。
  - 同盘 rename，零额外空间、不复制数据。
  - 目标已存在同名文件 -> 直接中止，绝不覆盖。
  - 片段名跨源目录重名 -> 直接中止。

用法：
  python flatten_move.py "E:\\迅雷下载" "E:\\PhotosUpload\\迅雷下载"
  python flatten_move.py "E:\\迅雷下载" "E:\\PhotosUpload\\迅雷下载" --watch --timeout 12000
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import sys
import time
from pathlib import Path

# 已经切好的片段：名字以 （数字） 或 (数字) 结尾
SEGMENTED_RE = re.compile(r"[（(]\d+[）)]$")
# 切分过程中的临时目录，里面是半成品
TMP_DIR_NAME = ".mp4split_tmp"


def video_base(stem: str) -> str:
    """去掉片段名尾部的序号，还原成原视频的文件名主干。"""
    m = SEGMENTED_RE.search(stem)
    return stem[: m.start()] if m else stem


def collect_ready(src_root: Path, dst: Path):
    """返回 (可搬片段列表, 仍在切分中的视频数, 重名冲突列表)。"""
    ready: list[Path] = []
    busy = 0
    conflicts: list[str] = []

    # 先扫一遍目标目录已有哪些名字
    existing = {}
    if dst.is_dir():
        for p in dst.iterdir():
            if p.is_file():
                existing[p.name] = p.stat().st_size

    seen_names: dict[str, Path] = {}
    for dp, dn, fn in os.walk(src_root):
        if TMP_DIR_NAME in Path(dp).parts:
            continue
        for name in fn:
            p = Path(dp) / name
            if p.suffix.lower() != ".mp4":
                continue
            stem = p.stem
            if not SEGMENTED_RE.search(stem):
                continue
            # 原件还在 -> 这个视频还在切，片段先别碰
            origin = Path(dp) / (video_base(stem) + p.suffix)
            if origin.exists():
                busy += 1
                continue
            # 同批次内重名（不同子目录同名片段）
            if name in seen_names:
                conflicts.append(
                    "%s  <->  %s" % (seen_names[name], p)
                )
                continue
            seen_names[name] = p
            ready.append(p)

    # 与目标目录已有文件重名
    for p in ready:
        if p.name in existing:
            conflicts.append("目标已存在: %s" % p.name)
    return ready, busy, conflicts


def move_all(ready: list[Path], dst: Path) -> tuple[int, int]:
    moved = 0
    total = 0
    dst.mkdir(parents=True, exist_ok=True)
    for p in ready:
        target = dst / p.name
        if target.exists():
            print("  [STOP] 目标已存在，未覆盖: %s" % target, flush=True)
            continue
        size = p.stat().st_size
        shutil.move(str(p), str(target))
        moved += 1
        total += size
    return moved, total


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="拍平搬运已切好的视频片段")
    ap.add_argument("src", help="源目录")
    ap.add_argument("dst", help="目标批次目录（监控目录下的单一批次目录）")
    ap.add_argument("--watch", action="store_true", help="持续轮询直到全部搬完")
    ap.add_argument("--interval", type=int, default=60, help="轮询间隔秒，默认 60")
    ap.add_argument("--timeout", type=int, default=0, help="最长运行秒数，0 表示不限")
    ap.add_argument("--idle-rounds", type=int, default=3, help="连续多少轮无事可做就结束")
    args = ap.parse_args(argv)

    src_root = Path(args.src)
    dst = Path(args.dst)
    if not src_root.is_dir():
        print("错误：源目录不存在 -> %s" % src_root)
        return 4

    t0 = time.time()
    grand_moved = 0
    grand_bytes = 0
    idle = 0

    while True:
        ready, busy, conflicts = collect_ready(src_root, dst)
        if conflicts:
            print("[STOP] 检出 %d 处重名冲突，拒绝搬运：" % len(conflicts))
            for c in conflicts[:20]:
                print("   ", c)
            return 3

        moved, total = move_all(ready, dst)
        grand_moved += moved
        grand_bytes += total
        print(
            "[%s] 本轮搬 %d 个 / %.2f GB   累计 %d 个 / %.2f GB   "
            "仍在切分 %d 段   可用 %.1f GB"
            % (
                time.strftime("%H:%M:%S"),
                moved,
                total / 1024 ** 3,
                grand_moved,
                grand_bytes / 1024 ** 3,
                busy,
                shutil.disk_usage(src_root).free / 1024 ** 3,
            ),
            flush=True,
        )

        # 切分器还在活动的信号：临时目录存在 / 有视频正在切
        tmp_alive = any(
            TMP_DIR_NAME in Path(dp).parts
            for dp, dn, fn in os.walk(src_root)
        )
        if moved > 0 or busy > 0 or tmp_alive:
            idle = 0
        else:
            idle += 1
            if idle >= args.idle_rounds:
                print("源目录已无待搬片段且切分器已停，结束。")
                break

        if not args.watch:
            break
        if args.timeout and time.time() - t0 > args.timeout:
            print("达到超时上限，结束。")
            break
        time.sleep(args.interval)

    print(
        "\n完成：搬运 %d 个片段 / %.2f GB -> %s"
        % (grand_moved, grand_bytes / 1024 ** 3, dst)
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
