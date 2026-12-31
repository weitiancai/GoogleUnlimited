#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
mp4split — 按目标文件大小把 MP4 切成多段（流复制，秒级完成）

思路：
  1. ffprobe 读总大小 / 总时长，算出平均每秒字节数
  2. 段数 N = round(总时长 / 预计每段时长)，再把总时长均分给 N 段
     （先算段数再均分，避免末尾出现一个几十秒的碎段）
  3. 单次 ffmpeg 调用，-c copy 流复制 + segment muxer 切分
     → 不重编码，画质零损失，速度是重编码的 20-50 倍

模式：
  fast    (默认) 流复制，一次调用切完，误差约 ±10%，最省时间
  encode  NVENC 重编码，用 -fs 精确限制到目标字节，可统一码率

扩展点：
  - MODES 字典注册执行器，加新模式只需写一个函数
  - 输出命名用模板 --pattern（占位符 {stem} {n} {index}）
  - 默认值集中在 DEFAULTS，可 --config 载入 JSON 覆盖

用法：
  python mp4split.py "D:/剧集/S01E01.mp4" 500MB
  python mp4split.py "D:/剧集/S01E01.mp4" 500MB --mode encode --out-dir D:/切好的
  python mp4split.py "D:/剧集" 500MB            # 整个目录批量
  python mp4split.py                            # 交互模式
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Sequence

__version__ = "1.0.0"

CREATE_NO_WINDOW = 0x08000000 if os.name == "nt" else 0

SIZE_UNITS = {
    "": 1, "b": 1,
    "k": 1024, "kb": 1024, "kib": 1024,
    "m": 1024 ** 2, "mb": 1024 ** 2, "mib": 1024 ** 2,
    "g": 1024 ** 3, "gb": 1024 ** 3, "gib": 1024 ** 3,
    "t": 1024 ** 4, "tb": 1024 ** 4, "tib": 1024 ** 4,
}

# 容器映射：源扩展名 -> (segment muxer 名, 中间文件扩展名)
# .mov/.m4v 走 mp4 muxer（同属 ISO-BMFF，更稳）；.wmv 走 asf
CONTAINERS = {
    ".mp4": ("mp4", ".mp4"),
    ".m4v": ("mp4", ".m4v"),
    ".mov": ("mp4", ".mov"),
    ".mkv": ("matroska", ".mkv"),
    ".avi": ("avi", ".avi"),
    ".wmv": ("asf", ".asf"),
    ".webm": ("webm", ".webm"),
    ".ts": ("mpegts", ".ts"),
    ".m2ts": ("mpegts", ".m2ts"),
    ".mpg": ("mpeg", ".mpg"),
    ".mpeg": ("mpeg", ".mpeg"),
}


def container_of(src: Path) -> tuple[str, str]:
    """返回 (segment muxer, 中间文件扩展名)。未登记的扩展名按 mp4 处理。"""
    return CONTAINERS.get(src.suffix.lower(), ("mp4", src.suffix.lower() or ".mp4"))

# 可扩展：新增模式只要在这里登记
MODES = {}

DEFAULTS = {
    "mode": "fast",
    "pattern": "{stem}_part{n:03d}.mp4",
    "min_segment_sec": 1.0,      # 单段最短秒数，防止切出一堆碎段
    "safety": 0.96,              # 流复制留 4% 余量，抵消每段容器开销
    "video_codec": "h264",       # encode 模式的编码器族
    "audio_bitrate": "192k",
}


# ============================================================
# 基础工具
# ============================================================

def find_tool(name: str) -> str:
    exe = name + (".exe" if os.name == "nt" else "")
    found = shutil.which(name) or shutil.which(exe)
    if found:
        return found

    for root in (Path.home() / "software", Path("C:/ffmpeg"), Path("C:/Program Files/ffmpeg")):
        try:
            if root.exists():
                for cand in root.glob(f"**/bin/{exe}"):
                    return str(cand)
        except OSError:
            continue

    raise FileNotFoundError(
        f"找不到 {name}，请安装 ffmpeg 并加入 PATH，或用 --ffmpeg / --ffprobe 指定。"
    )


