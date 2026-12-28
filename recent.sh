#!/bin/bash
# ============================================================
# recent.sh —— 查询「本次/最近传了什么」
#
# 数据源：gphotos.db 的 uploads 表（只记录真正上传成功的文件，
#         带 mediaKey，所以不会把"跳过"的文件算进去）。
#
# 用法：
#   ./recent.sh              最近 60 分钟
#   ./recent.sh 30           最近 30 分钟
#   ./recent.sh 0            ★「本次」= 最近一次有上传活动的那一段（见下）
#   ./recent.sh 1440         最近 24 小时
#   ./recent.sh 0 --list     逐个列出文件名
#   ./recent.sh 0 --live     每 10 秒刷新一次（盯着上传跑）
#
# 说明：
#   - 数据源：gphotos.db 的 uploads 表（只记录真正上传成功的文件，
#     带 mediaKey，所以不会把"跳过"的文件算进去）。
#   - 只有 watcher（google-unlimited.sh）会写数据库。
#     如果你用 ./sync.sh 手动传的，DB 里不会记，本工具也就看不到。
#     那种情况请看 ./check-missing.sh --stats 核对「是否还有没传的」。
# ============================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DB="${DB:-$SCRIPT_DIR/gphotos.db}"

MINUTES="${1:-60}"
LIST_MODE=0
LIVE=0
for a in "$@"; do
    case "$a" in
        --list) LIST_MODE=1 ;;
        --live) LIVE=1 ;;
    esac
done

[[ "$MINUTES" =~ ^[0-9]+$ ]] || { echo "用法: ./recent.sh [分钟数] [--list] [--live]" >&2; exit 2; }

[ -f "$DB" ] || { echo "❌ 找不到数据库: $DB" >&2; exit 1; }

show() {
    local since window_desc
    if [ "$MINUTES" = "0" ]; then
        # 「本次」= 从最近一次有上传记录的时刻起，往前 1 分钟算起
        #（覆盖最后一分钟内的连续上传活动），到此刻为止。
        local last_epoch
        # uploaded_at is stored with datetime('now','localtime'), i.e. local wall
        # clock. The 'utc' modifier tells SQLite to read that wall clock as
        # local time, so the resulting epoch matches the system epoch.
        last_epoch=$(sqlite3 "$DB" "SELECT COALESCE(MAX(strftime('%s', uploaded_at, 'utc')), 0) FROM uploads;")
        if [ "$last_epoch" -eq 0 ]; then
            echo "数据库里还没有任何上传记录。"
            return
        fi
        since="$(date -r "$(( last_epoch - 60 ))" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -d "@$(( last_epoch - 60 ))" '+%Y-%m-%d %H:%M:%S')"
        window_desc="最近一次上传活动起（含前后 1 分钟缓冲）"
    else
        since="$(date -v-"${MINUTES}"M '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -d "${MINUTES} minutes ago" '+%Y-%m-%d %H:%M:%S')"
        window_desc="最近 ${MINUTES} 分钟"
    fi

    echo ""
    echo "=============================================================="
    echo "  最近上传查询"
    echo "  窗口: $since  →  现在"
    echo "  口径: $window_desc"
    echo "  数据库: $DB"
    echo "  ------------------------------------------------------------"

    local cnt size
    cnt=$(sqlite3 "$DB" "SELECT COUNT(*) FROM uploads WHERE uploaded_at >= '$since';")
    size=$(sqlite3 "$DB" "SELECT COALESCE(SUM(file_size),0) FROM uploads WHERE uploaded_at >= '$since';")
    echo "  本次已上传: $cnt 个文件   合计 $(( size / 1048576 )) MB"

    # 按目录分组
    sqlite3 -separator '|' "$DB" "
        SELECT CASE
                 WHEN instr(path,'/macbook-picture/')>0 THEN '/PhotosUpload/macbook-picture'
                 WHEN instr(path,'/inna/')>0            THEN '/PhotosUpload/inna'
                 WHEN instr(path,'/图片/')>0             THEN '/PhotosUpload/图片'
                 WHEN instr(path,'/屏幕截图/')>0         THEN '/PhotosUpload/屏幕截图'
                 WHEN instr(path,'/PhotosUpload/')>0     THEN '/PhotosUpload/其他'
                 WHEN instr(path,'/vlog/')>0             THEN '/vlog'
                 ELSE '/其他'
               END AS dir,
               COUNT(*), COALESCE(SUM(file_size),0)
        FROM uploads WHERE uploaded_at >= '$since'
        GROUP BY dir ORDER BY 2 DESC;" | while IFS='|' read -r dir n sz; do
            [ -z "$dir" ] && continue
            printf "    %-38s %4d 个  %6d MB\n" "$dir" "$n" "$(( sz / 1048576 ))"
        done

    echo "  ------------------------------------------------------------"

    if [ "$LIST_MODE" = 1 ]; then
        echo "  文件列表（新→旧）:"
        sqlite3 -separator ' | ' "$DB" "
            SELECT uploaded_at, file_name, ROUND(file_size/1048576.0,1)
            FROM uploads WHERE uploaded_at >= '$since'
            ORDER BY uploaded_at DESC;" | sed 's/^/    /'
    fi

    # 实时状态：正在上传的进程 + 待重试
    local running
    running=$(ps aux | grep -E "gotohp-cli-custom upload" | grep -v grep | wc -l | tr -d ' ')
    local pending
    pending=$(sqlite3 "$DB" "SELECT COUNT(*) FROM retry_queue WHERE attempts < 3;")

    local lastup
    lastup=$(sqlite3 "$DB" "SELECT COALESCE(MAX(uploaded_at),'-') FROM uploads;")

    echo "  ------------------------------------------------------------"
    echo "  当前上传进程 : $running 个"
    echo "  待重试队列   : $pending 个"
    echo "  最后一次上传 : $lastup"
    echo "=============================================================="
}

if [ "$LIVE" = 1 ]; then
    while true; do
        clear
        show
        sleep 10
    done
else
    show
fi
