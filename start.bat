@echo off
setlocal
echo ========================================
echo  Zebra Bridge Service
echo  Web UI: http://127.0.0.1:8787/
echo ========================================

where powershell >nul 2>&1
if errorlevel 1 (
    echo [ERROR] PowerShell not found
    pause
    exit /b 1
)

sc query CoreScanner >nul 2>&1
if errorlevel 1 (
    echo.
    echo [WARN] Zebra CoreScanner Driver is not installed on this computer.
    if exist "%~dp0sdk\install-sdk.bat" (
        choice /c YN /n /m "Install the bundled Zebra SDK now (needs admin)? [Y/N]: "
        if not errorlevel 2 call "%~dp0sdk\install-sdk.bat"
    )
    sc query CoreScanner >nul 2>&1
    if errorlevel 1 (
        echo.
        echo [ERROR] CoreScanner is still not installed.
        echo         Please run "%~dp0sdk\install-sdk.bat" as administrator first.
        pause
        exit /b 1
    )
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0server.ps1" -OpenBrowser
pause
