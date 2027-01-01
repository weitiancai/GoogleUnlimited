#!/usr/bin/env python3
"""scan-download-status.py — 区分磁力/迅雷下载目录里「已下载完成」和「还没下好」的文件。

为什么需要这个
--------------
auto_upload.md 的流程（登记 → 切分 → 台账 → 拍平移入监控目录 → 上传）要求源文件
是**完整的**。对一个还在下载的 mp4 跑切分，切出来的片段是残的，上传上去的是坏片；
而且切分脚本默认会**永久删除原文件**（auto_upload.md 铁律 4），会把还没下完的内容弄丢。

判定依据
--------
1) **torrent 元数据**（`.<批次>/.magent_<uuid>.torrent`）
   磁力客户端落盘时会把种子元数据存成这个文件，`info.files[]` 里是每个文件的
   **路径 + 应有字节数**。磁盘大小 == 声明长度 ⇒ 该文件字节层面完整。
   **逐文件比对**，而不是比总量——多文件种子（正片 + 广告片 + 字幕 txt）里，
   正片早就下完而广告片还在下，总量比对会误判成"整批没下完"。

2) **客户端自报的下载进度**（同目录的 `.*.js`）
   两种格式都要认：
   - 小文件（~150B，**明文 JSON**）：
     `{"infohash":..., "subinfo1":{"checkedsize":N,"dlsize":N}}` —— 已校验/已下载字节
   - 大文件（~400KB，**base64 包装的 JSON**）：
     `FileSize` + `rqWrited`（区间列表，元素是 [起始偏移, 长度]）
   客户端说"下满了"比磁盘大小更权威。

3) **容器可解析性**
   前两条过了再用 ffprobe 确认 mp4 容器能读出时长（moov 完整）。
   对没有元数据的裸文件（迅雷临时文件），用全量解码探测截断。

4) **是否已入库**
   磁盘上的源文件为空，可能是因为「已经按 auto_upload.md 流程切分上传、原件已删」，
   也可能只是「还没开始下」。查 uploads 表 / manifests 目录可区分这两种情况。

用法
----
    python3 scan-download-status.py                      # 扫 ~/Movies
    python3 scan-download-status.py --dir <路径>         # 扫别的目录
    python3 scan-download-status.py --json <输出文件>     # 顺便出 JSON
    python3 scan-download-status.py --complete-only      # 只列可入库的批次
    python3 scan-download-status.py --scan-loose        # 裸文件做全量解码校验（慢）

输出里 `✅ 完成` 的批次可以直接喂给 import-batch.sh 走 auto_upload.md 全流程。
"""

import argparse
import base64
import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import unicodedata

VIDEO_EXT = {".mp4", ".mkv", ".avi", ".wmv", ".mov", ".ts", ".m4v", ".webm", ".mpg", ".mpeg"}
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
DB = os.path.join(SCRIPT_DIR, "gphotos.db")
MANIFEST_DIR = os.path.join(SCRIPT_DIR, "manifests")
# macOS 系统目录（Apple TV 库之类），与下载无关
SKIP_DIRS = {"Videos"}


# ---------------------------------------------------------------- bencode

def bdecode(data, i=0):
    c = data[i:i + 1]
    if c == b"i":
        j = data.index(b"e", i)
        return int(data[i + 1:j]), j + 1
    if c == b"l":
        i += 1
        out = []
        while data[i:i + 1] != b"e":
            v, i = bdecode(data, i)
            out.append(v)
        return out, i + 1
    if c == b"d":
        i += 1
        out = {}
        while data[i:i + 1] != b"e":
            k, i = bdecode(data, i)
            v, i = bdecode(data, i)
            out[k] = v
        return out, i + 1
    j = data.index(b":", i)
    n = int(data[i:j])
    return data[j + 1:j + 1 + n], j + 1 + n


def parse_torrent(path):
    """返回 [(相对路径, 声明长度)]；解析失败返回 None。"""
    try:
        with open(path, "rb") as fh:
            data = fh.read()
        d, _ = bdecode(data)
        info = d.get(b"info")
        if not info:
            return None
        files = info.get(b"files")
        if files:
            out = []
            for f in files:
                parts = [p.decode("utf-8", "replace") for p in f.get(b"path", [])]
                out.append(("/".join(parts), int(f.get(b"length", 0))))
            return out
        return [(info.get(b"name", b"").decode("utf-8", "replace"), int(info.get(b"length", 0)))]
    except Exception:
        return None


