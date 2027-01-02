#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
watchdog.py - Windows 版上传看门狗（只报告，不动手）

它做三件事：
  1. 读当前上传状态：watcher 进程、上传进度文件、SQLite 里的真实上传记录
  2. 和上次快照比对，算出「这几个小时推进了多少 / 速率多少 / 还剩多久」
  3. 把结论推送到 Bark（iOS 推送），一条 GET 请求就够

为什么不用 watcher_state.json 的 index 当进度：
  silent 后台模式下 index / total / queue_remaining 恒为 0（队列只在内存），
  拿它算推进量永远是 0。唯一可信的进度来源是 gphotos.db 的 uploads 表。

卡住的判定（任一命中即报警，且**绝不杀进程**）：
  · watcher 进程不存在              -> 挂了
  · 上传进度文件超过 N 分钟没更新   -> 传着传着卡死了
  · DB 里最近一条 SUCCESS 太老       -> 已经很久没成功传完一个了
  · 和上次巡检相比一��都没推进       -> 看着在忙其实在空转

用法：
  python watchdog.py                # 跑一次并打印报告（不推送）
  python watchdog.py --bark         # 跑一次并推送 Bark
  python watchdog.py --install      # 注册 12 小时一次的 Windows 计划任务
  python watchdog.py --uninstall    # 删除计划任务
  python watchdog.py --task-status  # 查看计划任务状态

Windows 一行命令（见 Watchdog.bat）：
  Watchdog.bat                      跑一次 + 推送
  Watchdog.bat install              注册 12 小时看门狗
  Watchdog.bat uninstall            注销
  Watchdog.bat status               看计划任务
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from monitor_upload import (  # noqa: E402
    BASE,
    DB_FILE,
    db_log_age_min,
    disk_free_gb,
    now_str,
    processes,
    progress_file_age_min,
    proxy_ok,
    read_heartbeat,
    read_last_progress,
)

WD_STATE = BASE / "watchdog_state.json"
BARK_CFG = BASE / "bark_config.json"
BARK_CFG_EXAMPLE = BASE / "bark_config.example.json"
TASK_NAME = "GoogleUnlimited Bark Watchdog"

CNW = 0x08000000
DEFAULT_INTERVAL_H = 12
DEFAULT_STALL_MIN = 30
AVG_SEG_MB = 470          # 片段实测均值


# ---------------------------------------------------------------- 配置

def load_config() -> dict:
    """Bark 密钥永远不进 git：环境变量 > 本地 bark_config.json（已 gitignore）。"""
    cfg: dict = {}
    if BARK_CFG.exists():
        try:
            cfg = json.loads(BARK_CFG.read_text(encoding="utf-8-sig"))
        except Exception:  # noqa: BLE001
            cfg = {}
    if not cfg and BARK_CFG_EXAMPLE.exists():
        try:
            cfg = json.loads(BARK_CFG_EXAMPLE.read_text(encoding="utf-8-sig"))
        except Exception:  # noqa: BLE001
            cfg = {}
    env_key = os.environ.get("BARK_KEY", "").strip()
    if env_key:
        cfg["key"] = env_key
    cfg.setdefault("server", "https://api.day.app")
    cfg.setdefault("group", "GoogleUnlimited")
    cfg.setdefault("ttl", 600)
    cfg.setdefault("watch_dir", r"E:\PhotosUpload")
    cfg.setdefault("stall_minutes", DEFAULT_STALL_MIN)
    cfg.setdefault("interval_hours", DEFAULT_INTERVAL_H)
    return cfg


def write_example_config() -> None:
    """首次使用时生成一份可直接编辑的本地配置（密钥请自行填）。"""
    if BARK_CFG.exists():
        return
    example = {
        "key": "",
        "server": "https://api.day.app",
        "group": "GoogleUnlimited",
        "ttl": 600,
        "watch_dir": r"E:\PhotosUpload",
        "stall_minutes": DEFAULT_STALL_MIN,
        "interval_hours": DEFAULT_INTERVAL_H,
        "_note": "key 从 Bark App 里拿到，形如 xxxxxxxxxxxxxxxxxxxxxxxx；本文件已在 .gitignore 里",
    }
    BARK_CFG.write_text(
        json.dumps(example, ensure_ascii=False, indent=2), encoding="utf-8"
    )


