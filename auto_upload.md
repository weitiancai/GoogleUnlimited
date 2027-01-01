# auto_upload：给一个目录路径 → 登记 → 切分 → 拍平移入监控目录 → 自动上传

> **v2.3 · 2026-12-15 实跑校准版**
> 本版按一次真实全量跑批（47.33 GB / 8 个 mp4 / 100 个片段）逐条校准，把踩到的坑固化成了可执行的检查项。
> **macOS 实跑差异与本批踩到的坑见 §12；相对 v1 的改动见文末 §13 修订记录。**

用户只需提供**一个文件夹路径**。其余按本文档顺序执行，三步一条线，不要跳步。

```
<源目录>
  ├─[1] collect.py   → 逐文件写入远端 MySQL collect.menu（跨机去重账本）
  ├─[2] mp4split     → 原名（1）.mp4 / 原名（2）.mp4 …，校验通过后删原文件
  └─[3] move         → 拍平移入 watch_dirs.txt 里的监控目录
                          → GoogleUnlimited watcher 实时拾取，自动上传
```

---

## 0. 输入契约

| 参数 | 必填 | 默认 | 说明 |
|---|---|---|---|
| 源目录 | 是 | — | 用户给的文件夹绝对路径，可为任意盘 |
| 每段大小 | 否 | `500MB` | 传给 split 的 `size`，支持 `500MB` / `1.5GB` / `500,000,000` |
| 目标监控目录 | 否 | 见 §6 | 缺省取 `watch_dirs.txt` 里的 `Videos` 行 |

用户没说大小就用 `500MB`，不要反问。

**分组子目录不保留**（拍平）：源目录里的 `AVOP-260-U/`、`IPZ-621-UC/` 等分组目录**不会**在目标端重建，所有片段平铺进 `Videos\<源目录名>\`。分组信息保留在文件名里（`AVOP-260-U（1）.mp4`）。这是**有意设计**：实测确认效果满意，好处是同一个批次的所有片段在一个目录里，便于统一清理与去重。

---

## 1. 固定路径

| 名称 | 路径 |
|---|---|
| PY | `C:\Python312\python.exe` |
| COLLECT | `C:\Users\17119\GoogleUnlimited\collect-javcurl.py`（**现行**，对齐 javCurl_ai 口径）；`collect.py`（旧版，兼容保留） |
| COLLECT 凭据 | `MEDIA_DB_CONFIG` 指向的 `db_config.json`（**现行**）；`collect.local.json`（**不入库**，见 §1.0） |
| SPLIT（默认） | `C:\Users\17119\GoogleUnlimited\mp4split\split_folder.py` |
| SPLIT（多格式后备） | `C:\Users\17119\GoogleUnlimited\media-pipeline\split\split_folder.py`（随仓库分发；现役安装副本在 `C:\Users\17119\software\media-pipeline\split\`） |
| WATCH_DIRS | `C:\Users\17119\GoogleUnlimited\watch_dirs.txt` |
| WATCH_STATE | `C:\Users\17119\GoogleUnlimited\watcher_state.json` |
| WATCHER 启动 | `C:\Users\17119\GoogleUnlimited\GoogleUnlimited.bat silent` |
| **上传日志（真实来源）** | `C:\Users\17119\GoogleUnlimited\gphotos.db` → 表 `logs` |
| 上传结果台账 | `C:\Users\17119\GoogleUnlimited\gphotos.db` → 表 `uploads` |
| **下载完整性扫描** | `scan-download-status.py`（仓库根目录，§3.4 用） |
| **待上传清单** | `batch-file-plan.py`（§5.3 小文件坑，Step 2/2.4/3 共用口径） |
| **批次原件清理** | `cleanup-batch-sources.py` + `wait-cleanup-sources.sh`（上传确认后才删原件） |
| 实时上传进度 | `%TEMP%\gotohp-progress-*.json`（每个上传进程一个，用完即删） |

**两版 split 的差别**：默认版只认 `.mp4`；后备版支持 `mp4/mkv/avi/wmv/mov/ts/mpg`，参数（目录、大小、`--recursive`、`--dry-run`、`--keep-source`）完全一致。Step 2 会先探测扩展名再选。**后备版是自包含的一对**：`split_folder.py` 会从自己所在目录 `import mp4split`，所以 `media-pipeline\split\` 下的 `split_folder.py` 和 `mp4split.py` 必须一起用。

### 1.0 凭据从哪来（重要）

登记脚本的数据库口令**不在代码里**，解析优先级：**环境变量 > `MEDIA_DB_CONFIG` 指向的配置文件 > `collect.local.json` > 默认值**。

| 变量 | 对应字段 |
|---|---|
| `MEDIA_DB_USER` / `MEDIA_DB_PASS` | user / password |
| `MEDIA_DB_HOST` / `MEDIA_DB_PORT` / `MEDIA_DB_NAME` | host / port / database |
| `MEDIA_DB_CONFIG` | 整个 JSON 配置文件的路径（推荐指向 `javCurl_ai\db_config.json`） |

`collect.local.json` 放在 `collect.py` 同目录，已在 `.gitignore` 里：

```json
{ "user": "root", "password": "改成你的口令", "host": "1.2.3.4", "port": 3306, "database": "collect" }
```

> 这个仓库是**公开的**。口令一旦进 git 就等于公开——`git log -S` 能翻出来，raw.githubusercontent.com 无需登录就能取到。所以口令只放本地文件或环境变量，**永远不要写进被跟踪的源码或文档**。

> **口令会轮换**：服务端轮换口令后，本地留的旧口令会报 `1045 Access denied for user 'root'@'<你的出口IP>'`。
> **报错里那个 IP 是 MySQL 服务端看到的「客户端来源地址」，不是服务器地址，也不是谁提供的配置**——家宽/拨号出口 IP 会变，同一台机器两次报错里的 IP 可以完全不同。**看到这个 IP 不要去改配置里的 host**，要查的是口令（见 `MEDIA_DB_CONFIG`）。


**关于 `job_watch.log`**：它只是**交互模式**下控制台输出的重定向文件。`Write-Log()`（`WatchAndUpload.ps1:1231`）真正写的是 **SQLite `gphotos.db` 的 `logs` 表**，外加 `Write-Host`。silent 后台模式下没有控制台，所以 **`job_watch.log` 不会更新，这是正常现象，不是故障**。查日志一律用 `GoogleUnlimited.bat logs` 或直接查 SQLite。

---

## 2. 六条铁律

1. **顺序锁死**：先 `collect` → 再 `split` → 最后 `move`。先切后采的话原文件名已不存在，账本采不到；`move` 必须在 split 校验通过之后，半成品不进监控目录。
2. **split 失败不移动**：脚本校验不过会自己删片段、保留原文件。看到 `校验失败` 或 `失败：` 就停止后续步骤，把报错原文报给用户，不要手动搬文件。
3. **只往 `watch_dirs.txt` 里列出的目录搬**：那是 watcher 唯一的扫描范围（含子目录）。搬到别处不会上传。
4. **默认删原文件，且不可恢复**：`split_folder.py` 默认走 `src.unlink()`（永久删除），**不会**进回收站。脚本 docstring 里写的"送进回收站"只在显式加 `--trash` 时成立。要可恢复必须自己加 `--trash`，见 §9。**新批次建议直接用 `--keep-source`**：多占一份磁盘，但片段出问题还能从原件重切。
5. **拍平，不重建分组子目录**：见 §0。
6. **切完必须留台账**：切分后原件已不可恢复（铁律 4），片段再丢就是**永久**损失。Step 2 结束时写一份「文件名 + 大小 + SHA-1」清单（§5.4），Step 3 结束时按清单点数，差异必须报告。

---

## 3. Step 0：前置检查（必做）

把 `<SRC>` 换成用户给的路径（全程加引号，路径常带空格和中文）。

### 3.1 目录存在 + 媒体盘点（按扩展名）

```powershell
$py = 'C:\Python312\python.exe'
@'
import os, collections
src = r"<SRC>"
VID = {'.mp4','.mkv','.avi','.wmv','.mov','.ts','.m4v','.webm','.mpg','.mpeg'}
c = collections.Counter(); total = 0; others = collections.Counter()
for dp,dn,fn in os.walk(src):
    if '.mp4split_tmp' in dp: continue
    for n in fn:
        p = os.path.join(dp,n)
        e = os.path.splitext(n)[1].lower()
        if e in VID:
            c[e] += 1; total += os.path.getsize(p)
        else:
            others[e or '(no-ext)'] += 1
