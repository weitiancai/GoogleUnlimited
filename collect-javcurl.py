#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
collect-javcurl.py —— auto_upload.md 第 1 步「登记入库」

为什么是这个脚本：
    javCurl_ai(meet-before) 仓库里**没有** collect.py —— 它的 README 第 32 行写明
    「⑤ 你下载种子 → 你自己的入库脚本写入 menu 表」，也就是说「写 menu」这一步
    一直是留给使用方的，仓库只提供了口径与基础设施。

    本脚本就是那个「自己的入库脚本」，但完全按 javCurl_ai 的口径实现，保证两边
    对同一张表、同一套字段、同一套番号规则的理解一致：

      · 表      menu（去重只查这张表，见 sql/01_schema.sql）
      · 字段    对齐 Java 版 MenuRepository.insert：
                (title, size, time, path, tag, f_size, code_norm)
                ——比旧 collect.py 多 f_size（字节数）和 code_norm（归一化番号）
      · 归一化  对齐 Java 版 CodeNormalizer（紧缩 + 小写，规则见下方 normalize）
      · 去重    对齐 Java 版 MenuRepository.findByCodes：按 code_norm 批量查 menu

    凭据来源（优先级从高到低）：
      1) 环境变量  MEDIA_DB_USER / MEDIA_DB_PASS / MEDIA_DB_HOST / MEDIA_DB_PORT / MEDIA_DB_NAME
      2) 文件      MEDIA_DB_CONFIG 指向的 JSON（推荐指向 javCurl_ai/db_config.json）
      3) 文件      本脚本同目录的 collect.local.json（不入库）
      4) 代码默认值

用法：
    python3 collect-javcurl.py <目录>            # 登记该目录下所有文件
    python3 collect-javcurl.py <目录> --dry-run  # 只查重、只打印，不写库
    cat 目录 | python3 collect-javcurl.py        # 从 stdin 读路径（兼容旧调用方式）
