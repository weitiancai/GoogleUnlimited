#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
monitor_upload.py - GoogleUnlimited 上传巡检 + 自动修复

设计目标：给定时任务一个确定性的判断入口，而不是每次靠人/agent 临场猜。

判断逻辑：
  1. 读 watcher_state.json 拿 index / queue_remaining / current_file
  2. 看 job_watch.log 的 mtime 和最后一行进度
  3. 与上次巡检快照比对（monitor_state.json）算出「这几个小时推进了多少」
  4. 日志超过 STALL_MIN 分钟没写入 -> 判定 STALL
  5. 环境体检：Clash 代理端口、磁盘余量、gotohp/pwsh 进程

用法：
  python monitor_upload.py            # 只检测，打印报告
  python monitor_upload.py --fix      # 检测 + 自动修复（清回收站 / 杀僵死进程 / 重启 watcher）
  python monitor_upload.py --json     # 机器可读输出

退出码：0=正常  2=已修复  3=需要人工  1=参数/内部错误
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

BASE = Path(r"C:\Users\17119\GoogleUnlimited")
STATE_FILE = BASE / "watcher_state.json"
LOG_FILE = BASE / "job_watch.log"
MON_FILE = BASE / "monitor_state.json"
PS1 = BASE / "WatchAndUpload.ps1"
PWSH = shutil.which("pwsh") or r"C:\Program Files\PowerShell\7\pwsh.exe"
# 代理端口跟着 gotohp.config 走（默认 7897），可用环境变量覆盖
PROXY_HOST = os.environ.get("GOTOHP_PROXY_HOST", "127.0.0.1")
PROXY_PORT = int(os.environ.get("GOTOHP_PROXY_PORT", "7897"))

STALL_MIN = 12          # 日志 12 分钟无写入 -> 卡住
LOW_DISK_GB = 15.0      # 低于此值尝试清回收站
CNW = 0x08000000


# ---------------------------------------------------------------- 基础

def now_str() -> str:
    return datetime.now().strftime("%Y-%m-%d %H:%M:%S")


def run(cmd, timeout=30):
    try:
        return subprocess.run(
            cmd, capture_output=True, text=True, encoding="utf-8",
            errors="replace", timeout=timeout, creationflags=CNW,
        )
    except Exception as exc:  # noqa: BLE001
        return subprocess.CompletedProcess(cmd, -1, "", str(exc))


def disk_free_gb() -> float:
    return shutil.disk_usage("C:/").free / 1024 ** 3


# ---------------------------------------------------------------- 状态读取

def read_heartbeat() -> dict:
    """心跳文件可能正被写入，重试几次。"""
    for _ in range(3):
        try:
            raw = STATE_FILE.read_text(encoding="utf-8", errors="replace").strip()
            if raw:
                return json.loads(raw)
        except Exception:  # noqa: BLE001
            pass
        time.sleep(0.4)
    return {}


def read_last_progress() -> dict:
    """从日志尾部提取最后一条进度条。"""
    out = {"line": "", "percent": None, "done_mb": None, "total_mb": None, "eta": ""}
    try:
        with LOG_FILE.open("rb") as fh:
            fh.seek(0, os.SEEK_END)
            size = fh.tell()
            fh.seek(max(0, size - 20000))
            tail = fh.read().decode("utf-8", errors="replace")
    except Exception:  # noqa: BLE001
        return out

    pat = re.compile(
        r"\[\s*[#\-.]+\s*\]\s+([\d.]+)%\s*\|\s*([\d.]+)\s*/\s*([\d.]+)\s*MB\s*\(([^)]*)\)"
    )
    for line in reversed(tail.splitlines()):
        m = pat.search(line)
        if m:
            out.update(
                line=line.strip(),
                percent=float(m.group(1)),
                done_mb=float(m.group(2)),
                total_mb=float(m.group(3)),
                eta=m.group(4).strip(),
            )
            break
    return out


def read_monitor_state() -> dict:
    try:
        return json.loads(MON_FILE.read_text(encoding="utf-8"))
    except Exception:  # noqa: BLE001
        return {}


def write_monitor_state(d: dict) -> None:
    try:
        MON_FILE.write_text(json.dumps(d, ensure_ascii=False, indent=2), encoding="utf-8")
    except Exception:  # noqa: BLE001
        pass


# ---------------------------------------------------------------- 进程 / 环境