print("视频文件:", sum(c.values()), "| 按扩展名:", dict(c), "| 合计 %.2f GB" % (total/1024**3))
print("非视频统计:", dict(others))
'@ | & $py -
```

`os.walk` **包含隐藏文件**，所以 `.torrent` 会被统计到。但用 PowerShell 复核时要加 `-Force`：

```powershell
Get-ChildItem '<SRC>' -Recurse -File -Force | Group-Object Extension
```

> 漏掉 `-Force` 会以为文件"凭空消失"——`.torrent` 在本机带隐藏属性，`Get-ChildItem` 默认不显示。

### 3.2 磁盘余量

峰值占用 = **源目录总量 + 最大单文件大小 + 2 GB**（原文件逐个删除，片段逐个生成，不是同时存在两份全集）。

```powershell
@'
import os, shutil
src = r"<SRC>"
files = [os.path.join(dp,n) for dp,dn,fn in os.walk(src) for n in fn
         if os.path.splitext(n)[1].lower() in {'.mp4','.mkv','.avi','.wmv','.mov','.ts','.m4v','.mpg'}]
total = sum(os.path.getsize(f) for f in files)
big = max((os.path.getsize(f) for f in files), default=0)
free = shutil.disk_usage(os.path.splitdrive(src)[0] + os.sep).free
need = total + big + 2*1024**3
print("总量 %.1f GB | 最大单文件 %.1f GB | 需要 >= %.1f GB | 可用 %.1f GB | %s"
      % (total/1024**3, big/1024**3, need/1024**3, free/1024**3,
         "OK" if free >= need else "不足"))
'@ | & $py -
```

脚本自己也会按**单个文件**校验：`当前文件 × 1.05 + 2 GB`（`split_folder.py:188`），空间不足会等回收最多 900 秒再放弃。

### 3.3 watcher 是否活着

```powershell
$st = Get-Content 'C:\Users\17119\GoogleUnlimited\watcher_state.json' -Encoding UTF8 -Raw | ConvertFrom-Json
"pid=$($st.pid) phase=$($st.phase) updated=$($st.updated_at)"
tasklist /FI "PID eq $($st.pid)" /FO CSV /NH
```

**判活要三条一起看，`updated_at` 不能单独当死判据**：

| 判据 | 含义 |
|---|---|
| `tasklist` 里有该 pid | watcher 主进程还活着 |
| 有 `gotohp-cli-custom.exe` 子进程 | 正在传 |
| `%TEMP%\gotohp-progress-*.json` 的 `uploaded` 在涨 | 真的在传数据（服务端确认字节） |

> **`updated_at` 在上传过程中不会更新**：watcher 同步阻塞等待上传进程结束（`WatchAndUpload.ps1:1743` 一带），上传没结束就不回到心跳循环。所以"上传中 `updated_at` 停在旧时间"是正常现象。只有在**没有上传在跑**的情况下，`updated_at` 超过 1 分钟不变才说明进程已死。

watcher 死了就拉起（`silent` 自带 `-CheckRunning` 幂等保护，不会起两个实例）：

```powershell
& 'C:\Users\17119\GoogleUnlimited\GoogleUnlimited.bat' silent
Start-Sleep -Seconds 8
Get-Content 'C:\Users\17119\GoogleUnlimited\watcher_state.json' -Encoding UTF8 -Raw
```

拉起后 `phase` 会先变成 `scanning`（Phase 1 启动全量扫描，实测约 900 个文件），扫完才转 `watching`（Phase 2 实时监听）。**中途移入的文件两条路都覆盖**：全量扫描会捡到，实时事件也会捡到。

### 3.4 ⚠️ 源文件是否已下载完整（磁力 / 迅雷目录必查）

给一个**下载目录**（迅雷磁力下载的落盘目录，macOS 上实测是 `~/Movies`）时，Step 0 必须先分清
哪些文件下完了、哪些还在下。**没下完就跑切分，切出来的是残片；而且 §2 铁律 4 默认永久删除原文件，
会把还没下完的内容直接弄丢。**

判定用三个独立信号，逐级加严（工具：`scan-download-status.py`）：

| # | 信号 | 判据 |
|---|---|---|
| 1 | **种子元数据** | 迅雷把种子存成 `.<批次>/.magent_<uuid>.torrent`，`info.files[].length` 是每个文件的应有字节数。磁盘大小 == 声明长度 ⇒ 字节完整 |
| 2 | **客户端自报进度** | 同目录 `.*.js`：小文件是明文 JSON `{"subinfo1":{"checkedsize":N,"dlsize":N}}`；大文件是 base64 包装的 JSON，含 `FileSize` + `rqWrited`（区间列表，元素是 `[起始偏移, 长度]`） |
| 3 | **分片哈希校验** | `info.pieces` 是每 piece length 字节的 SHA-1 串接。**逐块重算比对**——这才是下载器判"下完了"的同一把尺子，字节数对上也不代表内容对 |

**判定以「主片」为准，不要看总量。** 种子常带广告/推广伴随文件（`javcall.com.mp4`、
`18+游戏大全...mp4`、地址 txt 等），客户端往往只抓主片，这些伴随文件永远下不来——
用"全部文件齐了"当完成条件，会把早就下完主片的批次永远判成"没下完"。

macOS 命令：

```bash
python3 scan-download-status.py --dir ~/Movies                 # 扫描并分类
python3 scan-download-status.py --dir ~/Movies --verify-pieces # 追加分片哈希校验（最硬的一道）
python3 scan-download-status.py --dir ~/Movies --complete-only # 只列可入库的批次
```

输出的批次状态：

| 状态 | 含义 | 处理 |
|---|---|---|
| `✅ 完成` | 主片字节数与种子一致 + 容器可解析（+ 分片哈希全对） | **可以走 Step 1–3** |
| `⏳ 下载中` | 主片还在增长 | 等，别动 |
| `⬜ 未开始` | 主片还没落盘 | 等，别动 |
| `📦 已入库` | 已按流程切分上传过（查 `uploads` 表 + `manifests/` 区分"已处理"和"未开始"） | 跳过 |
| `⚠️ 待确认` | 字节完整但容器解析失败 / 分片哈希不符 | 停下来报给用户 |

> **迅雷的下载临时文件**：迅雷在写盘前会先建随机名的临时文件（权限 `600`，如
> `Tz9ZK3Ajj8n_K6Tr.mp4`），这些**不是**完整影片。若它们落进 `watch_dirs.txt` 里的目录，
> watcher 会当成正常影片传上云。导入前用扫描器确认目录里没有这种文件。

---

## 4. Step 1：登记入库（collect-javcurl.py）

### 4.0 为什么换成 collect-javcurl.py（口径对齐 javCurl_ai）

跨机去重账本是远端 MySQL 的 `collect.menu` 表。`javCurl_ai`（meet-before）那套服务端读写的就是同一张表，
但比旧 `collect.py` 多了两列、多了番号归一化：

| 列 | 含义 | 旧 collect.py | collect-javcurl.py |
|---|---|---|---|
| `title` / `size` / `time` / `path` / `tag` | 原名 / 显示体积 / mtime / 所在目录 / 标签 | ✅ | ✅ |
| `f_size` | 文件字节数（数值） | ❌ | ✅ |
| `code_norm` | 归一化番号（`BDST-131.mp4` → `bdst131`） | ❌ | ✅ |

`code_norm` 才是**去重的实际依据**——服务端只按它查重（`MenuRepository.findByCodes`），
规则见 `javCurl_ai` 的 `util\CodeNormalizer.java`（紧缩 + 小写：`@` 后半段优先 → FC2 → 日期型番号 → 标准番号 → 去分隔符）。
`collect-javcurl.py` 是它的 Python 等价实现，可与服务端 `/api/crawler/check/batch` 逐条对拍验证。

> `javCurl_ai` 仓库里**没有** collect.py——它的 README 明写「⑤ 你下载种子 → 你自己的入库脚本写入 menu 表」。
> `collect-javcurl.py` 就是那个「自己的入库脚本」，只是按 javCurl_ai 的口径实现，保证两端对同一张表的理解一致。

登记**直连同一个 MySQL** 写 `menu`，不依赖 javCurl_ai 服务端在跑；服务端只当交叉验证口（只读）。

### 4.1 用法

路径**作为命令行参数**传入，新脚本不再从 stdin 读路径：

```bash
python3 collect-javcurl.py "<SRC>"                # 登记
python3 collect-javcurl.py "<SRC>" --dry-run      # 只查重、只打印，不写库
python3 collect-javcurl.py "<SRC>" --all-files    # 连封面图等非影片文件一起登记
```

```powershell
$env:PYTHONUTF8 = '1'
& 'C:\Python312\python.exe' 'C:\Users\17119\GoogleUnlimited\collect-javcurl.py' '<SRC>'
```

### 4.2 ⚠️ BOM 陷阱（仅旧版 collect.py）

新脚本走 argv，PowerShell 管道的 BOM 进不了业务字符串，这一步不再踩坑。旧版 `collect.py` 从 stdin 读路径，仍然会踩：

**PowerShell 7.6 的 `$OutputEncoding` 是带 BOM 的 UTF-8**，直接 `$src | python collect.py` 时，原生管道写给子进程 stdin 的首 3 字节是 `EF BB BF`，Python 读到的路径会变成 `\ufeffC:\Users\...`，于是报：

```
路径不存在或不是文件夹：﻿C:\Users\17119\Downloads\xxx
```

路径明明是对的却"不存在"，十有八九就是它。**bash 的 `printf` 没有这个问题**（bash 版命令可照旧用）。PowerShell 下用下面这条：

```powershell
$env:PYTHONUTF8 = '1'
@'
import subprocess, sys
src = r"<SRC>"
p = subprocess.run(
    [r"C:\Python312\python.exe", r"C:\Users\17119\GoogleUnlimited\collect.py"],
    input=src + "\n", text=True, encoding="utf-8",
    cwd=r"C:\Users\17119\GoogleUnlimited",
    capture_output=True,
)
sys.stdout.write(p.stdout)
if p.stderr.strip():
    sys.stderr.write("[stderr] " + p.stderr)
