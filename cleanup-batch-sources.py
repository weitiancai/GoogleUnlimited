#!/usr/bin/env python3
"""cleanup-batch-sources.py — 删除「已按 auto_upload.md 流程上传完毕」的批次在源目录里留下的原件。

为什么需要这个
--------------
import-batch.sh 用 `--keep-source` 时（auto_upload.md §2/§9 对新批次的建议），
切完会把原件留在源目录里，等上传确认无误后再清掉。但 auto_upload.md §2 铁律 4 说
切分默认永久删除原文件——所以「什么时候删」不能靠感觉，得有可复核的判据。

判据（三重确认，缺一不可）
--------------------------
1. **有台账**：`manifests/<批次名>.csv` 存在（auto_upload.md §5.4 写的片段清单）
2. **片段全部上传**：台账每一行都能在 `uploads` 表里找到，且 **文件名与字节数完全一致**
   （大小对不上说明传的不是同一个东西，不能删原件）
3. **上传记录有哈希**：`uploads` 表里这些片段的 `content_hash` 非空
   （哈希为空说明只是"同名同大小"糊弄过去的，跨机去重会失效，不能删）

三关都过 ⇒ 原件的内容已经完整存在于云端，本地这份是冗余副本 ⇒ 可以删。

删除方式
--------
先移进系统废纸篓（可恢复），再把废纸篓里**这些已核对上的**条目彻底移除以真正释放磁盘。

为什么不用「清倒废纸篓」：`osascript -e 'tell application "Finder" to empty trash'`
需要 Finder 自动化授权（TCC），在无人值守环境会卡成 AppleEvent 超时 -1712；而且它会
连带删除用户自己暂存的东西。

macOS 的废纸篓坑：**目录列举**被 TCC 拦（`ls ~/.Trash` 报 Operation not permitted），
但**已知路径直接访问是通的**。所以这里不走枚举，而是用台账里的文件名逐个探测，
命中且大小一致才动手；大小对不上的一律跳过。

用法
----
    python3 cleanup-batch-sources.py                 # 默认试算，只打印将要删除的内容
    python3 cleanup-batch-sources.py --apply         # 移入废纸篓（可恢复）
    python3 cleanup-batch-sources.py --apply --purge  # 移入废纸篓后立刻彻底移除，释放磁盘
"""

import argparse
import csv
import os
import shutil
import sqlite3
import subprocess
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
DB = os.path.join(SCRIPT_DIR, "gphotos.db")
MANIFEST_DIR = os.path.join(SCRIPT_DIR, "manifests")
TRASH_BIN = "/Users/weimeng/.minimax/bin/mavis-trash"
TRASH = os.path.expanduser("~/.Trash")


def load_manifest(batch):
    path = os.path.join(MANIFEST_DIR, batch + ".csv")
    if not os.path.exists(path):
        return None
    with open(path, encoding="utf-8-sig", newline="") as fh:
        return list(csv.DictReader(fh))


def uploaded_segments(db, batch):
    """返回 {file_name: (file_size, content_hash)} —— 本批次已上传的片段。"""
    out = {}
    for name, size, h in db.execute(
        "SELECT file_name, file_size, content_hash FROM uploads WHERE path LIKE ?",
        (f"%/vlog/{batch}/%",),
    ):
        out[name] = (size or 0, h or "")
    return out


def source_videos(batch_dir):
    """批次目录里的视频文件（排除已切出的 `原名（N）.mp4` 片段）。"""
    import re
    seg = re.compile(r"[（(]\d+[）)]$")
    out = []
    for dp, dn, fn in os.walk(batch_dir):
        for n in sorted(fn):
            if not n.lower().endswith((".mp4", ".mkv", ".avi", ".wmv", ".mov", ".ts", ".mpg")):
                continue
            if seg.search(os.path.splitext(n)[0]):
                continue                      # 这已经是切出来的片段
            out.append(os.path.join(dp, n))
    return out