# ---------------------------------------------------------------- 进度

MEDIA_EXT = (".mp4", ".mkv", ".mov", ".avi", ".wmv", ".m4v", ".ts", ".webm", ".mpg", ".mpeg")


def watch_roots(cfg: dict) -> list[str]:
    """监控目录清单——直接读 watcher 自己的 watch_dirs.txt，别自己维护一份。

    盘符会变（E: 变 D:）、目录会增减，只有 watcher 读的那份才是真的。
    读不到就退回 bark_config.json 里的 watch_dir。
    """
    roots: list[str] = []
    f = BASE / "watch_dirs.txt"
    if f.exists():
        try:
            for line in f.read_text(encoding="utf-8-sig").splitlines():
                s = line.strip()
                if s and not s.startswith("#"):
                    roots.append(s)
        except Exception:  # noqa: BLE001
            roots = []
    if not roots:
        wd = str(cfg.get("watch_dir") or "").strip()
        if wd:
            roots = [wd]
    return roots


def _norm(p: str) -> str:
    try:
        return os.path.normcase(os.path.abspath(p))
    except Exception:  # noqa: BLE001
        return os.path.normcase(p)


def uploaded_progress(roots: list[str]) -> tuple[int, int]:
    """uploads 表里属于这些监控根目录的（段数, 字节数），按路径去重。"""
    if not DB_FILE.exists() or not roots:
        return 0, 0
    seen: dict[str, int] = {}
    try:
        con = sqlite3.connect(f"file:{DB_FILE}?mode=ro", uri=True, timeout=30)
        try:
            for r in roots:
                base = _norm(r)
                for p, fs in con.execute(
                    "SELECT path, file_size FROM uploads WHERE path LIKE ?",
                    (base + os.sep + "%",),
                ):
                    seen.setdefault(_norm(p), int(fs or 0))
        finally:
            con.close()
    except Exception:  # noqa: BLE001
        return 0, 0
    return len(seen), sum(seen.values())


def scan_watch_dirs(roots: list[str]) -> dict:
    """扫描所有监控根目录，区分「已入库」和「还没传」的媒体文件。

    两个坑：
    1. 不能用「文件数 − uploads 行数」算待传数：uploads 是历史累计（含已被 purge
       掉的旧批次），差值会是 0，把有待传文件误判成空闲。
    2. 中转目录会让路径对不上：片段从 D:\\PhotosUpload 搬到 C:\\DStage 再上传，
       库里记的是 C:\\DStage 的路径，磁盘上的文件却还在 D:\\PhotosUpload。
       所以除了比对绝对路径，还比对**相对路径**——同一个根下的相对路径相同就算已传。
    """
    out = {"total": 0, "done": 0, "pending": 0, "pending_bytes": 0,
           "total_bytes": 0, "roots": len(roots)}
    if not roots:
        return out

    # 每个根：库里的绝对路径集合 + 相对路径集合
    abs_by_root: dict[str, set[str]] = {}
    rel_all: set[str] = set()
    for r in roots:
        abs_by_root[r] = set()
    if DB_FILE.exists():
        try:
            con = sqlite3.connect(f"file:{DB_FILE}?mode=ro", uri=True, timeout=10)
            try:
                for r in roots:
                    base = _norm(r)
                    for (p,) in con.execute(
                        "SELECT path FROM uploads WHERE path LIKE ?", (base + os.sep + "%",)
                    ):
                        abs_by_root[r].add(_norm(p))
                        try:
                            rel_all.add(os.path.relpath(p, r).lower())
                        except Exception:  # noqa: BLE001
                            pass
            finally:
                con.close()
        except Exception:  # noqa: BLE001
            pass

    for r in roots:
        root_path = Path(r)
        if not root_path.is_dir():
            continue
        known = abs_by_root.get(r) or set()
        for dp, _dn, fn in os.walk(root_path):
            for name in fn:
                if not name.lower().endswith(MEDIA_EXT):
                    continue
                full = os.path.join(dp, name)
                out["total"] += 1
                try:
                    size = os.path.getsize(full)
                except OSError:
                    size = 0
                out["total_bytes"] += size
                rel = os.path.relpath(full, r).lower()
                if _norm(full) in known or rel in rel_all:
                    out["done"] += 1
                else:
                    out["pending"] += 1
                    out["pending_bytes"] += size
    return out