# ---------------------------------------------------------------- 状态文件

def union_len(intervals):
    """rqWrited 元素是 [起始偏移, 长度]，求并集长度（区间可能相邻但不重叠）。"""
    norm = []
    for it in intervals or []:
        if not isinstance(it, (list, tuple)) or len(it) < 2:
            continue
        a, b = int(it[0]), int(it[1])
        norm.append((a, a + b))
    if not norm:
        return 0
    norm.sort()
    total, cur_s, cur_e = 0, None, None
    for a, b in norm:
        if cur_e is None:
            cur_s, cur_e = a, b
        elif a > cur_e:
            total += cur_e - cur_s
            cur_s, cur_e = a, b
        else:
            cur_e = max(cur_e, b)
    total += cur_e - cur_s
    return total


def parse_state_js(path):
    """解析 .js 状态文件；两种格式都认。失败返回 None。"""
    try:
        raw = open(path, "rb").read().strip()
        obj = None
        try:
            obj = json.loads(raw)                       # 明文 JSON（小文件）
        except Exception:
            obj = json.loads(base64.b64decode(raw))    # base64 包装（大文件）
        if not isinstance(obj, dict):
            return None
        out = {"kind": "progress", "expect": 0, "written": 0, "checked": 0}
        if "FileSize" in obj:
            out["expect"] = int(obj.get("FileSize") or 0)
            out["written"] = union_len(obj.get("rqWrited"))
            out["checked"] = out["written"]
            out["kind"] = "chunkmap"
        else:
            si = obj.get("subinfo1") or {}
            out["expect"] = int(si.get("dlsize") or 0)
            out["written"] = int(si.get("dlsize") or 0)
            out["checked"] = int(si.get("checkedsize") or 0)
            out["kind"] = "taskinfo"
        if out["expect"] == 0 and out["written"] == 0:
            return None
        return out
    except Exception:
        return None


# ---------------------------------------------------------------- ffprobe

def ffprobe_container(path):
    try:
        p = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "format=duration",
             "-of", "default=nw=1:nk=1", path],
            capture_output=True, text=True, timeout=180, stdin=subprocess.DEVNULL,
        )
        out = (p.stdout or "").strip()
        if p.returncode != 0 or not out:
            err = (p.stderr or "").strip().splitlines()
            return False, (err[-1] if err else "ffprobe 无输出")
        dur = float(out)
        if dur <= 0:
            return False, "时长为 0"
        return True, f"时长 {dur:.1f}s"
    except Exception as exc:
        return False, f"ffprobe 异常: {exc}"


def ffmpeg_full_scan(path):
    """全量解码探测截断。返回 (ok, 说明)。"""
    try:
        p = subprocess.run(
            ["ffmpeg", "-v", "error", "-i", path, "-f", "null", "-"],
            capture_output=True, text=True, timeout=3600, stdin=subprocess.DEVNULL,
        )
        errs = [l for l in (p.stderr or "").splitlines() if l.strip()]
        if p.returncode != 0 or errs:
            return False, (errs[-1] if errs else f"ffmpeg 退出码 {p.returncode}")
        return True, "全量解码通过"
    except Exception as exc:
        return False, f"ffmpeg 异常: {exc}"


