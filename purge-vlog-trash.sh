#!/usr/bin/env bash
# purge-vlog-trash.sh — 定点清除系统废纸篓里「已上传的 vlog 影片片段」，真正释放磁盘。
#
# 为什么要单独写这个：
#   cleanup-uploaded.sh 把已传片段移进系统废纸篓（可恢复），但废纸篓和磁盘在同一个
#   卷里，**空间并不会释放**——下一批切分照样会撞空间不足。要真正腾出空间，必须把
#   它们从废纸篓里彻底移除。
#
# 为什么不用「清倒废纸篓」：
#   1. `osascript -e 'tell application "Finder" to empty trash'` 需要 Finder 自动化
#      授权（TCC），在无人值守环境里会卡成 AppleEvent 超时 -1712；
#   2. 就算能跑通，它会把废纸篓里**所有**内容一并删除，可能误伤用户自己暂存的东西。
#   本脚本只删「能用 uploads 台账核对上」的那一批，其余一概不动。
#
# macOS 废纸篓的一个坑：
#   `ls ~/.Trash` 会被 TCC 拦成 "Operation not permitted"（目录列举被保护），
#   但**已知路径直接访问是通的**——`ls ~/.Trash/某个具体文件` 正常返回。
#   所以本脚本不走「枚举废纸篓」，而是反过来：用 uploads 台账里的文件名逐个探测，
#   命中 + 大小一致才动手。
#
# 判定口径（与 check-missing.sh 一致）：
#   文件名在 uploads 表里 + 废纸篓中同名实体大小一致 → 认定是本流水线移进去的片段。
#   大小对不上 → 跳过（可能是用户自己放进废纸篓的同名文件，不该由脚本删）。
#
# 用法：
#   ./purge-vlog-trash.sh            # 默认试算，只打印将要清除的内容
#   ./purge-vlog-trash.sh --apply    # 真正清除（永久删除，不可恢复）
#
# 注意：这里是**永久删除**。回收站里已经没有副本了，清掉即不可恢复——但这些
# 文件早已在云端（uploads 表有记录 + content_hash），删的只是本地副本。

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DB="$SCRIPT_DIR/gphotos.db"
TRASH="$HOME/.Trash"
APPLY=0

case "${1:-}" in
    --apply) APPLY=1 ;;
    "") ;;
    *) echo "未知参数: $1（只支持 --apply）" >&2; exit 2 ;;
esac

[ -f "$DB" ] || { echo "❌ 找不到数据库: $DB" >&2; exit 1; }
[ -d "$TRASH" ] || { echo "❌ 找不到废纸篓: $TRASH" >&2; exit 1; }

python3 - "$DB" "$TRASH" "$APPLY" <<'PY'
import os, sqlite3, sys

db_path, trash, apply_flag = sys.argv[1], sys.argv[2], sys.argv[3] == "1"

db = sqlite3.connect(db_path)
rows = db.execute(
    "SELECT file_name, file_size FROM uploads WHERE path LIKE ?",
    ("%/vlog/%",),
).fetchall()

candidates = {}
for name, size in rows:
    if name:
        candidates.setdefault(name, set()).add(size or 0)

files, mismatched, total_bytes = [], [], 0
for name, sizes in candidates.items():
    p = os.path.join(trash, name)
    try:
        st = os.stat(p)
    except OSError:
        continue
    if st.st_size in sizes:
        files.append(p)
        total_bytes += st.st_size
    else:
        mismatched.append((name, st.st_size, sorted(sizes)))

# 空批次目录：段片刻完后批次目录是空的，一并清掉
#
# 注意：TCC 会拦住对 ~/.Trash 的**目录列举**（os.listdir 直接 PermissionError），
# 但对已知子路径的列举和 stat 是通的。所以这里不列废纸篓本身，而是从 uploads
# 台账的路径里反推批次目录名，再逐个去探。
empty_dirs = []
batch_dirs = set()
for (path,) in db.execute("SELECT path FROM uploads WHERE path LIKE ?", ("%/vlog/%",)):
    rest = path.split("/vlog/", 1)[-1]
    head = rest.split("/", 1)[0]
    if head:
        batch_dirs.add(head)
for entry in sorted(batch_dirs):
    p = os.path.join(trash, entry)
    if os.path.isdir(p):
        try:
            if not os.listdir(p):
                empty_dirs.append(p)
        except OSError:
            pass

print("=" * 62)
print("废纸篓定点清除试算")
print("=" * 62)
print(f"  uploads 中 vlog 记录      : {len(rows)}")
print(f"  候选文件名                : {len(candidates)}")
print(f"  ★ 命中(名+大小都对得上)   : {len(files)}")
print(f"  ★ 大小对不上(跳过不动)    : {len(mismatched)}")
print(f"  ★ 空批次目录              : {len(empty_dirs)}")
print(f"  ★ 可释放容量              : {total_bytes / 2**30:.2f} GiB")
if mismatched:
    print("  以下同名但大小不同，保持原样：")
    for name, actual, expected in mismatched[:10]:
        print(f"    - {name} (废纸篓 {actual}B / 台账 {expected}B)")

if not apply_flag:
    print()
    print("  这是试算。加 --apply 才真正清除。")
    sys.exit(0)

print()
removed = failed = 0
for p in files:
    try:
        os.remove(p)
        removed += 1
    except OSError as exc:
        failed += 1
        print(f"  ❌ {os.path.basename(p)}: {exc}")
for p in empty_dirs:
    try:
        os.rmdir(p)
        removed += 1
    except OSError as exc:
        failed += 1
        print(f"  ❌ {os.path.basename(p)}: {exc}")

print(f"  ✔ 已清除 {removed} 项，失败 {failed} 项")
PY