def run(cmd: Sequence[str], timeout: float | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(
        list(cmd),
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
        creationflags=CREATE_NO_WINDOW,
    )


def parse_size(text: str) -> int:
    """'500MB' / '1.5G' / '500,000,000' / '500000000' -> 字节"""
    s = str(text).strip().lower().replace(" ", "").replace("_", "").replace(",", "")
    m = re.fullmatch(r"([0-9]*\.?[0-9]+)([a-z]*)", s)
    if not m:
        raise ValueError(f"无法解析大小 {text!r}，示例：500MB / 1.5GB / 500000000")
    num, unit = m.group(1), m.group(2)
    if unit not in SIZE_UNITS:
        raise ValueError(f"未知单位 {unit!r}，支持 B/K/M/G/T")
    return int(float(num) * SIZE_UNITS[unit])


def human_size(n: float) -> str:
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or unit == "TB":
            return f"{n:.1f} {unit}" if unit != "B" else f"{int(n)} B"
        n /= 1024
    return f"{n:.1f} TB"


# ============================================================
# 探测
# ============================================================

@dataclass
class Probe:
    path: Path
    size: int
    duration: float
    vcodec: str
    width: int
    height: int
    audio_count: int
    subtitle_count: int

    @property
    def bytes_per_sec(self) -> float:
        return self.size / self.duration if self.duration > 0 else 0.0


def probe_file(path: Path, ffprobe: str) -> Probe:
    # ffprobe 偶发输出被截断（JSON 解析失败），重试几次比直接判坏更稳
    last_err = None
    for attempt in range(3):
        p = run([
            ffprobe, "-v", "error", "-print_format", "json",
            "-show_format", "-show_streams", str(path),
        ])
        if p.returncode != 0:
            raise RuntimeError(f"ffprobe 读取失败：{path.name}\n{p.stderr.strip()[:400]}")
        try:
            data = json.loads(p.stdout or "{}")
            break
        except json.JSONDecodeError as exc:
            last_err = exc
            if attempt < 2:
                time.sleep(0.8)
    else:
        raise RuntimeError(f"{path.name} ffprobe 输出无法解析（{last_err}）")

    fmt = data.get("format") or {}
    streams = data.get("streams") or []

    duration = float(fmt.get("duration") or 0)
    size = int(fmt.get("size") or 0) or path.stat().st_size

    if duration <= 0:
        raise RuntimeError(f"{path.name} 无法取得时长，可能文件损坏")

    video = [
        s for s in streams
        if s.get("codec_type") == "video"
        and not (s.get("disposition") or {}).get("attached_pic")
    ]
    v = video[0] if video else {}

    return Probe(
        path=path,
        size=size,
        duration=duration,
        vcodec=(v.get("codec_name") or "?"),
        width=int(v.get("width") or 0),
        height=int(v.get("height") or 0),
        audio_count=sum(1 for s in streams if s.get("codec_type") == "audio"),
        subtitle_count=sum(1 for s in streams if s.get("codec_type") == "subtitle"),
    )


# ============================================================
# 切分计划：先算段数，再均分时长
# ============================================================

def make_plan(probe: Probe, target_bytes: int, min_segment_sec: float) -> tuple[int, float]:
    """返回 (段数, 每段秒数)。"""
    if probe.size <= target_bytes:
        return 1, probe.duration

    est = target_bytes * DEFAULTS["safety"] / probe.bytes_per_sec
    count = max(1, round(probe.duration / est))
    # 文件确实超目标时至少切 2 段，避免 1.0~1.4 倍目标大小的文件被漏切
    if count < 2:
        count = 2

    # 防止目标太小切出一堆碎段
    max_count = max(1, int(probe.duration // min_segment_sec))
    count = min(count, max_count)

    return count, probe.duration / count


# ============================================================
# 执行器（可扩展）
# ============================================================

def register_mode(name: str):
    def deco(fn):
        MODES[name] = fn
        return fn
    return deco


@register_mode("fast")
def split_fast(src: Path, probe: Probe, target: int, out_dir: Path,
               pattern: str, tools: dict, dry_run: bool) -> list[Path]:
    """流复制 + segment muxer，一次调用切完。"""
    count, seg_time = make_plan(probe, target, DEFAULTS["min_segment_sec"])

    if count <= 1:
        print(f"  文件 {human_size(probe.size)} 未超过目标 {human_size(target)}，无需切分")
        return []

    out_dir.mkdir(parents=True, exist_ok=True)
    seg_format, seg_ext = container_of(src)
    tmp_pattern = "seg_%03d" + seg_ext

    cmd = [
        tools["ffmpeg"], "-hide_banner", "-loglevel", "error", "-y",
        "-i", str(src),
        "-map", "0", "-ignore_unknown",
        "-c", "copy",
        "-f", "segment",
        "-segment_time", f"{seg_time:.6f}",
        "-reset_timestamps", "1",
        "-segment_format", seg_format,
        str(out_dir / tmp_pattern),
    ]
    if dry_run:
        print("  [dry-run] 预计切 %d 段，每段约 %.1f 秒" % (count, seg_time))
        print("  [dry-run] " + " ".join(cmd))
        return []

    t0 = time.time()
    p = run(cmd, timeout=None)
    if p.returncode != 0:
        # 有些录制文件带 rtp/data 等 MP4 容器装不下的流，-map 0 会直接失败。
        # 这时降级成只映射视频+音频再试一次。
        err = (p.stderr or "").strip()
        fallback = list(cmd)
        i = fallback.index("-map")
        fallback[i:i + 2] = ["-map", "0:v:0", "-map", "0:a?"]
        for junk in sorted(out_dir.glob("seg_*" + seg_ext)):
            junk.unlink(missing_ok=True)
        p = run(fallback, timeout=None)
        if p.returncode != 0:
            raise RuntimeError(
                f"ffmpeg 切分失败（已尝试只保留视频+音频）：\n"
                f"{((p.stderr or err) or '').strip()[-800:]}"
            )
        print("  注意：原文件含无法放进 MP4 的数据流，已只保留视频+音频")

    parts = sorted(out_dir.glob("seg_*" + seg_ext))
    if not parts:
        raise RuntimeError("ffmpeg 执行完但没有产出分段文件")

    # 少数文件的 ELST（编辑列表）是坏的：ffmpeg 解析到它就直接放弃，
    # 结果只切出 1 段也算"成功"。忽略编辑列表重试一次就能正常切分。
    if len(parts) < 2:
        retry = list(cmd)
        idx = retry.index("-i")
        retry[idx:idx + 1] = ["-ignore_editlist", "1", "-i"]
        first = parts[0]
        backup = first.with_name("_keep_first" + seg_ext)
        first.replace(backup)
        p2 = run(retry, timeout=None)
        new_parts = sorted(out_dir.glob("seg_*" + seg_ext))
        if p2.returncode == 0 and len(new_parts) >= 2:
            backup.unlink(missing_ok=True)
            parts = new_parts
            print("  注意：原文件的编辑列表(ELST)损坏，已忽略编辑列表重新切分")
        else:
            for junk in sorted(out_dir.glob("seg_*" + seg_ext)):
                junk.unlink(missing_ok=True)
            backup.replace(first)

    finals = []
    for i, part in enumerate(parts, start=1):
        dst = out_dir / pattern.format(stem=src.stem, n=i, index=i)
        part.replace(dst)
        finals.append(dst)

    print(f"  切分完成：{len(finals)} 段，用时 {time.time() - t0:.1f} 秒")
    return finals


@register_mode("encode")
def split_encode(src: Path, probe: Probe, target: int, out_dir: Path,
                 pattern: str, tools: dict, dry_run: bool) -> list[Path]:
    """NVENC 重编码：按目标大小反推码率，时长均分。"""
    count, seg_time = make_plan(probe, target, DEFAULTS["min_segment_sec"])
    out_dir.mkdir(parents=True, exist_ok=True)

    if count <= 1:
        print(f"  文件 {human_size(probe.size)} 未超过目标，无需切分")
        return []

    encoder = f"{DEFAULTS['video_codec']}_nvenc"
    audio_bps = 192_000
    # 目标码率 = 每段字节数 * 8 / 每段秒数，扣掉音轨，留 5% 余量
    total_bps = int(target * 8 / seg_time * 0.95)
    video_bps = max(200_000, total_bps - audio_bps)

    finals = []
    for i in range(1, count + 1):
        dst = out_dir / pattern.format(stem=src.stem, n=i, index=i)
        start = (i - 1) * seg_time
        is_last = (i == count)

        if dry_run:
            print(f"  [dry-run] 第 {i} 段 start={start:.2f}s "
                  f"dur={'到结尾' if is_last else f'{seg_time:.2f}s'} "
                  f"码率={video_bps // 1000}k")
            continue

        cmd = [
            tools["ffmpeg"], "-hide_banner", "-loglevel", "error", "-y",
            "-ss", f"{start:.6f}", "-i", str(src),
            "-map", "0", "-ignore_unknown",
            "-c:v", encoder, "-preset", "p4", "-rc", "vbr",
            "-b:v", str(video_bps),
            "-maxrate", str(int(video_bps * 1.4)),
            "-bufsize", str(int(video_bps * 2.8)),
            "-c:a", "aac", "-b:a", DEFAULTS["audio_bitrate"],
        ]
        if not is_last:
            cmd += ["-t", f"{seg_time:.6f}"]
        cmd.append(str(dst))

        p = run(cmd)
        if p.returncode != 0:
            raise RuntimeError(f"第 {i} 段编码失败：\n{(p.stderr or '').strip()[-600:]}")

        if dst.exists() and dst.stat().st_size > 1024:
            finals.append(dst)
        else:
            dst.unlink(missing_ok=True)

    print(f"  重编码完成：{len(finals)} 段")
    return finals


# ============================================================
# 校验与报告
# ============================================================

def verify_outputs(files: list[Path], probe: Probe, target: int, ffprobe: str) -> None:
    if not files:
        return

    print("\n  {:<28} {:>10} {:>9} {:>7}".format("输出文件", "大小", "时长", "偏差"))
    print("  " + "-" * 58)

    total_dur = 0.0
    ok = True

    for f in files:
        try:
            info = probe_file(f, ffprobe)
        except Exception as exc:               # noqa: BLE001
            print(f"  {f.name:<28} 读取失败: {exc}")
            ok = False
            continue

        dev = (info.size / target - 1) * 100 if target else 0
        total_dur += info.duration
        # 关键帧吸附本身带来 ±15% 的正常波动，超 20% 才值得提示
        flag = "" if abs(dev) <= 20 or len(files) == 1 else "  <-偏差偏大"
        print("  {:<28} {:>10} {:>8.1f}s {:>+6.1f}%{}".format(
            f.name, human_size(info.size), info.duration, dev, flag))

    drift = (total_dur / probe.duration - 1) * 100 if probe.duration else 0
    print("  " + "-" * 58)
    print(f"  合计 {len(files)} 段，总时长 {total_dur:.1f}s "
          f"(源 {probe.duration:.1f}s，偏差 {drift:+.2f}%)")

    if abs(drift) > 3:
        print("  ! 总时长偏差偏大，建议检查输出")


# ============================================================
# 主流程
# ============================================================

def resolve_inputs(raw: str) -> list[Path]:
    p = Path(raw.strip().strip('"').strip("'"))
    if p.is_dir():
        files = sorted(
            f for f in p.iterdir()
            if f.is_file() and f.suffix.lower() in {".mp4", ".mov", ".m4v", ".mkv"}
        )
        if not files:
            raise FileNotFoundError(f"目录里没有可处理的视频：{p}")
        return files
    if not p.exists():
        raise FileNotFoundError(f"输入不存在：{p}")
    return [p]


def split_one(src: Path, target: int, args, tools: dict) -> list[Path]:
    print(f"\n[文件] {src}")
    probe = probe_file(src, tools["ffprobe"])
    print(f"  源：{human_size(probe.size)} / {probe.duration:.1f}s / "
          f"{probe.vcodec} {probe.width}x{probe.height} / "
          f"音轨 {probe.audio_count} 字幕 {probe.subtitle_count}")

    if args.mode == "fast" and probe.vcodec not in {
        "h264", "hevc", "av1", "mpeg4", "mpeg2video", "mjpeg", "vp9",
    }:
        print(f"  ! 视频编码 {probe.vcodec} 流复制到 MP4 可能不兼容，考虑 --mode encode")

    count, seg_time = make_plan(probe, target, DEFAULTS["min_segment_sec"])
    print(f"  计划：{count} 段，每段约 {seg_time:.1f}s ≈ {human_size(target)}")

    out_dir = Path(args.out_dir) if args.out_dir else src.parent / f"{src.stem}_parts"

    files = MODES[args.mode](src, probe, target, out_dir, args.pattern, tools, args.dry_run)

    if not args.dry_run and files:
        verify_outputs(files, probe, target, tools["ffprobe"])
        print(f"  输出目录：{out_dir}")

    return files


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="mp4split",
        description="按目标文件大小把 MP4 切成多段（默认流复制，不重编码）",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="示例：\n"
               "  mp4split.py video.mp4 500MB\n"
               "  mp4split.py video.mp4 500MB --mode encode\n"
               "  mp4split.py D:/剧集 500MB --out-dir D:/切好的\n",
    )
    ap.add_argument("input", nargs="?", help="MP4 文件或目录（省略则交互输入）")
    ap.add_argument("size", nargs="?", help="每段目标大小，如 500MB / 1.5GB / 500000000")
    ap.add_argument("--mode", default=DEFAULTS["mode"], choices=sorted(MODES),
                    help="切分模式：fast=流复制(默认) / encode=NVENC 重编码")
    ap.add_argument("--out-dir", help="输出目录（默认 <视频名>_parts）")
    ap.add_argument("--pattern", default=DEFAULTS["pattern"],
                    help="命名模板，占位符 {stem} {n} {index}，默认 {stem}_part{n:03d}.mp4")
    ap.add_argument("--dry-run", action="store_true", help="只打印计划，不实际执行")
    ap.add_argument("--json", action="store_true", help="以 JSON 输出结果摘要")
    ap.add_argument("--ffmpeg", help="ffmpeg 可执行文件路径")
    ap.add_argument("--ffprobe", help="ffprobe 可执行文件路径")
    ap.add_argument("--config", help="JSON 配置文件，覆盖默认值")
    ap.add_argument("--version", action="version", version=f"mp4split {__version__}")
    return ap


def apply_config(path: str) -> None:
    with open(path, "r", encoding="utf-8") as fh:
        cfg = json.load(fh)
    for k, v in cfg.items():
        if k in DEFAULTS:
            DEFAULTS[k] = v
        elif k == "pattern":
            DEFAULTS["pattern"] = v


def interactive() -> tuple[str, str]:
    print("=" * 56)
    print(" mp4split — 按大小切分视频")
    print("=" * 56)
    src = input("视频路径（可拖入本窗口）: ").strip()
    size = input("每段大小（如 500MB / 1.5GB）: ").strip()
    return src, size


def main(argv: list[str] | None = None) -> int:
    ap = build_parser()
    args = ap.parse_args(argv)

    if args.config:
        apply_config(args.config)

    if not args.input or not args.size:
        try:
            if args.input:
                # 把视频拖到 bat 上时只有路径，只补问大小
                src_raw = args.input
                size_raw = input("每段大小（如 500MB / 1.5GB）: ").strip()
            else:
                src_raw, size_raw = interactive()
        except (EOFError, KeyboardInterrupt):
            print("\n已取消")
            return 130
    else:
        src_raw, size_raw = args.input, args.size

    try:
        target = parse_size(size_raw)
    except ValueError as exc:
        print(f"参数错误：{exc}")
        return 2

    if target < 1024 * 1024:
        print("参数错误：目标大小太小（建议 >= 1MB）")
        return 2

    print(f"\n目标：每段 {human_size(target)}（{target:,} 字节）  模式：{args.mode}")

    try:
        tools = {
            "ffmpeg": args.ffmpeg or find_tool("ffmpeg"),
            "ffprobe": args.ffprobe or find_tool("ffprobe"),
        }
    except FileNotFoundError as exc:
        print(f"环境错误：{exc}")
        return 3

    try:
        sources = resolve_inputs(src_raw)
    except FileNotFoundError as exc:
        print(f"输入错误：{exc}")
        return 4

    summary = []
    failures = 0

    for src in sources:
        try:
            files = split_one(src, target, args, tools)
            summary.append({
                "input": str(src),
                "segments": [str(f) for f in files],
                "count": len(files),
            })
        except Exception as exc:              # noqa: BLE001
            failures += 1
            print(f"  处理失败：{exc}", file=sys.stderr)

    if args.json:
        print(json.dumps(summary, ensure_ascii=False, indent=2))
    elif len(sources) > 1:
        print(f"\n批量完成：{len(sources) - failures}/{len(sources)} 个文件成功")

    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
