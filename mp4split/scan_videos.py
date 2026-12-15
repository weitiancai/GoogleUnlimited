#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""体检 ~/Videos 下所有 mp4：能否解析、时长、编码、是否已是片段。
只读，不改任何文件。输出 JSON 供后续批处理挑选用。"""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(sys.argv[1] if len(sys.argv) > 1 else r"C:\Users\17119\Videos")
OUT = Path(sys.argv[2] if len(sys.argv) > 2 else r"C:\Users\17119\software\mp4split\scan_result.json")
SEG = re.compile(r"[（(]\d+[）)]$")

def find(name):
    for p in os.environ.get("PATH", "").split(os.pathsep):
        f = Path(p) / (name + ".exe")
        if f.exists():
            return str(f)
    for root in [Path.home() / "software", Path("C:/ffmpeg")]:
        if root.exists():
            for f in root.glob(f"**/bin/{name}.exe"):
                return str(f)
    raise FileNotFoundError(name)


FFPROBE = find("ffprobe")
CREATE_NO_WINDOW = 0x08000000

rows = []
for f in sorted(ROOT.rglob("*.mp4")):
    if not f.is_file():
        continue
    rec = {
        "path": str(f),
        "size": f.stat().st_size,
        "already_split": bool(SEG.search(f.stem)),
        "ok": False,
        "reason": "",
        "duration": 0.0,
        "vcodec": "",
        "acodec": "",
    }
    try:
        r = subprocess.run(
            [FFPROBE, "-v", "error", "-print_format", "json",
             "-show_format", "-show_streams", str(f)],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
            timeout=90, creationflags=CREATE_NO_WINDOW,
        )
        if r.returncode != 0 or not r.stdout.strip():
            rec["reason"] = "ffprobe 解析失败"
        else:
            j = json.loads(r.stdout)
            fmt = j.get("format") or {}
            streams = j.get("streams") or []
            vs = [s for s in streams if s.get("codec_type") == "video"]
            as_ = [s for s in streams if s.get("codec_type") == "audio"]
            rec["duration"] = float(fmt.get("duration") or 0)
            if not vs:
                rec["reason"] = "无视频流"
            elif rec["duration"] <= 1:
                rec["reason"] = "时长异常"
            else:
                rec["vcodec"] = vs[0].get("codec_name", "")
                rec["acodec"] = as_[0].get("codec_name", "") if as_ else ""
                rec["ok"] = True
    except subprocess.TimeoutExpired:
        rec["reason"] = "ffprobe 超时（文件损坏或网络盘卡死）"
    except Exception as exc:  # noqa: BLE001
        rec["reason"] = f"异常 {type(exc).__name__}"
    rows.append(rec)
    flag = "OK " if rec["ok"] else "BAD"
    print(f"{flag} {rec['duration']:8.1f}s {rec['size']/1024/1024/1024:6.2f}G "
          f"{rec['vcodec'] or '-':12s} {f.name[:60]} {rec['reason']}", flush=True)

OUT.write_text(json.dumps(rows, ensure_ascii=False, indent=1), encoding="utf-8")
ok = [r for r in rows if r["ok"] and not r["already_split"]]
bad = [r for r in rows if not r["ok"]]
print(f"\n合计 {len(rows)} 个：可用 {len(ok)}，坏 {len(bad)}，已片段 {len(rows)-len(ok)-len(bad)}")
print(f"结果已写入 {OUT}")
