@echo off
if exist "%LOCALAPPDATA%\Programs\BrotherScanKey\uninstall.ps1" (
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%LOCALAPPDATA%\Programs\BrotherScanKey\uninstall.ps1" %*
) else (
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0uninstall.ps1" %*
)
echo.
pause