def live_progress() -> dict:
    """当前正在传的那个文件：文件名 + 已传/总量 + 进度文件年龄。

    只认新鲜的进度文件（12 分钟以内）；%TEMP% 里有几天前的残留，
    拿旧的当现状会把"刚好在两个文件之间"误判成"卡了 13 天"。
    """
    import glob
    import tempfile
    out = {"file": "", "uploaded": 0, "total": 0, "age_min": None}
    best = None
    for p in glob.glob(os.path.join(tempfile.gettempdir(), "gotohp-progress-*.json")):
        try:
            m = os.path.getmtime(p)
        except OSError:
            continue
        if (time.time() - m) > 12 * 60:
            continue
        if best is None or m > best:
            best = (m, p)
    if best is None:
        return out
    out["age_min"] = (time.time() - best[0]) / 60
    try:
        data = json.loads(Path(best[1]).read_text(encoding="utf-8", errors="replace"))
        for entry in (data.get("files") or []):
            out["file"] = str(entry.get("file") or "")
            out["uploaded"] = int(entry.get("uploaded") or 0)
            out["total"] = int(entry.get("total") or 0)
            break
    except Exception:  # noqa: BLE001
        pass
    return out


def watch_disks(roots: list[str]) -> dict:
    """监控目录所在的所有盘：{"D:": 29.6, "C:": 178.4}（GB 空闲）。"""
    out: dict[str, float] = {}
    for r in roots:
        try:
            root = Path(r)
            anchor = root.anchor or "C:\\"
            if not root.is_dir():
                # 目录不存在（盘没挂上/盘符变了）→ 回退到盘符本身
                anchor = anchor if len(anchor) >= 2 else "C:\\"
            free = shutil.disk_usage(anchor).free / 1024 ** 3
            out[anchor.upper()] = round(free, 2)
        except Exception:  # noqa: BLE001
            continue
    return out


def watch_disk_free_gb(roots: list[str]) -> float:
    """监控目录所在盘的最小空闲 GB——比系统盘更有意义。"""
    d = watch_disks(roots)
    if not d:
        return disk_free_gb()
    return min(d.values())


def last_success_age_min() -> float | None:
    """DB 里最近一条 SUCCESS 距今多少分钟——最可信的「还在动」信号。"""
    if not DB_FILE.exists():
        return None
    try:
        con = sqlite3.connect(f"file:{DB_FILE}?mode=ro", uri=True, timeout=10)
        try:
            row = con.execute(
                "SELECT MAX(timestamp) FROM logs WHERE message LIKE 'SUCCESS%'"
            ).fetchone()
        finally:
            con.close()
        if not row or not row[0]:
            return None
        ts = datetime.strptime(str(row[0])[:19], "%Y-%m-%d %H:%M:%S")
        return (datetime.now() - ts).total_seconds() / 60
    except Exception:  # noqa: BLE001
        return None


# ---------------------------------------------------------------- Bark

