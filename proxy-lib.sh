#!/bin/bash
# ============================================================
# proxy-lib.sh —— 上传代理解析（唯一口径）
#
# 代理优先级（高 → 低）：
#   1. 环境变量 GU_PROXY        —— 手工临时指定（GU_PROXY=... ./gu.sh watch）
#   2. proxy.conf ACTIVE_GU_PROXY —— proxy-pick.sh 测速后写入的生效值
#   3. proxy.conf DEFAULT_GU_PROXY —— 启动默认（固定 7897）
#   4. http://127.0.0.1:7897   —— 兜底
#
# 为什么每次调用都重新读：
#   proxy-pick.sh 改完 proxy.conf，下一个上传即刻生效，
#   不需要重启 watcher（重启要重跑 Phase 1 全量扫描，约 10 分钟）。
# ============================================================

PROXY_CONF_DEFAULT="http://127.0.0.1:7897"

# 从 proxy.conf 读一个键（不 source 文件，避免执行任意内容）
proxy_conf_get() {
    local conf="$1" key="$2" val=""
    [ -f "$conf" ] || return 0
    val="$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$conf" 2>/dev/null | tail -1)"
    val="${val%\"}"; val="${val#\"}"
    val="${val%\'}"; val="${val#\'}"
    val="${val%%;*}"
    printf '%s' "$val"
}

# 输出当前应当生效的代理地址
proxy_effective() {
    local dir="${1:-.}" conf="$1/proxy.conf"
    local default active
    default="$(proxy_conf_get "$conf" DEFAULT_GU_PROXY)"
    active="$(proxy_conf_get "$conf" ACTIVE_GU_PROXY)"
    [ -z "$default" ] && default="$PROXY_CONF_DEFAULT"

    if [ -n "${GU_PROXY:-}" ]; then
        printf '%s' "$GU_PROXY"
        return 0
    fi
    if [ -n "$active" ]; then
        printf '%s' "$active"
        return 0
    fi
    printf '%s' "$default"
}

# 把解析结果导出到当前 shell 的环境里
proxy_export() {
    local eff
    eff="$(proxy_effective "${1:-.}")"
    [ -z "$eff" ] && eff="$PROXY_CONF_DEFAULT"
    export GU_PROXY="$eff"
    export HTTP_PROXY="$eff"
    export HTTPS_PROXY="$eff"
    export http_proxy="$eff"
    export https_proxy="$eff"
    export NO_PROXY="localhost,127.0.0.1,::1,*.local"
    export no_proxy="$NO_PROXY"
}

# 健康探针：某个代理能不能在超时内连上 Google Photos
#
#   0 = 通；1 = 不通
#
# 为什么要探：Clash Verge 的 H2 节点会瞬时中断（实测出现过连续 5s
# TLS 握手失败、对 Google 全域不通），这时上传会整个卡死。
proxy_reachable() {
    local proxy="$1" timeout="${2:-6}"
    [ -z "$proxy" ] && return 1
    curl -sS -x "$proxy" -m "$timeout" -o /dev/null \
        "https://photos.googleapis.com/" >/dev/null 2>&1
}

# 选一个「此刻能用」的代理：首选通就用首选，否则退到备用，都不通就用首选
# （都不通时让上传按正常方式失败，好过静默换错链路）
#
# 2026-12-28 起 proxy.conf 的 FALLBACK_GU_PROXY 为空 —— 备用端口已停用，
# 只有 7897 一个出口，此处保留回退逻辑以便日后重新填入备用端口。
proxy_pick_working() {
    local dir="${1:-.}" active fallback
    active="$(proxy_effective "$dir")"
    fallback="$(proxy_conf_get "$dir/proxy.conf" FALLBACK_GU_PROXY)"
    if [ -n "$fallback" ] && [ "$fallback" != "$active" ]; then
        if ! proxy_reachable "$active"; then
            if proxy_reachable "$fallback"; then
                printf '%s' "$fallback"
                return 0
            fi
        fi
    fi
    printf '%s' "$active"
}