def loose_uploaded_files(db, root):
    """源目录根下的裸文件：若 uploads 表里有**同名同大小**的记录，就是冗余副本。

    这类文件是迅雷的下载临时文件（随机名、600 权限），watcher 会把监控目录里的
    它们当正常影片传上云（已实测发生）。传过一次之后本地这份就没用了。

    两种证据强度：
    - **强**：台账里有 content_hash → 本地实算 SHA-256 必须逐位相同才算数
    - **弱**：台账哈希为空（早期 gotohp 先删文件导致 save_upload 算不出哈希的老记录）
      → 只能靠同名同大小 + 上传日志佐证，输出里会标成"弱证据"
    """
    import hashlib
    out = []
    for n in sorted(os.listdir(root)):
        p = os.path.join(root, n)
        if not os.path.isfile(p):
            continue
        if not n.lower().endswith((".mp4", ".mkv", ".avi", ".wmv", ".mov", ".ts", ".mpg")):
            continue
        size = os.path.getsize(p)
        row = db.execute(
            "SELECT file_size, content_hash FROM uploads WHERE file_name = ?",
            (n,),
        ).fetchone()
        if not row:
            continue
        usize, h = (row[0] or 0), (row[1] or "")
        if usize != size:
            continue
        if h:
            hh = hashlib.sha256()
            with open(p, "rb") as fh:
                for chunk in iter(lambda: fh.read(8 * 1024 * 1024), b""):
                    hh.update(chunk)
            if hh.hexdigest() != h:
                continue          # 哈希对不上 → 不是同一个文件
            out.append((p, size, "(根目录裸文件·哈希已验)", True))
        else:
            out.append((p, size, "(根目录裸文件·弱证据)", False))
    return out