def processes() -> dict:
    """列出 watcher(pwsh) 与 gotohp 进程。"""
    res = {"pwsh": [], "gotohp": []}
    p = run(["tasklist", "/FO", "CSV", "/NH"])
    if p.returncode != 0:
        return res
    for line in (p.stdout or "").splitlines():
        cols = [c.strip('"') for c in line.split('","')]
        if len(cols) < 2:
            continue
        name, pid = cols[0].lstrip('"'), cols[1]
        low = name.lower()
        if low.startswith("gotohp"):
            res["gotohp"].append({"name": name, "pid": pid})
        elif low in ("pwsh.exe", "powershell.exe"):
            res["pwsh"].append({"name": name, "pid": pid})
    return res


def proxy_ok(timeout=4.0) -> bool:
    try:
        with socket.create_connection((PROXY_HOST, PROXY_PORT), timeout=timeout):
            return True
    except Exception:  # noqa: BLE001
        return False


def google_reachable(timeout=12.0) -> bool:
    """经代理探测 Google Photos 端点是否通。"""
    p = run([
        "curl", "-x", f"http://{PROXY_HOST}:{PROXY_PORT}", "-s", "-o", os.devnull,
        "-w", "%{http_code}", "--max-time", str(int(timeout)),
        "https://photoslibrary.googleapis.com/",
    ], timeout=timeout + 6)
    code = (p.stdout or "").strip()
    return code not in ("", "000")


# ---------------------------------------------------------------- 修复动作

def empty_recycle_bin() -> bool:
    # 本机 360 防误删会把删除重定向到回收站，空间不释放 -> 需要清空
    p = run([
        "powershell", "-NoProfile", "-Command",
        "Clear-RecycleBin -DriveLetter C -Force -ErrorAction SilentlyContinue",
    ], timeout=180)
    return p.returncode == 0


def kill_pid(pid: str) -> bool:
    p = run(["taskkill", "/PID", str(pid), "/T", "/F"], timeout=30)
    return p.returncode == 0


def launch_watcher() -> dict:
    """以 DETACHED_PROCESS 拉起 watcher，尽量脱离当前进程树。"""
    log = BASE / f"watch_restart_{datetime.now():%Y%m%d_%H%M%S}.log"
    flags = 0
    if os.name == "nt":
        flags = 0x00000008 | 0x00000200  # DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP
    try:
        with log.open("ab") as fh:
            proc = subprocess.Popen(
                [PWSH, "-NoProfile", "-ExecutionPolicy", "Bypass",
                 "-WindowStyle", "Hidden", "-File", str(PS1)],
                cwd=str(BASE), stdout=fh, stderr=subprocess.STDOUT,
                stdin=subprocess.DEVNULL, creationflags=flags, close_fds=True,
            )
        return {"ok": True, "pid": proc.pid, "log": str(log)}
    except Exception as exc:  # noqa: BLE001
        return {"ok": False, "error": str(exc)}


# ---------------------------------------------------------------- 主流程