def bark_push(title: str, body: str, cfg: dict) -> dict:
    """推一条 Bark。GET 为主（和 App 内分享的链接同形），失败再退回 POST。"""
    key = str(cfg.get("key") or "").strip()
    if not key:
        return {"ok": False, "error": "没有 Bark key：填 bark_config.json 或设 BARK_KEY 环境变量"}

    server = str(cfg.get("server") or "https://api.day.app").rstrip("/")
    group = cfg.get("group") or ""
    ttl = cfg.get("ttl")
    sound = cfg.get("sound") or ""
    icon = cfg.get("icon") or ""

    # 锁屏通知正文别太长，Bark 的 GET 路径有长度限制
    if len(body) > 900:
        body = body[:900] + "…"

    url = "{}/{}/{}/{}".format(
        server,
        urllib.parse.quote(key, safe=""),
        urllib.parse.quote(title, safe=""),
        urllib.parse.quote(body, safe=""),
    )
    params = []
    if group:
        params.append("group=" + urllib.parse.quote(str(group), safe=""))
    if ttl:
        params.append("ttl=" + urllib.parse.quote(str(ttl), safe=""))
    if sound:
        params.append("sound=" + urllib.parse.quote(str(sound), safe=""))
    if icon:
        params.append("icon=" + urllib.parse.quote(str(icon), safe=""))
    if params:
        url += "?" + "&".join(params)

    try:
        req = urllib.request.Request(url, headers={"User-Agent": "GoogleUnlimited-watchdog/1.0"})
        with urllib.request.urlopen(req, timeout=25) as resp:
            text = resp.read().decode("utf-8", "replace")
        try:
            data = json.loads(text)
        except Exception:  # noqa: BLE001
            data = {"raw": text[:200]}
        ok = (isinstance(data, dict) and data.get("code") == 200) or resp.status == 200
        return {"ok": bool(ok), "status": resp.status, "response": data, "url": url}
    except urllib.error.HTTPError as exc:
        return {"ok": False, "error": f"HTTP {exc.code}: {exc.reason}", "url": url}
    except Exception as exc:  # noqa: BLE001
        return {"ok": False, "error": str(exc), "url": url}


# ---------------------------------------------------------------- 报告