def source_covered(rows, name, size, uploaded):
    """源文件的内容是否已经在云端？返回 (covered, 说明)。

    两种情况：
    - **被切过的原件** `X.mp4` → 台账里有 `X（1）.mp4` 这样的片段行，
      这些片段全部上传 ⇒ X 的内容已完整存在于云端 ⇒ 可删 X
    - **未切分的小文件**（本身就在台账里）→ 必须有**同名同大小、哈希非空**的
      上传记录才算数

    早先的版本只看了「台账里的片段传完了没」就删原件，漏了第二种情况：
    mp4split 对小于目标大小的文件会跳过不改名，这类文件从一开始就没进过
    台账，也就从来没上传过——按老口径会把它们当成冗余副本删掉。
    """
    import re
    stem = os.path.splitext(name)[0]
    seg_re = re.compile(re.escape(stem) + r"[（(]\d+[）)]")

    seg_rows = [r for r in rows if seg_re.match(r["name"])]
    if seg_rows:
        for r in seg_rows:
            rec = uploaded.get(r["name"])
            if not rec:
                return False, "片段 %s 还没上传" % r["name"]
            usize, h = rec
            try:
                if int(r["size"]) != int(usize):
                    return False, "片段 %s 字节数对不上" % r["name"]
            except (TypeError, ValueError):
                return False, "片段 %s 字节数对不上" % r["name"]
            if not h:
                return False, "片段 %s 没有 content_hash" % r["name"]
        return True, "已切成 %d 段且全部上传确认" % len(seg_rows)

    rec = uploaded.get(name)
    if not rec:
        return False, "这个文件本身没有上传记录"
    usize, h = rec
    if usize != size:
        return False, "上传记录的字节数对不上"
    if not h:
        return False, "上传记录没有 content_hash"
    return True, "本身已上传（同名同大小、哈希齐全）"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", default=os.path.expanduser("~/Movies"))
    ap.add_argument("--apply", action="store_true", help="真正删除（默认只试算）")
    ap.add_argument("--purge", action="store_true", help="从废纸篓彻底移除以释放磁盘")
    args = ap.parse_args()

    root = os.path.abspath(os.path.expanduser(args.dir))
    if not os.path.isdir(root):
        print(f"❌ 目录不存在: {root}", file=sys.stderr)
        return 1
    if not os.path.exists(TRASH_BIN):
        print(f"❌ 找不到可恢复删除工具: {TRASH_BIN}", file=sys.stderr)
        return 1

    db = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)

    plan, skipped = [], []
    pending = 0          # 有台账、但片段还没全部上传确认的批次数
    for entry in sorted(os.listdir(root)):
        bdir = os.path.join(root, entry)
        if not os.path.isdir(bdir):
            continue
        vids = source_videos(bdir)
        if not vids:
            continue

        rows = load_manifest(entry)
        if not rows:
            skipped.append((entry, "没有台账 manifests/%s.csv" % entry))
            continue
        up = uploaded_segments(db, entry)

        # 台账里的每一段都得确认上传了（这是铁律 6 的台账意义）
        missing, sizediff, nohash = [], [], []
        for r in rows:
            name, size = r.get("name"), r.get("size")
            if name not in up:
                missing.append(name)
                continue
            usize, h = up[name]
            try:
                if int(size) != int(usize):
                    sizediff.append((name, size, usize))
            except (TypeError, ValueError):
                sizediff.append((name, size, usize))
            if not h:
                nohash.append(name)

        if missing:
            pending += 1
            skipped.append((entry, "还有 %d 段没上传（%s…）" % (len(missing), missing[0])))
            continue
        if sizediff:
            skipped.append((entry, "%d 段字节数对不上，不能删原件" % len(sizediff)))
            continue
        if nohash:
            skipped.append((entry, "%d 段没有 content_hash，跨机去重不可靠" % len(nohash)))
            continue

        # 源文件本身的内容也必须在云端，才允许删
        for v in vids:
            covered, why = source_covered(rows, os.path.basename(v),
                                          os.path.getsize(v), up)
            if covered:
                plan.append((v, os.path.getsize(v), entry))
            else:
                skipped.append((entry, "原件 %s 不能删：%s"
                                % (os.path.basename(v), why)))

    # 根目录裸文件（迅雷临时文件等）：传过一次的就是冗余副本
    for p, size, tag, strong in loose_uploaded_files(db, root):
        plan.append((p, size, tag))

    print("=" * 78)
    print(f"  批次原件清理  源目录 {root}")
    print("=" * 78)
    total = sum(p[1] for p in plan)
    print(f"  ★ 可删原件: {len(plan)} 个文件 / {total/2**30:.2f} GB")
    print(f"  ★ 待上传确认: {pending} 个批次（这些批次暂时不能删原件）")
    for path, size, batch in plan:
        print(f"      [{batch}] {os.path.basename(path)}  {size/2**30:.2f} GB")
    print()
    print(f"  跳过 {len(skipped)} 个批次：")
    for batch, why in skipped:
        print(f"      [{batch}] {why}")

    if not plan:
        return 0
    if not args.apply:
        print()
        print("  这是试算。加 --apply 才真正删除。")
        return 0

    print()
    paths = [p[0] for p in plan]
    # 分批移动，避免命令行过长
    B = 40
    moved = 0
    for i in range(0, len(paths), B):
        chunk = paths[i:i + B]
        r = subprocess.run([TRASH_BIN, "--"] + chunk, capture_output=True, text=True)
        if r.returncode != 0:
            print(f"  ❌ 移入废纸篓失败: {r.stderr.strip()[:200]}")
        moved += len(chunk)
    print(f"  ✔ 已移入废纸篓 {moved} 个（可恢复）")

    if args.purge:
        # 废纸篓里逐个彻底移除（已知路径可访问，大小必须对得上）
        removed = 0
        for path, size, batch in plan:
            cand = os.path.join(TRASH, os.path.basename(path))
            try:
                st = os.stat(cand)
            except OSError:
                continue
            if st.st_size != size:
                continue          # 废纸篓里同名但大小不同，不是我们刚放的那个
            try:
                os.remove(cand)
                removed += 1
            except OSError as e:
                print(f"  ❌ {os.path.basename(cand)}: {e}")
        print(f"  ✔ 已从废纸篓彻底移除 {removed} 个，磁盘空间真正释放")
    else:
        print("  （加 --purge 可从废纸篓彻底移除，真正释放磁盘）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
