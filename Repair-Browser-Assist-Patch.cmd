@echo off
setlocal
chcp 65001 >nul
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0NikkeGoogleLoginPatch.ps1" -Action Repair -Mode BrowserAssist
set "PATCH_EXIT=%ERRORLEVEL%"
echo.
if not "%PATCH_EXIT%"=="0" echo BrowserAssist repair failed with exit code %PATCH_EXIT%.
pause
exit /b %PATCH_EXIT%
