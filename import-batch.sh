#!/bin/bash
# ============================================================
# import-batch.sh —— 把一个源目录按 auto_upload.md 完整走一遍
#
# 用法：
#   ./import-batch.sh <源目录>              # 切分后删除原件（文档默认，永久删除）
#   ./import-batch.sh <源目录> --keep-source # 切分后保留原件（多占一倍磁盘）
#
# 四个步骤（auto_upload.md 的顺序，缺一不可）：
#   1) 登记入库 collect-javcurl.py（必须在切分之前，否则采不到原文件名）
#   2) mp4split 切分 500MB（校验通过才处理原件；失败即停，原件保留）
#   3) 写片段台账 manifests/<批次名>.csv（文件名+大小+SHA-1）
#   4) 拍平移入监控目录 <TARGET_ROOT>/<批次名>/（重名即停，不覆盖）
#
# 可用环境变量：
#   TARGET_ROOT   目标监控目录，默认 $HOME/vlog
#   SPLIT_SIZE    每段大小，默认 500MB
# ============================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${1:-}"
KEEP_SOURCE=0
[ "${2:-}" = "--keep-source" ] && KEEP_SOURCE=1

TARGET_ROOT="${TARGET_ROOT:-$HOME/vlog}"
SPLIT_SIZE="${SPLIT_SIZE:-500MB}"

if [ -z "$SRC" ]; then
    echo "用法: $0 <源目录> [--keep-source]" >&2
    exit 2
fi
SRC="$(cd "$SRC" 2>/dev/null && pwd)" || { echo "❌ 源目录不存在: $1" >&2; exit 1; }
[ -d "$SRC" ] || { echo "❌ 不是目录: $SRC" >&2; exit 1; }

BATCH="$(basename "$SRC")"
DST="$TARGET_ROOT/$BATCH"
MANIFEST="$SCRIPT_DIR/manifests/$BATCH.csv"

echo "==================================================================="
echo "  批次: $BATCH"
echo "  源目录: $SRC"
echo "  目标  : $DST"
echo "  策略  : $([ "$KEEP_SOURCE" = 1 ] && echo '保留原件 (--keep-source)' || echo '切分校验通过后删除原件')"
echo "==================================================================="

# ---------- 前置：目标目录不能已有同名文件 ----------
if [ -d "$DST" ] && [ -n "$(ls -A "$DST" 2>/dev/null)" ]; then
    echo "❌ 目标批次目录已存在且非空: $DST"
    echo "   请人工确认后处理，脚本不会覆盖已有文件。"
    exit 3
fi

# ---------- Step 1: 登记入库（collect-javcurl.py） ----------
# 用 collect-javcurl.py 而不是上游的 collect.py：
#   javCurl_ai(meet-before) 的 menu 表多了 f_size / code_norm 两列，
#   去重也按 code_norm 走（见 javCurl_ai 的 MenuRepository / CodeNormalizer）。
#   凭据优先级：环境变量 > MEDIA_DB_CONFIG 指向的 db_config.json > collect.local.json
echo ""
echo "--- Step 1: 登记入库（collect-javcurl.py） ---"
COLLECT_OUT="$(PYTHONUTF8=1 python3 "$SCRIPT_DIR/collect-javcurl.py" "$SRC" </dev/null 2>&1)"
echo "$COLLECT_OUT" | tail -6
if echo "$COLLECT_OUT" | grep -q "路径不存在或不是文件夹"; then
    echo "❌ 登记脚本报路径不存在（编码/BOM 问题），已中止，后续步骤未执行"
    exit 4
fi
if echo "$COLLECT_OUT" | grep -q "✗ "; then
    echo ""
    echo "⚠⚠ 写库失败（跨机去重账本未登记，按文档 §4.3 不阻断后续切分/上传）"
    echo "   原始报错："
    echo "$COLLECT_OUT" | grep "✗ " | sed 's/^/     /'
    echo "   处理建议：口令轮换后用 MEDIA_DB_CONFIG 指向最新的 db_config.json"
    echo "              （默认指向 ../javCurl_ai/db_config.json）"
fi

# ---------- Step 2: 切分 ----------
echo ""
echo "--- Step 2: mp4split 切分 $SPLIT_SIZE ---"
SPLIT_ARGS=("$SRC" "$SPLIT_SIZE" --recursive)
[ "$KEEP_SOURCE" = 1 ] && SPLIT_ARGS+=(--keep-source)
SPLIT_OUT="$(PYTHONUTF8=1 python3 "$SCRIPT_DIR/mp4split/split_folder.py" "${SPLIT_ARGS[@]}" </dev/null 2>&1)"
echo "$SPLIT_OUT" | grep -E "^\[|完成：|校验失败|失败：|跳过|耗时" | tail -30
if echo "$SPLIT_OUT" | grep -qE "校验失败|失败："; then
    echo ""
    echo "❌ 切分出现校验失败/失败，按文档铁律 2 停止后续步骤；原件已保留，未做任何移动"
    echo "$SPLIT_OUT" | grep -E "校验失败|失败：" | head -10
    exit 5