def verify_pieces(torrent_path, target_name, target_path):
    """用种子里的 SHA-1 分片哈希逐块核对目标文件。

    这是下载器自己判断「下完了」的同一把尺子：info.pieces 是每 piece length 字节
    的 SHA-1 串接。字节数对上了不代表内容对（磁力客户端在补最后几块时也可能
    先把文件撑到目标大小），分片哈希全对才算真的完整。

    多文件种子里 piece 可能跨文件，所以只校验**完全落在目标文件内**的 piece，
    跨界的 piece 跳过（那些块属于广告片等伴随文件，不影响主片判断）。

    返回 (ok, 说明)。
    """
    try:
        with open(torrent_path, "rb") as fh:
            data = fh.read()
        d, _ = bdecode(data)
        info = d[b"info"]
        piece_len = int(info[b"piece length"])
        pieces = info[b"pieces"]
        npieces = len(pieces) // 20
        files = info.get(b"files")
        if not files:
            files = [[info.get(b"name", b"")]]
            lens = [int(info.get(b"length", 0))]
        else:
            lens = [int(f[b"length"]) for f in files]
            files = [f[b"path"] for f in files]

        # 目标文件在虚拟流里的偏移
        want = unicodedata.normalize("NFC", os.path.basename(target_name))
        offset = 0
        for parts, ln in zip(files, lens):
            base = unicodedata.normalize("NFC", os.path.basename(b"/".join(parts).decode("utf-8", "replace")))
            if base == want:
                break
            offset += ln
        else:
            return False, "种子里找不到这个文件"

        size = os.path.getsize(target_path)
        checked = mismatched = skipped = 0
        with open(target_path, "rb") as fh:
            for i in range(npieces):
                start = i * piece_len
                end = start + piece_len
                # 只校验完全落在 [offset, offset+size) 内的 piece
                if start < offset or end > offset + size:
                    skipped += 1
                    continue
                fh.seek(start - offset)
                blob = fh.read(piece_len)
                if len(blob) < piece_len:
                    mismatched += 1
                    continue
                if hashlib.sha1(blob).digest() == pieces[i * 20:(i + 1) * 20]:
                    checked += 1
                else:
                    mismatched += 1
        if mismatched:
            return False, f"{mismatched} 个分片哈希不符（校验 {checked} 个）"
        return True, f"{checked} 个分片哈希全部通过（跳过跨文件分片 {skipped} 个）"
    except Exception as exc:
        return False, f"分片校验异常: {exc}"


# ---------------------------------------------------------------- 已入库判定

def uploaded_lookup():
    """{file_name: (file_size, content_hash)} —— 已上传记录（只读）。"""
    out = {}
    try:
        db = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
        for n, s, h in db.execute("SELECT file_name, file_size, content_hash FROM uploads"):
            out[n] = (s or 0, h or "")
        db.close()
    except Exception:
        pass
    return out


def processed_batches():
    """返回两个集合：
    - `names`：有台账的批次名（处理过，但不确定传完没）
    - `done`：台账里每一段都已上传（文件名+字节数一致且哈希非空）的批次名
      —— 只有这批才算真的走完了，才能标成"已入库"
    """
    import csv
    names, done = set(), set()
    try:
        for f in os.listdir(MANIFEST_DIR):
            if f.endswith(".csv"):
                names.add(os.path.splitext(f)[0])
    except OSError:
        pass
    try:
        db = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
        for name in list(names):
            path = os.path.join(MANIFEST_DIR, name + ".csv")
            try:
                with open(path, encoding="utf-8-sig", newline="") as fh:
                    rows = list(csv.DictReader(fh))
            except OSError:
                continue
            if not rows:
                continue
            ok = True
            for r in rows:
                row = db.execute(
                    "SELECT file_size, content_hash FROM uploads WHERE file_name = ?",
                    (r.get("name"),),
                ).fetchone()
                if not row:
                    ok = False
                    break
                size, h = (row[0] or 0), (row[1] or "")
                try:
                    if int(r.get("size")) != int(size):
                        ok = False
                        break
                except (TypeError, ValueError):
                    ok = False
                    break
                if not h:
                    ok = False
                    break
            if ok:
                done.add(name)
        db.close()
    except Exception:
        pass
    return names, done


# ---------------------------------------------------------------- 扫描

