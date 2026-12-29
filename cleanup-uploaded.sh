#!/bin/bash
# ============================================================
# cleanup-uploaded.sh —— 清理「已确认上传成功、但本地副本还在」的片段
#
# 为什么需要它：
#   gotohp 的 preferences.delete_from_host 决定上传成功后是否删本地副本。
#   2026-12-29 已改为 true，但从那天之前传完的片段本地还留着（114.88 GB），
#   改开关不会追溯清理存量，需要单独收一次。
#
# 判定口径与 check-missing.sh 完全一致（同一套规则，避免两把尺子）：
#   路径命中 uploads 表 + 大小一致 + （mtime 一致 或 SHA-256 一致） → 已上传
#   同名同大小 + 哈希一致（异路径）                                → 已上传
#   其余（不在表里 / 大小变了 / 内容变了）                          → 保留，绝不删
#
# 用法：
#   ./cleanup-uploaded.sh            # 试算：只报告，不删任何东西
#   ./cleanup-uploaded.sh --apply    # 真删（移到废纸篓，可用 mavis-trash 找回）
#   ./cleanup-uploaded.sh --dir <路径>  # 只看某个批次
#   ./cleanup-uploaded.sh --only-vlog   # 只清 vlog 里的影片片段，保留 PhotosUpload 的照片本地副本
# ============================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DB="$SCRIPT_DIR/gphotos.db"
LIST_FILE="$SCRIPT_DIR/watch_dirs.txt"
TRASH_BIN="/Users/weimeng/.minimax/bin/mavis-trash"

APPLY=0
ONLY_DIR=""
ONLY_VLOG=0
while [ $# -gt 0 ]; do
    case "$1" in
        --apply) APPLY=1; shift ;;
        --dir)   ONLY_DIR="$2"; shift 2 ;;
        --only-vlog) ONLY_VLOG=1; shift ;;
        -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "未知参数: $1" >&2; exit 2 ;;
    esac
done

[ -f "$DB" ] || { echo "❌ 找不到数据库: $DB" >&2; exit 1; }
[ -f "$LIST_FILE" ] || { echo "❌ 找不到 watch_dirs.txt: $LIST_FILE" >&2; exit 1; }

TMP_LIST="$(mktemp "${TMPDIR%/}/cleanup_uploaded.XXXXXX")"
trap 'rm -f "$TMP_LIST"' EXIT

PYTHONUTF8=1 python3 - "$DB" "$LIST_FILE" "$ONLY_DIR" "$TMP_LIST" "$ONLY_VLOG" <<'PYEOF'
import os, sys, sqlite3, hashlib, collections

db_path, list_file, only_dir, out_path = sys.argv[1:5]
only_vlog = sys.argv[5] == "1" if len(sys.argv) > 5 else False
only_dir = os.path.abspath(only_dir.strip()) if only_dir.strip() else ""

EXTS = {".mp4", ".mkv", ".avi", ".wmv", ".mov", ".rmvb", ".ts", ".m4v", ".flv",
        ".iso", ".mpg", ".mpeg", ".webm", ".bik", ".heic", ".jpg", ".jpeg", ".png",
        ".gif", ".webp", ".gifv", ".mp3", ".wav", ".m4a", ".aac", ".flac", ".ogg"}
MIN_SIZE = 1024          # 小于 1KB 的不碰

dirs = []
for line in open(list_file, encoding="utf-8"):
    s = line.strip()
    if not s or s.startswith("#"):
        continue
    s = os.path.expanduser(os.path.expandvars(s))
    if os.path.isdir(s):
        dirs.append(s)

con = sqlite3.connect(db_path)
cols = [r[1] for r in con.execute("PRAGMA table_info(uploads)")]
if "file_mtime" in cols:
    rows = con.execute("SELECT path, file_name, file_size, content_hash, file_mtime FROM uploads").fetchall()
else:
    rows = [(p, n, s, h, 0) for (p, n, s, h) in
            con.execute("SELECT path, file_name, file_size, content_hash FROM uploads").fetchall()]

if not rows:
    sys.stderr.write("❌ uploads 表是空的，拒绝执行清理（避免误删整个目录）\n")
    sys.exit(3)

by_path = {}
by_ns = {}
for p, n, s, h, mt in rows:
    by_path[p] = (s or 0, h or "", mt or 0)
    if n and s:
        by_ns.setdefault((n, s), set()).add(h or "")

def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for c in iter(lambda: f.read(1024 * 1024), b""):
            h.update(c)
    return h.hexdigest()

# 正在上传中的文件（跑着 gotohp 的命令行里出现过）绝对不碰
inflight = set()
try:
    import subprocess
    ps = subprocess.run(["ps", "-eo", "command"], capture_output=True, text=True).stdout
    for line in ps.splitlines():
        if "gotohp" in line and "upload" in line:
            for tok in line.split():
                if tok.endswith((".mp4", ".mkv", ".mov", ".avi", ".ts")) and os.path.sep in tok:
                    inflight.add(os.path.abspath(tok))
