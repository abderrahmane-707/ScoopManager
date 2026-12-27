@echo off
cd /d "%~dp0"

:: Check script path
set "PS1_FILE=ScoopManager.ps1"
if not exist "%PS1_FILE%" (
    echo %PS1_FILE%: NOT FOUND
    pause & exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%PS1_FILE%"
exit /b
