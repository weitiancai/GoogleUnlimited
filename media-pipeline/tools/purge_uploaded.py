#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""purge_uploaded.py - 删除"已确认上传成功"的本地媒体，释放磁盘。

判定依据只有一条：GoogleUnlimited 的 gphotos.db 里 uploads 表有该文件
的完整路径记录，且本地文件的实际字节数与记录一致（容差 0.1%）。
不看文件名、不看日志 —— 名字会撞、日志会被轮转。

安全设计：
  * 默认只预览（dry-run），必须显式 --yes 才真删
  * 每批默认 10 个，批内先全量校验再删，任何异常立刻整批放弃并退出
  * --exclude-dir 可排除整个目录树（默认排除 Videos\\X 和 Videos\\y）
  * 删完可选清空回收站（本机 360 会把 DeleteFile 重定向到回收站，不清空不释放空间）

用法：
  python purge_uploaded.py                     # 预览
  python purge_uploaded.py --yes               # 真删（分批 + 校验）
  python purge_uploaded.py --yes --empty-bin   # 真删并清空回收站
  python purge_uploaded.py --only-video        # 只处理视频（默认就是）
  python purge_uploaded.py --include-images    # 连图片一起
  python purge_uploaded.py --exclude-dir "D:\\keep" --exclude-dir "D:\\also"