except Exception:
    pass

uploaded, keep, skipped_inflight = [], [], []
total = 0
for d in dirs:
    for root, ds, fs in os.walk(d):
        ds[:] = [x for x in ds if not x.startswith(".")]
        for f in fs:
            if f.startswith("."):
                continue
            fp = os.path.join(root, f)
            if os.path.splitext(f)[1].lower() not in EXTS:
                continue
            try:
                st = os.stat(fp)
            except OSError:
                continue
            if st.st_size < MIN_SIZE:
                continue
            total += 1
            if only_vlog and "/vlog/" not in fp:
                keep.append((fp, st.st_size, "--only-vlog：不在 vlog 目录"))
                continue
            if os.path.abspath(fp) in inflight:
                skipped_inflight.append(fp)
                continue

            sz = st.st_size
            if fp in by_path:
                prev_sz, prev_h, prev_mt = by_path[fp]
                if prev_sz and sz != prev_sz:
                    keep.append((fp, sz, "大小与上传时不一致"))
                    continue
                if prev_mt and int(st.st_mtime) == int(prev_mt):
                    uploaded.append((fp, sz))
                    continue
                if prev_h:
                    if sha256(fp) == prev_h:
                        uploaded.append((fp, sz))
                        continue
                    keep.append((fp, sz, "内容已改变"))
                    continue
                # 表里没有哈希也没 mtime → 只认路径+大小，谨慎起见算哈希前先跳过
                keep.append((fp, sz, "无哈希/mtime 基准，需人工确认"))
                continue

            cands = by_ns.get((f, sz))
            if cands and sha256(fp) in cands:
                uploaded.append((fp, sz))
                continue
            keep.append((fp, sz, "不在 uploads 表里（未上传）"))

with open(out_path, "w", encoding="utf-8") as fh:
    for fp, sz in uploaded:
        fh.write("%s\t%d\n" % (fp, sz))

g = collections.Counter()
gb = collections.Counter()
for fp, sz in uploaded:
    root = fp.split("/vlog/")[1].split("/")[0] if "/vlog/" in fp else "PhotosUpload/其他"
    g[root] += 1
    gb[root] += sz

print("扫描文件总数: %d" % total)
print("可清理(已确认上传): %d 个，%.2f GB" % (len(uploaded), sum(s for _, s in uploaded) / 1024 ** 3))
print("保留(未上传/有疑问): %d 个，%.2f GB" % (len(keep), sum(s for _, s, _ in keep) / 1024 ** 3))
print("跳过(正在上传中):   %d 个" % len(skipped_inflight))
print()
print("可清理明细（按批次）:")
for k in sorted(g, key=lambda x: -gb[x]):
    print("  %-46s %5d 个  %8.2f GB" % (k[:45], g[k], gb[k] / 1024 ** 3))
print()
print("保留原因分布:")
reason = collections.Counter(r for _, _, r in keep)
for r, c in reason.most_common():
    print("  %-28s %d" % (r, c))
PYEOF
RC=$?
[ $RC -ne 0 ] && exit $RC

UP_COUNT=$(wc -l < "$TMP_LIST" | tr -d ' ')
UP_GB=$(awk -F'\t' '{s+=$2} END {printf "%.2f", s/1024/1024/1024}' "$TMP_LIST")

echo ""
if [ "$APPLY" -ne 1 ]; then
    echo "（试算模式，未删除任何文件）"
    echo "确认无误后执行: ./cleanup-uploaded.sh --apply"
    exit 0
fi

if [ "$UP_COUNT" -eq 0 ]; then
    echo "✓ 没有可清理的文件"
    exit 0
fi

if [ ! -x "$TRASH_BIN" ]; then
    echo "❌ 找不到可恢复删除工具: $TRASH_BIN" >&2
    echo "   为避免不可逆删除，脚本拒绝使用 rm 兜底。" >&2
    exit 4
fi

echo "准备清理 $UP_COUNT 个文件（$UP_GB GB），移到废纸篓（可用 mavis-trash 找回）..."
MOVED=0
BATCH=()
while IFS=$'\t' read -r f _sz; do
    [ -z "$f" ] && continue
    BATCH+=("$f")
    if [ ${#BATCH[@]} -ge 40 ]; then
        "$TRASH_BIN" -- "${BATCH[@]}" >/dev/null 2>&1 && MOVED=$((MOVED + ${#BATCH[@]}))
        BATCH=()
    fi
done < "$TMP_LIST"
if [ ${#BATCH[@]} -gt 0 ]; then
    "$TRASH_BIN" -- "${BATCH[@]}" >/dev/null 2>&1 && MOVED=$((MOVED + ${#BATCH[@]}))
fi

echo "✓ 已移入废纸篓 $MOVED 个文件"
echo "  废纸篓里的文件占着磁盘，空掉废纸篓才会真正释放空间。"
