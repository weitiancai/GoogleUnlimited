# media-pipeline

影片落盘后的全流程：**跨机器去重 → 按 500MB 切分 → 登记入库 → 自动上传**。

核心是服务器上那张 `collect.menu`：**多台机器共享的已处理清单**。谁处理过一部片就写一行，别的机器再看到同名同大小的，直接跳过，不拆也不传。

完整说明看 **[SKILL.md](SKILL.md)**，这里只给最短路。

## 快速开始

```bash
# 1) 初始化（只做一次）
copy config.example.json config.json
rem 编辑 config.json 填 db.password，或设置环境变量 MEDIA_DB_PASS

# 2) 看状态
C:\Python312\python.exe pipeline.py status

# 3) 只查库：这批片别的机器传过没有
C:\Python312\python.exe pipeline.py check "D:\剧集\新番"

# 4) 处理一个目录（去重 → 切分 → 登记 → 上传，会二次确认）
C:\Python312\python.exe pipeline.py run "D:\剧集\新番"

# 5) 自动扫监控目录里的新内容
C:\Python312\python.exe pipeline.py auto
```

或者直接双击 `auto_upload.bat`，按菜单选。

## 五条注意事项

1. **只手动跑，不挂自动化。** 删源不可逆，跑前先 `check` / `--dry-run` 看一眼。唯一的定时任务是上传巡检（`monitor_upload.py`），它不碰影片文件。
2. **库里已有的片会被跳过，不会被重复上传。** 默认动作是把文件改名成 `*.dupkeep`（可逆），`dedupe.dup_action` 可改成 `delete` / `keep`。
3. **源文件会删，且不可恢复。** 想保留加 `--keep-source`。
4. **`auto_upload.bat` 必须保持纯 ASCII**，cmd 按 OEM 代码页读 .bat，中文会崩。
5. **本机删除会进回收站、空间不释放**（360 防误删），脚本已内置自动清空回收站。

## 对服务器和上传服务做了什么

| 对象 | 动作 |
|---|---|
| MySQL | 只 `SELECT` 查重；`run` 且拆分成功后 `INSERT` / `UPDATE` 本批记录。不改表结构、不删历史数据 |
| GoogleUnlimited | 只读 `watcher_state.json` / `job_watch.log` / `watch_dirs.txt`。不 stop、不 kill、不改它的文件 |
| 上传进程 | 只有检测到没在跑才用 `GoogleUnlimited.bat silent` 拉起；活着就只报一句 `already-running` |

## 文件

| 文件 | 作用 |
|---|---|
| `pipeline.py` | 四步编排器 `run` / `auto` / `check` / `status` |
| `collector.py` | 查库判重 + 登记入库（原始 `collect.py` 的增强版） |
| `auto_upload.bat` | 一键入口 |
| `monitor_upload.py` | 上传巡检 + 自动修复 |
| `split/` | 切分内核与文件夹批处理（支持 mp4/mkv/avi/wmv/mov/ts） |
| `config.json` | 本地配置（含口令，已 gitignore） |
