#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
collector.py - 影片元数据 <-> 服务器 MySQL（collect.menu 表），核心用途是【跨机器去重索引】

工作原理（关键）：
    每台机器下载完新片，先按 title/size 查这张表。
    * 库里已有 -> 说明别的机器已经收编/上传过这部片，本机直接跳过，不拆、不传
    * 库里没有 -> 登记入库，然后拆分 + 上传

    所以这张表是"多台机器共享的已处理清单"，不是本地缓存。入库时机必须晚于"拆分成功"，
    否则拆分失败的片子会被标成已处理，导致所有机器都不再碰它。

判定优先级（lookup）：
    1. title 相同 + 字节数一致（f_size，容差 0.1%）
    2. title 相同 + size 字符串一致（如 "4.95G"，同一文件在不同机器上必然相同）
    3. title 相同但大小不同 -> 只告警放行（同名不同版本），--dedup-title 才拦截
    4. 该 title 的任一切片已在库（X（1）.mp4）-> 视为原片已被拆过

与原始 collect.py 的区别：
    1. 原版是纯 INSERT，重复跑会插 N 遍（库里已有 5700+ 重复 title）；这里先查后插。
    2. 原版按目录采集，没有跨机器语义；这里按 title 全库查重，与 path 无关。
    3. 只看影片扩展名，跳过 .bt.xltd / .part 和已切分的 （n） 片段。
    4. 可脚本调用，返回结构化结果，供 pipeline.py 串流程用。

用法：
  python collector.py "C:/Users/17119/Videos"              采集（已存在的跳过，新的入库）
  python collector.py "C:/Users/17119/Videos" --check      只判定不写库（跨机器对比）
  python collector.py "D:/剧集" --dry-run                   同 --check
  python collector.py "D:/剧集" --dedup-title               同名即算已处理，不看大小
  python collector.py "D:/剧集" --json                      机器可读

退出码：0=成功  3=数据库不可达  1=参数错误
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
from pathlib import Path

CONFIG_PATH = Path(__file__).with_name("config.json")

# 影片扩展名白名单
VIDEO_EXT = {
    ".mp4", ".mkv", ".avi", ".wmv", ".mov", ".flv", ".ts", ".m2ts",
    ".rmvb", ".rm", ".webm", ".mpg", ".mpeg", ".m4v", ".iso", ".vob",
}

# 已切分片段的命名：原名（3）.mp4 / 原名(3).mp4
SEG_RE = re.compile(r"[（(]\d+[）)]$")

# 下载中间文件 / 种子残留
JUNK_RE = re.compile(r"(\.bt\.xltd|\.part|\.!ut|\.tmp|\.downloading|\.aria2)$", re.I)

DEFAULT_MIN_BYTES = 1 * 1024 * 1024  # 1MB 以下的忽略


# ---------------------------------------------------------------- 配置

def load_config() -> dict:
    cfg = {
        "db": {
            "host": "124.70.184.102",
            "port": 3306,
            "user": "root",
            "password": "",
            "database": "collect",
            "table": "menu",
        },
        "collect_filter_ext": True,
        "collect_min_bytes": DEFAULT_MIN_BYTES,
        "fill_f_size": True,
    }
    if CONFIG_PATH.exists():
        try:
            user = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
            for k, v in user.items():
                if isinstance(v, dict) and isinstance(cfg.get(k), dict):
                    cfg[k].update(v)
                else:
                    cfg[k] = v
        except Exception as exc:  # noqa: BLE001
            print(f"[WARN] config.json 解析失败，用内置默认值: {exc}")
    # 环境变量优先，方便不改文件换库
    for env, key in (("MEDIA_DB_HOST", "host"), ("MEDIA_DB_PORT", "port"),
                     ("MEDIA_DB_USER", "user"), ("MEDIA_DB_PASS", "password"),
                     ("MEDIA_DB_NAME", "database")):
        if os.environ.get(env):
            cfg["db"][key] = os.environ[env]
    if os.environ.get("MEDIA_DB_PORT"):
        cfg["db"]["port"] = int(os.environ["MEDIA_DB_PORT"])
    return cfg


# ---------------------------------------------------------------- 扫描

def human_size(n: int) -> str:
    b = float(n)
    for unit in ("", "K", "M", "G", "T"):
        if b < 1024 or unit == "T":
            return f"{b:.2f}{unit}"
        b /= 1024
    return f"{b:.2f}T"


