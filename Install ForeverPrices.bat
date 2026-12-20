@echo off
rem Double-click once: puts ForeverPrices in WoW Forever's AddOns folder and keeps it up to date by itself.
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0ForeverPrices\InstallForeverPrices.ps1"
echo.
pause
