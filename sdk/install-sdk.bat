@echo off
setlocal EnableExtensions EnableDelayedExpansion
title Zebra CoreScanner SDK Installer
cd /d "%~dp0"

:: Self-elevate: the CoreScanner driver/service must be installed as administrator.
net session >nul 2>&1
if errorlevel 1 (
    echo Requesting administrator privileges...
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs -Wait"
    exit /b
)

set "DRIVER=%~dp0Zebra_CoreScanner_Driver_(64bit)_v3.08.0022.exe"
set "SDK=%~dp0Zebra_Scanner_SDK_(64bit)_v3.07.0014.exe"

echo ========================================
echo  Zebra CoreScanner Driver / Scanner SDK
echo ========================================
echo.

if exist "%DRIVER%" (
    echo [1/2] Installing CoreScanner Driver ^(required by the bridge^)...
    "%DRIVER%" /s /v"/qn"
    set "DRIVER_RC=!errorlevel!"
    echo       exit code: !DRIVER_RC!
) else (
    echo [1/2] [ERROR] CoreScanner Driver installer not found.
    echo       Download it from Zebra and place it in this folder:
    echo       https://www.zebra.com/us/en/support-downloads/software/scanner-software/corescanner-driver.html
)

if exist "%SDK%" (
    echo [2/2] Installing Zebra Scanner SDK...
    "%SDK%" /s /v"/qn"
    set "SDK_RC=!errorlevel!"
    echo       exit code: !SDK_RC!
) else (
    echo [2/2] [WARN] Scanner SDK installer not found, skipping.
)

echo.
echo Checking CoreScanner service...
sc query CoreScanner >nul 2>&1
if errorlevel 1 (
    echo [WARN] CoreScanner service is not registered yet.
    echo        Please double-click the installers in this folder manually
    echo        and follow the wizard, then reboot and run start.bat again.
) else (
    echo [OK] CoreScanner service is installed.
    echo      If the bridge still reports missing SDK, please reboot Windows once.
)
echo.
echo Done. You can close this window and run start.bat.
pause