sys.exit(p.returncode)
'@ | & 'C:\Python312\python.exe' -
```

> 注意：`@'...'@ | & $py -` 这种"用管道喂 Python 源码"是**安全**的——Python 的分词器会自动剥掉源码开头的 BOM。而喂**数据**给 Python 时不会剥，所以 BOM 会进到业务字符串里。区别就在这。

### 4.3 期望输出

一次批量插入，打印一行 `✓ 成功插入 N 条数据`：

```
目标库: 124.70.184.102:3306/collect  用户=root
待登记 2 个文件（源目录 /Users/weimeng/Movies/AVOP-260-U）
✓ 成功插入 2 条数据
```

同名同目录已登记过时先打印 `同名同目录已入库，跳过 N 个`，再插入剩下的——**重跑同一目录是安全的**。

### 4.4 必须知道的五个事实（来自源码，实测）

- **只登记影片**：默认只收 `.mp4/.mkv/.avi/.wmv/.mov/.rmvb/.ts/.m4v/.flv/.iso/.mpg/.mpeg/.webm`，
  同目录的封面图、字幕、`.torrent` 会跳过并打印 `跳过非影片文件 N 个`（要一并登记加 `--all-files`）。
  旧版 `collect.py` 是"目录里所有文件都插库"，口径比这张表宽松，容易污染去重账本。
- **同名同目录才跳过（文件级）**：插入前按 `title` + `path` 查 `menu`，已登记过的跳过。所以同一目录**重跑安全**，不会插第二遍。
  番号相同但文件名不同的（`BDST-131.mp4` 与 `bdst131.mp4`）**会各占一行**——这是刻意的：既有历史数据里同番号就有多行
  （`pppd-682-C.mp4` / `pppd-682-C（1）.mp4` / `pppd-682-C（11）.mp4` 三行同番号），说明 `menu` 是**文件级**记录，
  `code_norm` 只是给服务端按番号查重用的辅助列。
- **`path` 列存的是文件的所在目录**，不是文件全路径。查账本要用 `WHERE path LIKE '<源目录>%'`（`=` 查不到）。同一台机器的 id 是递增的，但**多个采集端共用一张表**（见过 `/Users/weimeng/...` 的 Mac 行混在 Windows 的 id 序列里），所以按 id 区间清理时务必逐行核对 `path`。
- **写库失败不阻断流程**：连不上库时打印 `✗ 连不上数据库 ...` 和排查建议，退出码非 0，由调用方决定是否继续（后续切分/上传不依赖数据库也能走通）。
- **`1045 Access denied` 里那个 IP 是客户端出口地址**，不是服务器地址，也不是谁给的配置——出口 IP 会变，两次报错里的 IP 可以完全不同（实测同一台机器先报 `root'@'180.178.252.186`，几分钟后再报 `root'@'115.206.170.228'`）。**要改的是口令，不是 host**：用 `MEDIA_DB_CONFIG` 指向最新的 `db_config.json` 即可。

### 4.5 可选核对（只读）

`collect.py` 有 `if __name__ == '__main__':` 守卫，被 import 时不会进入交互循环，所以可以直接 `from collect import DB_CONFIG` 取配置——口令不落在命令里：

```powershell
@'
import sys, pymysql
sys.path.insert(0, r"C:\Users\17119\GoogleUnlimited")
from collect import DB_CONFIG
c = pymysql.connect(host=DB_CONFIG["host"], port=int(DB_CONFIG.get("port",3306)),
                     user=DB_CONFIG["user"], password=DB_CONFIG.get("password",""),
                     database=DB_CONFIG.get("database","collect"),
                     connect_timeout=8, charset="utf8mb4")
cur = c.cursor()
prefix = r"<SRC>"
# MySQL 的 LIKE 把反斜杠当转义符，Windows 路径必须先把 \ 写成 \\
cur.execute("SELECT COUNT(*) FROM menu WHERE path LIKE %s", (prefix.replace("\\", "\\\\") + "%",))
print("本目录已登记行数:", cur.fetchone()[0])
c.close()
'@ | & 'C:\Python312\python.exe' -
```

