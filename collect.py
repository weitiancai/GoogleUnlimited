import pymysql
import os
import json
import mysql.connector
import sys

# 统一数据库配置：connect_timeout 避免卡死
#
# 凭据不再写在代码里。解析优先级：环境变量 > collect.local.json（不入库）> 默认值。
#   环境变量：MEDIA_DB_USER / MEDIA_DB_PASS / MEDIA_DB_HOST / MEDIA_DB_PORT / MEDIA_DB_NAME
#   本地文件：与本脚本同目录的 collect.local.json，形如
#             {"user": "root", "password": "xxx", "host": "1.2.3.4", "port": 3306, "database": "collect"}
def load_db_config():
    cfg = {
        'user': 'root',
        'password': '',
        'host': '124.70.184.102',
        'port': 3306,
        'database': 'collect',
        'connect_timeout': 8,  # 8 秒连不上就报错，不再静默等待
    }
    local = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'collect.local.json')
    if os.path.exists(local):
        try:
            with open(local, encoding='utf-8') as f:
                cfg.update(json.load(f))
        except Exception as exc:
            print(f'[WARN] collect.local.json 解析失败，沿用默认配置: {exc}')
    # MEDIA_DB_CONFIG 指向的外部配置（推荐指向 javCurl_ai/db_config.json），
    # 优先级高于 collect.local.json —— 口令轮换时只改一处，不用再复制到本仓库。
    external = os.environ.get('MEDIA_DB_CONFIG', '').strip()
    if external and os.path.exists(external):
        try:
            with open(external, encoding='utf-8') as f:
                cfg.update(json.load(f))
        except Exception as exc:
            print(f'[WARN] MEDIA_DB_CONFIG 解析失败，沿用上一级配置: {exc}')
    env_map = {
        'user': 'MEDIA_DB_USER',
        'password': 'MEDIA_DB_PASS',
        'host': 'MEDIA_DB_HOST',
        'database': 'MEDIA_DB_NAME',
    }
    for key, var in env_map.items():
        val = os.environ.get(var)
        if val:
            cfg[key] = val
    port = os.environ.get('MEDIA_DB_PORT')
    if port:
        try:
            cfg['port'] = int(port)
        except ValueError:
            print(f'[WARN] MEDIA_DB_PORT 不是整数，沿用默认值: {port}')
    if not cfg.get('password'):
        print('[WARN] 未配置数据库口令：请设置 MEDIA_DB_PASS 或填写 collect.local.json')
    return cfg

DB_CONFIG = load_db_config()

def insert(value):
    db = pymysql.connect(host=DB_CONFIG['host'], user=DB_CONFIG['user'],
                         password=DB_CONFIG['password'], port=DB_CONFIG['port'],
                         db=DB_CONFIG['database'], connect_timeout=8)
    cursor = db.cursor()
    sql = "INSERT INTO menu(title,size,time,path,tag) values(%s, %s, %s, %s, %s)"
    try:
        cursor.execute(sql, value)
        db.commit()
        print('插入数据成功')
    except Exception as e:
        print(e)
        db.rollback()
        print("插入数据失败")
    db.close()

def insert_batch(file_list):
    """批量插入；连不上数据库时打印排查提示，不再让异常杀死整个 while 循环"""
    if not file_list:
        return
    cnx = None
    try:
        cnx = mysql.connector.connect(**DB_CONFIG)
        cursor = cnx.cursor()

        # 批量插入的 SQL 语句
        sql = "INSERT INTO menu (title, time, size, path, tag) VALUES (%s, %s, %s, %s, %s)"

        # 执行批量插入
        cursor.executemany(sql, file_list)

        # 提交事务并关闭连接
        cnx.commit()
        cursor.close()
        print(f'✓ 成功插入 {len(file_list)} 条数据')
    except mysql.connector.errors.InterfaceError as e:
        print(f'✗ 连不上数据库 {DB_CONFIG["host"]}:{DB_CONFIG["port"]} -> {e}')
        print('  排查建议：')
        print('  1) 云服务器安全组是否放行 3306 入站')
        print('  2) 服务器系统防火墙：firewall-cmd --add-port=3306/tcp --permanent && firewall-cmd --reload')
        print('  3) MySQL 是否监听 0.0.0.0（my.cnf 里 bind-address）')
        print('  4) 临时方案：ssh -L 3306:127.0.0.1:3306 root@124.70.184.102 -N 后改用 127.0.0.1 连接')
    except mysql.connector.errors.DatabaseError as e:
        print(f'✗ 数据库错误（账号/权限/表结构）-> {e}')
    except Exception as e:
        print(f'✗ 未知错误 -> {e}')
    finally:
        if cnx is not None and cnx.is_connected():
            cnx.close()

def get_file_size(filePath):
    unit=''
    fsize = os.path.getsize(filePath)
    if fsize > 1024 * 1024 * 1024:
        fsize = fsize/float(1024 * 1024 * 1024)
        unit = 'G'
    elif fsize > 1024 * 1024:
        fsize = fsize/float(1024 * 1024)
        unit = 'M'
    elif fsize > 1024:
        fsize = fsize/float(1024)
        unit = 'K'
    return str(round(fsize, 2))+unit
import time 
def get_file_time(file):
    #return time.ctime(os.path.getmtime(file)).format('yyyy-MM-dd HH:mm:ss')
    return time.strftime('%Y-%m-%d %H:%M:%S', time.localtime(os.path.getmtime(file)))
def insert_file_info(my_path):
    #my_path = 'D://menu.txt'
    #print('title = '+os.path.basename(os.path.realpath(my_path)))
    #print('size = '+get_file_size(my_path))
    #print('path = '+os.path.dirname(os.path.realpath(my_path)))
    #print('time = '+get_file_time(my_path))
    #print('tag = '+'#'.join(os.path.basename(os.path.realpath(my_path)).split('#')[1:]))

    title = os.path.basename(os.path.realpath(my_path))
    size = get_file_size(my_path)
    path = os.path.dirname(os.path.realpath(my_path))
    time = get_file_time(my_path)
    tag = '#'.join(os.path.basename(os.path.realpath(my_path)).split('#')[1:])
    return (title, time, size ,path ,tag)
    
def scan_file(root):
    for root, dirs, files in os.walk(root):
        for file in files:
            print(os.path.join(root, file)) #当前路径下所有非目录子文件
def get_all_path(open_file_path):
    rootdir = open_file_path
    path_list = []
    # list = os.listdir(rootdir)  # 列出文件夹下所有的目录与文件
    list = [item for item in os.listdir(rootdir) if not item.startswith(".")]
    file_list = []
    for i in range(0, len(list)):
        com_path = os.path.join(rootdir, list[i])
        #print(com_path)
        if os.path.isfile(com_path):
            #path_list.append(com_path)
            print(com_path)
            file_info = insert_file_info(com_path)
            file_list.append(file_info)
        if os.path.isdir(com_path):
            #path_list.extend(get_all_path(com_path))
            print(com_path + "乃是一个文件夹")
            get_all_path(com_path)
    insert_batch(file_list)

# 交互循环只在直接运行时启动；被 import 时（比如取 DB_CONFIG 做核对）不会进入循环
if __name__ == '__main__':
    while(1):
        try:
            file_path = input("\n请输入文件夹路径（Ctrl+C 退出）：")
        except (KeyboardInterrupt, EOFError):
            print('\n已退出')
            sys.exit(0)
        if not os.path.isdir(file_path):
            print(f'路径不存在或不是文件夹：{file_path}')
            continue
        get_all_path(file_path)

