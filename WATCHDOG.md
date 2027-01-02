# WATCHDOG.md — Windows 上传看门狗（Bark 推送）

> 只报告，**不动手**：不杀进程、不重启 watcher、不删文件。
> 判断和结论推到你手机（iOS Bark），你决定要不要处理。

---

## 1. 一行命令

```cmd
Watchdog.bat                :: 跑一次巡检 + 推送 Bark
Watchdog.bat install        :: 注册 12 小时一次的计划任务
Watchdog.bat uninstall      :: 注销计划任务
Watchdog.bat status         :: 查看计划任务
```

也可以走主入口：

```cmd
GoogleUnlimited.bat watchdog
GoogleUnlimited.bat watchdog-install
GoogleUnlimited.bat watchdog-uninstall
```

或者直接用 Python：

```cmd
python watchdog.py            :: 只打印报告，不推送
python watchdog.py --bark     :: 打印 + 推送 Bark
python watchdog.py --json     :: 机器可读输出
```

---

## 2. 配置 Bark 推送

推送用一条 GET 请求，形如：

```
https://api.day.app/<你的key>/<标题>/<正文>?group=GoogleUnlimited&ttl=600
```

**密钥不放进仓库。** 两种提供方式，任选其一：

| 方式 | 做法 |
|---|---|
| 本地配置文件 | 复制 `bark_config.example.json` 为 `bark_config.json`，填 `key` 字段（该文件已在 `.gitignore` 里） |
| 环境变量 | `set BARK_KEY=xxxxxxxx`（或写进系统环境变量） |

首次运行会自动生成一份 `bark_config.json` 模板（`key` 为空），填上即可。

配置项：

| 键 | 说明 | 默认 |
|---|---|---|
| `key` | Bark 设备密钥，App 右上角复制 | 空（必填） |
| `server` | Bark 服务器地址，自建可改 | `https://api.day.app` |
| `group` | 通知分组 | `GoogleUnlimited` |
| `ttl` | 锁屏通知保留秒数 | `600` |
| `sound` / `icon` | 推送声音 / 图标 URL | 空 |
| `watch_dir` | **兜底值**。真正的监控目录清单是同目录的 `watch_dirs.txt`（watcher 自己读的那份），看门狗跟着它走 | `D:\PhotosUpload` |
| `stall_minutes` | 多久没成功传完一个就算卡住 | `30` |
| `interval_hours` | 计划任务间隔小时数 | `12` |

> **为什么跟着 `watch_dirs.txt` 走**：盘符会变、目录会增减，只有 watcher 读的那份清单才是真的。
> 曾经看门狗死盯着 `E:\PhotosUpload`，结果外部盘重启后变成 `D:`，
> 它对着一个不存在的路径报「空闲待命 ✅」——批次明明在传，它却在说一切正常。
> 现在监控根目录从 `watch_dirs.txt` 读取，多个根一起统计。

---

## 3. 它判断什么

### 进度从哪里来

**不用** `watcher_state.json` 的 `index` / `total` / `queue_remaining`——
silent 后台模式下这三个值**恒为 0**（队列只在内存里），拿它算推进量永远是 0。

唯一可信的进度来源是 `gphotos.db` 的 `uploads` 表：

```
已传段数 = SELECT COUNT(*) FROM uploads WHERE path LIKE '<根目录>%'   -- 每个根各查一次
已传字节 = SELECT SUM(file_size) FROM uploads WHERE path LIKE '<根目录>%'
```

### 和上次比

快照写在 `watchdog_state.json`（已 gitignore），每次跑覆盖：

| 字段 | 含义 |
|---|---|
| `uploaded_count` | 上次巡检时已传段数 |
| `uploaded_bytes` | 上次巡检时已传字节 |
| `checked_at` | 上次巡检时间 |
| `roots` | 上次巡检时的监控根目录清单 |

由此算出：**这几个小时推进了多少段 / 多少 GB / 平均速率多少 MB/s / 按这个速率还剩多久**。

首次运行没有可比对象，报告里不显示「较上次」。
**监控根目录清单变了**（盘符换了、目录增减）→ 上次计数没有可比性，自动重新起算，不算出负的推进量。

### 卡住的判定（任一命中就报警）

| 现象 | 判据 |
|---|---|
| watcher 挂了 | 进程不存在（**按命令行匹配 `WatchAndUpload.ps1`**，不是按进程名匹配 pwsh） |
| 传着传着卡死 | `gphotos.db` 里最近一条 `SUCCESS` 超过 `stall_minutes` 分钟前 |
| 连接死了 | 引擎在跑，但进度文件超过 `stall_minutes` 分钟没更新 |
| 在空转 | 和上次巡检比，一段都没推进（且间隔 > 1 小时） |
| 代理挂了 | `127.0.0.1:7897` 连不上 |

> **进度文件只认新鲜的**：`%TEMP%` 里会残留几天前的 `gotohp-progress-*.json`。
> 引擎每秒写一次当前文件的进度，**两个文件之间**是有空窗的——那时候看不到新进度文件，
> 如果把旧残留当现状，就会误判成「13 天没动过」。所以只取 12 分钟以内的。

### 空闲待命（IDLE）：不是卡住

