#!/usr/bin/env python3
# ============================================================
# backfill-mtime.py —— 给 uploads 表回填 file_mtime
#
# 背景：uploads 表新增了 file_mtime 列，用来快速判断「文件在上传之后有没有
#       被改动过」。大小 + mtime 都没变 → 文件没动过 → 直接认定已上传，
#       不必再读盘算 SHA-256（本机监听目录约 93GB / 1.1 万个文件，每扫一遍
#       要 10 分钟左右）。
#
# 这个脚本只 stat 元数据，不读文件内容，几秒钟就能跑完。
#
# 用法：
#   ./backfill-mtime.py            # 回填 file_mtime 为 NULL / 0 的记录
#   ./backfill-mtime.py --check    # 只报告，不写库
#   ./backfill-mtime.py --force    # 全部重算（覆盖已有值）
#
# 注意：回填用的是「当前文件的 mtime」。如果某个文件在上传之后被改过、
#        而你希望重新校验它，跑完后用 GU_FORCE_HASH=1 启动 watcher 做一次
#        全量哈希校验即可。
# ============================================================

import argparse
import os
import sqlite3
import sys
import time

DEFAULT_DB = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'gphotos.db')


def ensure_column(con):
    cols = {r[1] for r in con.execute("PRAGMA table_info(uploads)")}
    if 'file_mtime' not in cols:
        con.execute("ALTER TABLE uploads ADD COLUMN file_mtime INTEGER")
        con.commit()
        return True
    return False


def main():
    ap = argparse.ArgumentParser(description='回填 uploads.file_mtime')
    ap.add_argument('--db', default=DEFAULT_DB, help='gphotos.db 路径')
    ap.add_argument('--check', action='store_true', help='只报告不写库')
    ap.add_argument('--force', action='store_true', help='覆盖已有的 file_mtime')
    args = ap.parse_args()

    if not os.path.isfile(args.db):
        print(f'❌ 找不到数据库: {args.db}')
        return 1

    con = sqlite3.connect(args.db)
    added = ensure_column(con)
    if added:
        print('  · 新增列 uploads.file_mtime')

    where = 'file_mtime IS NULL OR file_mtime = 0'
    if args.force:
        where = '1=1'

    rows = con.execute(f'SELECT path FROM uploads WHERE {where}').fetchall()
    total = con.execute('SELECT COUNT(*) FROM uploads').fetchone()[0]
    print(f'  数据库记录      : {total}')
    print(f'  待回填          : {len(rows)}')

    if args.check:
        missing = sum(1 for (p,) in rows if not os.path.isfile(p))
        print(f'  其中文件已不在  : {missing}')
        print('  （--check 模式，未写库）')
        return 0

    t0 = time.time()
    updated = gone = 0
    for (path,) in rows:
        try:
            mtime = int(os.stat(path).st_mtime)
        except OSError:
            gone += 1
            continue
        con.execute('UPDATE uploads SET file_mtime = ? WHERE path = ?', (mtime, path))
        updated += 1
    con.commit()
    dt = time.time() - t0

    still = con.execute(
        f'SELECT COUNT(*) FROM uploads WHERE {where}').fetchone()[0]
    print(f'  已回填          : {updated}  (用时 {dt:.1f}s)')
    print(f'  文件已不存在    : {gone}')
    print(f'  仍未回填        : {still}')
    con.close()
    return 0


if __name__ == '__main__':
    sys.exit(main())