def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--fix", action="store_true", help="允许自动修复")
    ap.add_argument("--json", action="store_true", help="输出 JSON")
    args = ap.parse_args()

    hb = read_heartbeat()
    prog = read_last_progress()
    prev = read_monitor_state()
    procs = processes()

    # --- 卡住判定
    try:
        log_age_min = (time.time() - LOG_FILE.stat().st_mtime) / 60
    except Exception:  # noqa: BLE001
        log_age_min = 9999.0

    index = hb.get("index")
    total = hb.get("total")
    remaining = hb.get("queue_remaining")
    phase = hb.get("phase", "?")

    prev_index = prev.get("index")
    prev_ts = prev.get("checked_at")
    advanced = None
    if isinstance(prev_index, int) and isinstance(index, int):
        advanced = index - prev_index

    # 上轮已完成数量 / 本轮推进速度（按时间折算成 MB/s）
    hours = None
    mbps = None
    if prev_ts:
        try:
            dt = (datetime.now() - datetime.strptime(prev_ts, "%Y-%m-%d %H:%M:%S")).total_seconds()
            hours = dt / 3600
            if advanced and hours > 0.05:
                # 用平均段大小 470MB 估算（片段实测均值 476MB）
                mbps = advanced * 470 / (dt)
        except Exception:  # noqa: BLE001
            pass

    finished = bool(total) and isinstance(remaining, int) and remaining == 0
    # 两种卡住形态：日志静默超过阈值，或上传子进程消失（主进程僵住）
    stalled = log_age_min > STALL_MIN or (
        not finished and not procs["gotohp"] and log_age_min > 3
    )

    env = {
        "proxy": proxy_ok(),
        "disk_gb": round(disk_free_gb(), 2),
    }

    actions: list[str] = []
    status = "OK"
    needs_human = False

    if finished:
        status = "DONE"
    elif stalled:
        status = "STALL"
        actions.append(f"log silent {log_age_min:.1f} min")
        if not env["proxy"]:
            actions.append("proxy 127.0.0.1:%d unreachable" % PROXY_PORT)
            needs_human = True
        if env["disk_gb"] < LOW_DISK_GB:
            actions.append(f"disk low {env['disk_gb']}G")

        if args.fix:
            # 1) 清僵死的 gotohp
            for g in procs["gotohp"]:
                if kill_pid(g["pid"]):
                    actions.append(f"killed gotohp {g['pid']}")
            time.sleep(2)
            # 2) 空间不够先清回收站
            if env["disk_gb"] < LOW_DISK_GB:
                if empty_recycle_bin():
                    time.sleep(3)
                    actions.append(f"recycle bin emptied -> {disk_free_gb():.1f}G")
            # 3) 若 watcher 主体也死了，重启
            if not env["proxy"]:
                actions.append("cannot restart: proxy down")
                needs_human = True
            else:
                if not procs["pwsh"]:
                    r = launch_watcher()
                    actions.append(f"launch watcher: {r}")
                    time.sleep(45)
                else:
                    # pwsh 还在但没干活：等 60 秒看日志是否恢复
                    time.sleep(60)
                try:
                    age2 = (time.time() - LOG_FILE.stat().st_mtime) / 60
                except Exception:  # noqa: BLE001
                    age2 = 9999.0
                if age2 < 2:
                    actions.append(f"recovered, log active again ({age2:.1f} min)")
                    status = "FIXED"
                    hb = read_heartbeat()
                    prog = read_last_progress()
                else:
                    actions.append(f"still silent {age2:.1f} min")
                    needs_human = True

    if stalled and status == "STALL":
        # 只检测没修，或修了没成功 -> 需要人工介入
        needs_human = True

    report = {
        "checked_at": now_str(),
        "status": status,
        "index": index,
        "total": total,
        "remaining": remaining,
        "current_file": hb.get("current_file"),
        "percent": prog.get("percent"),
        "log_age_min": round(log_age_min, 1),
        "rate_mbps": round(mbps, 2) if mbps else None,
        "advanced_since_last": advanced,
        "hours_since_last": round(hours, 2) if hours else None,
        "disk_gb": env["disk_gb"],
        "proxy_ok": env["proxy"],
        "pwsh_pids": [p["pid"] for p in procs["pwsh"]],
        "gotohp_pids": [p["pid"] for p in procs["gotohp"]],
        "actions": actions,
        "needs_human": needs_human,
    }

    # 收敛 ETA
    if mbps and isinstance(remaining, int) and mbps > 0:
        report["eta_hours"] = round(remaining * 470 / 1024 / mbps / 1, 1)

    write_monitor_state({
        "checked_at": report["checked_at"],
        "index": index,
        "remaining": remaining,
        "status": status,
    })

    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print(f"[{report['checked_at']}] status={status}")
        print(f"  progress : {index}/{total}  remaining={remaining}  "
              f"file={report['current_file']}  {prog.get('percent')}%")
        print(f"  log idle : {log_age_min:.1f} min   disk={env['disk_gb']}G   proxy={env['proxy']}")
        if advanced is not None:
            if mbps:
                print(f"  since last check: +{advanced} files in {hours:.2f}h  (≈{mbps:.2f} MB/s)")
            else:
                print(f"  since last check: +{advanced} files in {hours:.2f}h")
        if report.get("eta_hours"):
            print(f"  eta      : ~{report['eta_hours']} h")
        print(f"  procs    : pwsh={report['pwsh_pids']} gotohp={report['gotohp_pids']}")
        for a in actions:
            print(f"  action   : {a}")

    if finished:
        return 0
    if needs_human:
        return 3
    return 2 if status == "FIXED" else 0


if __name__ == "__main__":
    sys.exit(main())