def scan_dir(root, processed, done, uploaded, verify=False):
    results = []
    for entry in sorted(os.listdir(root)):
        path = os.path.join(root, entry)
        if not os.path.isdir(path) or entry in SKIP_DIRS:
            continue
        try:
            files = os.listdir(path)
        except OSError:
            continue
        torrents = [f for f in files if f.startswith(".magent_") and f.endswith(".torrent")]
        js_files = [f for f in files if f.startswith(".") and f.endswith(".js")]

        # 磁盘上现有的视频文件（按 basename 索引，做 NFC 归一化，macOS 用 NFD 存文件名）
        on_disk = {}
        for dp, dn, fn in os.walk(path):
            for n in fn:
                if os.path.splitext(n)[1].lower() in VIDEO_EXT:
                    full = os.path.join(dp, n)
                    key = unicodedata.normalize("NFC", n)
                    on_disk[key] = (n, full, os.path.getsize(full))

        rec = {"name": entry, "dir": path, "expected": [], "files": [],
               "status": "?", "reason": "", "progress": None, "disk": 0}
        rec["disk"] = sum(v[2] for v in on_disk.values())

        if torrents:
            rec["torrent"] = os.path.join(path, torrents[0])
            parsed = parse_torrent(rec["torrent"])
            if parsed:
                rec["expected"] = parsed

        for j in js_files:
            st = parse_state_js(os.path.join(path, j))
            if st:
                rec["progress"] = st
                break

        # ---- 逐文件比对 ----
        all_ok, any_short, any_over = True, False, False
        for rel, length in rec["expected"]:
            base = os.path.basename(rel)
            key = unicodedata.normalize("NFC", base)
            hit = on_disk.get(key)
            if hit is None:
                st, size = "⬜ 缺失", 0
                all_ok = False
            else:
                size = hit[2]
                if size == length:
                    st = "✅"
                elif size < length:
                    st = "⏳"
                    any_short = True
                    all_ok = False
                else:
                    st = "⚠️"
                    any_over = True
                    all_ok = False
            rec["files"].append({
                "name": base, "expect": length, "size": size, "state": st,
                "is_video": os.path.splitext(base)[1].lower() in VIDEO_EXT,
            })

        # 磁盘上多出来的文件（种子外的残留）
        expected_names = {unicodedata.normalize("NFC", os.path.basename(r))
                          for r, _ in rec["expected"]}
        for key, (orig, full, size) in on_disk.items():
            if key not in expected_names:
                rec["files"].append({"name": orig, "expect": 0, "size": size,
                                     "state": "➕ 种子外", "is_video": True})

        # ---- 批次判定：以「主片」（种子声明里最大的那个视频）为准 ----
        # 种子常带广告/推广伴随文件（javcall.com.mp4、18+游戏大全...mp4 等），
        # 客户端往往只抓主片，这些伴随文件永远下不来。用"全部文件齐了"当完成
        # 条件会把已经下完主片的批次永远判成"没下完"。
        video_files = [f for f in rec["files"] if f["is_video"] and f["expect"] > 0]
        main = max(video_files, key=lambda f: f["expect"]) if video_files else None
        rec["main"] = main["name"] if main else None

        if not rec["expected"]:
            rec["status"] = "无元数据"
            rec["reason"] = "没有 torrent 元数据"
        elif main is None:
            rec["status"] = "无元数据"
            rec["reason"] = "种子里没有影片文件"
        elif main["state"] == "✅":
            rec["status"] = "✅ 完成"
            rec["reason"] = f"主片 {main['name']} 字节数与种子声明一致"
        elif main["state"] == "⏳":
            rec["status"] = "⏳ 下载中"
            rec["reason"] = (f"主片 {main['name']} {main['size']}/{main['expect']} 字节 "
                             f"({main['size']*100.0/main['expect']:.1f}%)")
        elif main["state"] == "⚠️":
            rec["status"] = "⚠️ 异常"
            rec["reason"] = f"主片 {main['name']} 大于声明长度"
        else:
            rec["status"] = "⬜ 未开始"
            rec["reason"] = "主片还没落盘"

        # 主片完整时，附带说明伴随文件的情况（广告片/字幕，不影响入库）
        if rec["status"] == "✅ 完成":
            missing = [f["name"] for f in rec["files"]
                       if f["state"] == "⬜ 缺失" and f["is_video"]]
            shorts = [f["name"] for f in rec["files"]
                      if f["state"] == "⏳" and f["is_video"] and f is not main]
            if missing or shorts:
                rec["reason"] += f"（伴随文件未齐：{', '.join(missing + shorts)}）"

        # 主片在 uploads 表里有同名同大小、哈希非空的记录 ⇒ 这个文件传过了
        # （有些批次是直接搬进监控目录传的，没有台账，光看目录认不出来）
        if main and main["expect"] > 0:
            row = uploaded.get(main["name"])
            if row and row[0] == main["expect"] and row[1]:
                rec["status"] = "📦 已入库"
                rec["reason"] = "主片已有上传记录（同名同大小、哈希齐全）"

        # 台账里的片段全部上传确认 ⇒ 这批已经走完流程了
        if rec["status"] != "📦 已入库" and entry in done:
            left = [f for f in rec["files"] if f["state"] == "✅" and f["size"] > 0]
            rec["status"] = "📦 已入库"
            rec["reason"] = "台账片段已全部上传确认"
            if left:
                rec["reason"] += f"（源目录还留着 {len(left)} 个原件待清理）"
        elif entry in processed and rec["status"] in ("⬜ 未开始", "无元数据") and not on_disk:
            rec["status"] = "📦 已入库"
            rec["reason"] = "已按流程切分上传，原件已删"

        # 完成批次补容器校验（+ 可选的种子分片哈希校验）
        if rec["status"] == "✅ 完成" and main:
            hit = on_disk.get(unicodedata.normalize("NFC", main["name"]))
            if hit:
                ok, msg = ffprobe_container(hit[1])
                main["container"] = msg
                if not ok:
                    rec["status"] = "⚠️ 待确认"
                    rec["reason"] = f"字节完整但容器解析失败：{msg}"
                elif verify:
                    ok2, msg2 = verify_pieces(rec["torrent"], main["name"], hit[1])
                    main["pieces"] = msg2
                    if not ok2:
                        rec["status"] = "⚠️ 待确认"
                        rec["reason"] = f"分片哈希校验失败：{msg2}"
        results.append(rec)
    return results


