#!/bin/bash
# ============================================================
# proxy-pick.sh —— 测速并切换上传代理（一条命令搞定）
#
# 用法：
#   ./proxy-pick.sh              # 测速 → 把赢家写入 proxy.conf → 立即生效
#   ./proxy-pick.sh --dry-run    # 只测速，不改配置
#   ./proxy-pick.sh --port 7897  # 不测速，直接指定端口
#   ./proxy-pick.sh --auto       # 健康自愈：首选代理不通才换，不通就换
#   ./proxy-pick.sh --reset      # 清除生效值，回到启动默认（7897）
#
# 生效方式：
#   google-unlimited.sh 每次调用 gotohp 前都会重读 proxy.conf，
#   所以写完立即对【下一个上传】生效，不需要重启 watcher
#   （重启要重跑 Phase 1 全量扫描，约 10 分钟）。
#
# 测速期间请不要有上传在跑，否则两个代理会互抢上行带宽，数字失真。
# ============================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=proxy-lib.sh
[ -f "$SCRIPT_DIR/proxy-lib.sh" ] && . "$SCRIPT_DIR/proxy-lib.sh"

CONF="$SCRIPT_DIR/proxy.conf"
DRY=0
FORCE_PORT=""
BENCH_ARGS=()

RESET=0
AUTO=0
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY=1; shift ;;
        --reset)   RESET=1; shift ;;
        --auto)    AUTO=1; shift ;;
        --port)    FORCE_PORT="$2"; shift 2 ;;
        --samples) BENCH_ARGS+=(--samples "$2"); shift 2 ;;
        --size)    BENCH_ARGS+=(--size "$2"); shift 2 ;;
        --endpoint) BENCH_ARGS+=(--endpoint "$2"); shift 2 ;;
        -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)         BENCH_ARGS+=("$1"); shift ;;
    esac
done

# ---------- --auto：健康自愈 ----------
# 首选代理还通 Google 就什么都不做（保持当前配置）；
# 不通就在候选里找一个能通的顶上。适合放进定时任务里跑。
if [ "$AUTO" = "1" ]; then
    cur="$(proxy_effective "$SCRIPT_DIR")"
    if proxy_reachable "$cur"; then
        echo "✅ 当前代理可用，保持：$cur"
        exit 0
    fi
    echo "⚠️  当前代理连不上 Google：$cur"
    cand="$(proxy_conf_get "$CONF" CANDIDATES)"
    for p in $cand; do
        if proxy_reachable "http://127.0.0.1:$p"; then
            echo "   切到可用代理：http://127.0.0.1:$p"
            FORCE_PORT="$p"
            break
        fi
    done
    if [ -z "$FORCE_PORT" ]; then
        echo "❌ 所有候选都连不上 Google，保持原配置（上传会按正常方式失败/重试）"
        exit 2
    fi
fi

# ---------- --reset：清除生效值，回到启动默认 ----------
if [ "$RESET" = "1" ]; then
    if [ -f "$CONF" ]; then
        tmp="$(mktemp "${TMPDIR%/}/proxy_conf.XXXXXX")"
        sed 's/^[[:space:]]*ACTIVE_GU_PROXY[[:space:]]*=.*/ACTIVE_GU_PROXY=/' "$CONF" > "$tmp"
        mv "$tmp" "$CONF"
    fi
    echo "已清除生效值，回到启动默认：$(proxy_effective "$SCRIPT_DIR")"
    exit 0
fi

# ---------- 端口可达性 ----------
port_ok() {
    local p="$1"
    if command -v nc >/dev/null 2>&1; then
        nc -z -G 2 127.0.0.1 "$p" >/dev/null 2>&1 && return 0
    fi
    # 没有 nc 就用 curl 兜底（GET google.com）
    curl -sS -x "http://127.0.0.1:$p" -m 8 -o /dev/null https://www.google.com >/dev/null 2>&1
}

# ---------- 选端口 ----------
WINNER=""
if [ -n "$FORCE_PORT" ]; then
    WINNER="$FORCE_PORT"
    echo "按指定端口选取：$WINNER"
else
    BENCH_OUT="$("$SCRIPT_DIR/proxy-bench.sh" "${BENCH_ARGS[@]+"${BENCH_ARGS[@]}"}" 2>&1)"
    echo "$BENCH_OUT"
    WINNER="$(printf '%s\n' "$BENCH_OUT" | sed -n 's/^[[:space:]]*WINNER_PORT=//p' | tail -1 | tr -d '[:space:]')"
    if [ -z "$WINNER" ]; then
        echo "❌ 测速没有产出赢家，保持当前配置：$(proxy_effective "$SCRIPT_DIR")"
        exit 1
    fi
fi

if ! port_ok "$WINNER"; then
    def_port="$(proxy_effective "$SCRIPT_DIR" | sed 's/.*://')"
    echo "❌ 端口 $WINNER 不可达，回退到当前生效端口 $def_port"
    WINNER="$def_port"
fi

# 所有候选都测不通时，不写配置（避免把批次切到一条死链路上）
WINNER_MBPS="$(printf '%s\n' "$BENCH_OUT" 2>/dev/null | sed -n 's/^[[:space:]]*WINNER_MBPS=//p' | tail -1 | tr -d '[:space:]')"
if [ -z "$FORCE_PORT" ] && [ "${WINNER_MBPS:-0}" = "0" ]; then
    echo "❌ 所有候选代理对上传目标都不通，保持当前配置：$(proxy_effective "$SCRIPT_DIR")"
    exit 2
fi

CUR="$(proxy_effective "$SCRIPT_DIR")"
NEW="http://127.0.0.1:$WINNER"

echo ""
echo "=============================================================="
echo "  当前生效 : $CUR"
echo "  测速赢家 : $NEW"
echo "=============================================================="

if [ "$DRY" = "1" ]; then
    echo "  （--dry-run：未改配置）"
    exit 0
fi

# ---------- 写入配置 ----------
if [ -f "$CONF" ]; then
    tmp="$(mktemp "${TMPDIR%/}/proxy_conf.XXXXXX")"
    if grep -q '^[[:space:]]*ACTIVE_GU_PROXY[[:space:]]*=' "$CONF"; then
        sed "s|^[[:space:]]*ACTIVE_GU_PROXY[[:space:]]*=.*|ACTIVE_GU_PROXY=$NEW|" "$CONF" > "$tmp"
    else
        cp "$CONF" "$tmp"
        printf '\nACTIVE_GU_PROXY=%s\n' "$NEW" >> "$tmp"
    fi
    mv "$tmp" "$CONF"
else
    printf 'DEFAULT_GU_PROXY=http://127.0.0.1:7897\nACTIVE_GU_PROXY=%s\nFALLBACK_GU_PROXY=\nCANDIDATES=7897\n' "$NEW" > "$CONF"
fi

echo "  ✅ 已写入 $CONF"
echo "     ACTIVE_GU_PROXY=$NEW"
echo "  → 下一个上传即刻使用新代理，无需重启 watcher。"
echo "  → 启动默认值仍是 $(proxy_conf_get "$CONF" DEFAULT_GU_PROXY)"
echo "=============================================================="
