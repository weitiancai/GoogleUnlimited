#!/bin/bash
# ============================================================
# check-missing.sh —— 精确列出「尚未上传」的文件
#
# 判定逻辑（与 google-unlimited.sh 的 is_uploaded 保持一致）：
#   1. 路径命中 uploads 表，且文件大小一致、内容哈希一致 → 已上传
#   2. 同名 + 同大小 + 内容哈希一致（不同路径）           → 已上传
#   3. 其余                                                → 未上传
#
# 用法：
#   ./check-missing.sh            列出未上传文件（默认最多显示 200 条）
#   ./check-missing.sh --all      显示全部
#   ./check-missing.sh --out F    把未上传文件清单写入 F（每行一个绝对路径）
#   ./check-missing.sh --upload   直接调用 gotohp-cli-custom 上传未上传文件
#   ./check-missing.sh --stats    只看统计汇总
#   ./check-missing.sh --force-hash
#                                  禁用 mtime 快速通道，逐个文件算 SHA-256
#                                  做完整校验（慢，本机约 10 分钟）
#
# 说明：
#   - 读取 watch_dirs.txt 里的目录（与 sync.sh 一致）
#   - 只统计受支持的媒体格式，且 >= 10KB
#   - 数据库 gphotos.db 路径可由 DB 环境变量覆盖
#   - 判定：路径 + 大小 + mtime 都一致 → 已上传（不读盘算哈希）；
#           mtime 变了或对不上 → 退回算 SHA-256 确认
# ============================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DB="${DB:-$SCRIPT_DIR/gphotos.db}"
LIST_FILE="$SCRIPT_DIR/watch_dirs.txt"
BIN="$SCRIPT_DIR/gotohp-cli-custom"

# 代理口径：GU_PROXY 环境变量 > proxy.conf ACTIVE > proxy.conf DEFAULT > 7897
# shellcheck source=proxy-lib.sh
if [ -f "$SCRIPT_DIR/proxy-lib.sh" ]; then
    . "$SCRIPT_DIR/proxy-lib.sh"
    GU_PROXY="$(proxy_effective "$SCRIPT_DIR")"
else
    GU_PROXY="${GU_PROXY:-http://127.0.0.1:7897}"
fi
export HTTPS_PROXY="$GU_PROXY" HTTP_PROXY="$GU_PROXY"
export https_proxy="$GU_PROXY" http_proxy="$GU_PROXY"
export NO_PROXY="localhost,127.0.0.1,::1,*.local"
export no_proxy="$NO_PROXY"

SHOW_ALL=0
OUT_FILE=""
DO_UPLOAD=0
STATS_ONLY=0
FORCE_HASH=0

while [ $# -gt 0 ]; do
    case "$1" in
        --all)    SHOW_ALL=1; shift ;;
        --out)    OUT_FILE="${2:-}"; shift 2 ;;
        --upload) DO_UPLOAD=1; shift ;;
        --stats)  STATS_ONLY=1; shift ;;
        --force-hash) FORCE_HASH=1; shift ;;
        -h|--help) sed -n '2,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)        echo "未知参数: $1" >&2; exit 2 ;;
    esac
done

[ -f "$DB" ] || { echo "❌ 找不到数据库: $DB" >&2; exit 1; }

