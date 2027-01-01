#!/bin/bash
# gu.sh —— GoogleUnlimited 代理包装器
#
# 原因：中国大陆直连 Google API 会被墙（实测 context deadline exceeded），
#       所有上传/认证请求必须走本地代理。本项目原生不带代理参数，
#       但底层 Go 二进制引用 net/http.ProxyFromEnvironment，实测环境变量有效。
#
# 用法与 google-unlimited.sh 完全一致：
#   ./gu.sh setup
#   ./gu.sh creds add
#   ./gu.sh creds list
#   ./gu.sh watch
#   ./gu.sh enable / disable / status / logs
#
# 额外提供的几个命令：
#   ./gu.sh sync [参数]     手动同步（先停后台自动同步，实时日志 + 进度）
#   ./gu.sh start [参数]     同 sync（手动同步的别名）
#   ./gu.sh recent [分钟]    本次/最近传了什么
#   ./gu.sh missing          真正还有哪些没传
#   ./gu.sh search <关键词>  模糊搜索已同步的文件
#
# 换代理：GU_PROXY=http://127.0.0.1:7897 ./gu.sh watch
#        （Clash Verge 默认 mixed-port 7897；socks 为 7898）
#
# 额外提供的三个查询工具（不经过 google-unlimited.sh）：
#   ./recent.sh [分钟] [--list] [--live]   本次/最近传了什么
#   ./check-missing.sh [--stats|--upload]  真正还有哪些没传
#   ./search.sh <关键词> [过滤条件]        模糊搜索已同步的文件
#
# 另外两个批次级工具：
#   ./gu.sh cleanup install | uninstall | status
#         把「上传确认后自动删批次原件」挂成 launchd 任务
#         （会话里的后台命令有 1 小时上限，长驻任务必须交给 launchd）

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 代理口径（唯一）：GU_PROXY 环境变量 > proxy.conf 的 ACTIVE > proxy.conf 的 DEFAULT > 7897
# shellcheck source=proxy-lib.sh
if [ -f "$SCRIPT_DIR/proxy-lib.sh" ]; then
    . "$SCRIPT_DIR/proxy-lib.sh"
    proxy_export "$SCRIPT_DIR"
else
    GU_PROXY="${GU_PROXY:-http://127.0.0.1:7897}"
    export HTTPS_PROXY="$GU_PROXY"
    export HTTP_PROXY="$GU_PROXY"
    export https_proxy="$GU_PROXY"
    export http_proxy="$GU_PROXY"
    # 本机/内网不走代理
    export NO_PROXY="localhost,127.0.0.1,::1,*.local"
    export no_proxy="$NO_PROXY"
fi

# 便捷别名：./gu.sh recent [分钟] / ./gu.sh missing
case "${1:-}" in
    sync|start|manual|manual-sync)
        shift
        exec "$SCRIPT_DIR/sync.sh" "$@"
        ;;
    recent)
        shift
        exec "$SCRIPT_DIR/recent.sh" "$@"
        ;;
    missing)
        shift
        exec "$SCRIPT_DIR/check-missing.sh" "$@"
        ;;
    search)
        shift
        exec "$SCRIPT_DIR/search.sh" "$@"
        ;;
    proxy)
        shift
        exec "$SCRIPT_DIR/proxy-pick.sh" "$@"
        ;;
    upstatus|upstat)
        shift
        exec "$SCRIPT_DIR/upload-status.sh" "$@"
        ;;
    cleanup)
        shift
        exec "$SCRIPT_DIR/cleanup-daemon.sh" "$@"
        ;;
esac

exec "$SCRIPT_DIR/google-unlimited.sh" "$@"