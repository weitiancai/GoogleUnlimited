#!/bin/bash
# cleanup-daemon.sh —— 把「上传确认后自动删批次原件」挂成 launchd 任务。
#
# 为什么不用后台 shell 跑：
#   会话里的后台命令有 **1 小时上限**（maxRunMs=3600000），超时会被直接掐断。
#   实测踩到：守护跑了 5 个轮询周期（12:50→13:48）后在满 1 小时时被砍掉，
#   进程随之消失，后面没人再删那 55 GB 原件。macOS 上跑长驻任务本来就该用
#   launchd——watcher 也是这么跑了几天的。
#
# 用法：
#   ./cleanup-daemon.sh install     # 装 launchd 任务并立刻开跑
#   ./cleanup-daemon.sh uninstall   # 卸掉
#   ./cleanup-daemon.sh status      # 看状态
#
# 任务跑完（所有批次都上传确认并清理完毕）后脚本自己 exit 0，
# launchd 的 KeepAlive{SuccessfulExit:false} 就不会再把它拉起来。

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="com.googleunlimited.cleanup-sources"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOGDIR="$HOME/Library/Logs/GoogleUnlimited"
LOG="$LOGDIR/cleanup-sources.log"
SRC="${CLEANUP_SRC:-$HOME/Movies}"

case "${1:-status}" in
    install)
        mkdir -p "$HOME/Library/LaunchAgents" "$LOGDIR"
        cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$SCRIPT_DIR/wait-cleanup-sources.sh</string>
        <string>$SRC</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ProcessType</key>
    <string>Background</string>
    <key>StandardOutPath</key>
    <string>$LOG</string>
    <key>StandardErrorPath</key>
    <string>$LOG.err</string>
</dict>
</plist>
PLISTEOF
        launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
        launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null || \
            launchctl load -w "$PLIST" 2>/dev/null || true
        sleep 2
        echo "✅ 已安装并启动: $LABEL"
        echo "   源目录: $SRC"
        echo "   日志  : $LOG"
        launchctl list | grep "$LABEL" || echo "   （launchctl list 里没看到，检查 $LOG.err）"
        ;;
    uninstall)
        launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || \
            launchctl unload -w "$PLIST" 2>/dev/null || true
        rm -f "$PLIST"
        echo "✅ 已卸载 $LABEL"
        ;;
    status)
        launchctl list | grep "$LABEL" && echo "（PID 列是进程号，第三列是上次退出码）" || echo "未运行"
        echo "--- 日志尾部 ---"
        [ -f "$LOG" ] && tail -5 "$LOG" || echo "(暂无日志)"
        ;;
esac
