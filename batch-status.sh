#!/bin/bash
# ============================================================
# batch-status.sh —— 汇报某个批次的同步进度
#
# 用法：./batch-status.sh <批次名>
#   例：./batch-status.sh 20261209-nietu
#
# 输出四要素（缺一不可）：
#   剩余文件数 / 剩余容量 / 当前实时速率 / 预计还要多久
#
# 数据来源：
#   - manifests/<批次名>.csv      台账（批次应有多少片段、总量多少）
#   - gphotos.db 的 uploads 表     已经真正上传成功的有哪些
#   - netstat socket 字节         当前正在传的那一个文件的实时速率
#   - logs 表的 SUCCESS 行         最近若干个文件的实际平均速率
#
# 若没有台账，则退化为「监控目录里按批次名匹配现存文件」来统计。
# ============================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DB="${DB:-$SCRIPT_DIR/gphotos.db}"
BATCH="${1:-}"

if [ -z "$BATCH" ]; then
    echo "用法: ./batch-status.sh <批次名>" >&2
    exit 1
fi

PYTHONUTF8=1 python3 - "$BATCH" "$DB" "$SCRIPT_DIR" <<'PYEOF'
import csv, os, sqlite3, subprocess, sys, time, re

batch, db, script_dir = sys.argv[1], sys.argv[2], sys.argv[3]

# ---------- 1. 台账：批次应有的文件集合与总量 ----------
man_path = os.path.join(script_dir, "manifests", batch + ".csv")
manifest = {}
man_total = 0
if os.path.exists(man_path):
    with open(man_path, encoding="utf-8-sig") as f:
        for r in csv.DictReader(f):
            manifest[r["name"]] = int(r["size"])
            man_total += int(r["size"])

# ---------- 2. uploads 表：本批已上传成功的文件名 ----------
done = {}
try:
    con = sqlite3.connect(db)
    cur = con.execute(
        "SELECT file_name, file_size FROM uploads WHERE path LIKE ?", ("%" + batch + "%",))
    for name, size in cur:
        if name:
            done[name] = size or 0
    con.close()
except Exception as e:
    print("读取 uploads 表失败: %s" % e)

# ---------- 3. 剩余集合 ----------
if manifest:
    remaining = {n: s for n, s in manifest.items() if n not in done}
    total_count = len(manifest)
    total_bytes = man_total
else:
    # 无台账：按监控目录现存文件统计
    remaining = {}
    for line in open(os.path.join(script_dir, "watch_dirs.txt"), encoding="utf-8"):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        d = os.path.expanduser(line)
        if not os.path.isdir(d):
            continue
        for dp, dn, fn in os.walk(d):
            if ".mp4split_tmp" in dp:
                continue
            for n in fn:
                if batch in n and n.lower().endswith((".mp4", ".mkv", ".avi", ".mov", ".ts")):
                    remaining[n] = os.path.getsize(os.path.join(dp, n))
    total_count = len(remaining) + len(done)
    total_bytes = sum(remaining.values()) + sum(done.values())

rem_count = len(remaining)
rem_bytes = sum(remaining.values())

# ---------- 4. 当前实时速率：采样 socket 累计字节 ----------
def socket_bytes():
    """当前所有 gotohp 上传进程的 socket 累计字节（取最大值作为进度计数）"""
    try:
        out = subprocess.run(["netstat", "-anv", "-p", "tcp"], capture_output=True,
                             text=True, timeout=10).stdout
    except Exception:
        return 0
    best = 0
    for line in out.splitlines():
        if "gotohp" not in line:
            continue
        parts = line.split()
        if len(parts) < 8:
            continue
        try:
            v = int(parts[7])
        except ValueError:
            continue
        best = max(best, v)
    return best

b1 = socket_bytes()
t1 = time.time()
time.sleep(20)
b2 = socket_bytes()
t2 = time.time()
live_bps = (b2 - b1) / (t2 - t1) if (b2 > b1 and t2 > t1) else 0.0

# ---------- 5. 近期实际平均速率（logs 表 SUCCESS 行） ----------
recent = []
try:
    con = sqlite3.connect(db)
    cur = con.execute(
        "SELECT message FROM logs WHERE level='OK' AND message LIKE 'SUCCESS | %' ORDER BY id DESC LIMIT 12")
    for (msg,) in cur:
        m = re.search(r"\(([\d.]+)\s*MB in (\d+)s", msg)
        if m:
            mb, secs = float(m.group(1)), float(m.group(2))
            if secs > 0:
                recent.append(mb * 1048576 / secs)
    con.close()
except Exception:
    pass

avg_bps = sum(recent) / len(recent) if recent else 0.0

# 估算用速率：优先近期实测均值，没有就用实时速率
est_bps = avg_bps or live_bps
eta = (rem_bytes / est_bps) if est_bps > 0 else None

def gb(n):
    return n / 1024.0 ** 3

print("=" * 62)
print("  批次进度  %s" % batch)
print("=" * 62)
print("  批次总文件      : %d 个  (%.2f GB)" % (total_count, gb(total_bytes)))
print("  已上传完成      : %d 个" % len(done))
print("  剩余文件数      : %d 个" % rem_count)
print("  剩余容量        : %.2f GB" % gb(rem_bytes))
if live_bps > 0:
    print("  当前实时速率    : %.2f MB/s" % (live_bps / 1048576))
else:
    print("  当前实时速率    : 无在传连接（或 20 秒内无字节增长）")
if recent:
    print("  近期实测均值    : %.2f MB/s  (%d 个样本)" % (avg_bps / 1048576, len(recent)))
if eta is not None:
    h, m = divmod(int(eta), 3600)
    m //= 60
    print("  预计还要        : %d 小时 %d 分钟" % (h, m))
else:
    print("  预计还要        : 无法估算（无速率样本）")
print("=" * 62)
PYEOF