# ---- 解析目录 ----
DIRS=()
if [ -f "$LIST_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [ -z "$line" ] && continue
        case "$line" in \#*) continue ;; esac
        # shellcheck disable=SC2016
        eval "p=\"$(printf '%s' "$line" | sed 's/\$/\\$/g; s/`/\\`/g')\"" 2>/dev/null || true
        p="$(python3 -c 'import os,sys; print(os.path.expanduser(os.path.expandvars(sys.argv[1])))' "$line")"
        [ -d "$p" ] && DIRS+=("$p")
    done < "$LIST_FILE"
fi
if [ ${#DIRS[@]} -eq 0 ]; then
    echo "❌ watch_dirs.txt 里没有有效目录（$LIST_FILE）" >&2
    exit 1
fi

# ---- 扫描 + 比对 ----
TMPDIR_SCAN="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_SCAN"' EXIT

python3 - "$DB" "$TMPDIR_SCAN" "$FORCE_HASH" "${DIRS[@]}" <<'PY'
import sqlite3, os, sys, hashlib, json

db_path, outdir = sys.argv[1], sys.argv[2]
force_hash = sys.argv[3] == "1"
dirs = sys.argv[4:]

EXTS = {".jpg",".jpeg",".png",".heic",".heif",".webp",".gif",".bmp",".tiff",".tif",
        ".svg",".ico",".jfif",".avif",".dng",".raw",".cr2",".cr3",".nef",".arw",".orf",
        ".rw2",".pef",".srw",".raf",".mp4",".mov",".mkv",".avi",".m4v",".3gp",".3g2",
        ".wmv",".webm",".mpg",".mpeg",".mts",".m2ts",".ts",".flv",".vob"}
MIN_SIZE = 10240

con = sqlite3.connect(db_path)
cols = {r[1] for r in con.execute("PRAGMA table_info(uploads)")}
if "file_mtime" in cols:
    rows = con.execute("SELECT path, file_name, file_size, content_hash, file_mtime FROM uploads").fetchall()
else:
    rows = [(p, n, s, h, 0) for (p, n, s, h) in
            con.execute("SELECT path, file_name, file_size, content_hash FROM uploads").fetchall()]
by_path = {}
by_ns = {}
for p, n, s, h, mt in rows:
    by_path[p] = (s, h or "", mt or 0)
    if s and s > 0:
        by_ns.setdefault((n, s), []).append(h or "")

def sha256(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for c in iter(lambda: f.read(1024 * 1024), b""):
            h.update(c)
    return h.hexdigest()

missing = []
total = 0
dup_by_hash = 0
fast_skipped = 0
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
            sz = st.st_size
            if sz < MIN_SIZE:
                continue
            total += 1

            # 1) 路径命中
            if fp in by_path:
                prev_sz, prev_h, prev_mt = by_path[fp]
                if prev_sz and sz != prev_sz:
                    missing.append((fp, sz, "size-changed"))
                    continue
                # 快速通道：mtime 与上传时记录一致 → 文件没动过，不必读盘算哈希
                if prev_mt and not force_hash and int(st.st_mtime) == int(prev_mt):
                    fast_skipped += 1
                    continue
                if prev_h:
                    if sha256(fp) != prev_h:
                        missing.append((fp, sz, "content-changed"))
                        continue
                    # 内容没变 → 刷新基准 mtime，下次就能走快速通道
                    if prev_mt != int(st.st_mtime):
                        con.execute("UPDATE uploads SET file_mtime = ? WHERE path = ?",
                                    (int(st.st_mtime), fp))
                    continue
                continue

            # 2) 同名同大小 + 哈希一致 → 已上传（异路径）
            cands = by_ns.get((f, sz))
            if cands:
                cur = sha256(fp)
                if cur in cands:
                    dup_by_hash += 1
                    continue
                missing.append((fp, sz, "same-name-size-different-content"))
                continue

            missing.append((fp, sz, "not-in-db"))

with open(os.path.join(outdir, "missing.txt"), "w") as fh:
    for fp, sz, why in missing:
        fh.write(fp + "\n")
with open(os.path.join(outdir, "why.txt"), "w") as fh:
    for fp, sz, why in missing:
        fh.write(f"{why}\t{fp}\n")
with open(os.path.join(outdir, "stats.json"), "w") as fh:
    json.dump({"total": total, "missing": len(missing), "dup_by_hash": dup_by_hash,
               "fast_skipped": fast_skipped,
               "db_rows": len(rows)}, fh)
PY

# ---- 输出统计 ----
read_stats() {
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["total"],d["missing"],d["dup_by_hash"],d["db_rows"],d.get("fast_skipped",0))' "$TMPDIR_SCAN/stats.json"
}
set -- $(read_stats)
TOTAL_FILES="$1"; MISSING="$2"; DUP_HASH="$3"; DB_ROWS="$4"; FAST_SKIPPED="$5"

echo "=============================================================="
echo "  未上传文件检查  ($(date '+%Y-%m-%d %H:%M:%S'))"
echo "  数据库: $DB"
echo "  目录  : ${DIRS[*]}"
echo "  ------------------------------------------------------------"
printf "  磁盘受支持文件      : %d\n" "$TOTAL_FILES"
printf "  DB 已上传记录       : %d\n" "$DB_ROWS"
printf "  异路径重复(已上传)  : %d\n" "$DUP_HASH"
printf "  mtime快速判定跳过   : %d%s\n" "$FAST_SKIPPED" "$([ "$FORCE_HASH" = 1 ] && echo ' (--force-hash 已禁用快速通道)' || echo '')"
printf "  ★ 真正未上传        : %s\n" "$MISSING"
echo "=============================================================="

[ "$STATS_ONLY" = 1 ] && exit 0

if [ "$MISSING" -gt 0 ]; then
    echo ""
    echo "未上传文件清单："
    if [ "$SHOW_ALL" = 1 ]; then
        cat "$TMPDIR_SCAN/why.txt" | sed 's/^/    /'
    else
        head -200 "$TMPDIR_SCAN/why.txt" | sed 's/^/    /'
        [ "$MISSING" -gt 200 ] && echo "    ... 还有 $((MISSING - 200)) 条（用 --all 查看全部）"
    fi
else
    echo ""
    echo "✅ 没有未上传的文件。全部已在 Google 相册中。"
fi

if [ -n "$OUT_FILE" ]; then
    cp "$TMPDIR_SCAN/missing.txt" "$OUT_FILE"
    echo ""
    echo "📄 清单已写入: $OUT_FILE （$MISSING 行）"
fi

if [ "$DO_UPLOAD" = 1 ]; then
    if [ "$MISSING" -eq 0 ]; then
        echo ""
        echo "✅ 无需上传。"
        exit 0
    fi
    if [ ! -x "$BIN" ]; then
        echo "❌ 找不到可执行文件: $BIN" >&2
        exit 1
    fi
    echo ""
    echo "🚀 开始上传 $MISSING 个文件..."
    echo "   （gotohp 会先做远端 SHA1 查重，已在相册里的会自动跳过）"
    echo ""
    # 分批上传，避免命令行过长
    split -l 200 "$TMPDIR_SCAN/missing.txt" "$TMPDIR_SCAN/batch_"
    for b in "$TMPDIR_SCAN"/batch_*; do
        [ -s "$b" ] || continue
        n=$(wc -l < "$b" | tr -d ' ')
        echo "--- 批次: $n 个文件 ---"
        # shellcheck disable=SC2046
        xargs -a "$b" -d '\n' "$BIN" upload --no-tui --threads 2 2>&1 | tail -30
    done
    echo ""
    echo "✅ 上传批次执行完毕。重跑 ./check-missing.sh --stats 验证。"
fi