一批传完之后，本地副本被 `purge_uploaded.py` 删掉，目录里没有待传文件，
也就不会再有新的 `SUCCESS` 记录——「距上次成功 N 分钟」会一直变大。
看门狗会把这种情况单独识别成 **IDLE（空闲待命）**，**不报警**，否则每 12 小时推一次假警报。

判定条件（三条同时满足）：

1. 监控目录里**没有任何还没入库的媒体文件**；
2. 没有 `gotohp` 子进程在跑；
3. 没有正在传的文件（进度文件里没有当前文件，watcher 心跳里 `current_path` 为空）。

> **待传数不能靠「目录文件数 − uploads 表行数」算。**
> `uploads` 表的行数是历史累计（含已被 purge 掉的上一批），
> 上一批清空、新一批刚丢进来的那一刻，差值会是 0，会把有待传文件误判成空闲。
> 现在是逐个文件比：**这条路径在不在 `uploads` 表里**。
>
> **中转目录会让绝对路径对不上。** 片段先落在 `D:\PhotosUpload\2025-04-02\X.mp4`，
> 搬到 `C:\DStage\2025-04-02\X.mp4` 再上传，库里记的是后者。
> 所以除了比绝对路径，还比**相对路径**——同一个根下的相对路径相同，就算已入库。

---

## 4. 推送长什么样

```
GoogleUnlimited 上传看门狗
状态：正常推进 ✅
进度：250/560 段 · 117.08 GB（44.6%）　还剩 310 段 / 145.09 GB
较上次：+38 段 / 18.9 GB（12.0h，1.57 MB/s）
预计剩余 6.6 小时 → 01-01 00:30 完成
在传：blk-424（8）.mp4 437.6 MB
C:\ 盘空闲 178.39 GB · D:\ 盘空闲 29.59 GB · watcher 在 · 最近成功 0.1 分钟前
```

异常时第一行变成：

```
状态：异常 ❌ 已经 47 分钟没有成功传完一个文件（卡住）
```

整批传完、本地副本已清理时，第一行变成：

```
状态：空闲待命 ✅（没有待传文件，watcher 在等下一批）
进度：已传 1188 段 · 556.28 GB（本地副本已清理）
```

> 报告里的速率单位是 **MB/秒**（`速率 = 推进字节 ÷ 1024 ÷ 1024 ÷ 间隔秒数`）。
> 早期版本漏除了 3600，算出来是 MB/小时却标成 MB/s，一度报出过 36000+ MB/s 的假速率。

---

## 5. 计划任务

`Watchdog.bat install` 实际执行的是：

```cmd
schtasks /Create /TN "GoogleUnlimited Bark Watchdog" ^
  /TR "\"C:\Python312\python.exe\" \"...\watchdog.py\" --bark" ^
  /SC HOURLY /MO 12 /F
```

- 默认**每 12 小时**跑一次；改间隔：`Watchdog.bat install 6`（6 小时）
- 任务在**用户登录时**运行（不存密码、不用 SYSTEM 身份）
- 手动触发一次：`schtasks /Run /TN "GoogleUnlimited Bark Watchdog"`
- 看上次结果：`schtasks /Query /TN "GoogleUnlimited Bark Watchdog" /V /FO LIST`（`Last Result: 0` = 成功）

---

## 6. 排错

| 现象 | 原因 | 处置 |
|---|---|---|
| `bark: 推送失败 -> 没有 Bark key` | 没配密钥 | 填 `bark_config.json` 的 `key`，或设 `BARK_KEY` 环境变量 |
| `bark: 推送失败 -> HTTP 404` | 密钥写错 | 在 Bark App 里重新复制密钥 |
| 推送里中文变成 `%E9%93%BE` 之类 | 极少见：正文里有特殊字符 | 脚本已做 URL 编码；若仍失败改用 POST |
| `进度：0/0 段` | `watch_dir` 指错了，或 DB 不在默认位置 | 改 `bark_config.json` 的 `watch_dir` |
| 一直报「零推进（在空转）」但实际在传 | 快照没更新（比如任务被禁用） | 手动跑一次 `Watchdog.bat` 建立快照 |
| 计划任务 `Last Result: 0x1` | Python 路径变了 | `schtasks /Query ... /V /FO LIST` 看 `Task To Run`，重新 `Watchdog.bat install` |
| `.bat` 里的中文注释把脚本搞坏 | **cmd 按系统 ANSI 代码页读 .bat**（中文 Windows 是 GBK/936），UTF-8 中文会变成乱码并打断语法 | `.bat` 一律只写 ASCII；中文说明放这个 `.md` |

---

## 7. 为什么不用 `monitor_upload.py --fix`

`monitor_upload.py` 还能**自动修复**（杀僵死的 gotohp、清回收站、重启 watcher）。
但它会**动进程**——误判一次就能把正在上传的文件掐断。

所以分工是：

| 工具 | 作用 | 动不动手 |
|---|---|---|
| `watchdog.py` | 12 小时一次的巡检 + Bark 推送 | **只报告** |
| `monitor_upload.py --fix` | 需要时手动修复 | 会杀进程/重启 |

`watchdog.py` 复用 `monitor_upload.py` 的检测函数（进程识别、进度文件年龄、日志年龄等），
不重复实现，避免两套判定标准打架。
