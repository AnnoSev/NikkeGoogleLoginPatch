@echo off
setlocal
chcp 65001 >nul
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0NikkeGoogleLoginPatch.ps1" -Action Uninstall
set "PATCH_EXIT=%ERRORLEVEL%"
echo.
if not "%PATCH_EXIT%"=="0" echo BrowserAssist removal failed with exit code %PATCH_EXIT%.
pause
exit /b %PATCH_EXIT%
