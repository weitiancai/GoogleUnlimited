#!/bin/bash
# ============================================================
# upload-status.sh —— 一眼看懂：监控目录里还剩多少没传、已传多少
#
# 用法：
#   ./upload-status.sh            # 默认：≤64MB 的疑点自动算 SHA-256（准且快），大文件只标注
#   ./upload-status.sh --hash     # 严格校验：所有疑点都算 SHA-256（大文件会慢）
#   ./upload-status.sh --fast     # 最快：完全不计算哈希（疑点全部计入待传，可能高估）
#   ./upload-status.sh --live     # 额外采样 30 秒 socket 实时速率
#   ./upload-status.sh --dir <路径> # 只看某个子目录（例如某个批次）
#
# 判定口径与 check-missing.sh 一致：
#   已传 = 路径命中 uploads 表 + 大小一致 + mtime 一致（未记录 mtime 的需 --hash 确认）
#   待传 = 其余全部
#
# ⚠ 重要背景：gotohp 上传成功后会把本地副本删掉（delete_from_host），
#   所以「磁盘现存文件数」会随着上传推进而下降，这是正常回收磁盘空间，
#   不是文件丢失。已传总数请看 uploads 表的累计值。
#
# 输出四要素（缺一不可）：剩余文件数 / 剩余容量 / 当前速率 / 预计还要多久
# ============================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DB="${DB:-$SCRIPT_DIR/gphotos.db}"
LIST_FILE="$SCRIPT_DIR/watch_dirs.txt"

DO_HASH=0
DO_FAST=0
DO_LIVE=0
ONLY_DIR=""
while [ $# -gt 0 ]; do
    case "$1" in
        --hash) DO_HASH=1; shift ;;
        --fast) DO_FAST=1; shift ;;
        --live) DO_LIVE=1; shift ;;
        --dir)  ONLY_DIR="$2"; shift 2 ;;
        -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done

[ -f "$DB" ] || { echo "❌ 找不到数据库: $DB" >&2; exit 1; }

PYTHONUTF8=1 python3 - "$DB" "$LIST_FILE" "$DO_HASH" "$ONLY_DIR" "$DO_LIVE" "$DO_FAST" <<'PYEOF'
import os, sys, sqlite3, hashlib, collections, subprocess, time, re

db_path, list_file, do_hash, only_dir, do_live, do_fast = sys.argv[1:7]
do_hash = do_hash == "1"
do_fast = do_fast == "1"
only_dir = os.path.abspath(only_dir.strip()) if only_dir.strip() else ""
do_live = do_live == "1"

# 疑点文件的哈希上限：小于该值直接算（大文件算哈希很慢，只标注不算）
HASH_MAX = (64 * 1024 * 1024) if not do_hash else (1 << 62)

# ---------- 监控目录 ----------
dirs = []
if os.path.exists(list_file):
    for line in open(list_file, encoding="utf-8"):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        p = os.path.expanduser(os.path.expandvars(line))
        if os.path.isdir(p):
            p = os.path.abspath(p)
            if p not in dirs:
                dirs.append(p)
if not dirs:
    print("❌ watch_dirs.txt 里没有有效目录")
    sys.exit(1)

EXTS = {".jpg",".jpeg",".png",".heic",".heif",".webp",".gif",".bmp",".tiff",".tif",
        ".svg",".ico",".jfif",".avif",".dng",".raw",".cr2",".cr3",".nef",".arw",".orf",
        ".rw2",".pef",".srw",".raf",".mp4",".mov",".mkv",".avi",".m4v",".3gp",".3g2",
        ".wmv",".webm",".mpg",".mpeg",".mts",".m2ts",".ts",".flv",".vob"}
MIN_SIZE = 10240


def group_of(path):
    """文件路径 -> 监控目录下的顶层分组（批次）；直接躺在监控目录根下的文件归到该目录"""
    for d in dirs:
        if path == d or path.startswith(d + os.sep):
            rel = os.path.relpath(path, d)
            if os.path.dirname(rel) == "":
                return d                     # 直接在监控目录根下
            return os.path.join(d, rel.split(os.sep)[0])
    return None


# ---------- 已上传台账 ----------
con = sqlite3.connect(db_path)
cols = {r[1] for r in con.execute("PRAGMA table_info(uploads)")}
if "file_mtime" in cols:
    rows = con.execute("SELECT path, file_name, file_size, content_hash, file_mtime FROM uploads").fetchall()
else:
    rows = [(p, n, s, h, 0) for (p, n, s, h) in
            con.execute("SELECT path, file_name, file_size, content_hash FROM uploads").fetchall()]
by_path = {}
by_ns = {}
db_group = collections.Counter()          # 分组 -> 已传累计
db_alive = collections.Counter()          # 分组 -> 已传且仍在磁盘
for p, n, s, h, mt in rows:
    by_path[p] = (s or 0, h or "", mt or 0)
    if n and s:
        by_ns.setdefault((n, s), []).append(h or "")
    g = group_of(p)
    if g:
        db_group[g] += 1
        if os.path.exists(p):
            db_alive[g] += 1