"""

import os
import re
import sys
import time

try:
    import pymysql
except ImportError:  # pragma: no cover - 环境缺依赖时给出可执行的提示
    sys.stderr.write("缺少依赖 pymysql，请先执行: python3 -m pip install pymysql\n")
    sys.exit(3)

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))

DEFAULT_HOST = "124.70.184.102"
DEFAULT_PORT = 3306
DEFAULT_USER = "root"
DEFAULT_NAME = "collect"

# javCurl_ai 仓库里的 db_config.json（与本项目平级）
DEFAULT_JAVCURL_CONFIG = os.path.join(
    os.path.dirname(SCRIPT_DIR), "javCurl_ai", "db_config.json"
)

# menu 表的语义是「已下载入库的影片」，默认只登记影片。
# 源目录里混进来的封面图/字幕之类的附属文件不写库，避免污染去重表。
VIDEO_EXTS = (
    ".mp4", ".mkv", ".avi", ".wmv", ".mov", ".rmvb", ".ts", ".m4v", ".flv",
    ".iso", ".mpg", ".mpeg", ".webm",
)


# --------------------------------------------------------------------------
# 配置
# --------------------------------------------------------------------------
def load_db_config():
    """环境变量 > MEDIA_DB_CONFIG 文件 > collect.local.json > 默认值"""
    cfg = {
        "user": DEFAULT_USER,
        "password": "",
        "host": DEFAULT_HOST,
        "port": DEFAULT_PORT,
        "database": DEFAULT_NAME,
        "charset": "utf8mb4",
        "connect_timeout": 8,
    }

    # 3) 同目录 collect.local.json（最低优先级的文件来源）
    local_json = os.path.join(SCRIPT_DIR, "collect.local.json")
    # 2) 显式指定的配置文件（默认指向 javCurl_ai/db_config.json）
    config_json = os.environ.get("MEDIA_DB_CONFIG", "").strip() or DEFAULT_JAVCURL_CONFIG

    for path in (local_json, config_json):
        if not path or not os.path.isfile(path):
            continue
        try:
            import json
            with open(path, "r", encoding="utf-8") as fp:
                data = json.load(fp)
            for key in ("user", "password", "host", "port", "database", "charset"):
                if data.get(key) not in (None, ""):
                    cfg[key] = data[key]
        except Exception as exc:  # 配置坏了不要让整批流程挂掉
            sys.stderr.write("⚠ 读取配置文件失败 %s: %s\n" % (path, exc))

    # 1) 环境变量最终覆盖
    if os.environ.get("MEDIA_DB_USER"):
        cfg["user"] = os.environ["MEDIA_DB_USER"]
    if os.environ.get("MEDIA_DB_PASS"):
        cfg["password"] = os.environ["MEDIA_DB_PASS"]
    if os.environ.get("MEDIA_DB_HOST"):
        cfg["host"] = os.environ["MEDIA_DB_HOST"]
    if os.environ.get("MEDIA_DB_PORT"):
        cfg["port"] = int(os.environ["MEDIA_DB_PORT"])
    if os.environ.get("MEDIA_DB_NAME"):
        cfg["database"] = os.environ["MEDIA_DB_NAME"]

    try:
        cfg["port"] = int(cfg["port"])
    except (TypeError, ValueError):
        cfg["port"] = DEFAULT_PORT
    return cfg


# --------------------------------------------------------------------------
# 番号归一化 —— 对齐 javCurl_ai 的 CodeNormalizer.java
# --------------------------------------------------------------------------
EXTS = (
    ".mp4", ".mkv", ".avi", ".wmv", ".mov", ".rmvb", ".ts", ".m4v", ".flv",
    ".iso", ".torrent", ".mpg", ".mpeg", ".webm", ".bik", ".zip", ".rar", ".7z",
)
RE_FC2 = re.compile(r"fc2[\s_-]*ppv[\s_-]*(\d{3,10})", re.ASCII)
RE_DATE = re.compile(r"(?<!\d)(\d{6})[-_](\d{3})(?!\d)", re.ASCII)
RE_STD = re.compile(r"(\d{0,4})(?<![a-z])([a-z]{2,10})[\s_-]?(\d{2,6})(?!\d)", re.ASCII)


def strip_extension(s):
    for ext in EXTS:
        if s.endswith(ext) and len(s) > len(ext):
            return s[: -len(ext)]
    return s


def _extract(s):
    """在字符串里提取番号；出现多个候选时取最后一个（与 Java 版一致）。"""
    last = None
    for m in RE_FC2.finditer(s):
        last = "fc2ppv" + m.group(1)
    if last is not None:
        return last
    for m in RE_DATE.finditer(s):
        last = m.group(1) + m.group(2)
    if last is not None:
        return last
    for m in RE_STD.finditer(s):
        last = m.group(1) + m.group(2) + m.group(3)
    return last if last is not None else ""


def normalize(raw):
    """归一化标题：转小写 → 去扩展名 → '@' 后半段优先 → 提取番号 → 去分隔符。"""
    if not raw:
        return ""
    s = raw.strip().lower()
    if not s:
        return ""
    s = strip_extension(s)
    at = s.rfind("@")
    if at >= 0 and at < len(s) - 1:
        tail = _extract(s[at + 1:])
        if tail:
            return tail
    return _extract(s)


# --------------------------------------------------------------------------
# 记录组装（与旧 collect.py 的字段语义保持一致，只是多了 f_size / code_norm）
# --------------------------------------------------------------------------
def human_size(num_bytes):
    """'1.5G' / '430.2M' —— 沿用旧 collect.py 的显示口径。"""
    size = float(num_bytes)
    if size > 1024 ** 3:
        return str(round(size / 1024 ** 3, 2)) + "G"
    if size > 1024 ** 2:
        return str(round(size / 1024 ** 2, 2)) + "M"
    if size > 1024:
        return str(round(size / 1024, 2)) + "K"
    return str(int(size))


def build_row(path):
    real = os.path.realpath(path)
    name = os.path.basename(real)
    stat = os.stat(real)
    return {
        "title": name,
        "size": human_size(stat.st_size),
        "time": time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(stat.st_mtime)),
        "path": os.path.dirname(real),
        "tag": "#".join(name.split("#")[1:]),
        "f_size": int(stat.st_size),
        "code_norm": normalize(name),
    }


def list_files(root, video_only=True):
    out = []
    skipped = []
    for dirpath, _dirs, files in os.walk(root):
        for fn in files:
            if fn.startswith("."):
                continue
            full = os.path.join(dirpath, fn)
            if video_only and not fn.lower().endswith(VIDEO_EXTS):
                skipped.append(full)
                continue
            out.append(full)
    out.sort()
    return out, skipped


# --------------------------------------------------------------------------
# 数据库
# --------------------------------------------------------------------------
def connect(cfg):
    return pymysql.connect(
        host=cfg["host"], user=cfg["user"], password=cfg["password"],
        port=cfg["port"], db=cfg["database"], charset=cfg["charset"],
        connect_timeout=cfg["connect_timeout"],
    )


def find_existing_files(conn, rows):
    """按 (title, path) 查已登记的同名同目录文件。

    为什么不是按 code_norm 去重：
      menu 表的既有数据里，同一个番号本来就会有多行（历史上手工登记过
      `xxx（1）.mp4`、`xxx（11）.mp4` 这类片段名），说明它是**文件级**记录，
      code_norm 只是给服务端查番号用的辅助列（MenuRepository.findByCodes）。
      按 code_norm 去重会把同一部片的不同分段/不同文件悄悄丢掉。
    """
    found = set()
    for r in rows:
        with conn.cursor() as cur:
            cur.execute("SELECT id FROM menu WHERE title=%s AND path=%s LIMIT 1",
                        (r["title"], r["path"]))
            if cur.fetchone():
                found.add((r["title"], r["path"]))
    return found


def insert_rows(conn, rows):
    sql = ("INSERT INTO menu (title, size, time, path, tag, f_size, code_norm) "
           "VALUES (%s, %s, %s, %s, %s, %s, %s)")
    with conn.cursor() as cur:
        cur.executemany(sql, [
            (r["title"], r["size"], r["time"], r["path"], r["tag"], r["f_size"], r["code_norm"])
            for r in rows
        ])
    conn.commit()


# --------------------------------------------------------------------------
def main():
    dry_run = "--dry-run" in sys.argv
    video_only = "--all-files" not in sys.argv
    args = [a for a in sys.argv[1:] if not a.startswith("--")]

    root = args[0] if args else ""
    if not root:
        sys.stdout.write("请输入文件夹路径（Ctrl+C 退出）：")
        sys.stdout.flush()
        line = sys.stdin.readline()
        if not line:
            print("\n已退出")
            return 0
        root = line.strip()

    if not os.path.isdir(root):
        print("✗ 路径不存在或不是文件夹: %s" % root)
        return 2

    cfg = load_db_config()
    files, skipped = list_files(root, video_only=video_only)
    if skipped:
        print("  跳过非影片文件 %d 个（--all-files 可一并登记）" % len(skipped))
    if not files:
        print("✓ 目录下没有可登记的影片: %s" % root)
        return 0

    rows = [build_row(p) for p in files]

    print("目标库: %s:%s/%s  用户=%s" % (cfg["host"], cfg["port"], cfg["database"], cfg["user"]))
    print("待登记 %d 个文件（源目录 %s）" % (len(rows), root))
    if dry_run:
        for r in rows:
            print("  [dry-run] title=%s | size=%s | f_size=%d | code_norm=%s"
                  % (r["title"], r["size"], r["f_size"], r["code_norm"] or "(空)"))
        return 0

    try:
        conn = connect(cfg)
    except Exception as exc:
        print("✗ 连不上数据库 %s:%s -> %s" % (cfg["host"], cfg["port"], exc))
        print("  排查建议：")
        print("  1) 云服务器安全组是否放行 3306 入站")
        print("  2) 口令是否已轮换（可用 MEDIA_DB_CONFIG 指向最新 db_config.json）")
        print("  3) 临时方案：ssh -L 3306:127.0.0.1:3306 root@%s -N 后改用 127.0.0.1 连接" % cfg["host"])
        return 1

    try:
        # 去重：同名同目录的文件已登记过就跳过（文件级，重跑幂等）
        try:
            existing = find_existing_files(conn, rows)
        except Exception:
            existing = set()
        todo = [r for r in rows if (r["title"], r["path"]) not in existing] if existing else rows
        skipped = len(rows) - len(todo)
        if skipped:
            print("  同名同目录已入库，跳过 %d 个" % skipped)

        if not todo:
            print("✓ 全部已入库，无需重复登记（%d 个）" % len(rows))
            return 0

        insert_rows(conn, todo)
        print("✓ 成功插入 %d 条数据" % len(todo))
        return 0
    except Exception as exc:
        print("✗ 写入失败 -> %s" % exc)
        try:
            conn.rollback()
        except Exception:
            pass
        return 1
    finally:
        try:
            conn.close()
        except Exception:
            pass


if __name__ == "__main__":
    sys.exit(main())
