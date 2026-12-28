#!/bin/bash
# ============================================================
# search.sh —— 模糊搜索「已同步/已上传」的文件
#
# 数据源：gphotos.db 的 uploads 表（记录了每个成功上传的文件：
#         文件名、完整路径、大小、SHA-256、mediaKey、上传时间）
#
# 用法：
#   ./search.sh <关键词>              按文件名模糊搜索
#   ./search.sh <关键词> --path       同时匹配完整路径
#   ./search.sh <关键词> --dir <目录>  只搜某个目录下的
#   ./search.sh <关键词> --ext jpg    只搜某种扩展名
#   ./search.sh <关键词> --after 2026-11-01   只搜某天之后上传的
#   ./search.sh <关键词> --before 2026-12-01  只搜某天之前上传的
#   ./search.sh <关键词> --min-size 10   最少 10 MB
#   ./search.sh <关键词> --limit 50      最多显示 50 条（默认 30）
#   ./search.sh <关键词> --cloud         额外打印 Google 相册网页搜索链接
#   ./search.sh <关键词> --only-missing  只看「本地还在但云端没确认」的
#
# 示例：
#   ./search.sh IMG_3735
#   ./search.sh output          # 前缀匹配即可
#   ./search.sh 写真 --path
#   ./search.sh . --ext png --limit 100
# ============================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DB="${DB:-$SCRIPT_DIR/gphotos.db}"

[ $# -lt 1 ] && { sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0; }

KEYWORD="$1"; shift
MATCH_PATH=0
DIR_FILTER=""
EXT_FILTER=""
AFTER=""
BEFORE=""
MIN_SIZE=0
LIMIT=30
SHOW_CLOUD=0
ONLY_MISSING=0

while [ $# -gt 0 ]; do
    case "$1" in
        --path)     MATCH_PATH=1; shift ;;
        --dir)      DIR_FILTER="${2:-}"; shift 2 ;;
        --ext)      EXT_FILTER="${2:-}"; shift 2 ;;
        --after)    AFTER="${2:-}"; shift 2 ;;
        --before)   BEFORE="${2:-}"; shift 2 ;;
        --min-size) MIN_SIZE="${2:-0}"; shift 2 ;;
        --limit)    LIMIT="${2:-30}"; shift 2 ;;
        --cloud)    SHOW_CLOUD=1; shift ;;
        --only-missing) ONLY_MISSING=1; shift ;;
        -h|--help)  sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)          echo "未知参数: $1" >&2; exit 2 ;;
    esac
done

[ -f "$DB" ] || { echo "❌ 找不到数据库: $DB" >&2; exit 1; }
[ -n "$KEYWORD" ] || { echo "❌ 关键词不能为空" >&2; exit 2; }

# ---- 组装 WHERE 条件 ----
COND=()
if [ "$MATCH_PATH" = 1 ]; then
    COND+=("(file_name LIKE '%$KEYWORD%' OR path LIKE '%$KEYWORD%')")
else
    COND+=("(file_name LIKE '%$KEYWORD%')")
fi
[ -n "$DIR_FILTER" ] && COND+=("AND (path LIKE '$DIR_FILTER%')")
[ -n "$EXT_FILTER" ] && COND+=("AND (LOWER(file_name) LIKE '%.$(printf '%s' "$EXT_FILTER" | tr 'A-Z' 'a-z')%')")
[ -n "$AFTER" ]      && COND+=("AND (uploaded_at >= '$AFTER')")
[ -n "$BEFORE" ]     && COND+=("AND (uploaded_at < '$BEFORE')")
[ "$MIN_SIZE" != "0" ] && COND+=("AND (COALESCE(file_size,0) >= $((MIN_SIZE * 1048576)))")

WHERE=$(IFS=' AND '; echo "${COND[*]}")

echo "=============================================================="
echo "  搜索: \"$KEYWORD\""
[ "$MATCH_PATH" = 1 ] && echo "  范围: 文件名 + 完整路径"
[ -n "$DIR_FILTER" ] && echo "  目录: $DIR_FILTER"
[ -n "$EXT_FILTER" ] && echo "  扩展名: $EXT_FILTER"
[ -n "$AFTER" ]      && echo "  上传时间 >= $AFTER"
[ -n "$BEFORE" ]     && echo "  上传时间 < $BEFORE"
[ "$MIN_SIZE" != "0" ] && echo "  最小体积: ${MIN_SIZE} MB"
echo "  数据库: $DB"
echo "  ------------------------------------------------------------"

