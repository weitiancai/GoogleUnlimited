#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
manual_sync.py —— 手动同步引擎（由 sync.sh 调用）

职责：
  1. 扫描目录，得到「受支持格式 且 > 10KB」的文件清单
  2. 与本地 gphotos.db 对账，算出「已同步 / 待同步」
  3. 分批调用 `gotohp-cli upload --log-level debug`，
     逐个文件实时打印成功 / 失败，并显示进度、剩余、速度、ETA
  4. 成功后写回 gphotos.db（下次运行不会重复传）
  5. 失败清单写到文件，退出码非 0，方便重跑

被 sync.sh 使用；也可以单独运行（参数见 --help）。
"""

import argparse
import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
import threading
import time

# --------------------------------------------------------------------------
# 常量
# --------------------------------------------------------------------------
SUPPORTED_EXT = {
    'jpg', 'jpeg', 'png', 'heic', 'heif', 'webp', 'gif', 'bmp', 'tiff', 'tif',
    'avif', 'jfif', 'dng', 'raw', 'cr2', 'cr3', 'nef', 'arw', 'orf', 'rw2',
    'pef', 'srw', 'raf',
    'mp4', 'mov', 'mkv', 'avi', 'm4v', '3gp', '3g2', 'wmv', 'webm', 'mpg',
    'mpeg', 'mts', 'm2t', 'm2ts', 'ts', 'flv', 'vob',
}
MIN_SIZE = 10240                     # < 10KB 不传
SKIP_DIRS = {'Modules', 'node_modules', '.git', '.svn', '__pycache__'}

C_RESET = '\033[0m'
C_DIM = '\033[2m'
C_RED = '\033[31m'
C_GREEN = '\033[32m'
C_YELLOW = '\033[33m'
C_BLUE = '\033[36m'
C_BOLD = '\033[1m'


def colorize(text, color, enabled):
    return f'{color}{text}{C_RESET}' if enabled else text


# --------------------------------------------------------------------------
# 输出（终端里底部有一行实时状态栏，日志行从上面滚过）
# --------------------------------------------------------------------------
class Printer:
    def __init__(self):
        self.tty = sys.stdout.isatty()
        self.use_color = self.tty and os.environ.get('NO_COLOR') is None
        self.status = ''
        self.lock = threading.Lock()

    def line(self, text=''):
        with self.lock:
            self._clear()
            sys.stdout.write(text + '\n')
            sys.stdout.flush()

    def _clear(self):
        if self.tty and self.status:
            sys.stdout.write('\r\033[2K')
            self.status = ''

    def clear_status(self):
        with self.lock:
            self._clear()
            sys.stdout.flush()

    def set_status(self, text):
        with self.lock:
            if not self.tty:
                return
            self.status = text
            sys.stdout.write('\r\033[2K' + text)
            sys.stdout.flush()


OUT = Printer()


def human_size(num):
    if num is None:
        return '?'
    units = ['B', 'KB', 'MB', 'GB', 'TB']
    val = float(num)
    for u in units:
        if val < 1024 or u == units[-1]:
            return f'{val:.0f} {u}' if u == 'B' else f'{val:.1f} {u}'
        val /= 1024
    return f'{val:.1f} TB'


def human_dur(sec):
    if sec is None or sec < 0:
        return '--'
    sec = int(sec)
    if sec >= 3600:
        return f'{sec // 3600}h{(sec % 3600) // 60:02d}m'
    if sec >= 60:
        return f'{sec // 60}m{sec % 60:02d}s'
    return f'{sec}s'


def now_hms():
    return time.strftime('%H:%M:%S')


def bar(ratio, width=16):
    ratio = max(0.0, min(1.0, ratio))
    filled = int(ratio * width)
    return '█' * filled + '░' * (width - filled)


# --------------------------------------------------------------------------
# 文件清单
# --------------------------------------------------------------------------
def collect_files(dirs):
    """返回 [{path,name,size,dir}]，只保留受支持格式且 >= MIN_SIZE 的普通文件"""
    files = []
    for root_dir in dirs:
        if not os.path.isdir(root_dir):
            continue
        for cur, dirnames, filenames in os.walk(root_dir, followlinks=False):
            dirnames[:] = [d for d in dirnames
                           if not d.startswith('.') and d not in SKIP_DIRS]
            for fn in filenames:
                if fn.startswith('.'):
                    continue
                ext = fn.rsplit('.', 1)[-1].lower() if '.' in fn else ''
                if ext not in SUPPORTED_EXT:
                    continue
                path = os.path.join(cur, fn)
                if os.path.islink(path) or not os.path.isfile(path):
                    continue
                try:
                    size = os.path.getsize(path)
                except OSError:
                    continue
                if size < MIN_SIZE:
                    continue
                files.append({'path': path, 'name': fn, 'size': size,
                              'dir': root_dir})
    files.sort(key=lambda f: f['path'])
    return files


def scan_unsupported(dirs):
    """分类统计「不会被上传」的文件，返回 {reason: [path, ...]}"""
    groups = {'unsupported-ext': [], 'too-small': [], 'likely-rejected': []}
    for root_dir in dirs:
        if not os.path.isdir(root_dir):
            continue
        for cur, dirnames, filenames in os.walk(root_dir, followlinks=False):
            dirnames[:] = [d for d in dirnames
                           if not d.startswith('.') and d not in SKIP_DIRS]
            for fn in filenames:
                if fn.startswith('.'):
                    continue
                path = os.path.join(cur, fn)
                ext = fn.rsplit('.', 1)[-1].lower() if '.' in fn else ''
                if ext in ('svg', 'ico'):
                    groups['likely-rejected'].append(path)
                elif ext in SUPPORTED_EXT:
                    try:
                        size = os.path.getsize(path)
                    except OSError:
                        continue
                    if size < MIN_SIZE:
                        groups['too-small'].append(path)
                else:
                    groups['unsupported-ext'].append(path)
    return groups


def sha256_of(path):
    h = hashlib.sha256()
    try:
        with open(path, 'rb') as fh:
            for chunk in iter(lambda: fh.read(1024 * 1024), b''):
                h.update(chunk)
    except OSError:
        return ''
    return h.hexdigest()


# --------------------------------------------------------------------------
# 本地数据库（与 google-unlimited.sh 共用 gphotos.db）
# --------------------------------------------------------------------------
def open_db(db_path):
    os.makedirs(os.path.dirname(db_path) or '.', exist_ok=True)
    conn = sqlite3.connect(db_path, timeout=30)
    conn.execute('PRAGMA journal_mode=WAL')
    conn.execute('PRAGMA synchronous=NORMAL')
    conn.execute("""
        CREATE TABLE IF NOT EXISTS uploads (
            path        TEXT PRIMARY KEY,
            media_key   TEXT,
            uploaded_at TEXT NOT NULL DEFAULT (datetime('now','localtime')),
            file_name   TEXT,
            file_size   INTEGER,
            content_hash TEXT
        )""")
    conn.execute("""
        CREATE TABLE IF NOT EXISTS retry_queue (
            path     TEXT PRIMARY KEY,
            attempts INTEGER NOT NULL DEFAULT 0,
            last_attempt TEXT
        )""")
    conn.execute("""
        CREATE TABLE IF NOT EXISTS logs (
            id        INTEGER PRIMARY KEY AUTOINCREMENT,
            timestamp TEXT NOT NULL DEFAULT (datetime('now','localtime')),
            level     TEXT NOT NULL,
            message   TEXT NOT NULL
        )""")
    conn.execute("CREATE INDEX IF NOT EXISTS idx_uploads_file ON uploads(file_name, file_size)")
    conn.commit()
    return conn


def split_by_db(conn, files, verify_hash=False):
    """把文件分成 (已同步, 待同步)。规则与 google-unlimited.sh 的 is_uploaded 一致。"""
    by_path = {}
    by_name_size = set()
    for path, fsize, fname, chash in conn.execute(
            'SELECT path, file_size, file_name, content_hash FROM uploads'):
        by_path[path] = (fsize or 0, chash or '')
        if fsize and fname:
            by_name_size.add((fname, fsize))

    done, todo = [], []
    for f in files:
        row = by_path.get(f['path'])
        if row:
            psize, phash = row
            if psize and f['size'] and psize != f['size']:
                todo.append(f)              # 文件变了，要重传
                continue
            if verify_hash and phash:
                if sha256_of(f['path']) != phash:
                    todo.append(f)
                    continue
            done.append(f)
            continue
        if f['size'] and (f['name'], f['size']) in by_name_size:
            done.append(f)                  # 同名同大小，判定已传过
            continue
        todo.append(f)
    return done, todo


_DB_PENDING = [0]


def record_upload(conn, path, name, size, media_key=None):
    """写入/更新上传记录（保留已有的 content_hash）"""
    try:
        conn.execute(
            'INSERT OR IGNORE INTO uploads '
            '(path, media_key, file_name, file_size, uploaded_at) '
            "VALUES (?,?,?,?, datetime('now','localtime'))",
            (path, media_key, name, size))
        conn.execute(
            'UPDATE uploads SET media_key=COALESCE(?, media_key), '
            'file_name=?, file_size=? WHERE path=?',
            (media_key, name, size, path))
        # 批量提交：每 20 条 flush 一次，别每个文件都 fsync
        _DB_PENDING[0] += 1
        if _DB_PENDING[0] >= 20:
            conn.commit()
            _DB_PENDING[0] = 0
    except sqlite3.Error:
        pass


# --------------------------------------------------------------------------
# 解析 gotohp-cli 的 logfmt 日志
# --------------------------------------------------------------------------
def log_value(line, key):
    m = re.search(r'(?:^|\s)' + re.escape(key) + r'=("([^"]*)"|[^\s]*)', line)
    if not m:
        return ''
    if m.group(2) is not None:
        return m.group(2)
    return m.group(1)


def parse_summary(text):
    """从 stdout 里找出 JSON 汇总（前面可能夹杂日志）"""
    dec = json.JSONDecoder()
    idx = text.find('{')
    while idx >= 0:
        try:
            doc, _ = dec.raw_decode(text[idx:])
            return doc if isinstance(doc, dict) else None
        except Exception:
            idx = text.find('{', idx + 1)
    return None


_SOCK_RE = re.compile(r'gotohp[^ ]*:(\d+)\s')


def socket_bytes(pid):
    """某个进程的 socket 累计流量（字节）；取不到返回 -1。

    macOS 的 netstat -v 会为每条连接打印累计收发字节（第 8 列），并带上
    持有该 socket 的进程名:pid。用它判断上传是否还在推进：数字在涨就是
    还在传（哪怕只有 140KB/s），长时间不动才是连接死了。
    """
    if not pid:
        return -1
    try:
        out = subprocess.run(['netstat', '-anv', '-p', 'tcp'],
                             capture_output=True, text=True,
                             errors='replace', timeout=15).stdout
    except Exception:
        return -1
    total = 0
    found = False
    for line in out.splitlines():
        m = _SOCK_RE.search(line)
        if not m or m.group(1) != str(pid):
            continue
        parts = line.split()
        if len(parts) > 7:
            try:
                total += int(parts[7])
                found = True
            except ValueError:
                pass
    return total if found else -1


# --------------------------------------------------------------------------
# 上传主循环
# --------------------------------------------------------------------------
class Uploader:
    def __init__(self, args, conn):
        self.args = args
        self.conn = conn
        self.total = 0
        self.done = 0
        self.ok = 0
        self.fail = 0
        self.skip = 0
        self.bytes_total = 0
        self.bytes_done = 0
        self.start = time.time()
        self.last_name = ''
        self.failures = []
        self.unfinished = []
        self.interrupted = False
        self.stop_flag = False
        self.use_color = OUT.use_color

    # ---- 状态栏 -------------------------------------------------------
    def status_text(self, batch_no, batch_total, pending_names):
        elapsed = time.time() - self.start
        ratio = (self.done / self.total) if self.total else 0.0
        remain_files = self.total - self.done
        remain_bytes = max(0, self.bytes_total - self.bytes_done)
        speed = (self.bytes_done / elapsed) if elapsed > 0 and self.bytes_done else 0
        eta = (remain_bytes / speed) if speed > 0 else None
        nxt = ''
        if pending_names:
            nxt = ' · 接下来: ' + ', '.join(pending_names[:2])
        text = (f'[{batch_no}/{batch_total} 批] {self.done}/{self.total} '
                f'({ratio * 100:.1f}%) {bar(ratio)} '
                f'✔{self.ok} ✘{self.fail} · 剩 {remain_files} 个 '
                f'· {human_size(speed)}/s · ETA {human_dur(eta)}'
                f' · {self.last_name or "启动中"}{nxt}')
        return C_DIM + text + C_RESET

    # ---- 看门狗阈值 -----------------------------------------------------
    @staticmethod
    def stall_limit(batch=None):
        """多久「一个字节都不动」就判定连接已死。

        注意这不是「多久传不完」：本机实测有些文件本身就要传 40~60 分钟
        （约 140KB/s），只要字节还在流动就该放行，只有连接彻底不动了才杀。
        """
        try:
            return int(os.environ.get('GU_STALL_SECONDS', '900'))
        except ValueError:
            return 900

    # ---- 单批 ---------------------------------------------------------
    def run_batch(self, batch, batch_no, batch_total):
        args = self.args
        cmd = [args.bin, 'upload', '--no-tui', '--log-level', 'debug',
               '--threads', str(args.threads)]
        if args.saver:
            cmd.append('--saver')
        cmd += [f['path'] for f in batch]

        head = (f'▶ 批次 {batch_no}/{batch_total} · {len(batch)} 个文件 · '
                f'{human_size(sum(f["size"] for f in batch))} · '
                f'首个: {os.path.basename(batch[0]["path"])}')
        OUT.line(C_BLUE + head + C_RESET)

        by_path = {f['path']: f for f in batch}
        pending = [f['name'] for f in batch]
        logged = set()
        stdout_chunks = []
        stderr_lines = []

        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True,
                                errors='replace', bufsize=1)

        def _read_stdout():
            try:
                for line in proc.stdout:
                    stdout_chunks.append(line)
            except Exception:
                pass

        t_out = threading.Thread(target=_read_stdout, daemon=True)
        t_out.start()

        stop_beat = threading.Event()

        def _heartbeat():
            while not stop_beat.wait(20):
                OUT.line(f'  {C_DIM}⏳ 仍在上传本批（已用 {human_dur(time.time() - self.start)}）'
                         f' 待完成: {", ".join(pending[:3]) if pending else "-"}{C_RESET}')
                OUT.set_status(self.status_text(batch_no, batch_total, pending))

        t_beat = threading.Thread(target=_heartbeat, daemon=True)
        t_beat.start()

        # 看门狗：判断「还有没有在传」。
        #
        # 关键点：不能只看「有没有文件完成」。本机实测有些文件本身就要传
        # 40~60 分钟（速度约 140KB/s），期间不会有任何文件完成事件 —— 按
        # 总耗时或按完成事件判死，会让这些文件永远重传不完（死循环）。
        # 真正的判据是 socket 上还有没有字节在流动：慢但在传就放行，
        # 长时间一个字节都不动才是连接死了。
        stall_limit = self.stall_limit(batch)
        stall_info = {'last_progress': time.time(), 'killed': False}

        def _watchdog():
            seen_done = self.done
            seen_bytes = self.bytes_done
            last_sock = -1
            while not stop_beat.wait(10):
                progressed = False
                if self.done != seen_done or self.bytes_done != seen_bytes:
                    seen_done = self.done
                    seen_bytes = self.bytes_done
                    progressed = True
                sock = socket_bytes(proc.pid)
                if sock >= 0:
                    if last_sock < 0 or sock > last_sock:
                        last_sock = sock
                        progressed = True
                if progressed:
                    stall_info['last_progress'] = time.time()
                    continue
                idle = time.time() - stall_info['last_progress']
                if idle > stall_limit:
                    stall_info['killed'] = True
                    OUT.line(f'  {C_RED}⛔ 看门狗：{human_dur(idle)} 没有任何字节流动，'
                             f'判定连接卡死，终止本批并标记为待重传{C_RESET}')
                    try:
                        proc.terminate()
                        proc.wait(timeout=10)
                    except Exception:
                        try:
                            proc.kill()
                        except Exception:
                            pass
                    return

        t_watch = None
        if not getattr(args, 'no_stall_watchdog', False):
            t_watch = threading.Thread(target=_watchdog, daemon=True)
            t_watch.start()

        last_beat = time.time()
        try:
            for line in proc.stderr:
                line = line.rstrip('\n')
                if not line:
                    continue
                msg = log_value(line, 'msg')
                path = log_value(line, 'path')
                if msg == 'upload success':
                    f = by_path.get(path)
                    name = os.path.basename(path) if path else '?'
                    size = f['size'] if f else 0
                    self.done += 1
                    self.ok += 1
                    self.bytes_done += size
                    self.last_name = name
                    if name in pending:
                        pending.remove(name)
                    logged.add(path)
                    record_upload(self.conn, path, name, size)
                    OUT.line(f'  {C_GREEN}✔{C_RESET} {now_hms()}  {name} '
                             f'{C_DIM}({human_size(size)}){C_RESET}')
                    OUT.set_status(self.status_text(batch_no, batch_total, pending))
                elif msg == 'upload error':
                    f = by_path.get(path)
                    name = os.path.basename(path) if path else '?'
                    size = f['size'] if f else 0
                    err = log_value(line, 'error') or '未知错误'
                    self.done += 1
                    self.fail += 1
                    self.bytes_done += size
                    self.last_name = name
                    if name in pending:
                        pending.remove(name)
                    logged.add(path)
                    self.failures.append((path, err))
                    OUT.line(f'  {C_RED}✘{C_RESET} {now_hms()}  {name} '
                             f'{C_DIM}({human_size(size)}){C_RESET} → {err[:120]}')
                    OUT.set_status(self.status_text(batch_no, batch_total, pending))
                elif msg in ('upload complete',):
                    continue
                else:
                    # 没识别出来的日志行：存到原始日志里；只有报错类的才打印
                    stderr_lines.append(line)
                    low = line.lower()
                    if ('panic' in low or 'fatal' in low
                            or 'level=error' in low or 'level=warn' in low):
                        OUT.line(f'  {C_YELLOW}!{C_RESET} {C_DIM}{line[:200]}{C_RESET}')
                        OUT.set_status(self.status_text(batch_no, batch_total, pending))
                now = time.time()
                if now - last_beat > 20:
                    last_beat = now
        except KeyboardInterrupt:
            self.interrupted = True
            raise
        finally:
            stop_beat.set()
            if proc.poll() is None:
                # 中断时别把 CLI 留成孤儿进程
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
            t_out.join(timeout=5)

        # 原始输出留档，方便排查
        raw_log = os.path.join(os.environ.get('TMPDIR', '/tmp').rstrip('/'),
                               f'sync_cli_batch_{batch_no:04d}.log')
        try:
            with open(raw_log, 'w', encoding='utf-8') as fh:
                fh.write('=== STDERR ===\n')
                fh.write('\n'.join(stderr_lines))
                fh.write('\n=== STDOUT ===\n')
                fh.write(''.join(stdout_chunks))
        except OSError:
            raw_log = ''
        if proc.returncode != 0:
            OUT.line(f'  {C_RED}✘ CLI 退出码 {proc.returncode}{C_RESET}'
                     f'{C_DIM}（原始输出: {raw_log}）{C_RESET}')
        if raw_log and (proc.returncode != 0 or self.fail):
            OUT.line(f'  {C_DIM}原始输出: {raw_log}{C_RESET}')

        # 汇总 JSON（可能带 mediaKey，也可能补上没打日志的结果）
        summary = parse_summary(''.join(stdout_chunks))
        if summary:
            for item in summary.get('results', []) or []:
                p = item.get('path')
                if not p:
                    continue
                if item.get('success'):
                    if p not in logged:
                        f = by_path.get(p)
                        size = f['size'] if f else 0
                        self.done += 1
                        self.ok += 1
                        self.bytes_done += size
                        self.last_name = os.path.basename(p)
                        logged.add(p)
                    if item.get('mediaKey'):
                        f = by_path.get(p)
                        record_upload(self.conn, p,
                                      os.path.basename(p),
                                      f['size'] if f else 0,
                                      item.get('mediaKey'))
                elif item.get('error'):
                    if p not in logged:
                        f = by_path.get(p)
                        size = f['size'] if f else 0
                        self.done += 1
                        self.fail += 1
                        self.bytes_done += size
                        self.last_name = os.path.basename(p)
                        logged.add(p)
                        self.failures.append((p, item.get('error')))
            skipped = summary.get('skipped', 0)
            if skipped:
                self.skip += skipped

        # 本批里既没成功也没报错的 = 没确认传完，按失败算
        skipped_left = summary.get('skipped', 0) if summary else 0
        for f in batch:
            if f['path'] in logged:
                continue
            self.done += 1
            if self.interrupted:
                # 用户中断：在传的文件算「未完成」，不算失败
                self.unfinished.append(f['path'])
                continue
            if skipped_left > 0:
                # CLI 认为它在相册里已经存在（跳过），不算失败
                skipped_left -= 1
                self.skip += 1
                continue
            self.fail += 1
            self.bytes_done += f['size']
            if stall_info['killed']:
                reason = (f'看门狗判定卡死（{human_dur(stall_limit)} 无进度），'
                          f'已终止批次，重跑可单独重传')
            else:
                reason = f'CLI 未返回结果（退出码 {proc.returncode}）'
            self.failures.append((f['path'], reason))

        try:
            self.conn.commit()
        except sqlite3.Error:
            pass

        # --prune：成功上传的本地文件删掉
        if args.prune:
            for f in batch:
                p = f['path']
                try:
                    row = self.conn.execute(
                        'SELECT media_key FROM uploads WHERE path=?', (p,)
                    ).fetchone()
                    if row and row[0] and os.path.exists(p):
                        os.remove(p)
                except Exception:
                    pass

        OUT.set_status(self.status_text(batch_no, batch_total, pending))


# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------
def main():
    ap = argparse.ArgumentParser(
        description='手动同步引擎：分批上传 + 实时日志 + 进度统计')
    ap.add_argument('--bin', default='', help='gotohp-cli 可执行文件')
    ap.add_argument('--db', default='', help='gphotos.db 路径')
    ap.add_argument('--dirs', nargs='+', required=True, help='要同步的目录')
    ap.add_argument('--threads', type=int, default=3)
    ap.add_argument('--batch', type=int, default=200, help='每批多少个文件')
    ap.add_argument('--saver', action='store_true', help='压缩画质（占配额）')
    ap.add_argument('--prune', action='store_true', help='上传成功后删除本地文件')
    ap.add_argument('--resync', action='store_true', help='忽略本地记录，全部重传')
    ap.add_argument('--verify-hash', action='store_true',
                    help='判断是否已传时校验 sha256（慢）')
    ap.add_argument('--no-stall-watchdog', action='store_true',
                    help='关闭批次看门狗（默认开启：长时间无进度就终止并标记重传）')
    ap.add_argument('--fail-log', default='', help='失败清单输出文件')
    ap.add_argument('--verbose', action='store_true', help='打印 CLI 的全部日志行')
    ap.add_argument('--mode', choices=['upload', 'unsupported'], default='upload',
                    help='upload=正常同步；unsupported=只统计「不会上传」的文件')
    ap.add_argument('--show-list', action='store_true',
                    help='unsupported 模式下打印明细')
    ap.add_argument('--out', default='', help='unsupported 模式下输出 reason<TAB>path 清单')
    args = ap.parse_args()

    if args.mode == 'unsupported':
        groups = scan_unsupported(args.dirs)
        titles = {
            'unsupported-ext': '格式不支持（音频、文档、压缩包等）',
            'too-small': '文件过小（<10KB）',
            'likely-rejected': '白名单内但 Google 实测会拒绝',
        }
        for reason in ('unsupported-ext', 'too-small', 'likely-rejected'):
            paths = groups[reason]
            if not args.show_list:
                print(f'{reason}={len(paths)}')
            if args.show_list and paths:
                print(f'【{titles[reason]}】 共 {len(paths)} 个')
                for p in paths:
                    print(f'    {p}')
                print()
        if args.out:
            with open(args.out, 'w', encoding='utf-8') as fh:
                for reason in ('unsupported-ext', 'too-small', 'likely-rejected'):
                    for p in groups[reason]:
                        fh.write(f'{reason}\t{p}\n')
        return 0

    if not args.bin or not args.db:
        ap.error('upload 模式需要 --bin 和 --db')

    conn = open_db(args.db)

    t0 = time.time()
    files = collect_files(args.dirs)
    scan_time = time.time() - t0

    if args.resync:
        done, todo = [], files
    else:
        done, todo = split_by_db(conn, files, verify_hash=args.verify_hash)

    total_bytes = sum(f['size'] for f in todo)

    OUT.line(C_DIM + '  ' + '-' * 60 + C_RESET)
    OUT.line(f'  扫描     : {len(files)} 个受支持文件（>10KB），用时 {scan_time:.1f}s')
    OUT.line(f'  已同步   : {C_GREEN}{len(done)}{C_RESET} 个 '
             f'{C_DIM}（本地记录，本次跳过）{C_RESET}')
    OUT.line(f'  待同步   : {C_BOLD}{C_YELLOW}{len(todo)}{C_RESET} 个 · '
             f'{human_size(total_bytes)}')
    OUT.line(C_DIM + '  ' + '-' * 60 + C_RESET)

    if not todo:
        OUT.line(C_GREEN + '  ✅ 没有待同步的文件，全部已完成。' + C_RESET)
        return 0

    up = Uploader(args, conn)
    up.total = len(todo)
    up.bytes_total = total_bytes

    batch_size = max(1, args.batch)
    batches = [todo[i:i + batch_size] for i in range(0, len(todo), batch_size)]
    total_batches = len(batches)

    OUT.line(f'  开始上传：{total_batches} 批 × 最多 {batch_size} 个文件，'
             f'并发 {args.threads}')
    OUT.line('')

    for i, batch in enumerate(batches, 1):
        if up.stop_flag:
            break
        try:
            up.run_batch(batch, i, total_batches)
        except KeyboardInterrupt:
            up.stop_flag = True
            OUT.line(C_YELLOW + '  ⚠️  已中断（Ctrl-C）' + C_RESET)
            break

    elapsed = time.time() - up.start
    speed = up.bytes_done / elapsed if elapsed > 0 else 0
    OUT.clear_status()
    try:
        conn.commit()
    except sqlite3.Error:
        pass

    OUT.line('')
    OUT.line(C_BOLD + '  ================ 结果 ================' + C_RESET)
    OUT.line(f'  待同步   : {up.total}')
    OUT.line(f'  成功     : {C_GREEN}{up.ok}{C_RESET}')
    OUT.line(f'  失败     : {"\033[31m" if up.fail else ""}{up.fail}'
             f'{C_RESET if up.fail else ""}')
    OUT.line(f'  跳过     : {up.skip}')
    if up.unfinished:
        OUT.line(f'  未完成   : {C_YELLOW}{len(up.unfinished)}{C_RESET} '
                 f'{C_DIM}（中断时还在传）{C_RESET}')
    OUT.line(f'  耗时     : {human_dur(elapsed)}')
    OUT.line(f'  平均速度 : {human_size(speed)}/s')
    OUT.line(f'  已同步总数: {len(done) + up.ok} / {len(files)}')

    if up.failures:
        OUT.line('')
        OUT.line(C_RED + f'  ⚠️ {len(up.failures)} 个文件失败，【不要】删除本地！' + C_RESET)
        for p, err in up.failures[:20]:
            OUT.line(f'     {os.path.basename(p)} → {err[:110]}')
        if len(up.failures) > 20:
            OUT.line(C_DIM + f'     ... 还有 {len(up.failures) - 20} 个' + C_RESET)
        if args.fail_log:
            with open(args.fail_log, 'w', encoding='utf-8') as fh:
                for p, err in up.failures:
                    fh.write(f'{p}\t{err}\n')
            OUT.line(C_DIM + f'  📄 失败清单: {args.fail_log}' + C_RESET)
        OUT.line(C_YELLOW + '  重跑本脚本即可只补传失败/未完成的文件。' + C_RESET)
    else:
        OUT.line('')
        if up.unfinished:
            OUT.line(C_YELLOW + f'  ⚠️ 有 {len(up.unfinished)} 个文件在中断时还没传完。'
                     + C_RESET)
            OUT.line(C_YELLOW + '  重跑 ./sync.sh 即可只补传这些。' + C_RESET)
        else:
            OUT.line(C_GREEN + '  ✅ 本次全部成功。' + C_RESET)

    return 1 if (up.failures or up.unfinished) else 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
