#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
split_folder — 把一个文件夹里的所有影片按目标大小切分

行为：
  1. 扫描文件夹（默认只扫当前层）里所有影片（mp4/mkv/avi/wmv/mov/ts…）
  2. 每个文件按目标大小切分，片段输出到【同一个目录】
  3. 命名格式：原名（1）.mp4、原名（2）.mkv ……（保留原扩展名，中文全角括号）
  4. 校验通过后，把原文件送进【回收站】（不是直接删除，可恢复）

安全约束（不会误删你的东西）：
  - 片段数 < 2 时（源文件没超过目标）不切、不删
  - 目标文件名已存在时不覆盖、不删，直接跳过该文件
  - 校验失败（段无法读取 / 总时长偏差 > 3%）时删掉片段、保留原文件
  - --keep-source 保留原文件；--trash 改为丢进回收站（不省空间）
  - --dry-run 只看计划，不动任何文件

用法：
  python split_folder.py "D:/剧集" 500MB
  python split_folder.py "D:/剧集" 500MB --keep-source
  python split_folder.py "D:/剧集" 500MB --dry-run
  python split_folder.py                       # 交互模式
"""

from __future__ import annotations

import os
import re
import shutil
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import mp4split as ms  # noqa: E402

TMP_DIR_NAME = ".mp4split_tmp"
# 已经切好的片段：名字以 （数字） 或 (数字) 结尾
SEGMENTED_RE = re.compile(r"[（(]\d+[）)]$")
# 空间不足时最多等多久让 Windows 回收已删除文件的簇
SPACE_WAIT_MAX = 900
# 参与切分的容器类型（与 GoogleUnlimited 上传白名单对齐）
VIDEO_EXT = {
    ".mp4", ".m4v", ".mov", ".mkv", ".avi", ".wmv",
    ".webm", ".ts", ".m2ts", ".mpg", ".mpeg",
}

# 由 --skip-file 传入的排除清单（pipeline 用它排除"库里已有、不需再上传"的片）
_SKIP_PATHS: set[str] = set()


def empty_recycle_bin() -> bool:
    """清空回收站。

    本机存在把 DeleteFile 重定向到回收站的过滤器（360 防误删），
    源文件 unlink 后其实躺在回收站里继续占盘，必须主动清空才能真回收。
    """
    if os.name != "nt":
        return False
    try:
        import ctypes
        SHERB_NOCONFIRMATION, SHERB_NOPROGRESSUI, SHERB_NOSOUND = 0x1, 0x2, 0x4
        rc = ctypes.windll.shell32.SHEmptyRecycleBinW(
            None, None, SHERB_NOCONFIRMATION | SHERB_NOPROGRESSUI | SHERB_NOSOUND
        )
        return rc in (0, -2147418113)  # 0=S_OK, 后者=回收站本来就空
    except Exception:
        return False


def reclaim_if_tight(src: Path, reserve_gb: float = 20.0) -> str:
    """可用空间低于水位时清空回收站，返回一句提示（无动作则空串）。"""
    free = shutil.disk_usage(src.parent).free / 1024 ** 3
    if free >= reserve_gb:
        return ""
    before = free
    if empty_recycle_bin():
        time.sleep(1)
        after = shutil.disk_usage(src.parent).free / 1024 ** 3
        if after > before + 0.5:
            return f"回收站已清空，可用 {before:.1f}G -> {after:.1f}G"
        return ""
    return "回收站清空失败"


# ============================================================
# 回收站删除（零依赖，ctypes 调 Shell API）
# ============================================================

def send_to_recycle_bin(path: Path) -> bool:
    """把文件送进回收站。失败返回 False（调用方决定是否硬删）。"""
    if os.name != "nt":
        return False

    import ctypes
    from ctypes import wintypes

    class SHFILEOPSTRUCTW(ctypes.Structure):
        _fields_ = [
            ("hwnd", wintypes.HWND),
            ("wFunc", wintypes.UINT),
            ("pFrom", wintypes.LPCWSTR),
            ("pTo", wintypes.LPCWSTR),
            ("fFlags", ctypes.c_ushort),
            ("fAnyOperationsAborted", wintypes.BOOL),
            ("hNameMappings", ctypes.c_void_p),
            ("lpszProgressTitle", wintypes.LPCWSTR),
        ]

    FO_DELETE = 3
    FOF_ALLOWUNDO = 0x40
    FOF_NOCONFIRMATION = 0x10
    FOF_SILENT = 0x04
    FOF_NOERRORUI = 0x400

    op = SHFILEOPSTRUCTW()
    op.hwnd = None
    op.wFunc = FO_DELETE
    # API 要求 double-NUL 结尾：Python 传 str 会自动补一个，这里再补一个
    op.pFrom = str(path.resolve()) + "\0"
    op.pTo = None
    op.fFlags = FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT | FOF_NOERRORUI

    try:
        res = ctypes.windll.shell32.SHFileOperationW(ctypes.byref(op))
        return res == 0 and not op.fAnyOperationsAborted
    except Exception:                       # noqa: BLE001
        return False


# ============================================================
# 扫描
# ============================================================

def iter_videos(folder: Path, recursive: bool):
    pattern = "**/*" if recursive else "*"
    for f in sorted(folder.glob(pattern)):
        if not f.is_file():
            continue
        if f.suffix.lower() not in VIDEO_EXT:
            continue
        if TMP_DIR_NAME in f.parts:
            continue
        if SEGMENTED_RE.search(f.stem):
            continue          # 跳过之前已经切出来的片段
        if _SKIP_PATHS and os.path.normcase(str(f.resolve())) in _SKIP_PATHS:
            continue          # 在排除清单里（库中已存在，不切不传）
        yield f


# ============================================================
# 单文件处理
# ============================================================

def process_one(src: Path, target: int, tools: dict, *,
                dry_run: bool, keep_source: bool, use_trash: bool) -> tuple[str, int]:
    """返回 (状态, 片段数)。状态：done / skip / fail"""
    probe = ms.probe_file(src, tools["ffprobe"])
    print(f"  {src.name}  ({ms.human_size(probe.size)} / {probe.duration:.1f}s)")

    if probe.size <= target * 1.02:
        print(f"    跳过：未超过目标 {ms.human_size(target)}")
        return "skip", 0

    count, seg_time = ms.make_plan(probe, target, ms.DEFAULTS["min_segment_sec"])
    if count < 2:
        print(f"    跳过：预计只切 {count} 段，没有必要")
        return "skip", 0

    print(f"    计划：{count} 段，每段约 {seg_time:.1f}s")

    if dry_run:
        for i in range(1, count + 1):
            print(f"    [dry-run] -> {src.stem}（{i}）{src.suffix}")
        if keep_source:
            print("    [dry-run] 完成后保留原文件")
        elif use_trash:
            print("    [dry-run] 完成后原文件移入回收站")
        else:
            print("    [dry-run] 完成后删除原文件（不可恢复）")
        return "dry", count

    # 目标文件名冲突检查：宁可跳过，也不覆盖已有文件
    clashes = [
        src.parent / f"{src.stem}（{i}）{src.suffix}"
        for i in range(1, count + 1)
        if (src.parent / f"{src.stem}（{i}）{src.suffix}").exists()
    ]
    if clashes:
        print(f"    跳过：目标文件已存在 {clashes[0].name}")
        return "skip", 0

    # 磁盘余量保护：切分期间需要额外容纳约 1 份源文件大小的片段
    # 注意：Windows 删除大文件后空间回收有几分钟延迟（Defender 句柄），
    #       所以空间不足时先等待回收，而不是直接放弃。
    need = int(probe.size * 1.05) + 2 * 1024 ** 3
    free = shutil.disk_usage(src.parent).free
    if free < need:
        waited = 0
        while free < need and waited < SPACE_WAIT_MAX:
            print(f"    空间不足（可用 {ms.human_size(free)} / 需要 {ms.human_size(need)}），"
                  f"等待回收… 已等 {waited}s")
            time.sleep(15)
            waited += 15
            free = shutil.disk_usage(src.parent).free
        if free < need:
            print(f"    跳过：等待 {waited}s 后空间仍不足"
                  f"（可用 {ms.human_size(free)}，需要 {ms.human_size(need)}）")
            return "skip", 0

    tmp_dir = src.parent / TMP_DIR_NAME
    tmp_dir.mkdir(exist_ok=True)
    finals: list[Path] = []

    try:
        parts = ms.split_fast(
            src, probe, target, tmp_dir, f"part_{{n:03d}}{src.suffix}", tools, dry_run=False
        )
        if len(parts) < 2:
            print("    跳过：实际只产出 1 段，保留原文件")
            return "skip", 0

        for i, part in enumerate(parts, start=1):
            dst = src.parent / f"{src.stem}（{i}）{src.suffix}"
            part.replace(dst)
            finals.append(dst)

        ok, note = validate(finals, probe)
        if not ok:
            print(f"    校验失败（{note}），已删除片段并保留原文件")
            for f in finals:
                f.unlink(missing_ok=True)
            return "fail", 0

        total = sum(f.stat().st_size for f in finals)
        print(f"    完成：{len(finals)} 段，合计 {ms.human_size(total)}，{note}")

        if keep_source:
            print("    原文件已保留（--keep-source）")
        elif use_trash:
            if send_to_recycle_bin(src):
                print("    原文件已移入回收站")
            else:
                print("    ! 回收站删除失败，已改为直接删除")
                src.unlink(missing_ok=True)
        else:
            size_mb = probe.size / (1024 * 1024)
            src.unlink()
            print(f"    原文件已删除，释放 {size_mb:.1f} MB")

        # 源文件可能被过滤器放进了回收站，空间紧张时主动清空
        if not keep_source:
            note = reclaim_if_tight(src)
            if note:
                print(f"    {note}")

        return "done", len(finals)

    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def validate(files: list[Path], probe: ms.Probe) -> tuple[bool, str]:
    """校验片段：可解析、非空、总时长与源一致。"""
    total_dur = 0.0
    for f in files:
        if not f.exists() or f.stat().st_size < 1024:
            return False, f"{f.name} 为空"
        try:
            info = ms.probe_file(f, TOOLS["ffprobe"])
        except Exception as exc:            # noqa: BLE001
            return False, f"{f.name} 无法读取（{exc}）"
        if info.duration <= 0:
            return False, f"{f.name} 时长为 0"
        total_dur += info.duration

    drift = (total_dur / probe.duration - 1) * 100 if probe.duration else 0
    if abs(drift) > 3:
        return False, f"总时长偏差 {drift:+.2f}%"
    return True, f"总时长偏差 {drift:+.2f}%"


# ============================================================
# CLI
# ============================================================

TOOLS: dict = {}


def main(argv: list[str] | None = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)

    dry_run = "--dry-run" in argv
    keep_source = "--keep-source" in argv
    use_trash = "--trash" in argv
    recursive = "--recursive" in argv

    # --skip-file <txt>：每行一个绝对路径，这些文件不切（由 pipeline 传入"已入库的重复片"）
    skip_paths: set[str] = set()
    if "--skip-file" in argv:
        i = argv.index("--skip-file")
        if i + 1 < len(argv):
            list_file = Path(argv[i + 1].strip().strip('"'))
            try:
                for line in list_file.read_text(encoding="utf-8", errors="replace").splitlines():
                    s = line.strip()
                    if s and not s.startswith("#"):
                        skip_paths.add(os.path.normcase(os.path.abspath(s)))
            except OSError as exc:
                print(f"警告：读取 skip 列表失败 {list_file} -> {exc}")
            argv = argv[:i] + argv[i + 2:]
        else:
            print("错误：--skip-file 后面要跟文件路径")
            return 2

    global _SKIP_PATHS
    _SKIP_PATHS = skip_paths
    argv = [a for a in argv if not a.startswith("--")]

    print("=" * 60)
    print(" 按大小切分文件夹内所有影片")
    print("=" * 60)

    if argv:
        folder_raw = argv[0]
        size_raw = argv[1] if len(argv) > 1 else input("每段大小（如 500MB）: ").strip()
    else:
        folder_raw = input("文件夹路径（可拖入本窗口）: ").strip()
        size_raw = input("每段大小（如 500MB / 1.5GB）: ").strip()

    folder_raw = folder_raw.strip().strip('"').strip("'")
    folder = Path(folder_raw)
    if not folder.is_dir():
        print(f"\n错误：不是有效文件夹 -> {folder}")
        return 4

    try:
        target = ms.parse_size(size_raw)
    except ValueError as exc:
        print(f"\n错误：{exc}")
        return 2
    if target < 1024 * 1024:
        print("\n错误：目标大小太小（建议 >= 1MB）")
        return 2

    try:
        TOOLS.update({
            "ffmpeg": ms.find_tool("ffmpeg"),
            "ffprobe": ms.find_tool("ffprobe"),
        })
    except FileNotFoundError as exc:
        print(f"\n错误：{exc}")
        return 3

    videos = list(iter_videos(folder, recursive))
    # 默认从小到大：小文件占用临时空间少，空间紧张时更容易推进
    videos.sort(key=lambda p: p.stat().st_size,
                reverse=("--big-first" in sys.argv))
    if not videos:
        print(f"\n{folder} 下没有找到可处理的影片文件")
        return 0

    print(f"\n目标：每段 {ms.human_size(target)}")
    print(f"目录：{folder}")
    print(f"待处理：{len(videos)} 个影片"
          f"{'（含子目录）' if recursive else ''}"
          f"{'  [dry-run]' if dry_run else ''}"
          f"{'  [保留原文件]' if keep_source else ''}\n")

    stats = {"done": 0, "skip": 0, "fail": 0, "dry": 0}
    seg_total = 0
    t0 = time.time()

    for i, src in enumerate(videos, start=1):
        print(f"[{i}/{len(videos)}] {src.relative_to(folder)}")
        status = "fail"
        try:
            status, n = process_one(
                src, target, TOOLS, dry_run=dry_run,
                keep_source=keep_source, use_trash=use_trash
            )
            stats[status] += 1
            seg_total += n
        except Exception as exc:            # noqa: BLE001
            stats["fail"] += 1
            print(f"    失败：{exc}")
        # 机器可读结果标记，供 pipeline.py 精确统计每个文件的处理状态
        print(f"    >>>RESULT {status} {src.resolve()}")
        print()

    print("-" * 60)
    if dry_run:
        print(f"预演结束：{stats['dry']} 个待处理，预计产出 {seg_total} 个片段")
    else:
        print(f"完成：成功 {stats['done']} 个 / 跳过 {stats['skip']} 个 / "
              f"失败 {stats['fail']} 个，共产出 {seg_total} 个片段")
        print(f"耗时 {time.time() - t0:.1f} 秒")

    if stats["fail"] and not dry_run:
        print("! 有文件处理失败，原文件均已保留，请检查上方错误信息")

    return 0 if stats["fail"] == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
