#!/bin/bash
# ============================================================
# proxy-bench.sh —— 实测候选代理的上传吞吐
#
# 用法：
#   ./proxy-bench.sh                     # 测 proxy.conf 里 CANDIDATES 的候选
#   ./proxy-bench.sh 7897               # 指定端口（覆盖 CANDIDATES）
#   ./proxy-bench.sh --samples 5         # 每个端口跑 5 轮（默认 3）
#   ./proxy-bench.sh --size 48           # 每轮推送 48MB（默认 32）
#
# 两个端点，各测各的：
#   A. Google Photos 上传端点 —— 【主指标】
#      走的就是 gotohp 上传时的同一条链路（本地 → 代理 → Google）。
#      未授权会返回 404，body 推不完，所以看的是「推了多少字节 / 多快」；
#      实测该值与真实 gotohp 上传速率一致（7897 合成测 ~3.7MB/s，
#      真实上传日志 3.1~5.1MB/s）。
#   B. speed.cloudflare.com/__up —— 【参考指标】
#      通用 CDN，能完整推完，但它是另一条路径，不代表传到 Google 的速度。
#
# 排名只看 A。B 差距大而 A 差距小时，以 A 为准（目标是 Google）。
#
# 输出结尾会打印：
#   WINNER_PORT=<端口>
#   WINNER_MBPS=<主指标中位速度>
#
# 注意：测速期间不要有上传在跑，否则两个代理互抢上行带宽，数字失真。
# ============================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=proxy-lib.sh
[ -f "$SCRIPT_DIR/proxy-lib.sh" ] && . "$SCRIPT_DIR/proxy-lib.sh"

SAMPLES=3
SIZE_MB=32
PORTS=()

EP_GOOGLE="https://photos.googleapis.com/upload/photos?uploadType=media"
EP_CLOUDFLARE="https://speed.cloudflare.com/__up"

while [ $# -gt 0 ]; do
    case "$1" in
        --samples) SAMPLES="$2"; shift 2 ;;
        --size)    SIZE_MB="$2"; shift 2 ;;
        -h|--help) sed -n '2,28p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)         PORTS+=("$1"); shift ;;
    esac
done

