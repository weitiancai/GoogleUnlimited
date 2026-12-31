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
DB_FILE = BASE / "gphotos.db"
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


def db_log_age_min() -> float | None:
    """SQLite logs 表里最新一条记录距今多少分钟。

    关键：watcher 是 silent 后台模式时**不会**写 job_watch.log（Write-Log 写的是
    SQLite 的 logs 表），所以用日志文件的 mtime 判断卡死会永远误判 STALL。
    这个函数才是真实的活动信号。
    """
    try:
        import sqlite3
        con = sqlite3.connect(f"file:{DB_FILE}?mode=ro", uri=True)
        try:
            row = con.execute("SELECT MAX(timestamp) FROM logs").fetchone()
        finally:
            con.close()
        ts = (row or [None])[0]
        if not ts:
            return None
        return (datetime.now() - datetime.strptime(str(ts), "%Y-%m-%d %H:%M:%S")).total_seconds() / 60
    except Exception:  # noqa: BLE001
        return None


def progress_file_age_min() -> float | None:
    """上传进度文件距今多少分钟；没有进度文件说明当前没有上传在跑。

    上传引擎每秒写一次进度文件，这是最灵敏的存活信号。

    注意：%TEMP% 里会残留上一次崩溃的旧进度文件（可以几天前的老文件）。
    只认 STALL_MIN 分钟以内的新鲜文件，否则会把"当前正好在两个文件之间"
    误判成"13 天没动过"。
    """
    try:
        import glob
        import tempfile
        best = None
        for p in glob.glob(os.path.join(tempfile.gettempdir(), "gotohp-progress-*.json")):
            try:
                m = os.path.getmtime(p)
            except OSError:
                continue
            if (time.time() - m) > STALL_MIN * 60:
                continue          # 旧残留不算"当前在传"
            if best is None or m > best:
                best = m
        if best is None:
            return None
        return (time.time() - best) / 60
    except Exception:  # noqa: BLE001
        return None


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
    """当前上传进度。

    优先读引擎写的进度文件（%TEMP%\\gotohp-progress-*.json），它带服务端确认的
    字节数，silent 模式下日志文件是陈旧的，只能当兜底。
    """
    out = {"line": "", "percent": None, "done_mb": None, "total_mb": None, "eta": ""}
    try:
        import glob
        import tempfile
        best = None
        for p in glob.glob(os.path.join(tempfile.gettempdir(), "gotohp-progress-*.json")):
            try:
                m = os.path.getmtime(p)
            except OSError:
                continue
            # 超过阈值没更新的进度文件是上次崩溃的残留，不算"当前在传"
            if (time.time() - m) > STALL_MIN * 60:
                continue
            if best is None or m > best:
                best = p
        if best:
            data = json.loads(Path(best).read_text(encoding="utf-8", errors="replace"))
            files = data.get("files") or []
            if files:
                f0 = files[0]
                done = float(f0.get("uploaded", 0))
                total = float(f0.get("total", 0))
                out.update(
                    line=str(f0.get("file", "")),
                    percent=round(done * 100.0 / total, 1) if total else None,
                    done_mb=round(done / 1024 / 1024, 1),
                    total_mb=round(total / 1024 / 1024, 1),
                    eta="",
                )
                return out
    except Exception:  # noqa: BLE001
        pass

    # 兜底：从日志尾部提取最后一条进度条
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
    """列出 watcher 与 gotohp 进程。

    watcher 必须按**命令行**识别（命令行里带 WatchAndUpload.ps1）。只按进程名
    匹配 pwsh 会把用户终端、Agent 的 shell 等一起算进来，导致"watcher 还活着"
    的误判——真死了也不会去拉起。
    """
    res = {"pwsh": [], "gotohp": []}
    p = run(["tasklist", "/FO", "CSV", "/NH"])
    if p.returncode == 0:
        for line in (p.stdout or "").splitlines():
            cols = [c.strip('"') for c in line.split('","')]
            if len(cols) < 2:
                continue
            name, pid = cols[0].lstrip('"'), cols[1]
            low = name.lower()
            if low.startswith("gotohp"):
                res["gotohp"].append({"name": name, "pid": pid})

    # watcher：命令行含 WatchAndUpload.ps1。用 PowerShell 查（wmic 在新 Windows
    # 上已被移除）。必须排除 $PID —— 查询命令自己的命令行里也含 WatchAndUpload.ps1，
    # 不排除就会把自己算成 watcher。
    try:
        q = run(["powershell", "-NoProfile", "-Command",
                 "(Get-CimInstance Win32_Process -Filter "
                 "\"Name='pwsh.exe' or Name='powershell.exe'\" | "
                 "Where-Object { $_.CommandLine -like '*WatchAndUpload.ps1*' "
                 "-and $_.ProcessId -ne $PID } | "
                 "ForEach-Object { $_.ProcessId }) -join ' '"], timeout=45)
        for pid in (q.stdout or "").split():
            if pid.isdigit():
                res["pwsh"].append({"name": "pwsh.exe", "pid": pid})
    except Exception:  # noqa: BLE001
        pass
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
    # job_watch.log 只在交互模式下有内容，silent 后台模式不更新它，
    # 拿它的 mtime 判断卡死会 100% 误判 STALL，进而 --fix 杀掉正在上传的进程。
    # 真实信号有三个：watcher 进程在不在、上传进度文件新不新、DB 日志新不新。
    try:
        log_age_min = (time.time() - LOG_FILE.stat().st_mtime) / 60
    except Exception:  # noqa: BLE001
        log_age_min = 9999.0
    db_age_min = db_log_age_min()
    prog_age_min = progress_file_age_min()

    pwsh_alive = bool(procs["pwsh"])
    gotohp_alive = bool(procs["gotohp"])

    if not pwsh_alive:
        stalled = True
        stall_reason = "watcher 进程不存在"
    elif not gotohp_alive:
        # 没有上传子进程 = 当前没在传。%TEMP% 里可能残留着上次崩溃的进度文件，
        # 那不是"卡死"的证据。
        stalled = False
        stall_reason = ""
    elif prog_age_min is None:
        stalled = False
        stall_reason = ""
    else:
        stalled = prog_age_min > STALL_MIN
        stall_reason = (f"上传进度文件已 {prog_age_min:.1f} 分钟没更新"
                        if stalled else "")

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
    # 两种卡住形态：watcher 进程死了，或上传进度文件长时间不更新（上传僵住）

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
        actions.append(stall_reason or "watcher 无响应")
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
                    # pwsh 还在但上传僵住：等 60 秒看进度文件是否恢复
                    time.sleep(60)
                age2 = progress_file_age_min()
                age2 = 9999.0 if age2 is None else age2
                if age2 < 2:
                    actions.append(f"recovered, progress active again ({age2:.1f} min)")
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
        "db_log_age_min": round(db_age_min, 1) if db_age_min is not None else None,
        "progress_age_min": round(prog_age_min, 1) if prog_age_min is not None else None,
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
        print(f"  真实活动 : db_log={db_age_min if db_age_min is None else round(db_age_min,1)} min   "
              f"progress={prog_age_min if prog_age_min is None else round(prog_age_min,1)} min")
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
