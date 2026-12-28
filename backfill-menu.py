#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
backfill-menu.py —— 补登记「切分后原件已删除」的批次到 menu 表

背景：
    2026-12-28 那轮 21 个批次在切分时因为磁盘不足走了「校验通过后删原件」，
    而登记步骤正好撞上 MySQL 口令轮换（1045），所以这批片子在 menu 表里查不到。
    原件已经删了，但台账 manifests/<批次名>.csv 还在——mp4split 是无损字节切分，
    所以「同一切分批次内所有片段的字节数之和」= 原件的精确字节数。

数据来源（按可靠度）：
    1. 原件还在磁盘上  → 直接 stat，size/mtime 全是精确值
    2. 原件已删除      → 用台账分组求和还原 size，time 取台账文件自身的 mtime（即切分时刻）

用法：
    python3 backfill-menu.py --dry-run     # 只算不写
    python3 backfill-menu.py               # 实际写入
"""

import csv
import os
import re
import sys
import time
import collections

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import importlib.util

_spec = importlib.util.spec_from_file_location(
    "collect_javcurl", os.path.join(os.path.dirname(os.path.abspath(__file__)), "collect-javcurl.py"))
cj = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cj)

REPO = os.path.dirname(os.path.abspath(__file__))
MANIFESTS = os.path.join(REPO, "manifests")
MOVIES = "/Users/weimeng/Movies"
LOGS = ["/tmp/import-batches.log", "/tmp/import-batches2.log"]

# 本轮要补登记的批次：直接按台账目录枚举（批次名 = 台账文件名 = 源目录 basename）。
# 已被登记过的批次（nietu / neitu 等）会在这里被文件级去重自动跳过。
def all_batches():
    out = []
    for fn in sorted(os.listdir(MANIFESTS)):
        if not fn.endswith(".csv") or ".bak" in fn:
            continue
        batch = fn[:-4]
        if os.path.isdir(os.path.join(MOVIES, batch)):
            out.append(batch)
    return out

SEG_RE = re.compile(r"^(.*?)[（(]\d+[）)]\.(mp4|mkv|avi|mov|wmv|ts|webm)$")


def parse_logs():
    """从导入日志里取「批次 -> 原始文件清单」"""
    batch_files = collections.defaultdict(list)
    cur = None
    for path in LOGS:
        if not os.path.exists(path):
            continue
        for line in open(path, encoding="utf-8", errors="replace"):
            line = line.rstrip("\n")
            m = re.match(r"^\s*批次:\s*(.+?)\s*$", line)
            if m:
                cur = m.group(1)
                continue
            m = re.match(r"^\[\d+/\d+\]\s+(.+?\.(?:mp4|mkv|avi|mov|wmv|ts|webm))\s*$", line)
            if m and cur:
                batch_files[cur].append(m.group(1))
    return batch_files


def load_manifest(batch):
    path = os.path.join(MANIFESTS, batch + ".csv")
    with open(path, encoding="utf-8-sig") as f:
        return path, list(csv.DictReader(f))


def build_rows(dry_run=False):
    log_files = parse_logs()
    rows = []
    report = []

    for batch in all_batches():
        mf_path, mrows = load_manifest(batch)
        src_dir = os.path.join(MOVIES, batch)
        mf_mtime = os.path.getmtime(mf_path)

        # 片段按「去掉 （N）」分组 = 按原文件分组
        groups = collections.defaultdict(int)
        for r in mrows:
            m = SEG_RE.match(r["name"])
            if m:
                groups[m.group(1) + "." + m.group(2)] += int(r["size"])

        # 原件清单：优先用导入日志；日志里没有（SABB-002）就从台账反推
        originals = log_files.get(batch) or sorted(groups.keys())
        if not log_files.get(batch):
            report.append((batch, "日志缺该批次，原件名由台账反推"))

        for name in originals:
            live = os.path.join(src_dir, name)
            if os.path.isfile(live):
                st = os.stat(live)
                f_size = st.st_size
                when = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(st.st_mtime))
                how = "磁盘直读"
            else:
                f_size = groups.get(name)
                if f_size is None:
                    report.append((batch, "跳过 %s：台账里找不到对应片段" % name))
                    continue
                when = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(mf_mtime))
                how = "台账还原"
            rows.append({
                "title": name,
                "size": cj.human_size(f_size),
                "time": when,
                "path": src_dir,
                "tag": "#".join(name.split("#")[1:]),
                "f_size": int(f_size),
                "code_norm": cj.normalize(name),
                "_how": how,
                "_batch": batch,
            })
    return rows, report


def main():
    dry = "--dry-run" in sys.argv
    rows, report = build_rows()

    print("=" * 70)
    print("  menu 表补登记   %s" % ("（dry-run，不写库）" if dry else ""))
    print("=" * 70)
    print("待登记 %d 条" % len(rows))
    print()
    for r in rows:
        print("  %-46s %10s  %-10s code=%-12s [%s]"
              % (r["title"], r["size"], r["_how"], r["code_norm"] or "(空)", r["_batch"]))
    if report:
        print()
        for b, why in report:
            print("  · %s: %s" % (b, why))
    print()

    if dry:
        return 0

    cfg = cj.load_db_config()
    try:
        conn = cj.connect(cfg)
    except Exception as exc:
        print("✗ 连不上数据库 %s:%s -> %s" % (cfg["host"], cfg["port"], exc))
        return 1
    try:
        existing = cj.find_existing_files(conn, rows)
        todo = [r for r in rows if (r["title"], r["path"]) not in existing]
        skip = len(rows) - len(todo)
        if skip:
            print("  同名同目录已入库，跳过 %d 个" % skip)
        if todo:
            cj.insert_rows(conn, todo)
            print("✓ 成功插入 %d 条数据" % len(todo))
        else:
            print("✓ 无需新增（全部已入库）")
        return 0
    except Exception as exc:
        print("✗ 写入失败 -> %s" % exc)
        conn.rollback()
        return 1
    finally:
        conn.close()


if __name__ == "__main__":
    sys.exit(main())
