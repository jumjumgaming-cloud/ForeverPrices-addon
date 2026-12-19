@echo off
rem Downloads the newest ForeverPrices into this folder (from github.com/jumjumgaming-cloud/ForeverPrices-addon).
rem Your prices and history are kept: they aren't in this folder.
echo Checking for a new ForeverPrices...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0ForeverPricesUpdate.ps1"
echo.
pause
