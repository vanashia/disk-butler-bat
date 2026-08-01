@echo off
setlocal

set "DB_POWERSHELL=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
if exist "%DB_POWERSHELL%" goto run_scan

set "DB_POWERSHELL=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%DB_POWERSHELL%" goto run_scan

set "DB_POWERSHELL=powershell.exe"

:run_scan
"%DB_POWERSHELL%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0DiskButler-Scan.ps1"
set "DB_EXIT=%ERRORLEVEL%"
echo.
if not "%DB_EXIT%"=="0" echo Scan ended with error code %DB_EXIT%.
pause
exit /b %DB_EXIT%
