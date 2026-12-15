@echo off
REM Split every MP4 in a folder by target size, output next to the originals.
REM ASCII only: cmd.exe reads .bat in the OEM codepage, UTF-8 comments break it.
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

python "%~dp0split_folder.py" %*
set RC=%errorlevel%

REM Double click or drag a folder onto this file: keep the window open
if "%~1"=="" (
    echo.
    pause
)

exit /b %RC%
