#!/bin/bash
# wait-cleanup-sources.sh — 等「本批片段全部上传确认」后，才删源目录里的原件。
#
# 为什么要有这个：
#   import-batch.sh 用 --keep-source 时（auto_upload.md §2/§9 对新批次的建议），
#   切完原件留在源目录。删原件的时机不能拍脑袋——auto_upload.md §2 铁律 4 说
#   切分默认永久删除原文件，所以一旦删了就不可恢复。只有等台账里的每一段都在
#   uploads 表里（且字节数一致、哈希非空），才敢动原件。
#
# cleanup-batch-sources.py 本身就带这三重校验，所以这里只需要反复调用它：
# 没校验过就跳过，校验过了才删。这个脚本因此是**幂等**的——跑多少次都一样，
# 校验不通过时它只会继续等。
#
# 用法：
#   ./wait-cleanup-sources.sh [源目录]     # 默认 ~/Movies，一直等到没有可删项为止

set -u
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${1:-$HOME/Movies}"
CLEANER="$SCRIPT_DIR/cleanup-batch-sources.py"
[ -x "$CLEANER" ] || CLEANER="python3 $CLEANER"

echo "[$(date '+%H:%M:%S')] 守候原件清理：$SRC"
while true; do
    out="$("$CLEANER" --dir "$SRC" --apply --purge 2>&1)"
    n="$(printf '%s' "$out" | grep -oE '可删原件: [0-9]+' | grep -oE '[0-9]+')"
    pend="$(printf '%s' "$out" | grep -oE '待上传确认: [0-9]+' | grep -oE '[0-9]+')"
    moved="$(printf '%s' "$out" | grep -oE '已从废纸篓彻底移除 [0-9]+' | grep -oE '[0-9]+$')"
    if [ "${n:-0}" -gt 0 ]; then
        echo "[$(date '+%H:%M:%S')] 删除 $n 个原件（已彻底移除 ${moved:-0} 个，释放磁盘）"
    else
        echo "[$(date '+%H:%M:%S')] 本批片段尚未全部上传确认（${pend:-?} 个批次待传），继续等待…"
        sleep 600
        continue
    fi
    # 退出条件：既没有可删项、也没有待上传确认的批次。
    # 早先只看「可删原件 = 0」就退出，会在片段还在传的时候就判定"全部完成"
    # ——实测踩到：23:49 只删掉 1 个原件就退出，剩下 8 个原件（46 GB）一直没人管。
    sleep 60
    out2="$("$CLEANER" --dir "$SRC" 2>&1)"
    n2="$(printf '%s' "$out2" | grep -oE '可删原件: [0-9]+' | grep -oE '[0-9]+')"
    pend2="$(printf '%s' "$out2" | grep -oE '待上传确认: [0-9]+' | grep -oE '[0-9]+')"
    if [ "${n2:-0}" -eq 0 ] && [ "${pend2:-0}" -eq 0 ]; then
        echo "[$(date '+%H:%M:%S')] ✔ 全部批次已上传确认并清理完毕"
        exit 0
    fi
    sleep 60
done
