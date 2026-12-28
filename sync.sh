#!/bin/bash
# ============================================================
# sync.sh —— 手动同步目录到 Google 相册（原画质 / 不计配额）
#
# 【目录来源】默认读取同目录下的 watch_dirs.txt（每行一个路径，
#   支持 $HOME / ${VAR} / ~ 展开，# 开头为注释），可列多个目录。
#   也可用命令行参数临时覆盖。
#
# 用法：
#   ./sync.sh                    手动同步 watch_dirs.txt 里列出的全部目录
#   ./sync.sh /path/a /path/b    忽略 watch_dirs.txt，只同步这些目录
#   ./sync.sh --prune            同步后删除「上传成功」的本地文件
#                                （本地已记录传过的文件也会被删掉，慎用）
#   ./sync.sh --saver            改用「压缩画质」上传（会占配额，一般别用）
#   ./sync.sh --threads 3        指定并发（默认 3，建议 1-2 防限速）
#   ./sync.sh --batch 200        每批多少个文件（默认 200）
#   ./sync.sh --resync           忽略本地「已上传」记录，全部重传
#   ./sync.sh --list             只列出解析后的目录与文件数，不上传
#   ./sync.sh --unsupported      列出「不会被上传」的文件（可据此移走）
#   ./sync.sh --unsupported-out f.txt   把不上传的文件路径存到文件
#   ./sync.sh --move-to DIR      把不上传的文件移动到 DIR
#   ./sync.sh --help
#
# 说明：
#   - 开始前会「暂停后台自动同步」（停 watch 进程 + 临时卸载 launchd 自启），
#     结束后自动恢复，避免手动同步和后台同步抢同一个文件。
#   - 实时日志：每个文件上传成功/失败立刻打印，并显示进度 / 剩余 / 速度 / ETA。
#   - 走代理（墙内必需），可用 GU_PROXY=... 覆盖
#   - 自动跳过本地已记录「上传成功」的文件（--resync 可强制全传）
#   - 只上传受支持的格式，且跳过 <10KB 的碎文件
#   - 失败的文件不会被 --prune 删除
# ============================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# 代理口径：GU_PROXY 环境变量 > proxy.conf ACTIVE > proxy.conf DEFAULT > 7897
# shellcheck source=proxy-lib.sh
if [ -f "$SCRIPT_DIR/proxy-lib.sh" ]; then
    . "$SCRIPT_DIR/proxy-lib.sh"
    GU_PROXY="$(proxy_effective "$SCRIPT_DIR")"
else
    GU_PROXY="${GU_PROXY:-http://127.0.0.1:7897}"
fi
LIST_FILE="$SCRIPT_DIR/watch_dirs.txt"
DB_FILE="$SCRIPT_DIR/gphotos.db"
FAIL_LOG="$SCRIPT_DIR/sync_failures.txt"

# ---- 代理（墙内直连必失败，实测需代理）----
export HTTPS_PROXY="$GU_PROXY"
export HTTP_PROXY="$GU_PROXY"
export https_proxy="$GU_PROXY"
export http_proxy="$GU_PROXY"
export NO_PROXY="localhost,127.0.0.1,::1,*.local"
export no_proxy="$NO_PROXY"

# Prefer the locally built, identity-customised binary when present.
if [ -x "$SCRIPT_DIR/gotohp-cli-custom" ]; then
    BIN="$SCRIPT_DIR/gotohp-cli-custom"
else
    BIN="$SCRIPT_DIR/gotohp-cli-macos-universal"
fi

PRUNE=0
SAVER=0
LIST_ONLY=0
SHOW_UNSUP=0
UNSUP_OUT=""
MOVE_TO=""
THREADS="3"
BATCH="200"
RESYNC=0
VERIFY_HASH=0
NO_PAUSE=0
CLI_DIRS=()

usage() {
    awk 'NR>1 { if (/^#/) { sub(/^# ?/, ""); print; next } exit }' "${BASH_SOURCE[0]}"
    exit 0
}