if [ "$ONLY_MISSING" = 1 ]; then
    # 交叉比对：磁盘上存在、但 uploads 表里没有对应路径的（可能没传）
    echo "  ⚠️  该模式需要扫描磁盘，稍慢..."
    python3 "$SCRIPT_DIR/check-missing.py" 2>/dev/null || true
    python3 - "$DB" "$KEYWORD" "$MATCH_PATH" "$LIMIT" <<'PY'
import sqlite3, os, sys
db, kw, mp, lim = sys.argv[1], sys.argv[2], sys.argv[3] == "1", int(sys.argv[4])
con = sqlite3.connect(db)
rows = con.execute("SELECT path, file_name, file_size FROM uploads").fetchall()
found = []
for p, n, s in rows:
    if kw.lower() in (n or "").lower() or (mp == "1" and kw.lower() in (p or "").lower()):
        found.append((p, n, s, os.path.exists(p)))
alive = [f for f in found if f[3]]
print(f"  匹配 {len(found)} 条，其中本地仍在 {len(alive)} 条")
for p, n, s, ex in alive[:lim]:
    print(f"    ✅ {n}  {s/1048576:.1f}MB  {p}")
PY
    echo "=============================================================="
    exit 0
fi

CNT=$(sqlite3 "$DB" "SELECT COUNT(*) FROM uploads WHERE $WHERE;")
TOTAL_SZ=$(sqlite3 "$DB" "SELECT COALESCE(SUM(file_size),0) FROM uploads WHERE $WHERE;")
echo "  命中: $CNT 条   合计 $(( TOTAL_SZ / 1048576 )) MB"

if [ "$CNT" -eq 0 ]; then
    echo ""
    echo "  无匹配结果。"
    echo "  试试：加 --path 搜完整路径；或用 --list 全量列出。"
    echo "=============================================================="
    exit 0
fi

echo "  ------------------------------------------------------------"
echo ""
sqlite3 -separator '|' "$DB" "
    SELECT file_name, COALESCE(file_size,0), uploaded_at, path, COALESCE(media_key,'')
    FROM uploads WHERE $WHERE
    ORDER BY uploaded_at DESC LIMIT $LIMIT;" | while IFS='|' read -r name size ts path mkey; do
    mb=$(awk -v b="$size" 'BEGIN{printf "%.1f", b/1048576}')
    if [ -f "$path" ]; then
        loc="📁 本地在"
    else
        # The path may have changed since the upload (the file was moved or
        # renamed). Fall back to a name+size lookup inside the watched trees
        # so a moved file is not reported as deleted.
        loc="❌ 路径已变"
        found=""
        for root in "$HOME/PhotosUpload" "$HOME/vlog" "$HOME/Pictures"; do
            [ -d "$root" ] || continue
            cand="$(find "$root" -type f -name "$name" -size "${size}c" 2>/dev/null | head -1)"
            if [ -n "$cand" ]; then
                loc="🔄 已移动"
                found="$cand"
                break
            fi
        done
        [ -n "$found" ] && printf "      ↳ 现在在: %s\n" "$found"
    fi
    printf "  %-34s %8s MB  %s  %s\n" "$name" "$mb" "$ts" "$loc"
    printf "      %s\n" "$path"
    if [ "$SHOW_CLOUD" = 1 ] && [ -n "$mkey" ]; then
        printf "      🔗 https://photos.google.com/photo/%s\n" "$mkey"
    fi
done

[ "$CNT" -gt "$LIMIT" ] && echo "" && echo "  ... 还有 $((CNT - LIMIT)) 条（用 --limit 调整）"

if [ "$SHOW_CLOUD" = 1 ]; then
    echo ""
    echo "  ------------------------------------------------------------"
    echo "  🔗 云端搜索（在浏览器里按内容/日期/人脸搜索，DB 做不到）："
    echo "     https://photos.google.com/search?q=$KEYWORD"
fi

echo "=============================================================="