"""

from __future__ import annotations

import argparse
import ctypes
import os
import sqlite3
import sys
import time
from pathlib import Path

DB_DEFAULT = Path(r"C:\Users\17119\GoogleUnlimited\gphotos.db")
STATE_DEFAULT = Path(r"C:\Users\17119\GoogleUnlimited\watcher_state.json")

VIDEO_EXT = {".mp4", ".mkv", ".avi", ".wmv", ".mov", ".ts", ".m4v", ".webm", ".mpg", ".mpeg"}
IMAGE_EXT = {".jpg", ".jpeg", ".png", ".webp", ".gif", ".bmp", ".heic"}

DEFAULT_EXCLUDE = [
    r"C:\Users\17119\Videos\X",
    r"C:\Users\17119\Videos\y",
]

TOL = 0.001  # 字节数容差 0.1%


# ------------------------------------------------------------------ 回收站
def _empty_recycle_bin() -> bool:
    """清空回收站，真正释放空间。失败返回 False。"""
    try:
        # SHERB_NOCONFIRMATION | SHERB_NOPROGRESSUI | SHERB_NOSOUND
        res = ctypes.windll.shell32.SHEmptyRecycleBinW(None, None, 0x00000007)
        return res == 0
    except Exception:
        return False


def _recycle_bin_bytes() -> int:
    """粗略统计回收站占用（所有盘的 $Recycle.Bin）。"""
    total = 0
    for drive in "CDEFGHIJ":
        base = Path(f"{drive}:\\$Recycle.Bin")
        if not base.is_dir():
            continue
        try:
            for p in base.rglob("*"):
                try:
                    if p.is_file():
                        total += p.stat().st_size
                except OSError:
                    pass
        except OSError:
            pass
    return total


# ------------------------------------------------------------------ 清单
def human(n: float) -> str:
    b = float(n)
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if b < 1024 or unit == "TB":
            return f"{b:.2f} {unit}"
        b /= 1024
    return f"{b:.2f} TB"


def load_targets(db: Path, exts: set[str], exclude_dirs: list[str],
                 current_path: str | None) -> tuple[list[tuple[str, int]], list[tuple[str, int]]]:
    """返回 (待删, 被排除)。被排除用于回报，便于核对。"""
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    try:
        rows = con.execute("SELECT path, file_size FROM uploads").fetchall()
    finally:
        con.close()

    norm_ex = [os.path.normcase(os.path.abspath(d)) for d in exclude_dirs]
    cur_norm = os.path.normcase(current_path) if current_path else None

    def excluded(p: str) -> bool:
        d = os.path.normcase(os.path.dirname(os.path.abspath(p)))
        for e in norm_ex:
            if d == e or d.startswith(e + os.sep):
                return True
        return False

    target: list[tuple[str, int]] = []
    skipped: list[tuple[str, int]] = []
    seen: set[str] = set()

    for p, fs in rows:
        if p.lower().rsplit(".", 1)[-1] not in {e.lstrip(".") for e in exts}:
            continue
        if p in seen:
            continue
        seen.add(p)
        if not os.path.isfile(p):
            continue
        try:
            size = os.path.getsize(p)
        except OSError:
            continue
        if fs and abs(size - int(fs)) > max(1, int(int(fs) * TOL)):
            skipped.append((p, size))
            continue
        if cur_norm and os.path.normcase(os.path.abspath(p)) == cur_norm:
            skipped.append((p, size))
            continue
        if excluded(p):
            skipped.append((p, size))
            continue
        target.append((p, size))

    target.sort()
    return target, skipped


# ------------------------------------------------------------------ 删除
def purge(target: list[tuple[str, int]], batch: int, empty_bin: bool) -> int:
    total = len(target)
    done = 0
    freed = 0
    failed: list[tuple[str, str]] = []
    t0 = time.time()

    for start in range(0, total, batch):
        chunk = target[start:start + batch]
        idx = start + len(chunk)

        # --- 批内全量校验（任何一条不过，整批放弃）---
        bad: list[str] = []
        for p, expect in chunk:
            try:
                st = os.stat(p)
            except OSError as exc:
                bad.append(f"{p} -> {exc}")
                continue
            if st.st_size != expect:
                bad.append(f"{p} -> 大小变化 {st.st_size} != {expect}")
        if bad:
            print(f"[STOP] 第 {start//batch + 1} 批校验失败，整批未删：")
            for b in bad:
                print("   ", b)
            break

        # --- 执行 ---
        for p, expect in chunk:
            try:
                os.remove(p)
                done += 1
                freed += expect
            except OSError as exc:
                failed.append((p, str(exc)))
                print(f"   [WARN] 删除失败 {os.path.basename(p)}: {exc}")

        print(f"[{idx}/{total}] 已删 {done} 个 / 释放 {human(freed)}  "
              f"用时 {time.time()-t0:.0f}s")

    if empty_bin:
        before = _recycle_bin_bytes()
        if before:
            print(f"[bin] 回收站当前占用 {human(before)}，清空中 ...")
        ok = _empty_recycle_bin()
        print(f"[bin] 清空回收站: {'成功' if ok else '失败（需手动清空）'}")

    print()
    print(f"完成：删除 {done} 个，释放 {human(freed)}，失败 {len(failed)}，"
          f"耗时 {time.time()-t0:.0f}s")
    if failed:
        for p, e in failed[:10]:
            print(f"   [FAIL] {p} -> {e}")
        return 2
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="删除已确认上传成功的本地媒体")
    ap.add_argument("--db", default=str(DB_DEFAULT))
    ap.add_argument("--state", default=str(STATE_DEFAULT))
    ap.add_argument("--exclude-dir", action="append", default=None,
                    help="排除整个目录树，可多次指定（默认排除 Videos\\X 与 Videos\\y）")
    ap.add_argument("--include-images", action="store_true", help="连图片一起删")
    ap.add_argument("--images-only", action="store_true", help="只删图片")
    ap.add_argument("--batch", type=int, default=10, help="每批个数（默认 10）")
    ap.add_argument("--yes", action="store_true", help="真的执行删除")
    ap.add_argument("--empty-bin", action="store_true", help="删完清空回收站")
    ap.add_argument("--list", action="store_true", help="只打印完整清单")
    args = ap.parse_args()

    exts: set[str] = set()
    if args.images_only:
        exts = set(IMAGE_EXT)
    elif args.include_images:
        exts = set(VIDEO_EXT) | set(IMAGE_EXT)
    else:
        exts = set(VIDEO_EXT)

    cur = None
    try:
        import json
        cur = json.loads(Path(args.state).read_text(encoding="utf-8")).get("current_path")
    except Exception:
        pass

    exclude = DEFAULT_EXCLUDE if args.exclude_dir is None else args.exclude_dir
    db = Path(args.db)
    if not db.is_file():
        print(f"[ERR] 找不到数据库: {db}")
        return 1

    target, skipped = load_targets(db, exts, exclude, cur)
    size = sum(s for _, s in target)

    print("=" * 66)
    print(f"  数据库 : {db}")
    print(f"  范围   : {', '.join(sorted(exts))}")
    print(f"  排除   : {', '.join(exclude) if exclude else '(无)'}")
    if cur:
        print(f"  上传中 : {cur}（不动）")
    print("=" * 66)
    print(f"  待删 {len(target)} 个 / {human(size)}")
    print(f"  跳过 {len(skipped)} 个（目录排除 / 大小不符 / 正在上传）")

    if args.list:
        for p, s in target:
            print(f"{s}\t{p}")
        return 0

    if not target:
        print("  没有可删文件。")
        return 0

    print("\n  按目录汇总（前 15）:")
    from collections import defaultdict
    agg: dict[str, list] = defaultdict(lambda: [0, 0])
    for p, s in target:
        d = os.path.dirname(p)
        agg[d][0] += 1
        agg[d][1] += s
    for d, (n, s) in sorted(agg.items(), key=lambda x: -x[1][1])[:15]:
        print(f"    {n:4d} 个  {human(s):>10}  {d}")
    if len(agg) > 15:
        print(f"    ... 另有 {len(agg)-15} 个目录")

    if not args.yes:
        print("\n[预览模式] 未删除任何文件。确认后加 --yes 执行。")
        return 0

    print("\n3 秒后开始删除，Ctrl+C 取消 ...")
    time.sleep(3)
    return purge(target, max(1, args.batch), args.empty_bin)


if __name__ == "__main__":
    sys.exit(main())
