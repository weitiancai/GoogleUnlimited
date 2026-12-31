@echo off
title GoogleUnlimited Upload Watchdog - Bark
cd /d "%~dp0"
rem ---------------------------------------------------------------
rem  Windows upload watchdog - one command to run
rem    Watchdog.bat              run one check + push to Bark
rem    Watchdog.bat install      register a scheduled task (every 12h)
rem    Watchdog.bat uninstall    remove the scheduled task
rem    Watchdog.bat status       show the scheduled task
rem
rem  NOTE: keep this file pure ASCII. cmd.exe reads .bat files with
rem  the system ANSI code page (936 on Chinese Windows), so UTF-8
rem  Chinese comments get mangled and break the parser.
rem
rem  Bark key lives in bark_config.json (gitignored) or env BARK_KEY
rem ---------------------------------------------------------------

set "PY="
where python.exe >nul 2>&1 && set "PY=python"
if not defined PY where py.exe >nul 2>&1 && set "PY=py -3"
if not defined PY if exist "C:\Python312\python.exe" set "PY=C:\Python312\python.exe"
if not defined PY (
    echo [ERROR] No Python interpreter found. Install Python 3.8+ or add it to PATH.
    exit /b 1
)

if "%~1"=="" goto run_push
if /i "%~1"=="push" goto run_push
if /i "%~1"=="run" goto run_push
if /i "%~1"=="install" goto do_install
if /i "%~1"=="uninstall" goto do_uninstall
if /i "%~1"=="status" goto do_status
if /i "%~1"=="task" goto do_status
echo Usage: Watchdog.bat [push^|install^|uninstall^|status]
exit /b 1

:run_push
%PY% "%~dp0watchdog.py" --bark
exit /b %ERRORLEVEL%

:do_install
%PY% "%~dp0watchdog.py" --install %2 %3 %4
exit /b %ERRORLEVEL%

:do_uninstall
%PY% "%~dp0watchdog.py" --uninstall
exit /b %ERRORLEVEL%

:do_status
%PY% "%~dp0watchdog.py" --task-status
exit /b %ERRORLEVEL%