_UNIT_BYTES = {"": 1, "B": 1, "K": 1024, "M": 1024 ** 2, "G": 1024 ** 3, "T": 1024 ** 4}


def parse_size_str(s: str) -> tuple[float, float] | None:
    """把库里的 "40.1M" / "4.95G" / "0" 解析成 (字节数, 该单位的字节数)。

    第二个值是单位大小，用来算这个字符串的舍入误差上界（保留 2 位小数 -> ±0.005 单位）。
    """
    if not s:
        return None
    m = re.fullmatch(r"\s*([0-9]+(?:\.[0-9]+)?)\s*([KMGTB]?)\s*", s.upper())
    if not m:
        return None
    val, unit = float(m.group(1)), m.group(2)
    ub = _UNIT_BYTES.get(unit, 1)
    return val * ub, ub


def size_matches(db_size: str, local_bytes: int) -> bool:
    """库里的 size 字符串与本机字节数是否指向同一个文件。

    原版 collect.py 写的是 str(round(x,2))（"40.1M"），新版写 "40.10M"，
    所以不能比字符串，必须比数值 + 容差（容差 = 字符串自身舍入上界）。
    """
    if not local_bytes:
        return False
    p = parse_size_str(db_size)
    if p is None:
        return False
    db_bytes, unit_bytes = p
    return abs(db_bytes - local_bytes) <= 0.005 * unit_bytes + 1e-6


def scan(root: Path, *, ext_filter: bool, min_bytes: int,
         skip_segments: bool = True) -> tuple[list[dict], dict]:
    """遍历目录，返回待采集条目与统计信息。"""
    rows: list[dict] = []
    stat = {"scanned": 0, "skip_ext": 0, "skip_junk": 0, "skip_seg": 0,
            "skip_small": 0, "skip_other": 0}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if not d.startswith(".")]
        for name in filenames:
            if name.startswith("."):
                continue
            full = Path(dirpath) / name
            stat["scanned"] += 1
            suffix = full.suffix.lower()
            stem = full.stem

            if JUNK_RE.search(name) or full.name.endswith("bt.xltd"):
                stat["skip_junk"] += 1
                continue
            if skip_segments and SEG_RE.search(stem):
                stat["skip_seg"] += 1
                continue
            if ext_filter and suffix not in VIDEO_EXT:
                stat["skip_ext"] += 1
                continue
            try:
                st = full.stat()
            except OSError:
                stat["skip_other"] += 1
                continue
            if st.st_size < min_bytes:
                stat["skip_small"] += 1
                continue

            rows.append({
                "title": full.name,
                "size": human_size(st.st_size),
                "time": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(st.st_mtime)),
                "path": str(full.parent),
                "tag": "#".join(full.name.split("#")[1:]),
                "bytes": st.st_size,
            })
    return rows, stat


# ---------------------------------------------------------------- 数据库

def connect(cfg: dict):
    import pymysql
    d = cfg["db"]
    return pymysql.connect(
        host=d["host"], port=int(d["port"]), user=d["user"], password=d["password"],
        database=d["database"], connect_timeout=8, charset="utf8mb4",
        autocommit=False,
    )


def _like_escape(s: str) -> str:
    """转义 LIKE 通配符，片名里带 % _ \\ 也不会误匹配。"""
    return s.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


