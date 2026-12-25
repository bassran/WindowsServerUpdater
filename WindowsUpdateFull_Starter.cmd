@echo off
:: WindowsUpdateFull_Starter.cmd
:: Starts the WindowsUpdate script with elevated (UAC) administrator privileges

:: Check whether the script is already running as administrator
net session >nul 2>&1
if %errorLevel% == 0 (
    goto :run
) else (
    echo Starte mit Administrator-Rechten...
    powershell -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

:run
echo Starte WindowsUpdateFull.ps1 ...
powershell.exe -NoProfile -ExecutionPolicy Bypass -NonInteractive -File "%~dp0WindowsUpdateFull.ps1"
if %errorLevel% neq 0 (
    echo.
    echo [FEHLER] Script wurde mit Fehlercode %errorLevel% beendet.
    pause
)