def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for c in iter(lambda: f.read(1024 * 1024), b""):
            h.update(c)
    return h.hexdigest()


# ---------- 扫描磁盘 ----------
stats = collections.OrderedDict()          # 分组 -> dict
uncertain = 0
changed = 0
hash_checked = 0
t_pending = t_pending_bytes = t_disk = t_disk_done = 0

for d in dirs:
    for root, ds, fs in os.walk(d):
        ds[:] = [x for x in ds if not x.startswith(".")]
        for f in fs:
            if f.startswith("."):
                continue
            if os.path.splitext(f)[1].lower() not in EXTS:
                continue
            fp = os.path.join(root, f)
            if only_dir and not fp.startswith(only_dir):
                continue
            try:
                st = os.stat(fp)
            except OSError:
                continue
            sz = st.st_size
            if sz < MIN_SIZE:
                continue

            key = group_of(fp) or d
            s = stats.setdefault(key, {"disk": 0, "done": 0, "pending": 0, "bytes": 0,
                                       "unc": 0, "diff": 0})
            s["disk"] += 1
            t_disk += 1

            state = "pending"
            unc = 0
            diff = 0
            can_hash = (not do_fast) and sz <= HASH_MAX
            hit = by_path.get(fp)
            if hit:
                prev_sz, prev_hash, prev_mt = hit
                if prev_sz and sz != prev_sz:
                    state = "pending"          # 大小变了 → 重新传
                elif prev_mt and int(st.st_mtime) == int(prev_mt):
                    state = "done"            # 快速通道：大小+mtime 一致
                elif prev_hash and can_hash:
                    hash_checked += 1
                    cur = sha256(fp)
                    if cur == prev_hash:
                        con.execute("UPDATE uploads SET file_mtime = ? WHERE path = ?",
                                    (int(st.st_mtime), fp))
                        state = "done"
                    else:
                        diff = 1               # 内容变了 → 确实要重传
                elif prev_hash:
                    unc = 1                   # 大文件 / --fast：没算哈希，按待传算
                else:
                    state = "pending"
            else:
                cands = by_ns.get((f, sz))
                if cands and can_hash:
                    hash_checked += 1
                    cur = sha256(fp)
                    if cur in cands:
                        state = "done"
                    else:
                        diff = 1               # 同名同大小但内容不同 → 确实要重传
                elif cands:
                    unc = 1                   # 未校验
                else:
                    state = "pending"

            if unc:
                s["unc"] += 1
                uncertain += 1
            if diff:
                s["diff"] += 1
                changed += 1

            if state == "done":
                s["done"] += 1
                t_disk_done += 1
            else:
                s["pending"] += 1
                s["bytes"] += sz
                t_pending += 1
                t_pending_bytes += sz

con.commit()


def gb(n):
    return n / 1024.0 ** 3


def short(p, n=44):
    p = p.replace(os.path.expanduser("~"), "~")
    return p if len(p) <= n else "…" + p[-(n - 1):]


print("=" * 70)
print("  上传状态总览   %s" % time.strftime("%Y-%m-%d %H:%M:%S"))
print("=" * 70)
print("  监控目录: %s" % ", ".join(dirs))
print("  数据库  : %s" % db_path)
if only_dir:
    print("  过滤    : %s" % only_dir)

# ---------- 块 1：待传 ----------
print("-" * 70)
print("  【待传】磁盘上还没传完的")
print("  %-40s %8s %9s %8s %8s" % ("目录 / 批次", "文件数", "容量", "未校验", "内容变"))
for key in sorted(stats, key=lambda k: (-stats[k]["pending"], k)):
    s = stats[key]
    if s["pending"] == 0 and s["disk"] == 0:
        continue
    print("  %-40s %8d %8.2fG %8d %8d" % (short(key, 40), s["pending"], gb(s["bytes"]), s["unc"], s["diff"]))
print("  %-40s %8d %8.2fG %8d %8d" % ("合计", t_pending, gb(t_pending_bytes), uncertain, changed))
if uncertain:
    print("  ⚠ 未校验 = 没算哈希的疑点（%dMB 以上的大文件，或 --fast 模式）；内容变 = 同名同大小但哈希不同，确实要重传" % 64)
if hash_checked:
    print("  本次算 SHA-256 的文件: %d 个" % hash_checked)

# ---------- 块 2：已传 ----------
print("-" * 70)
print("  【已传】uploads 表累计（上传成功后本地副本会被引擎自动删除）")
print("  %-44s %8s %10s %8s" % ("目录 / 批次", "已传累计", "仍在磁盘", "已删除"))
done_groups = []
for key in sorted(set(list(stats.keys()) + list(db_group.keys())),
                  key=lambda k: (-db_group[k], k)):
    if only_dir and not key.startswith(only_dir):
        continue
    total = db_group.get(key, 0)
    alive = db_alive.get(key, 0)
    if total == 0 and stats.get(key, {}).get("disk", 0) == 0:
        continue
    done_groups.append((key, total, alive))
for key, total, alive in done_groups[:20]:
    print("  %-44s %8d %10d %8d" % (short(key), total, alive, total - alive))