def lookup(conn, table: str, rows: list[dict], *, check_segments: bool = True,
           strict_title: bool = False) -> tuple[dict[int, dict], list[int], list[dict]]:
    """【跨机器去重核心】判断这批文件里哪些已经在库里（= 已被某台机器收编/上传过）。

    判定优先级（命中即停）：
      1. title 相同 且 字节数一致（f_size 非空时，容差 0.1%）—— 最可靠，跨机器不变
      2. title 相同 且 size 字符串一致（如 "4.95G"）—— same 文件在不同机器上 size 字符串必然相同
      3. title 相同（大小不同）—— 默认只告警，视为"同名不同版本"放行；strict_title=True 才算命中
      4. title 的任一切片存在（X（1）.mp4 / X(1).mp4）—— 说明原片已被拆过

    返回 (known, fresh_idx, warnings)
      known      : {行下标: {"reason", "path", "time"}}
      fresh_idx  : 判定为新片的下标列表
      warnings   : 同名但大小不同的条目，供人工判断
    """
    known: dict[int, dict] = {}
    warnings: list[dict] = []
    if not rows:
        return known, [], warnings

    cur = conn.cursor()
    titles = list({r["title"] for r in rows})
    dbmap: dict[str, list[tuple]] = {}
    for i in range(0, len(titles), 200):
        chunk = titles[i:i + 200]
        ph = ",".join(["%s"] * len(chunk))
        cur.execute(
            f"SELECT id, title, `size`, f_size, path, `time` FROM `{table}` WHERE title IN ({ph})",
            chunk,
        )
        for rid, t, s, fs, p, tm in cur.fetchall():
            dbmap.setdefault(t, []).append((rid, s, fs, p, tm))

    def _hit(idx: int, reason: str, rid, p, tm) -> None:
        if idx not in known:
            known[idx] = {"reason": reason, "path": p, "time": tm, "id": rid}

    for idx, r in enumerate(rows):
        hits = dbmap.get(r["title"])
        if not hits:
            continue
        local_bytes = r.get("bytes") or 0
        by_bytes = by_size = None
        for rid, s, fs, p, tm in hits:
            if fs and local_bytes:
                tol = max(1, int(local_bytes * 0.001))
                if abs(int(fs) - local_bytes) <= tol:
                    by_bytes = (rid, p, tm)
                    break
            if by_size is None and size_matches(s, local_bytes):
                by_size = (rid, p, tm)
        if by_bytes:
            _hit(idx, "同名字节数一致", *by_bytes)
        elif by_size:
            _hit(idx, "同名且大小一致", *by_size)
        else:
            db_sizes = sorted({s for _rid, s, _fs, _p, _tm in hits})
            if strict_title:
                _hit(idx, "同名（大小不同，严格模式）",
                     hits[0][0], hits[0][3], hits[0][4])
            else:
                warnings.append({"title": r["title"], "local_size": r["size"],
                                 "db_sizes": db_sizes, "local_path": r["path"]})

    # 4) 历史数据里存过切片名的，也算原片已被处理
    if check_segments:
        for idx, r in enumerate(rows):
            if idx in known:
                continue
            stem = Path(r["title"]).stem
            esc = _like_escape(stem)
            pats = [esc + "（%", esc + "(%"]
            try:
                cur.execute(
                    f"SELECT id, title, path, `time` FROM `{table}` "
                    f"WHERE title LIKE %s OR title LIKE %s LIMIT 1", pats,
                )
                row = cur.fetchone()
            except Exception:  # noqa: BLE001
                row = None
            if row:
                _hit(idx, f"已有切片 {row[1]}", row[0], row[2], row[3])

    cur.close()
    fresh_idx = [i for i in range(len(rows)) if i not in known]
    return known, fresh_idx, warnings


def register(conn, table: str, rows: list[dict], *, fill_f_size: bool = True) -> int:
    """把原片元数据写进库 —— 这一步等于向其他机器宣告"这部片我收编了"。"""
    if not rows:
        return 0
    cols = ["title", "size", "`time`", "path", "tag"]
    if fill_f_size:
        cols.append("f_size")
    sql = (f"INSERT INTO `{table}` ({', '.join(cols)}) "
           f"VALUES ({', '.join(['%s'] * len(cols))})")
    data = []
    for r in rows:
        row = [r["title"], r["size"], r["time"], r["path"], r["tag"]]
        if fill_f_size:
            row.append(r.get("bytes"))
        data.append(tuple(row))
    cur = conn.cursor()
    cur.executemany(sql, data)
    conn.commit()
    n = cur.rowcount if cur.rowcount and cur.rowcount > 0 else len(data)
    cur.close()
    return n