def build_report(cfg: dict) -> dict:
    hb = read_heartbeat()
    prog = read_last_progress()
    procs = processes()
    roots = watch_roots(cfg)
    watch_dir = roots[0] if roots else str(cfg.get("watch_dir") or r"E:\PhotosUpload")

    up_count, up_bytes = uploaded_progress(roots)
    disk = scan_watch_dirs(roots)
    on_disk = int(disk["total"])
    pending = int(disk["pending"])

    prev: dict = {}
    if WD_STATE.exists():
        try:
            prev = json.loads(WD_STATE.read_text(encoding="utf-8"))
        except Exception:  # noqa: BLE001
            prev = {}

    prev_count = int(prev.get("uploaded_count") or 0)
    prev_bytes = int(prev.get("uploaded_bytes") or 0)
    prev_ts = prev.get("checked_at")
    prev_roots = prev.get("roots") or []
    # 监控目录清单变了（盘符换了、目录增减）→ 上次的计数没有可比性，重新起算
    roots_changed = [str(r).lower() for r in prev_roots] != [str(r).lower() for r in roots]
    first_run = (prev_count == 0 and not prev_ts) or roots_changed

    delta_count = (up_count - prev_count) if not first_run else None
    delta_bytes = (up_bytes - prev_bytes) if not first_run else None
    hours = None
    if prev_ts:
        try:
            hours = (datetime.now() -
                     datetime.strptime(str(prev_ts)[:19], "%Y-%m-%d %H:%M:%S")).total_seconds() / 3600
        except Exception:  # noqa: BLE001
            hours = None
    # 注意单位：这里是 MB/**秒**。除以 hours 得到的是 MB/小时，
    # 曾经直接当 MB/s 显示，一度报出过 36000+ MB/s 的假速率。
    rate_mbps = (delta_bytes / 1024 / 1024 / (hours * 3600)) if (hours and hours > 0.05) else None

    prog_age = progress_file_age_min()
    succ_age = last_success_age_min()
    db_age = db_log_age_min()
    live = live_progress()

    watcher_alive = bool(procs["pwsh"])
    gotohp_alive = bool(procs["gotohp"])
    stall_min = int(cfg.get("stall_minutes") or DEFAULT_STALL_MIN)

    remaining_seg = pending
    # 空闲判定：目录里没有任何还没入库的文件，且此刻没有任何东西在传。
    # 这种情况不是「卡住」——是这批已经传完、watcher 在等下一个批次。
    cur_path = str(hb.get("current_path") or "").strip()
    idle = (pending == 0 and not gotohp_alive
            and not live["file"] and not cur_path)

    problems: list[str] = []
    if not watcher_alive:
        problems.append("watcher 进程不存在（已挂）")
    elif not idle:
        if succ_age is not None and succ_age > stall_min:
            # 最可信的信号：DB 里最近一次"成功传完"太久以前
            problems.append(f"已经 {succ_age:.0f} 分钟没有成功传完一个文件（卡住）")
        elif succ_age is None and gotohp_alive and prog_age is not None and prog_age > stall_min:
            problems.append(f"上传进度文件 {prog_age:.0f} 分钟没更新（连接死了）")
        if hours and hours > 1 and delta_count == 0 and prev_count > 0:
            problems.append(f"和上次巡检比 {hours:.1f} 小时零推进（在空转）")
    if not proxy_ok():
        problems.append("代理 127.0.0.1 不可达")

    eta_hours = None
    if rate_mbps and rate_mbps > 0 and remaining_seg:
        # 用真实的待传字节数算，比按 470MB 均值估准
        pend_mb = int(disk["pending_bytes"]) / 1024 / 1024
        eta_hours = (pend_mb if pend_mb > 0
                     else remaining_seg * AVG_SEG_MB) / rate_mbps / 3600

    # 进度百分比：库里已入库的 + 磁盘上还欠着的 = 本批总数
    batch_total = up_count + pending
    percent = None
    if batch_total > 0:
        percent = round(up_count * 100 / batch_total, 1)
    elif on_disk:
        percent = round(disk["done"] * 100 / on_disk, 1)

    if problems:
        status = "STALL"
    elif idle:
        status = "IDLE"
    else:
        status = "OK"

    return {
        "checked_at": now_str(),
        "status": status,
        "problems": problems,
        "uploaded_count": up_count,
        "uploaded_bytes": up_bytes,
        "uploaded_gb": round(up_bytes / 1024 ** 3, 2),
        "on_disk": on_disk,
        "done_on_disk": int(disk["done"]),
        "remaining_segments": remaining_seg,
        "pending_gb": round(int(disk["pending_bytes"]) / 1024 ** 3, 2),
        "batch_total": batch_total,
        "idle": idle,
        "delta_count": delta_count,
        "delta_gb": round(delta_bytes / 1024 ** 3, 2) if delta_bytes is not None else None,
        "hours_since_last": round(hours, 2) if hours else None,
        "rate_mbps": round(rate_mbps, 2) if rate_mbps else None,
        "eta_hours": round(eta_hours, 1) if eta_hours else None,
        "eta_at": (datetime.now() + timedelta(hours=eta_hours)).strftime("%m-%d %H:%M")
        if eta_hours else None,
        "current_file": (live["file"] or hb.get("current_path") or hb.get("current_file") or ""),
        "current_size_mb": round((live["total"] or hb.get("current_size") or 0) / 1048576, 1),
        "live_percent": (round(live["uploaded"] * 100 / live["total"], 1)
                         if live["total"] else None),
        "percent": percent,
        "last_success_age_min": round(succ_age, 1) if succ_age is not None else None,
        "progress_age_min": round(prog_age, 1) if prog_age is not None else None,
        "db_log_age_min": round(db_age, 1) if db_age is not None else None,
        "watcher_alive": watcher_alive,
        "gotohp_alive": gotohp_alive,
        "pwsh_pids": [p["pid"] for p in procs["pwsh"]],
        "disk_gb": round(disk_free_gb(), 2),
        "watch_disk_gb": round(watch_disk_free_gb(roots), 2),
        "watch_disks": watch_disks(roots),
        "watch_roots": roots,
        "watch_dir": watch_dir,
    }