if len(done_groups) > 20:
    rest = done_groups[20:]
    print("  …其余 %d 个分组：已传 %d 个，其中仍在磁盘 %d 个，已删除 %d 个"
          % (len(rest), sum(r[1] for r in rest), sum(r[2] for r in rest),
             sum(r[1] - r[2] for r in rest)))
t_db = sum(db_group.values())
t_alive = sum(db_alive.values())
print("  %-44s %8d %10d %8d" % ("合计", t_db, t_alive, t_db - t_alive))

# ---------- 速率 ----------
# 成功日志里的速率单位有两种：低于 1 MB/s 时脚本记成 KB/s。
# 只认 MB/s 会把慢速样本整批丢掉，中位数被系统性抬高，必须两种都收。
rates = []
for (msg,) in con.execute("SELECT message FROM logs WHERE level='OK' AND message LIKE 'SUCCESS | %' ORDER BY id DESC LIMIT 40"):
    m = re.search(r"\(([\d.]+) MB in (\d+)s \(([\d.]+) (MB|KB)/s\)\)", msg)
    if m:
        v = float(m.group(3)) * (1024.0 if m.group(4) == "KB" else 1048576.0)
        rates.append(v / 1048576.0)
rates.sort()
median_mbps = rates[len(rates) // 2] if rates else 0.0

live_bps = 0.0
if do_live:
    # netstat -anv -p tcp 的字段：Proto Recv-Q Send-Q Local Foreign (state)
    #   rxbytes txbytes rhiwat shiwat process:pid ...
    # 即 f[6]=rxbytes, f[7]=txbytes（0 起下标）。
    def sample():
        try:
            out = subprocess.run(["netstat", "-anv", "-p", "tcp"], capture_output=True,
                                 text=True, timeout=10).stdout
        except Exception:
            return {}
        d = {}
        for line in out.splitlines():
            if "gotohp" not in line:
                continue
            f = line.split()
            if len(f) < 11:
                continue
            if f[5] != "ESTABLISHED":
                continue
            try:
                v = int(f[7])          # txbytes
            except ValueError:
                continue
            d[f[3]] = v               # 以本地地址为键
        return d
    a = sample(); t0 = time.time(); time.sleep(30); b = sample(); dt = max(time.time() - t0, 1)
    # 逐连接求增量再求和。
    # 不能用 max(b)-max(a)：并行上传时，计数器最大的那条一旦卡住，
    # max() 就锁死在它身上，正在跑的小连接被完全掩盖，实测把 1.5 MB/s 报成 0.16 MB/s。
    live_bps = sum(max(b.get(k, 0) - a.get(k, 0), 0) for k in set(a) | set(b)) / dt

# ---------- 运行状态 ----------
inflight = []
try:
    out = subprocess.run(["ps", "-eo", "command"], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if "gotohp-cli-custom upload --no-tui" in line and "grep" not in line:
            inflight.append(line.split("--no-tui", 1)[1].strip())
except Exception:
    pass

proxy_ports = set()
try:
    out = subprocess.run(["netstat", "-anv", "-p", "tcp"], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if "gotohp" not in line:
            continue
        f = line.split()
        if len(f) >= 6 and f[5].startswith("127.0.0.1."):
            proxy_ports.add(f[5].rsplit(".", 1)[-1])
except Exception:
    pass

watcher = "未运行"
try:
    out = subprocess.run(["ps", "-eo", "command"], capture_output=True, text=True).stdout
    n = sum(1 for l in out.splitlines() if "google-unlimited.sh watch" in l and "grep" not in l)
    watcher = "运行中（%d 个进程）" % n if n else "未运行"
except Exception:
    pass

print("-" * 70)
print("  上传器: %s" % watcher)
if inflight:
    print("  当前传输: %s" % inflight[0])
if proxy_ports:
    print("  代理端口: 127.0.0.1:%s" % ",".join(sorted(proxy_ports)))

print("-" * 70)
print("  ★ 剩余文件数 : %d" % t_pending)
print("  ★ 剩余容量   : %.2f GB" % gb(t_pending_bytes))
if live_bps > 0:
    print("  ★ 当前速率   : %.2f MB/s（30 秒 socket 采样）" % (live_bps / 1048576))
elif median_mbps > 0:
    print("  ★ 当前速率   : %.2f MB/s（最近 %d 个成功样本的中位值）" % (median_mbps, len(rates)))
else:
    print("  ★ 当前速率   : 无样本")
if rates:
    print("    近期速率区间: %.2f ~ %.2f MB/s" % (rates[0], rates[-1]))
rate_bps = live_bps if live_bps > 0 else median_mbps * 1048576
if t_pending_bytes == 0:
    print("  ★ 预计还要   : 已全部传完 ✅")
elif rate_bps > 0:
    print("  ★ 预计还要   : %.1f 小时（按 %.2f MB/s）" % (t_pending_bytes / rate_bps / 3600.0, rate_bps / 1048576))
else:
    print("  ★ 预计还要   : 无法估算（无速率样本）")
print("=" * 70)
PYEOF