> `menu.path` 存的是文件的**所在目录**（`os.path.dirname`），不是文件全路径，所以要按前缀查。而且 **MySQL 的 `LIKE` 把反斜杠当转义符**——`LIKE 'C:\Users\...\%'` 里的 `\%` 是"字面量百分号"，不是通配符，结果恒为 0。必须先把路径里的 `\` 写成 `\\` 再拼 `%`（上面的写法），或者改用 `LEFT(path, LEN(prefix)) = prefix`。这是本节早先版本的两个 bug，已修。

---

## 5. Step 2：mp4split 切分（默认 500MB，删原文件）

### 5.1 选脚本

看 Step 0 的扩展名统计：

- 只有 `.mp4` → 用默认 `GoogleUnlimited\mp4split\split_folder.py`
- 出现 `.avi/.wmv/.mkv/.mov/.ts/...` → 用后备 `media-pipeline\split\split_folder.py`（同名片段归档语义相同），或在告知用户后只处理 mp4

### 5.2 先演练，再真跑

```powershell
$env:PYTHONUTF8 = '1'
# 演练：只列计划，不动任何文件
& 'C:\Python312\python.exe' 'C:\Users\17119\GoogleUnlimited\mp4split\split_folder.py' '<SRC>' 500MB --recursive --dry-run

# 真跑（校验通过后【永久删除】原文件）
& 'C:\Python312\python.exe' 'C:\Users\17119\GoogleUnlimited\mp4split\split_folder.py' '<SRC>' 500MB --recursive
```

- 片段落在**原文件同目录**：`原名（1）.mp4`、`原名（2）.mp4` …（全角括号）；源文件小于目标的只保留原样不切。
- 已经切过的片段（文件名以 `（数字）` 结尾）和 `.mp4split_tmp` 临时目录会被自动跳过，重跑安全。
- 脚本自带完整性校验：段数 ≥2、每段可读、总时长偏差 ≤3%，任一条不过就删片段、留原文件。
- 输出里认这几句：`完成：N 段，合计 ...`、`原文件已删除，释放 ... MB`；出现 `校验失败` / `失败：` 就必须停下来。
- **速度参考**：流复制（`-c copy`）实测约 **250 MB/s**（47.33 GB 用时 188.7 秒）。GB 级批次大约 3 分钟，不用干等。

### 5.3 切完核对

```powershell
@'
import os, collections, re
src = r"<SRC>"
seg = re.compile(r"[（(]\d+[）)]$")
segments, sources = [], []
for dp,dn,fn in os.walk(src):
    if '.mp4split_tmp' in dp: continue
    for n in fn:
        p = os.path.join(dp,n)
        if not n.lower().endswith(('.mp4','.mkv','.avi','.wmv','.mov','.ts','.mpg')): continue
        (segments if seg.search(os.path.splitext(n)[0]) else sources).append(p)
print("片段:", len(segments), "| 未切/残留原件:", len(sources))
for p in sources[:10]: print("   残留:", p)
print("片段总体积: %.2f GB" % (sum(os.path.getsize(p) for p in segments)/1024**3))
'@ | & 'C:\Python312\python.exe' -
```

`未切/残留原件` 应为 0（除非有文件本身小于目标或单段无法切，需逐条说明）。同时确认没有 `.mp4split_tmp` 残留目录。

> ### ⚠️ 小于目标大小的文件：切分脚本会**跳过**，但它仍然是交付物
>
> 源文件小于 `500MB` 时 mp4split 打印「跳过：未超过目标 500.0 MB」并**保持原名不切**。
> 它没有 `（N）` 后缀，所以**只按 `（N）` 挑片段的搬运逻辑会把它整个漏掉**——
> 实测踩到过：单文件 7.7 MB 的批次，登记进库了、切分跳过了、搬运搬了 0 个文件，
> 台账 0 行，**这个文件在云端根本不存在**。
>
> 所以"待上传清单"的口径必须是：**切出来的片段 + 未切分的小文件**。
> 区分办法：不是片段、且**没有**同名片段系列（`X.mp4` ↔ `X（1）.mp4`）的，
> 就是未切分的小文件；有同名片段系列的才是被切过的原件（`--keep-source` 模式下留在原地）。
>
> macOS 上由 `batch-file-plan.py` 统一实现，Step 2 核对 / 台账 / 搬运三处共用同一口径。
> **台账是待上传清单的唯一真相**：搬运按台账走，不重新扫目录——片段一旦搬走，
> 源目录里的原件就长得像"小文件"，重新分类会把同一份内容上传两遍。

### 5.4 写片段台账（丢失可定位）

原件已被删除，片段再丢就是永久损失。所以切完立刻留一份清单，之后任何时候都能**算出少了哪几个**。

```powershell
$env:PYTHONUTF8 = '1'
@'
import os, hashlib, csv, datetime
src = r"<SRC>"
manifest_dir = r"C:\Users\17119\GoogleUnlimited\manifests"
os.makedirs(manifest_dir, exist_ok=True)
batch = os.path.basename(src.rstrip('\\'))
out = os.path.join(manifest_dir, batch + ".csv")
rows = []
for dp,dn,fn in os.walk(src):
    if '.mp4split_tmp' in dp: continue
    for n in sorted(fn):
        p = os.path.join(dp,n)
        if not n.lower().endswith(('.mp4','.mkv','.avi','.wmv','.mov','.ts','.mpg')): continue
        h = hashlib.sha1()
        with open(p,'rb') as f:
            for chunk in iter(lambda: f.read(8*1024*1024), b''):
                h.update(chunk)
        rows.append((n, os.path.getsize(p), h.hexdigest(), os.path.relpath(p, src)))
with open(out,'w',newline='',encoding='utf-8-sig') as f:
    w = csv.writer(f); w.writerow(["name","size","sha1","relpath"]); w.writerows(rows)
print("台账:", out, "| 片段数:", len(rows))
'@ | & 'C:\Python312\python.exe' -
```

台账落在 `GoogleUnlimited\manifests\<批次名>.csv`（UTF-8 BOM，Excel 可直接打开）。SHA-1 用分块读，47 GB 大约 1–2 分钟。

**后续随时可以核对**（把 `BATCH` 改成批次名）：

```powershell
@'
import os, csv
BATCH = "<批次名>"
man = r"C:\Users\17119\GoogleUnlimited\manifests\%s.csv" % BATCH
dst = r"C:\Users\17119\Videos\%s" % BATCH
if not os.path.exists(man):
    print("台账不存在:", man); raise SystemExit(1)
rows = list(csv.DictReader(open(man, encoding='utf-8-sig')))
have = set(os.listdir(dst)) if os.path.isdir(dst) else set()
missing = [r["name"] for r in rows if r["name"] not in have]
print("台账 %d | 现存 %d | 缺失 %d" % (len(rows), len(have), len(missing)))
for m in missing[:20]: print("   缺失:", m)
'@ | & 'C:\Python312\python.exe' -
```

> 不要把批次名当命令行参数传（`<批次名>` 会被 PowerShell 当成重定向符）。直接改代码里的 `BATCH` 最稳。

---

## 6. Step 3：拍平移入 `watch_dirs.txt` 指定的目录

### 6.1 选定目标目录

读 `C:\Users\17119\GoogleUnlimited\watch_dirs.txt`：忽略 `#` 注释行，取绝对路径行。

- 正常情况两行：`C:\Users\17119\Pictures`、`C:\Users\17119\Videos`。**默认选 `Videos`**。
- 只有一行 → 就用那行。
- 自定义监控目录时，可能只是别的盘路径，同样直接用它。
- 都不存在/为空 → 停手，告诉用户先在 `watch_dirs.txt` 配目录并重启 watcher。

### 6.2 移动（建批次子目录，拍平，重名即停）

在目标目录下用**源目录名**建一个批次子目录，避免与已上传文件撞名、也便于日后清理；**但不再重建源目录下的分组子目录**：