def format_body(rep: dict) -> str:
    """Bark 正文：手机上要一眼看完，所以短句 + 关键数字。"""
    lines: list[str] = []
    if rep["status"] == "OK":
        lines.append("状态：正常推进 ✅")
    elif rep["status"] == "IDLE":
        lines.append("状态：空闲待命 ✅（没有待传文件，watcher 在等下一批）")
    else:
        lines.append("状态：异常 ❌ " + "；".join(rep["problems"]))
    if rep.get("percent") is not None and rep.get("batch_total"):
        lines.append(f"进度：{rep['uploaded_count']}/{rep['batch_total']} 段 · "
                     f"{rep['uploaded_gb']} GB（{rep['percent']}%）"
                     f"　还剩 {rep.get('remaining_segments', 0)} 段 / {rep.get('pending_gb', 0)} GB")
    elif rep.get("on_disk") == 0:
        lines.append(f"进度：已传 {rep['uploaded_count']} 段 · {rep['uploaded_gb']} GB"
                     "（本地副本已清理）")
    else:
        lines.append(f"进度：已传 {rep['uploaded_count']} 段 · {rep['uploaded_gb']} GB")
    if rep.get("hours_since_last") and rep.get("delta_count") is not None:
        delta = f"+{rep['delta_count']} 段 / {rep['delta_gb']} GB"
        if rep.get("rate_mbps"):
            delta += f"（{rep['hours_since_last']}h，{rep['rate_mbps']} MB/s）"
        else:
            delta += f"（{rep['hours_since_last']}h）"
        lines.append("较上次：" + delta)
    if rep.get("eta_hours"):
        lines.append(f"预计剩余 {rep['eta_hours']} 小时 → {rep['eta_at']} 完成")
    if rep.get("current_file"):
        name = os.path.basename(rep["current_file"])
        live_txt = f"（{rep['live_percent']}%）" if rep.get("live_percent") else ""
        lines.append(f"在传：{name} {rep['current_size_mb']} MB{live_txt}")
    disks = rep.get("watch_disks") or {}
    if disks:
        dtxt = " · ".join(f"{k} 空闲 {v} GB" for k, v in sorted(disks.items()))
    else:
        dtxt = f"{Path(rep['watch_dir']).anchor or 'C:'} 盘空闲 {rep.get('watch_disk_gb', rep['disk_gb'])} GB"
    tail = f"{dtxt} · watcher {'在' if rep['watcher_alive'] else '不在'}"
    if rep.get("last_success_age_min") is not None:
        tail += f" · 最近成功 {rep['last_success_age_min']} 分钟前"
    lines.append(tail)
    return "\n".join(lines)


# ---------------------------------------------------------------- 计划任务

def _schtasks(*args: str) -> tuple[int, str]:
    try:
        p = subprocess.run(["schtasks", *args], capture_output=True, text=True,
                           encoding="utf-8", errors="replace", timeout=60, creationflags=CNW)
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except Exception as exc:  # noqa: BLE001
        return -1, str(exc)


def install_task(interval_hours: int = DEFAULT_INTERVAL_H) -> tuple[bool, str]:
    py = sys.executable or shutil.which("python") or "python"
    script = str(Path(__file__).resolve())
    tr = '"{}" "{}" --bark'.format(py, script)
    rc, out = _schtasks("/Create", "/TN", TASK_NAME, "/TR", tr,
                         "/SC", "HOURLY", "/MO", str(interval_hours), "/F")
    ok = rc == 0
    return ok, out.strip() or f"schtasks rc={rc}"


def uninstall_task() -> tuple[bool, str]:
    rc, out = _schtasks("/Delete", "/TN", TASK_NAME, "/F")
    return rc == 0, out.strip() or f"schtasks rc={rc}"


def task_status() -> tuple[bool, str]:
    rc, out = _schtasks("/Query", "/TN", TASK_NAME)
    return rc == 0, out.strip()


# ---------------------------------------------------------------- 主流程