def collect(root: Path, *, dry_run: bool = False, ext_filter: bool = True,
            min_bytes: int = DEFAULT_MIN_BYTES, fill_f_size: bool = True,
            dedup_title: bool = False, check_segments: bool = True,
            strict_title: bool = False, register_fresh: bool = True) -> dict:
    """采集一个目录：先查库分流（已处理 / 新片），新片按需入库。

    register_fresh=False 时只做判定不入库 —— pipeline 用它做"预检"，
    真正的入库要等拆分成功后再调 register()，避免拆分失败却把片子标成已处理。
    """
    cfg = load_config()
    table = cfg["db"].get("table", "menu")
    root = Path(root).expanduser().resolve()  # 统一存绝对路径，避免相对路径写库
    rows, stat = scan(root, ext_filter=ext_filter, min_bytes=min_bytes)

    result = {
        "root": str(root), "found": len(rows), "new": 0, "duplicate": 0,
        "inserted": 0, "ambiguous_title": 0, "dry_run": dry_run,
        "db_ok": True, "error": None, "scan": stat,
        "fresh": [], "known": [], "warnings": [],
    }
    if not rows:
        return result

    try:
        conn = connect(cfg)
    except Exception as exc:  # noqa: BLE001
        result["db_ok"] = False
        result["error"] = f"数据库连接失败: {exc}"
        # 连不上就别乱动，把全部文件当"未知"交回给调用方决定
        result["fresh"] = rows
        result["new"] = len(rows)
        return result

    try:
        known, fresh_idx, warns = lookup(
            conn, table, rows, check_segments=check_segments,
            strict_title=strict_title or dedup_title,
        )
        fresh = [rows[i] for i in fresh_idx]
        result["known"] = [
            {"title": rows[i]["title"], "size": rows[i]["size"],
             "local_path": rows[i]["path"], "db_path": info.get("path"),
             "db_time": info.get("time"), "db_id": info.get("id"),
             "reason": info.get("reason")}
            for i, info in sorted(known.items())
        ]
        result["warnings"] = warns
        result["duplicate"] = len(known)
        result["ambiguous_title"] = len(warns)
        result["new"] = len(fresh)
        result["fresh"] = fresh

        if dry_run or not fresh or not register_fresh:
            result["inserted"] = 0
            return result

        result["inserted"] = register(conn, table, fresh, fill_f_size=fill_f_size)
    except Exception as exc:  # noqa: BLE001
        try:
            conn.rollback()
        except Exception:  # noqa: BLE001
            pass
        result["db_ok"] = False
        result["error"] = f"查库/写入失败: {exc}"
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass
    return result


# ---------------------------------------------------------------- CLI

def main() -> int:
    ap = argparse.ArgumentParser(description="采集影片元数据到 collect.menu（跨机器去重索引）")
    ap.add_argument("folder", help="要采集的目录")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--check", action="store_true", help="只查库判定，绝不写库")
    ap.add_argument("--all", action="store_true", help="不限影片扩展名")
    ap.add_argument("--min-mb", type=float, default=DEFAULT_MIN_BYTES / 1024 / 1024)
    ap.add_argument("--no-fill-size", action="store_true", help="不写字节数 f_size")
    ap.add_argument("--dedup-title", action="store_true", help="同名即视为已处理（不看大小）")
    ap.add_argument("--no-segments", action="store_true", help="不检查历史切片名")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    root = Path(args.folder).expanduser()
    if not root.is_dir():
        print(f"[ERR] 目录不存在: {root}")
        return 1

    res = collect(
        root, dry_run=args.dry_run or args.check, ext_filter=not args.all,
        min_bytes=int(args.min_mb * 1024 * 1024), fill_f_size=not args.no_fill_size,
        dedup_title=args.dedup_title, check_segments=not args.no_segments,
        register_fresh=not args.check,
    )

    if args.json:
        print(json.dumps(res, ensure_ascii=False, indent=2))
    else:
        s = res["scan"]
        print(f"[collect] {res['root']}")
        print(f"  扫描 {s['scanned']} 个文件 -> 符合条件 {res['found']} 个")
        print(f"  过滤: 非影片 {s['skip_ext']} / 已切片段 {s['skip_seg']} / "
              f"下载中间件 {s['skip_junk']} / 过小 {s['skip_small']}")
        if not res["db_ok"]:
            print(f"  [ERR] {res['error']}")
        else:
            print(f"  库内已存在 {res['duplicate']} 个（跳过上传） / 新片 {res['new']} 个")
            for k in res["known"][:10]:
                print(f"    = {k['title']}  [{k['reason']}]  {k['db_path']}")
            if len(res["known"]) > 10:
                print(f"    ... 另有 {len(res['known']) - 10} 个已存在")
            for w in res["warnings"][:10]:
                print(f"    ~ 同名不同大小: {w['title']}  本地 {w['local_size']} / "
                      f"库内 {', '.join(w['db_sizes'][:3])}")
            if args.check:
                print("  （--check 模式，未写库）")
            else:
                tail = "（dry-run，未写库）" if res["dry_run"] else ""
                print(f"  已入库 {res['inserted']} 条{tail}")
    if not res["db_ok"]:
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main())
