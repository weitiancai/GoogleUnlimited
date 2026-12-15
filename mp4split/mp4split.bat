@echo off
REM mp4split launcher - double click to run, or drag a video file onto this file
REM Keep this file ASCII-only: cmd.exe reads .bat as the OEM codepage (936 here),
REM so UTF-8 Chinese comments would be mangled and break parsing.
chcp 65001 >nul 2>&1
setlocal
set PYTHONUTF8=1
set PYTHONIOENCODING=utf-8

where python >nul 2>&1
if errorlevel 1 (
    echo.
    echo  [!] python not found. Install Python and add it to PATH.
    echo.
    pause
    exit /b 3
)

python "%~dp0mp4split.py" %*
set RC=%errorlevel%

if "%~1"=="" (
    echo.
    pause
)

exit /b %RC%