# ---- 解析参数 ----
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)  usage ;;
        --prune)    PRUNE=1; shift ;;
        --saver)    SAVER=1; shift ;;
        --resync|--force) RESYNC=1; shift ;;
        --verify-hash) VERIFY_HASH=1; shift ;;
        --no-pause) NO_PAUSE=1; shift ;;
        --list)     LIST_ONLY=1; shift ;;
        --unsupported) SHOW_UNSUP=1; shift ;;
        --unsupported-out) UNSUP_OUT="${2:-}"; SHOW_UNSUP=1; shift 2 ;;
        --move-to)  MOVE_TO="${2:-}"; SHOW_UNSUP=1; shift 2 ;;
        --threads)  THREADS="${2:-}"; shift 2 ;;
        --batch)    BATCH="${2:-}"; shift 2 ;;
        -*)         echo "未知参数: $1（用 --help 查看）" >&2; exit 2 ;;
        *)          CLI_DIRS+=("$1"); shift ;;
    esac
done

# ---- 路径展开：~ 和 $HOME / ${VAR} ----
expand_path() {
    python3 -c 'import os,sys; print(os.path.expanduser(os.path.expandvars(sys.argv[1])))' "$1"
}

DIRS=()

if [ ${#CLI_DIRS[@]} -gt 0 ]; then
    # 命令行显式指定，优先
    for d in "${CLI_DIRS[@]}"; do
        DIRS+=("$(expand_path "$d")")
    done
else
    # 从 watch_dirs.txt 读取
    if [ ! -f "$LIST_FILE" ]; then
        echo "❌ 找不到目录清单: $LIST_FILE"
        echo "   请创建它，每行写一个要同步的目录，例如："
        echo "     \$HOME/PhotosUpload"
        exit 1
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        # 去首尾空白
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        # 跳过空行和注释
        [ -z "$line" ] && continue
        case "$line" in \#*) continue ;; esac
        DIRS+=("$(expand_path "$line")")
    done < "$LIST_FILE"
fi

# ---- 去重 + 校验存在性 ----
UNIQUE=()
for d in "${DIRS[@]+"${DIRS[@]}"}"; do
    [ -z "$d" ] && continue
    dup=0
    for u in "${UNIQUE[@]+"${UNIQUE[@]}"}"; do
        [ "$u" = "$d" ] && dup=1 && break
    done
    [ "$dup" = 1 ] && continue
    if [ -d "$d" ]; then
        UNIQUE+=("$d")
    else
        echo "⚠️  跳过（不存在）: $d"
    fi
done

if [ ${#UNIQUE[@]} -eq 0 ]; then
    echo "❌ 没有可同步的有效目录。"
    echo "   检查 $LIST_FILE（当前列出的目录都不存在？）"
    exit 1
fi

# ---- 前置检查 ----
if [ ! -x "$BIN" ]; then
    echo "❌ 找不到可执行文件: $BIN"
    echo "   请先运行: ./google-unlimited.sh setup"
    exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
    echo "❌ 需要 python3（macOS 自带）。"
    exit 1
fi

# ---- 统计待传文件（跨所有目录）----
count_files() {
    local n=0
    local d f
    for d in "$@"; do
        while IFS= read -r f; do
            n=$((n+1))
        done < <(find "$d" -type f \
            \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.heic' \
            -o -iname '*.heif' -o -iname '*.webp' -o -iname '*.gif' -o -iname '*.bmp' \
            -o -iname '*.tiff' -o -iname '*.tif' -o -iname '*.avif' -o -iname '*.jfif' \
            -o -iname '*.dng' -o -iname '*.raw' -o -iname '*.cr2' -o -iname '*.cr3' \
            -o -iname '*.nef' -o -iname '*.arw' -o -iname '*.orf' -o -iname '*.rw2' \
            -o -iname '*.pef' -o -iname '*.srw' -o -iname '*.raf' \
            -o -iname '*.mp4' -o -iname '*.mov' -o -iname '*.mkv' -o -iname '*.avi' \
            -o -iname '*.m4v' -o -iname '*.3gp' -o -iname '*.3g2' -o -iname '*.wmv' \
            -o -iname '*.webm' -o -iname '*.mpg' -o -iname '*.mpeg' -o -iname '*.mts' \
            -o -iname '*.m2ts' -o -iname '*.ts' -o -iname '*.flv' -o -iname '*.vob' \) \
            -size +10k 2>/dev/null)
    done
    echo "$n"
}

TOTAL=0

# ---- 不支持的文件清单 ----
# （改用 python 扫描：旧的 shell 版每文件 fork 几次，1 万个文件要跑一分多钟）
# 输出：UNSUP_TMP 里是 reason<TAB>path（在主流程里创建）

# ===========================================================================
# 暂停 / 恢复后台自动同步
# ===========================================================================
PAUSED_AUTOSTART=0
PLIST_FILE="$HOME/Library/LaunchAgents/com.googleunlimited.watcher.plist"
SYSTEMD_UNIT="google-unlimited.service"
SYSTEMD_WAS_ENABLED=0

restore_background() {
    [ "$PAUSED_AUTOSTART" = 1 ] || return 0
    if [ "$(uname -s)" = "Darwin" ]; then
        if [ -f "$PLIST_FILE" ]; then
            launchctl load -w "$PLIST_FILE" 2>/dev/null || \
            launchctl bootstrap "gui/$(id -u)/com.googleunlimited.watcher" 2>/dev/null || true
            echo ""
            echo "✅ 已恢复后台自动同步（launchd 自启已重新加载）"
        fi
    else
        if [ "$SYSTEMD_WAS_ENABLED" = 1 ]; then
            systemctl --user enable "$SYSTEMD_UNIT" 2>/dev/null || true
            echo "✅ 已恢复后台自动同步（systemd 自启已恢复）"
        fi
    fi
    PAUSED_AUTOSTART=0
}
trap 'restore_background' EXIT
trap 'restore_background; exit 130' INT TERM

pause_background() {
    echo "--------------------------------------------------------------"
    echo "  ⏸  暂停后台自动同步（避免和手动同步抢同一批文件）"

    # 1) 先卸载 launchd 自启：它的 KeepAlive 会在 watch 进程退出后立刻重启
    if [ "$(uname -s)" = "Darwin" ]; then
        if launchctl list 2>/dev/null | grep -q "com.googleunlimited.watcher"; then
            launchctl unload "$PLIST_FILE" 2>/dev/null || \
            launchctl bootout "gui/$(id -u)/com.googleunlimited.watcher" 2>/dev/null || true
            if ! launchctl list 2>/dev/null | grep -q "com.googleunlimited.watcher"; then
                PAUSED_AUTOSTART=1
                echo "     · 已临时卸载 launchd 自启项（同步完自动恢复）"
            fi
        else
            echo "     · launchd 自启项未启用，无需处理"
        fi
    else
        if command -v systemctl >/dev/null 2>&1; then
            systemctl --user is-enabled --quiet "$SYSTEMD_UNIT" 2>/dev/null && SYSTEMD_WAS_ENABLED=1
            systemctl --user stop "$SYSTEMD_UNIT" 2>/dev/null || true
            PAUSED_AUTOSTART=1
            echo "     · 已停止 systemd 用户服务"
        fi
    fi

    # 2) 停掉正在跑的 watch 进程 / 文件监听器
    if [ -x "$SCRIPT_DIR/google-unlimited.sh" ]; then
        "$SCRIPT_DIR/google-unlimited.sh" stop 2>&1 \
            | sed -E $'s/\033\\[[0-9;]*m//g; s/^/     /'
    fi

    # 3) 停掉其它遗留的上传进程（比如上一次没关干净的 ./sync.sh）
    local strays
    strays=$(pgrep -f "gotohp-cli.*upload" 2>/dev/null || true)
    if [ -n "$strays" ]; then
        local sp
        for sp in $strays; do
            [ "$sp" = "$$" ] && continue
            kill -TERM "$sp" 2>/dev/null || true
        done
        sleep 1
        echo "     · 已终止遗留的上传进程: $(echo "$strays" | tr '\n' ' ')"
    fi
    echo "--------------------------------------------------------------"
    echo ""
}

# ===========================================================================
# 主流程
# ===========================================================================
UNSUP_TMP="$(mktemp)"
trap 'rm -f "$UNSUP_TMP"; restore_background' EXIT

UNSUP_COUNTS="$(python3 "$SCRIPT_DIR/manual_sync.py" --mode unsupported --dirs "${UNIQUE[@]}" --out "$UNSUP_TMP" 2>/dev/null)"
U_EXT=$(printf '%s\n' "$UNSUP_COUNTS" | sed -n 's/^unsupported-ext=//p'); U_EXT=${U_EXT:-0}
U_SMALL=$(printf '%s\n' "$UNSUP_COUNTS" | sed -n 's/^too-small=//p'); U_SMALL=${U_SMALL:-0}
U_REJ=$(printf '%s\n' "$UNSUP_COUNTS" | sed -n 's/^likely-rejected=//p'); U_REJ=${U_REJ:-0}
U_ALL=$((U_EXT + U_SMALL + U_REJ))

echo "=============================================================="
if [ ${#CLI_DIRS[@]} -gt 0 ]; then
    echo "  目录来源: 命令行参数"
else
    echo "  目录来源: $LIST_FILE"
fi
for d in "${UNIQUE[@]}"; do
    c=$(count_files "$d")
    TOTAL=$((TOTAL+c))
    printf "   - %-46s %5d 个\n" "$d" "$c"
done
echo "  ------------------------------------------------------------"
echo "  合计    : $TOTAL 个受支持文件（>10KB）"
if [ "$U_ALL" -gt 0 ]; then
    echo "  不会传  : $U_ALL 个  (不支持格式 $U_EXT / 过小 $U_SMALL / 易被拒 $U_REJ)"
fi
echo "  代理    : $GU_PROXY"
echo "  模式    : $([ "$PRUNE" = 1 ] && echo '上传后删除本地 ⚠️' || echo '保留本地')"
echo "  画质    : $([ "$SAVER" = 1 ] && echo '压缩画质(占配额)' || echo '原画质 · 不计配额')"
if [ "${BIN##*/}" = "gotohp-cli-custom" ]; then
    _id="$("$BIN" identity 2>/dev/null | sed -n 's/^  model          : //p' | head -1)"
    _an="$("$BIN" identity 2>/dev/null | sed -n 's/^  android        : //p' | head -1)"
    _tls="$("$BIN" identity 2>/dev/null | sed -n 's/^  tls fingerprint: //p' | head -1)"
    echo "  设备身份: ${_id:-?} / ${_an:-?} / TLS ${_tls:-?}  (定制版)"
else
    echo "  设备身份: 上游默认  (未使用定制版)"
fi
echo "=============================================================="

if [ "$LIST_ONLY" = 1 ]; then
    echo "（--list 模式：仅列目录，未上传）"
    if [ "$U_ALL" -gt 0 ]; then
        echo "    查看不上传的 $U_ALL 个文件 -> ./sync.sh --unsupported"
    fi
    exit 0
fi

# ---- 输出不支持的清单 ----
if [ "$SHOW_UNSUP" = 1 ]; then
    echo
    dump_group() {
        local reason="$1" title="$2" n
        n=$(grep -c "^$reason" "$UNSUP_TMP" 2>/dev/null || true)
        n=${n:-0}
        [ "$n" -eq 0 ] && return 0
        echo "【${title}】 共 ${n} 个"
        grep "^$reason" "$UNSUP_TMP" | cut -f2- | sed 's/^/    /'
        echo
    }
    dump_group unsupported-ext "格式不支持（音频、文档、压缩包等）"
    dump_group too-small       "文件过小（<10KB）"
    dump_group likely-rejected "白名单内但 Google 实测会拒绝"

    if [ -n "$UNSUP_OUT" ]; then
        cut -f2- "$UNSUP_TMP" > "$UNSUP_OUT"
        echo "📄 路径已写入: $UNSUP_OUT  （共 $U_ALL 行）"
        echo "   批量移走示例："
        echo "   while read -r p; do mv \"\$p\" /目标目录/; done < \"$UNSUP_OUT\""
        echo
    fi

    if [ -n "$MOVE_TO" ]; then
        if [ ! -d "$MOVE_TO" ]; then
            echo "❌ 目标目录不存在: $MOVE_TO"
            echo "   先建：mkdir -p \"$MOVE_TO\""
        else
            moved=0; failed=0
            while IFS=$'\t' read -r _reason p; do
                [ -z "$p" ] && continue
                dst="$MOVE_TO/$(basename "$p")"
                base="$MOVE_TO/$(basename "${p%.*}")"
                ext="${p##*.}"
                i=1
                while [ -e "$dst" ]; do
                    dst="${base}_$i.$ext"; i=$((i+1))
                done
                if mv "$p" "$dst" 2>/dev/null; then
                    moved=$((moved+1))
                else
                    failed=$((failed+1)); echo "   ❌ 移动失败: $p"
                fi
            done < "$UNSUP_TMP"
            echo "✅ 已移动 $moved 个文件到: $MOVE_TO"
            [ "$failed" -gt 0 ] && echo "⚠️  $failed 个移动失败"
        fi
        echo
    fi

    [ "$UNSUP_OUT" = "" ] && [ "$MOVE_TO" = "" ] && \
        echo "提示：用 --unsupported-out 文件.txt 存路径，或 --move-to 目录 直接移走。"
    exit 0
fi

if [ "$TOTAL" -eq 0 ]; then
    echo "没有可上传的文件。放文件进上述目录再来。"
    exit 0
fi

# ---- 真正要传了，才暂停后台自动同步（--list / --unsupported 是只读的）----
if [ "$NO_PAUSE" != 1 ]; then
    pause_background
fi

# 代理连通性快速自检
if ! curl -s --max-time 6 -x "$GU_PROXY" -o /dev/null \
        "https://photoslibrary.googleapis.com/v1/" 2>/dev/null; then
    echo "⚠️  代理 $GU_PROXY 似乎不通。"
    echo "   Clash Verge 开着吗？端口对吗？可用 GU_PROXY=http://127.0.0.1:7897 覆盖。"
    echo "   继续尝试上传（可能失败）... 5s"
    sleep 5
fi

# ---- 交给同步引擎：分批上传 + 实时日志 + 进度 ----
PY_ARGS=(
    --bin "$BIN"
    --db "$DB_FILE"
    --dirs "${UNIQUE[@]}"
    --threads "$THREADS"
    --batch "$BATCH"
    --fail-log "$FAIL_LOG"
)
[ "$PRUNE" = 1 ] && PY_ARGS+=(--prune)
[ "$SAVER" = 1 ] && PY_ARGS+=(--saver)
[ "$RESYNC" = 1 ] && PY_ARGS+=(--resync)
[ "$VERIFY_HASH" = 1 ] && PY_ARGS+=(--verify-hash)

python3 "$SCRIPT_DIR/manual_sync.py" "${PY_ARGS[@]}"
RC=$?

echo
if [ "$RC" -eq 0 ]; then
    echo "提示：查看累计统计 -> ./gu.sh status"
else
    echo "提示：有失败项，可直接重跑 ./sync.sh 只补传未完成的文件。"
    echo "      查看累计统计 -> ./gu.sh status"
fi
exit $RC