def main() -> int:
    ap = argparse.ArgumentParser(description="Windows 上传看门狗 + Bark 推送")
    ap.add_argument("--bark", action="store_true", help="把报告推送到 Bark")
    ap.add_argument("--install", action="store_true", help="注册计划任务（默认每 12 小时）")
    ap.add_argument("--uninstall", action="store_true", help="删除计划任务")
    ap.add_argument("--task-status", action="store_true", help="查看计划任务")
    ap.add_argument("--interval", type=int, default=0, help="计划任务间隔小时数，默认 12")
    ap.add_argument("--json", action="store_true", help="输出 JSON")
    args = ap.parse_args()

    cfg = load_config()
    write_example_config()

    if args.install:
        hours = args.interval or int(cfg.get("interval_hours") or DEFAULT_INTERVAL_H)
        ok, out = install_task(hours)
        print(f"[{'OK' if ok else 'FAIL'}] 注册计划任务 {TASK_NAME}：每 {hours} 小时一次")
        print(out)
        return 0 if ok else 1

    if args.uninstall:
        ok, out = uninstall_task()
        print(f"[{'OK' if ok else 'FAIL'}] 注销计划任务 {TASK_NAME}")
        print(out)
        return 0 if ok else 1

    if args.task_status:
        ok, out = task_status()
        print(out or "（没有这个计划任务）")
        return 0 if ok else 1

    rep = build_report(cfg)
    body = format_body(rep)

    WD_STATE.write_text(json.dumps({
        "checked_at": rep["checked_at"],
        "uploaded_count": rep["uploaded_count"],
        "uploaded_bytes": rep["uploaded_bytes"],
        "status": rep["status"],
        "roots": rep.get("watch_roots") or [],
    }, ensure_ascii=False, indent=2), encoding="utf-8")

    pushed = None
    if args.bark:
        pushed = bark_push("GoogleUnlimited 上传看门狗", body, cfg)
        rep["bark"] = pushed

    if args.json:
        print(json.dumps(rep, ensure_ascii=False, indent=2))
    else:
        print(f"[{rep['checked_at']}] status={rep['status']}")
        if rep.get("batch_total"):
            print(f"  进度   : {rep['uploaded_count']}/{rep['batch_total']} 段  "
                  f"{rep['uploaded_gb']} GB  ({rep['percent']}%)  "
                  f"还剩 {rep.get('remaining_segments', 0)} 段 / {rep.get('pending_gb', 0)} GB")
        elif rep.get("on_disk"):
            print(f"  进度   : {rep['uploaded_count']}/{rep['on_disk']} 段  "
                  f"{rep['uploaded_gb']} GB  ({rep['percent']}%)")
        else:
            print(f"  进度   : 已传 {rep['uploaded_count']} 段  {rep['uploaded_gb']} GB  (本地已清理)")
        if rep.get("hours_since_last") and rep.get("delta_count") is not None:
            print(f"  较上次 : +{rep['delta_count']} 段 / {rep['delta_gb']} GB  "
                  f"({rep['hours_since_last']}h"
                  + (f", {rep['rate_mbps']} MB/s)" if rep.get("rate_mbps") else ")"))
        if rep.get("current_file"):
            print(f"  在传   : {os.path.basename(str(rep['current_file']))}  {rep['current_size_mb']} MB")
        else:
            print("  在传   : 无")
        disks = rep.get("watch_disks") or {}
        dtxt = " · ".join(f"{k} {v} GB" for k, v in sorted(disks.items())) or f"{Path(rep['watch_dir']).anchor} {rep.get('watch_disk_gb')} GB"
        print(f"  磁盘   : {dtxt}   watcher={'alive' if rep['watcher_alive'] else 'DEAD'}")
        if rep.get("watch_roots"):
            print(f"  监控   : {', '.join(rep['watch_roots'])}")
        if rep.get("eta_hours"):
            print(f"  预计   : {rep['eta_hours']} 小时后完成（{rep['eta_at']}）")
        for p in rep["problems"]:
            print(f"  !!     : {p}")
        if pushed is not None:
            print(f"  bark   : {'已推送 ' + str(pushed.get('response', {}).get('message', '')) if pushed.get('ok') else '推送失败 -> ' + str(pushed.get('error'))}")
        if args.bark:
            print("--- 正文 ---")
            print(body)

    return 0 if rep["status"] in ("OK", "IDLE") else 3


if __name__ == "__main__":
    sys.exit(main())