if [ ${#PORTS[@]} -eq 0 ]; then
    cand="$(proxy_conf_get "$SCRIPT_DIR/proxy.conf" CANDIDATES)"
    for p in $cand; do PORTS+=("$p"); done
fi
[ ${#PORTS[@]} -eq 0 ] && PORTS=(7897)

PAYLOAD="$(mktemp "${TMPDIR%/}/proxy_bench.XXXXXX")"
trap 'rm -f "$PAYLOAD"' EXIT
dd if=/dev/urandom of="$PAYLOAD" bs=1048576 count="$SIZE_MB" >/dev/null 2>&1
PAYLOAD_BYTES=$(( SIZE_MB * 1048576 ))

# 一轮：返回 "完整|推送字节|速度B/s|耗时s|http码"
one_sample() {
    local port="$1" ep="$2" out
    out="$(curl -sS -x "http://127.0.0.1:$port" -m 180 --http1.1 -H 'Expect:' \
            --data-binary "@$PAYLOAD" -o /dev/null \
            -w '%{http_code}|%{size_upload}|%{speed_upload}|%{time_total}' "$ep" 2>/dev/null)"
    local code sent speed total
    code="${out%%|*}"; out="${out#*|}"
    sent="${out%%|*}"; out="${out#*|}"
    speed="${out%%|*}"; total="${out#*|}"
    [ -z "$sent" ] && sent=0
    [ -z "$speed" ] && speed=0
    local full=0
    [ "$sent" -ge "$PAYLOAD_BYTES" ] && full=1
    printf '%s|%s|%s|%s|%s' "$full" "$sent" "$speed" "$total" "$code"
}

mbps() { awk -v b="$1" 'BEGIN { printf "%.2f", b/1048576 }'; }

median() {
    printf '%s\n' "$@" | sort -n | awk '{a[NR]=$1} END {
        if (NR==0) {print 0; exit}
        if (NR%2) printf "%.4f\n", a[(NR+1)/2]; else printf "%.4f\n", (a[NR/2]+a[NR/2+1])/2
    }'
}

# 测一个端口跑一个端点，明细直接打印，汇总放进全局 MEASURE_SUMMARY
MEASURE_SUMMARY=""
measure() {
    local port="$1" ep="$2" label="$3"
    local full_list=() all_list=() i r full sent speed total code m zeros=0
    echo ""
    echo "  [端口 $port · $label]"
    for i in $(seq 1 "$SAMPLES"); do
        r="$(one_sample "$port" "$ep")"
        full="${r%%|*}"; r="${r#*|}"
        sent="${r%%|*}"; r="${r#*|}"
        speed="${r%%|*}"; r="${r#*|}"
        total="${r%%|*}"; code="${r#*|}"
        m="$(mbps "$speed")"
        all_list+=("$m")
        [ "$sent" -eq 0 ] && zeros=$((zeros+1))
        [ "$full" = "1" ] && full_list+=("$m")
        if [ "$full" = "1" ]; then
            printf "    样本%d: %6.2f MB/s  (推送 %d B / %.1fs, HTTP %s) 完整\n" "$i" "$m" "$sent" "$total" "$code"
        elif [ "$sent" -eq 0 ]; then
            printf "    样本%d:   失败   (0 字节, %.1fs, HTTP %s)\n" "$i" "$total" "$code"
        else
            printf "    样本%d: %6.2f MB/s  (推送 %d/%d B / %.1fs, HTTP %s)\n" "$i" "$m" "$sent" "$PAYLOAD_BYTES" "$total" "$code"
        fi
    done
    local med best nfull
    if [ ${#full_list[@]} -gt 0 ]; then
        med="$(median "${full_list[@]}")"
        best="$(printf '%s\n' "${full_list[@]}" | sort -n | tail -1)"
        nfull=${#full_list[@]}
    else
        med="$(median "${all_list[@]}")"
        best="$(printf '%s\n' "${all_list[@]}" | sort -n | tail -1)"
        nfull=0
    fi
    if [ "$zeros" -eq "$SAMPLES" ]; then
        printf "    → 该端口对目标【完全不通】（%d/%d 样本 0 字节）\n" "$zeros" "$SAMPLES"
    else
        printf "    → 中位 %s MB/s | 最快 %s MB/s | 完整 %d/%d\n" "$med" "$best" "$nfull" "$SAMPLES"
    fi
    MEASURE_SUMMARY="$med|$best|$nfull"
}

echo "=============================================================="
echo "  代理上传吞吐实测"
echo "=============================================================="
echo "  候选端口    : ${PORTS[*]}"
echo "  每轮 payload : ${SIZE_MB} MB    每端口每端点轮数: ${SAMPLES}"
echo "  当前生效    : $(proxy_effective "$SCRIPT_DIR")"
echo "  主指标      : Google Photos 上传端点（真实目标）"
echo "--------------------------------------------------------------"

declare -a GOOGLE_ROWS CF_ROWS
for port in "${PORTS[@]}"; do
    measure "$port" "$EP_GOOGLE" "Google Photos 端点"
    GOOGLE_ROWS+=("$port|${MEASURE_SUMMARY}")
    measure "$port" "$EP_CLOUDFLARE" "Cloudflare 参考"
    CF_ROWS+=("$port|${MEASURE_SUMMARY}")
done

# ---------- 排名（主指标）----------
echo ""
echo "--------------------------------------------------------------"
printf "  %-8s %-22s %-22s\n" "端口" "Google端点(主)" "Cloudflare(参考)"
WINNER_PORT=""
WINNER_MBPS=0
for i in "${!PORTS[@]}"; do
    port="${PORTS[$i]}"
    g="${GOOGLE_ROWS[$i]}" ; g="${g#*|}"; gmed="${g%%|*}"
    c="${CF_ROWS[$i]}"     ; c="${c#*|}"; cmed="${c%%|*}"
    printf "  %-8s %-22s %-22s\n" "$port" "${gmed} MB/s" "${cmed} MB/s"
    if awk -v a="$gmed" -v b="$WINNER_MBPS" 'BEGIN { exit !(a>b) }'; then
        WINNER_MBPS="$gmed"; WINNER_PORT="$port"
    fi
done

# 差距 <10% 时偏向当前生效端口，避免无意义抖动（默认 7897 优先）
cur_port="$(proxy_effective "$SCRIPT_DIR" | sed 's/.*://')"
for i in "${!PORTS[@]}"; do
    port="${PORTS[$i]}"
    g="${GOOGLE_ROWS[$i]}"; g="${g#*|}"; gmed="${g%%|*}"
    if [ "$port" != "$WINNER_PORT" ] && [ "$port" = "$cur_port" ]; then
        if awk -v a="$gmed" -v b="$WINNER_MBPS" 'BEGIN { exit !((b-a)/b < 0.10) }'; then
            WINNER_PORT="$port"
            WINNER_MBPS="$gmed"
        fi
    fi
done

echo "--------------------------------------------------------------"
echo "  WINNER_PORT=$WINNER_PORT"
echo "  WINNER_MBPS=$WINNER_MBPS"
echo "  （判定依据：Google Photos 端点中位速度）"
echo "=============================================================="
