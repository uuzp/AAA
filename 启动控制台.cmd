@echo off
setlocal
cd /d "%~dp0" || goto fail
if exist "aaa.exe" (
    ".\aaa.exe" --web %*
    if errorlevel 1 goto fail
    exit /b 0
)
if not exist "zig-out\bin\aaa.exe" (
    zig build
    if errorlevel 1 goto fail
)
"zig-out\bin\aaa.exe" --web %*
if not errorlevel 1 exit /b 0
:fail
echo.
echo Could not start AAA. Check the port and configuration above.
pause
exit /b 1