```powershell
@'
import os, shutil, re
src = r"<SRC>"
dst_root = r"C:\Users\17119\Videos"          # ← 按 §6.1 选定
dst = os.path.join(dst_root, os.path.basename(src.rstrip('\\/')))
seg = re.compile(r"[（(]\d+[）)]$")
VID = ('.mp4','.mkv','.avi','.wmv','.mov','.ts','.m4v','.mpg')
plan = []
for dp,dn,fn in os.walk(src):
    if '.mp4split_tmp' in dp: continue
    for n in fn:
        if n.lower().endswith(VID) and seg.search(os.path.splitext(n)[0]):
            plan.append(os.path.join(dp,n))
clash = [p for p in plan if os.path.exists(os.path.join(dst, os.path.basename(p)))]
if clash:
    print("[STOP] 目标已存在同名文件，先人工确认:", len(clash)); [print("  ", x) for x in clash[:10]]
else:
    os.makedirs(dst, exist_ok=True)
    for p in plan: shutil.move(p, os.path.join(dst, os.path.basename(p)))
    print("移入 %d 个片段 -> %s" % (len(plan), dst))
'@ | & 'C:\Python312\python.exe' -
```

- 同名冲突**不要自动覆盖**：停下来让用户决定（大小相同多半是重复，可删源；不同则改名）。
- 移动完成后，源目录应只剩非视频文件（本例是 8 个隐藏的 `.torrent`）——用 `Get-ChildItem -Force` 复核，别漏看隐藏文件。

### 6.3 确认 watcher 拾取并开始上传

watcher 用 `FileSystemWatcher` 监听监控目录（`IncludeSubdirectories=true`），`Created/Changed/Renamed` 触发 `Process-WatchEvent`，收到新文件后自己排队上传，**不需要重启**。

**三个判据**（任一即可判定链路通了）：

```powershell
# 判据 1：watcher_state 的 current_file 是本批文件之一
Get-Content 'C:\Users\17119\GoogleUnlimited\watcher_state.json' -Encoding UTF8 -Raw

# 判据 2：进度文件的 uploaded 在涨（服务端确认字节，不是估算）
Get-ChildItem ([System.IO.Path]::GetTempPath()) -Filter 'gotohp-progress-*.json' -Force |
  Where-Object { $_.LastWriteTime -gt (Get-Date).AddMinutes(-5) } |
  ForEach-Object { Get-Content $_.FullName -Encoding UTF8 -Raw }

# 判据 3：SQLite 日志出现 SUCCESS 行
@'
import sqlite3
con = sqlite3.connect(r"C:\Users\17119\GoogleUnlimited\gphotos.db")
for r in con.execute("SELECT timestamp, level, message FROM logs ORDER BY id DESC LIMIT 8"):
    print("[%s] %s" % (r[1], r[2]))
'@ | & 'C:\Python312\python.exe' -
```

或直接 `& 'C:\Users\17119\GoogleUnlimited\GoogleUnlimited.bat' logs`（等价于查 `logs` 表最后 30 条）。

> `watcher_state.json` 的 `total` / `queue_remaining` **长期为 0**，这是正常的——上传队列只存在于 watcher 内存里，不落盘。不要拿它判断"有没有任务"。

---

## 7. 验收清单

| 检查 | 命令 | 期望 |
|---|---|---|
| Step 1 | 登记脚本输出 | 一行 `✓ 成功插入 N 条数据`（或已告知写库失败） |
| Step 1 | BOM 检查 | 输出里**不能**出现 `路径不存在或不是文件夹` |
| Step 1 | 去重核对 | `menu` 里该番号的行数 = 1（`code_norm` 去重，重跑不重复插） |
| Step 2 | §5.3 核对脚本 | 片段数 = 预期段数；`未切/残留原件` = 0；无 `.mp4split_tmp` |
| Step 2 | 切分输出 | 8/8 成功、`失败 0`、各文件总时长偏差 ≤3% |
| Step 2 | §5.4 台账 | `manifests\<批次名>.csv` 生成，行数 = 片段数 |
| Step 3 移动 | 目标批次目录 | 片段数 = Step 2 片段数，0 丢失；无非 mp4 混进 |
| Step 3 移动 | §5.4 核对脚本 | 台账数 = 现存数，缺失 0 |
| watcher | `tasklist` + 进度文件 | pid 存活；`uploaded` 在涨 |
| 上传启动 | SQLite `logs` | 出现 `SUCCESS \| <片段名> (...)` |
| 上传完成 | SQLite `uploads` | 记录数 = 片段总数（见下） |
| **上传期间** | §5.4 核对脚本（重复跑） | 片段数只减不增；减少的必须是已 SUCCESS 的那批 |
| 源目录 | `Get-ChildItem -Force` | 只剩非视频文件；无 `.mp4split_tmp`；无视频 |
| **Step 0** | **§3.4 下载完整性** | 源文件状态 = `✅ 完成`（字节数对种子 + 容器可解析 + 分片哈希全对）；下载中的文件一个都不能碰 |

**统计本批次已上传完成数**（最准的验收口径）：

```powershell
@'
import sqlite3
batch = "<批次目录名>"          # 如 20261215-mianmomeng
con = sqlite3.connect(r"C:\Users\17119\GoogleUnlimited\gphotos.db")
n = con.execute("SELECT COUNT(*) FROM uploads WHERE path LIKE ?", ("%"+batch+"%",)).fetchone()[0]
print("本批次已上传完成: %d" % n)
'@ | & 'C:\Python312\python.exe' -
```

---

## 8. 故障排查

