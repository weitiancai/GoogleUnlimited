import pymysql
import os
import mysql.connector
import sys

# 数据库配置统一来自 test 目录下的 db_config.json（改密码/换库只改这一个文件）
import pathlib
_ROOT = next((p for p in pathlib.Path(__file__).resolve().parents if (p / "db_config.py").exists()), None)
if _ROOT:
    sys.path.append(str(_ROOT))
from db_config import load_db_config, mysql_connector_kwargs, pymysql_kwargs

DB_CONFIG = load_db_config(__file__)              # 原始配置：host/port/user/password/database/...
DB_KWARGS = mysql_connector_kwargs(DB_CONFIG)     # mysql.connector.connect(**DB_KWARGS)
DB_PYMYSQL_KWARGS = pymysql_kwargs(DB_CONFIG)     # pymysql.connect(**DB_PYMYSQL_KWARGS)

def insert(value):
    db = pymysql.connect(**DB_PYMYSQL_KWARGS)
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
        cnx = mysql.connector.connect(**DB_KWARGS)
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