fi

# ---------- Step 2 核对 ----------
echo ""
echo "--- Step 2 核对（片段数 / 未切分小文件 / 保留原件 / 临时目录）---"
# 用 batch-file-plan.py 统一口径：待上传清单 = 切出来的片段 + 未切分的小文件。
# mp4split 对小于目标大小的文件会跳过不改名，这类文件同样是交付物，必须一起走。
CHECK="$(PYTHONUTF8=1 python3 "$SCRIPT_DIR/batch-file-plan.py" counts "$SRC" </dev/null)"
SEG_N="$(echo "$CHECK" | sed -n 's/^SEG=//p')"
SMALL_N="$(echo "$CHECK" | sed -n 's/^SMALL=//p')"
KEPT_N="$(echo "$CHECK" | sed -n 's/^KEPT=//p')"
UPLOAD_N="$(echo "$CHECK" | sed -n 's/^UPLOAD=//p')"
SEG_BYTES="$(echo "$CHECK" | sed -n 's/^BYTES=//p')"
TMP_LEFT="$(echo "$CHECK" | sed -n 's/^TMP=//p')"
echo "  片段: $SEG_N | 未切分小文件: $SMALL_N | 保留原件: $KEPT_N | 待上传合计: $UPLOAD_N | 体积: $((SEG_BYTES / 1024 / 1024)) MB | 临时目录残留: $TMP_LEFT"
[ "$TMP_LEFT" = "1" ] && { echo "❌ 有 .mp4split_tmp 残留，中止"; exit 6; }

# ---------- Step 2.4 台账 ----------
echo ""
echo "--- Step 2.4: 写片段台账 ---"
# 台账 = 待上传清单的**唯一真相**：Step 3 按台账搬，Step 3 验收按台账点。
# 必须包含"未切分的小文件"——它们不在 `（N）` 命名系列里，但同样要传。
PYTHONUTF8=1 python3 "$SCRIPT_DIR/batch-file-plan.py" manifest "$SRC" "$MANIFEST" </dev/null

# ---------- Step 3: 拍平移入监控目录 ----------
echo ""
echo "--- Step 3: 拍平移入 $DST ---"
# 按**台账**搬，而不是重新扫目录——片段一旦搬走，源目录里的原件就长得像
# "未切分的小文件"，重新分类会把它也搬过去，导致同一份内容上传两遍。
MOVE_OUT="$(PYTHONUTF8=1 python3 - "$SRC" "$DST" "$MANIFEST" </dev/null <<'PYEOF'
import os, shutil, csv, sys
src, dst, man = sys.argv[1], sys.argv[2], sys.argv[3]
rows = list(csv.DictReader(open(man, encoding="utf-8-sig")))
plan = []
for r in rows:
    p = os.path.join(src, r["relpath"])
    if not os.path.exists(p):
        p = os.path.join(src, r["name"])
    plan.append(p)
missing = [p for p in plan if not os.path.exists(p)]
if missing:
    print("[STOP] 台账里的文件在源目录找不到: %d" % len(missing))
    for x in missing[:10]: print("  ", x)
    sys.exit(3)
clash = [p for p in plan if os.path.exists(os.path.join(dst, os.path.basename(p)))]
if clash:
    print("[STOP] 目标已存在同名文件，先人工确认: %d" % len(clash))
    for x in clash[:10]: print("  ", x)
    sys.exit(3)
os.makedirs(dst, exist_ok=True)
for p in plan:
    shutil.move(p, os.path.join(dst, os.path.basename(p)))
print("移入 %d 个文件 -> %s" % (len(plan), dst))
PYEOF
)" && MOVE_RC=0 || MOVE_RC=$?
echo "  $MOVE_OUT"
if [ "$MOVE_RC" != "0" ]; then
    echo "❌ 移动被中止（同名冲突/源文件缺失），文件仍在源目录，未丢失"
    exit 7
fi

# ---------- Step 3 验收 ----------
echo ""
echo "--- Step 3 验收：台账点数 ---"
PYTHONUTF8=1 python3 - "$MANIFEST" "$DST" </dev/null <<'PYEOF'
import os, csv, sys
man, dst = sys.argv[1], sys.argv[2]
rows = list(csv.DictReader(open(man, encoding='utf-8-sig')))
have = set(os.listdir(dst)) if os.path.isdir(dst) else set()
names = {r["name"] for r in rows}
missing = [r["name"] for r in rows if r["name"] not in have]
extra = [n for n in have if n not in names]
print("  台账 %d | 现存 %d | 缺失 %d | 多余 %d" % (len(rows), len(have), len(missing), len(extra)))
for m in missing[:10]: print("     缺失:", m)
PYEOF

echo ""
echo "✅ 批次 ${BATCH} 完成：${UPLOAD_N} 个文件（片段 ${SEG_N} + 小文件 ${SMALL_N}）已移入 ${DST}，等待 watcher 自动上传"