| 现象 | 原因 | 处置 |
|---|---|---|
| 批次导入完"0 段已移入"，但源文件明明有 | **源文件小于分段阈值**，mp4split 跳过不改名，旧版搬运逻辑只挑 `（N）` 片段，把小文件漏了 | 用新版 `import-batch.sh`（§5.3 小文件坑）；已漏的批次重跑一次即可 |
| 废纸篓里的文件 `ls` 得到 "Operation not permitted" | macOS 保护**废纸篓的目录列举**，但**已知路径直接访问是通的** | 用台账里的文件名逐个探测，别去枚举目录；`purge-vlog-trash.sh` / `cleanup-batch-sources.py --purge` 就是这么做的 |
| `collect.py` 报 `路径不存在或不是文件夹`（路径看着完全正确） | **PowerShell 管道 BOM**，路径前多了 `\ufeff` | 换 §4.2 的 Python subprocess 写法；bash 下用 `printf` 即可 |
| `collect.py` 中文路径乱码/找不到目录 | stdin 编码非 UTF-8 | 加 `PYTHONUTF8=1`（§4.2） |
| `collect.py` 卡在 `请输入文件夹路径` | 没用管道喂路径，或路径含空格被拆 | 整段复制 §4.2 命令；路径用双引号 |
| `✗ 连不上数据库` | 云 MySQL 3306 不通 / 安全组 | 照脚本内的 4 条建议排查；可先跳过登记继续后续步骤，下次补采 |
| `1045 Access denied for user 'root'@'<某个IP>'` | **口令过期**，不是 IP 白名单问题——报错里的 IP 是客户端出口地址，会变 | 用 `MEDIA_DB_CONFIG` 指向最新的 `db_config.json`；不要去改 host |
| `collect-javcurl.py` 报 `缺少依赖 pymysql` | 解释器没装 pymysql | `python3 -m pip install pymysql` |
| `collect.py` 报 `No module named 'mysql'` | 解释器不是 `C:\Python312` 或装了空壳 `mysql` 包 | 用 `C:\Python312\python.exe`；缺包装 `mysql-connector-python` / `pymysql` |
| split 报 `不是有效文件夹` | 路径带引号被当字面量或拖尾空格 | 传参时不要包含外层引号；用 `--recursive` 覆盖子目录 |
| split 显示 `完成：N 段` 但 `未切/残留原件`>0 | 文件小于目标或源不是有效视频 | 正常保留；逐个汇报给用户 |
| split 中途 `空间不足` | 原文件与片段并存 + 360 把删除重定向到回收站 | 脚本会等空间回收（最多 900s）；仍不足就清空回收站或腾盘后续跑 |
| 切完发现原文件没了且**回收站里也没有** | 默认走 `unlink()` 永久删除 | 这就是预期行为（铁律 4）；下次要可恢复就加 `--trash` |
| `job_watch.log` 一直不更新 | silent 模式无控制台，日志在 SQLite | 查 `gphotos.db` 的 `logs` 表，或 `GoogleUnlimited.bat logs`（**不是故障**） |
| `watcher_state.json` 的 `updated_at` 停住不动 | 上传中同步阻塞，心跳没机会跑 | 看 pid + 进度文件判断（§3.3）；没在上传时才按"死了"处理 |
| `watcher_state.json` 的 `total` / `queue_remaining` 恒为 0 | 队列只在内存，不落盘 | 正常；以 `current_file` 和进度文件为准 |
| 源目录"少了" `.torrent` 文件 | `.torrent` 带隐藏属性，默认不显示 | `Get-ChildItem -Force` 复核 |
| 移完日志无反应 | watcher 已死 / 目标目录不在 watch_dirs / 搬错盘 | 拉起 watcher；核对 `watch_dirs.txt` 与目标路径一致 |
| 片段被改名或出现 `*.dupkeep` | 之前去重流程的产物 | 忽略；不影响本次 |
| `.mp4split_tmp` 目录残留 | 上次异常中断 | 确认里面无有用文件后删除该目录再重跑 |
| **监控目录里的片段数量悄悄变少** | 原件已被删除（铁律 4），片段再丢=永久损失。实测踩到：100 段移入后变 95 段，丢的 5 段不在磁盘、不在回收站、无任何日志（watcher / SQLite / journal 都没有），watcher 与 gotohp 引擎代码里都没有删媒体文件的路径 | ① 立刻跑 §5.4 核对脚本，定位丢了哪几个 ② 对照 SQLite `logs`：**没有 SUCCESS 记录却消失**=上传前就被删；有 SUCCESS 记录却消失=上传后被删 ③ 检查 `gotohp.config` 的 `delete_from_host`（为 true 时引擎会删本地副本）④ 检查 360 / 清理类常驻进程 ⑤ 要坐实执行者需**管理员**权限读 USN 日志：`fsutil usn readjournal C: csv`（非管理员报 `Error 5: Access is denied`） |
| 片段没上传就被删，且查不到执行者 | 同上，可能是文件过滤器 / 清理工具在扫描目录后清理 | 兜底：下批改用 `--keep-source`（§9），原件不删，片段丢了还能从原件重切 |
| **公开仓库里出现明文口令** | 本仓库是公开的，git 历史里的口令任何人可读（`raw.githubusercontent.com/<repo>/<branch>/<file>` 免登录） | ①**立刻改口令** ②云安全组把 3306 限制到本机 IP，别对 0.0.0.0 开放 ③用 `git filter-repo` 清历史再强推 ④之后凭据只走环境变量或 gitignore 的本地文件（§1.0）。**改口令比清历史更急**：历史清掉了，旧口令仍然有效 |

---

## 9. 可选变体

```powershell
# 只看不做：只演练 split，不调 collect、不移动
& $py '...\mp4split\split_folder.py' '<SRC>' 500MB --recursive --dry-run

# 保留原文件（不删源）——新批次首选
& $py '...\mp4split\split_folder.py' '<SRC>' 500MB --recursive --keep-source

# 原文件删进回收站（可恢复，不是永久删除）
& $py '...\mp4split\split_folder.py' '<SRC>' 500MB --recursive --trash

# 只登记、不切分
# bash: printf '%s\n' "<SRC>" | PYTHONUTF8=1 C:/Python312/python.exe collect.py
# PowerShell: 见 §4.2
```