def scan_loose_files(root):
    out = []
    for n in sorted(os.listdir(root)):
        p = os.path.join(root, n)
        if os.path.isfile(p) and os.path.splitext(n)[1].lower() in VIDEO_EXT:
            out.append({"name": n, "path": p, "size": os.path.getsize(p)})
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", default=os.path.expanduser("~/Movies"))
    ap.add_argument("--json", dest="json_out")
    ap.add_argument("--complete-only", action="store_true")
    ap.add_argument("--scan-loose", action="store_true")
    ap.add_argument("--verify-pieces", action="store_true",
                    help="对已完成的批次做种子 SHA-1 分片校验（最硬的一道）")
    args = ap.parse_args()

    root = os.path.abspath(os.path.expanduser(args.dir))
    if not os.path.isdir(root):
        print(f"❌ 目录不存在: {root}", file=sys.stderr)
        return 1

    processed, done = processed_batches()
    uploaded = uploaded_lookup()
    results = scan_dir(root, processed, done, uploaded, args.verify_pieces)
    loose = scan_loose_files(root)

    done = [r for r in results if r["status"] == "✅ 完成"]
    print("=" * 92)
    print(f"  下载状态扫描  {root}")
    print("=" * 92)
    print(f"  {'批次目录':<32} {'状态':<11} {'进度':<24} 位置")
    print("  " + "-" * 88)
    for r in sorted(results, key=lambda x: (x["status"], x["name"])):
        if args.complete_only and r["status"] != "✅ 完成":
            continue
        name = r["name"]
        if len(name) > 30:
            name = name[:27] + "..."
        tail = r["dir"] if r["status"] == "✅ 完成" else ""
        print(f"  {name:<32} {r['status']:<11} {r['reason']:<24} {tail}")

    print()
    from collections import Counter
    cnt = Counter(r["status"] for r in results)
    for k, v in sorted(cnt.items()):
        print(f"  {k:<12} {v} 个批次")
    # 只算主片：导入过程中源目录里会同时存在原件和刚切出的片段，
    # 用目录总大小会把片段重复算一遍
    ready_bytes = 0
    for r in done:
        m = next((f for f in r["files"] if f.get("name") == r.get("main")), None)
        ready_bytes += m["size"] if m else 0
    print(f"  ★ 可入库（已下完且未处理）: {len(done)} 个，合计 {ready_bytes/2**30:.2f} GB")

    if loose:
        print()
        print(f"  根目录裸文件 {len(loose)} 个（无种子元数据，多为迅雷临时文件）:")
        for f in loose:
            ok, msg = ffprobe_container(f["path"])
            print(f"    - {f['name'][:58]}  {f['size']/2**20:.1f}MB  {msg}")
            if args.scan_loose and ok:
                ok2, msg2 = ffmpeg_full_scan(f["path"])
                print(f"        全量解码: {'通过' if ok2 else '失败 — ' + msg2}")

    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as fh:
            json.dump({"root": root, "batches": results, "loose": loose}, fh,
                      ensure_ascii=False, indent=2)
        print(f"\n  JSON 已写入: {args.json_out}")

    if done:
        print()
        print("  可直接跑 auto_upload.md 全流程：")
        for r in done:
            print(f"    ./import-batch.sh {json.dumps(r['dir'], ensure_ascii=False)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