上传完成后若要清理本地已上传副本（释放空间），用 `media-pipeline\tools\purge_uploaded.py`（随仓库分发；现役安装副本在 `C:\Users\17119\software\media-pipeline\tools\`），先跑无参预览，再 `--yes --empty-bin`，**不要手删监控目录里的文件**。

---

## 10. 与 media-pipeline 的分工

| | auto_upload.md（本文档） | media-pipeline |
|---|---|---|
| 定位 | 用户给目录 → 一条线做完登记/切分/搬入监控目录 | 完整编排器：跨机去重、登记时机控制、上传兜底、巡检 |
| 去重 | 依赖 `collect.py`（只插不查） | `collector.py` 查重 + 复核 + `.dupkeep` |
| 适用 | 一次性处理新鲜目录 | 多台机器协作、长期运维 |

两者可同时存在：本文档只管「把东西送进去」，上传之后的运维交给 GoogleUnlimited 与 media-pipeline。

---

## 11. 速率与耗时速查

| 环节 | 实测速率 | 47.31 GB 批次耗时 |
|---|---|---|
| 切分（`-c copy` 流复制） | ~250 MB/s | ~3 分钟 |
| 切割分上传（经本机代理 `127.0.0.1:7897`） | ~3.0 MB/s（2.9–3.3） | **~4.5 小时**（100 段 × ~150 秒） |

估算公式：`上传时长(小时) ≈ 总量(MB) / 3 / 3600`。上传是 watcher 单线程串行，批量越大总时长线性增长。

**macOS 实测要按更保守的值估**：同一代理链路下，2026-12-15 那批稳态只有 **~1.4 ~ 1.8 MB/s**（单段在 312 KB/s ~ 1.1 MB/s 之间大幅波动，慢连接占比高）。32 GB 批次实际跑了 5.5 ~ 10 小时。**用 3.0 MB/s 估算会乐观一倍**。实时速率用 `./batch-status.sh <批次名>` 看，详见 §12.6 / §12.9。

---

## 12. macOS（Darwin）适配说明

本节全部来自 2026-12-15 在 macOS 26.7.3 / arm64 上实跑「32.21 GB / 5 个 mp4 / 69 片段」这一批的记录。正文各节写的是 Windows 版的路径与命令，这里只列**两边不一样**的地方和这一批实际踩到的坑。

### 12.1 命令与工具差异速查

| 事项 | Windows | macOS |
|---|---|---|
| 文件监听 | `inotifywait` | `fswatch`（brew install fswatch） |
| 给命令设超时 | `Start-Sleep` / `Wait-Process` | **没有 `timeout` 命令** |
| 取文件大小 | `stat -c%s` | **`stat -f%z`**（BSD 语法） |
| 进程锁 | 无需 | **没有 `flock`**，要互斥用 `mkdir` 原子锁 |
| 路径分隔 / 裁剪 | `\` / `rstrip('\')` | `/` / **`rstrip('/\\')`** |
| 给脚本喂路径的 BOM 陷阱 | 有（§4.2） | **没有**，bash 管道用 `printf` 即可 |
| 上传代理 | 系统代理 | **必须走 `http://127.0.0.1:7897`** |
| 下载完整性扫描 | 无此步 | **`python3 scan-download-status.py --dir ~/Movies --verify-pieces`**（§3.4）；迅雷落盘目录是 `~/Movies` |
| 切分/搬运/清理 | 手写脚本 | **`import-batch.sh`**（Step 2 核对+台账+搬运）、**`batch-file-plan.py`**（待上传清单口径）、**`cleanup-batch-sources.py`**（三重确认后才删原件） |

### 12.2 坑 1：Phase 2 与 sweep 会把同一个文件上传两次

**现象**：片段搬进监控目录后，`ps` 里出现**两个** gotohp 进程，传的是同一个文件。

**根因**：`invoke_upload` 有两个彼此独立的入口——

- Phase 2 的 fswatch 事件分支（文件一搬进来就触发）
- 每 30 秒一次的周期性 sweep 分支（扫目录，把 `is_uploaded == false` 的补上）

`is_uploaded()` 只知道**已经传完**的文件。正在传的文件在 `uploads` 表里还没有记录，于是 sweep 分支会把它当成漏网文件再传一遍。后果：**同一份内容进相册两次**，代理带宽被两个进程平分。

**处置**：分两层，两层都要。

**① 进程扫描（`upload_in_flight()`）**：比对在跑的 gotohp 进程命令行里是否含该路径，命中就记一条 `Upload already in flight, skipping duplicate` 并跳过。

**② 原子锁（`claim_upload_slot()` / `release_upload_slot()`）**：**光靠 ① 挡不住**——两条分支可能在**同一秒**到达同一个文件，双双看到「没有上传在跑」，然后各起一个进程。实测抓到过：两个 gotohp 进程的启动时间戳完全相同（`22:09:26`），同一文件传了两遍。

原子锁用 `mkdir` 实现（目录创建是原子操作），按路径哈希建锁目录：

- `mkdir` 成功 → 拿到上传权，继续
- `mkdir` 失败 → 另一条分支已拿到，跳过，记 `Upload slot taken by another branch, skipping`
- 锁里记录调用方 shell 的 PID；该 shell 随 `invoke_upload` 返回而退出，所以被 kill 留下的**残留锁会被下一轮自动识别为 stale 并回收**（`kill -0` 判活）
- 锁目录 `.upload_locks/`，已加进 `.gitignore`

改完**必须重启 watcher**才生效（§3.3）。

验证——同一时刻只应有一个上传进程，且锁目录里最多一个锁：

```bash
pgrep -f "gotohp-cli-custom upload" | wc -l          # 期望 1
ls -1 .upload_locks/ | wc -l                         # 期望 ≤ 1
```

**历史影响排查**：修好之前传过的文件，有一部分在相册里留下了重复副本。本机统计（按批次台账过滤文件名，文件名在本批内唯一）：

```bash
sqlite3 gphotos.db "SELECT message FROM logs WHERE level='OK' AND message LIKE 'SUCCESS | %';"
```

2026-12-16 那批 147 个已传文件里 129 个传了两遍，上一批 13 个——共 142 次重复上传。**服务端是否真的存了两份取决于 gotohp 自身的查重行为**，本机无法确认，需要在相册里抽查。

### 12.3 坑 2：`--keep-source` 与 §5.4 台账脚本冲突

**现象**：按 §5.4 原样写台账，验收时永远报「缺失 5 个」。

**根因**：§5.4 的脚本收录目录下**所有**视频文件。用 `--keep-source` 时原件还在原地，5 个原件也被写进了台账；等片段搬走、原件仍留在源目录，核对脚本对照的是**目标目录**，于是这 5 个原件永远显示缺失。

**处置**：台账只收**片段**，用 §5.3 同一个分段正则过滤：

```python
seg = re.compile(r"[（(]\d+[）)]$")
...
if not seg.search(os.path.splitext(n)[0]):
    continue          # 跳过原件，只收片段
```

这样「台账数 = 片段数 = 目标目录现存数」才成立。

### 12.4 坑 3：§5.3 核对脚本要在**目标目录**跑

`--keep-source` + 拍平搬运之后，源目录里已经没有片段了（全部搬走），只剩原件。在源目录跑 §5.3 必然得到「片段: 0 | 未切/残留原件: 5」——**这不是失败，是正常**。片段数要在目标批次目录上跑，残留原件数才在源目录上跑。

### 12.5 坑 4：launchd 把日志吞了，「没日志」不等于「没在跑」

`~/Library/LaunchAgents/com.googleunlimited.watcher.plist` 里 stdout/stderr 指向 `/dev/null`，所以日志长时间不动是**假象**。判活要看进程和字节，不是看日志时间戳：

```bash
ps -eo pid,etime,command | grep "google-unlimited.sh watch" | grep -v grep
launchctl list | grep com.googleunlimited
```

上传是否在推进，看 SQLite `logs` 表的 SUCCESS 行（§6.3 判据 3），或看 socket 字节（§12.6）。

### 12.6 怎么测实时速率

macOS 没有 `ss`，用 `netstat -anv -p tcp` 第 8 列的累计字节：

```bash
GP=$(pgrep -f "gotohp-cli-custom upload" | head -1)
netstat -anv -p tcp | grep -E "gotohp[^ ]*:$GP"     # 第 8 列 = 累计字节
```

间隔 20–30 秒采两次相减就是速率。项目里已有现成脚本，直接给四要素：

```bash
./batch-status.sh <批次名>
# 剩余文件数 / 剩余容量 / 当前实时速率 / 预计还要多久
```

**ETA 要给区间，不要只给一个均值。** 代理链路上快慢连接差异极大（本批实测：快连接 28/40 个，均 307 秒 / 1.55 MB/s；慢连接 12/40 个，均 1238 秒 / 0.39 MB/s），按整体均值单点估算两头都可能不准。建议同时给三个口径：

```bash
sqlite3 gphotos.db "SELECT message FROM logs WHERE level='OK' \
  AND message LIKE 'SUCCESS | %' AND message LIKE '%MB in %s%' ORDER BY id DESC LIMIT 40;"
```

按快连接估 ≈ 4.9 小时 / 按整体均值 ≈ 9.4 小时 / 全是慢连接 ≈ 19.7 小时（以剩余 26.84 GB 为例）。

> ⚠️ SQLite 的 `LIKE` 模式末尾没有 `%` 时，要求整串以该字符结尾：`'%MB in %s'` 匹配不到 `... MB in 235s (2.0 MB/s))`，必须写 `'%MB in %s%'`。

### 12.7 坑 5：每次重启 watcher 要先等 ~10 分钟才开传

Phase 1 是全量扫描 11,000+ 个文件并逐个判定。判定函数 `is_media_file` 每个文件 fork 3 次进程（`echo` | `tr` | `grep`），`escape_sqlite_literal` 再 fork 一次 `sed` → 每个文件约 6~7 次进程创建，11,395 个文件 ≈ 10 分钟。

**这是正常现象，不是卡死**。判断依据：能看到 `find /Users/weimeng/PhotosUpload ... -type f` 进程在跑，就说明还在扫描。

提速办法是把 `is_media_file` 改成纯 bash 参数展开（零 fork），扫描可压到 ~2 分钟；本版未改，因为属于提速改造，需要另行确认。

### 12.8 其他环境差异

- **代理**：上传必须走 `GU_PROXY`（默认 `http://127.0.0.1:7897`，Clash Verge mixed-port）。`gu.sh` 会导出 `HTTP_PROXY`/`HTTPS_PROXY`，手工跑脚本时记得自己 export。
- **`watch_dirs.txt` 里的 `$HOME`**：脚本内部会展开，但用 `os.path.expanduser` 读的时候同样要展开。
- **路径裁剪**：§6.2 的移动脚本 Windows 版写的是 `src.rstrip('\\')`，macOS 要写 `rstrip('/\\')`。
- **喂路径给 collect.py**：bash 下用 `printf '%s\n' "<SRC>" | PYTHONUTF8=1 python3 collect.py`。bash 管道没有 BOM，§4.2 那个坑在 macOS 上不存在。
- **磁盘余量**：`--keep-source` 时峰值 = 片段总量 + 原件总量（两者并存）。本批实测 32.21 GB 源 → 64 GB 峰值，需要 ≥ 80 GB 可用。

### 12.9 本批实测数据（macOS 参考值）

| 环节 | 实测 |
|---|---|
| 切分 | 32.21 GB / 5 个 mp4 → 69 段，耗时 **40 秒**，各文件总时长偏差 ≤0.01% |
| 单段上传 | 312 KB/s ~ 1.1 MB/s（慢连接占比高，与代理节点质量相关） |
| 稳态速率 | ~1.4 ~ 1.8 MB/s |
| 剩余时长估算 | 31.92 GB ÷ ~1.6 MB/s ≈ **5.5 ~ 10 小时** |

---

## 13. 修订记录

### v2.3 · 2026-12-15 晚（macOS 实跑 + 重复上传修复）

在 macOS 上实跑 32.21 GB / 5 个 mp4 / 69 片段这一批，把 macOS 特有的坑集中写进 **§12**，并修掉一个会直接毁掉本批的并发 bug。

| # | 问题 | 处理 |
|---|---|---|
| 1 | 片段搬进监控目录后，**两个 gotohp 进程同时传同一个文件** → 相册出现重复项、带宽被平分 | 定位到 `invoke_upload` 的 fswatch 事件分支与周期性 sweep 分支是两个独立入口，而 `is_uploaded` 只认已传完的文件。新增 `upload_in_flight()` 去重 + 重启 watcher 生效。§12.2 |
| 2 | 按 §5.4 写台账，验收永远报「缺失 5 个」 | `--keep-source` 的原件被台账脚本一并收录。台账改为只收片段（复用 §5.3 的分段正则）。§12.3 |
| 3 | 在源目录跑 §5.3 得到「片段 0 / 残留 5」，误判切分失败 | 拍平搬运后源目录本就只剩原件；片段数改在目标批次目录核对。§12.4 |
| 4 | `gu.sh logs` 长时间空白，误以为 watcher 卡死 | launchd plist 把 stdout/stderr 指向 `/dev/null`，日志空白是假象；判活改看进程与字节。§12.5 |
| 5 | macOS 上没有 `ss`/`timeout`/`flock`，`stat -c%s` 也不支持 | §12.1 差异速查表 + §12.6 用 `netstat` 第 8 列测速率；新增 `batch-status.sh` 输出四要素 |
| 6 | 每次重启 watcher 要等 ~10 分钟才开传 | 定位到 `is_media_file` 每文件 fork 6~7 次进程。记为可优化项（本版未改，属提速改造）。§12.7 |

### v2.2 · 2026-12-15 下午（凭据外置）

提交到公开仓库时发现：`collect.py` 和本文件都写着 MySQL 的**明文口令**，且已随 `origin/main` 推送。`https://raw.githubusercontent.com/weitiancai/GoogleUnlimited/main/collect.py` **无需登录即可取到**——等于口令已公开。

| # | 处理 |
|---|---|
| 1 | `collect.py` 的 `DB_CONFIG` 改为运行时解析：**环境变量（`MEDIA_DB_*`）> `collect.local.json` > 默认值**，代码里不再有口令。新增 §1.0 说明凭据来源 |
| 2 | 新增 `collect.local.json`（**已 gitignore**），本机凭据照常生效，实测连库正常 |
| 3 | 本文件 §4.5 的核对命令不再硬编码口令，改为 `from collect import DB_CONFIG`（`collect.py` 加了 `__main__` 守卫，import 不会进交互循环） |
| 4 | **修掉 §4.5 一直失效的查询**：`menu.path` 存的是所在目录而非文件全路径，且 MySQL `LIKE` 把 `\` 当转义符——原写法 `WHERE path=%s` 恒返回 0。改为转义反斜杠的前缀 `LIKE`，实测返回 16 |
| 5 | §1 路径表补上 `media-pipeline\split\` 后备 split（随仓库分发），并注明它和 `mp4split.py` 必须成对使用 |
| 6 | **未解决**：口令仍在 git 历史里（`f3919ff` 的 collect.py、`5cc4080` 的本文件）。必须①改 MySQL 口令 ②云安全组限制 3306 只放行本机 IP ③用 `git filter-repo` 清历史后强推。详见 §8「凭据泄露」行 |

### v2.1 · 2026-12-15 晚（片段丢失复盘）

跑批过程中监控目录里的片段数从 100 悄悄变成 95，5 段消失且查不到执行者。这次复盘补上了 v2 的一个真缺口：**切分后原件已不可恢复，却没有任何台账能发现片段丢失**。

| # | 问题 | 处理 |
|---|---|---|
| 1 | 片段丢失后无法定位丢了哪几个、丢了多少 | 新增 **§5.4 片段台账**：切分后写「文件名+大小+SHA-1」CSV 到 `manifests\`，提供随时的核对脚本；§7 验收清单加「台账数 = 现存数」与上传期间的守恒检查 |
| 2 | 默认删原件 + 片段可能丢 = 永久损失 | 铁律 4 与 §9 改为：**新批次首选 `--keep-source`**，片段出问题可从原件重切 |
| 3 | 丢失后无诊断路径 | §8 新增「监控目录里的片段数量悄悄变少」条目：给出用 SQLite `logs` 区分「上传前被删 / 上传后被删」的手法、`delete_from_host` 检查、清理工具排查，以及**管理员权限读 USN 日志**才能坐实执行者（非管理员报 `Error 5`） |
| 4 | 5 段消失的元凶未定位 | 已排除：watcher 无删媒体文件路径、gotohp 引擎 `delete_from_host=false`、无 AV 隔离事件、不在回收站/SysCleanPro/360 隔离区、`monitor_upload.py` 只清回收站不删媒体。**结论记为"待查"，下次同类事件带台账 + 管理员 USN 复查** |

### v2 · 2026-12-15（实跑校准）

跑批数据：源目录 `C:\Users\17119\Downloads\20261215-mianmomeng`，8 个 mp4 / 47.33 GB + 8 个隐藏 `.torrent`，切出 100 段。

| # | 问题 | 处理 |
|---|---|---|
| 1 | `collect.py` 报"路径不存在"，实际路径正确 | 定位到 **PowerShell `$OutputEncoding` 带 BOM**（首字节 `EF BB BF`），路径前多 `\ufeff`。新增 §4.2 专用写法；§4.4 补充"失败那一次不算跑过" |
| 2 | watcher 进程早已死亡（pid 不存在、状态文件 52 分钟未更新） | §3.3 升级为三判据；补充"上传中 `updated_at` 不更新是正常的" |
| 3 | `job_watch.log` 一直不更新，误以为上传没日志 | 查明 `Write-Log` 写的是 SQLite `logs` 表，`job_watch.log` 只是交互模式控制台重定向。§1/§6.3/§8 全面改为查 SQLite |
| 4 | `watcher_state.json` 的 `total`/`queue_remaining` 恒为 0 | 队列只在内存。§6.3 补充说明，验收改看 `current_file` + 进度文件 + `uploads` 表 |
| 5 | 复核源目录时以为 8 个 `.torrent` 消失 | `.torrent` 带隐藏属性，`Get-ChildItem` 漏了 `-Force`。§3.1/§8 补 `-Force` 提醒 |
| 6 | 不确定原文件删得干不干净、能不能恢复 | 源码确认默认 `unlink()` **永久删除**，回收站路径只在 `--trash` 时生效。新增铁律 4，§8 加对应条目，§9 加 `--trash` 变体 |
| 7 | 磁盘要求"2 倍总量"过于保守 | 实际峰值 = 总量 + 最大单文件 + 2 GB（逐个删除）。§3.2 改为按峰值公式校验，并附脚本自身的单文件校验口径 |
| 8 | 不知道切分要跑多久、能不能等 | 实测 ~250 MB/s，§5.2/§11 给出速率与耗时 |
| 9 | 期望输出示例只写了"一次插入" | 实际是**每个子目录一次** `✓ 成功插入 N 条数据`，§4.3 修正 |
| 10 | 分组子目录被拍平 | 用户确认拍平效果满意。§0 写进输入契约，§2 加铁律 5，§6.2 标注"不重建分组子目录" |

### v1

初始版本：三步流程、默认 500MB、只认 mp4、日志查 `job_watch.log`。
