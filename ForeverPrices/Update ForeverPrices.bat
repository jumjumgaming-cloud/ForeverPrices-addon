@echo off
rem (runs from a copy in your temp folder, so an update can replace this file safely while it runs)
if "%~1"=="--run" goto run
copy /y "%~f0" "%TEMP%\ForeverPrices-%~nx0" >nul
"%TEMP%\ForeverPrices-%~nx0" --run "%~dp0"
:run
set "FP=%~2"
rem Downloads the newest ForeverPrices into this folder (from github.com/jumjumgaming-cloud/ForeverPrices-addon).
rem Your prices and history are kept: they aren't in this folder.
echo Checking for a new ForeverPrices...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%FP%ForeverPricesUpdate.ps1"
echo.
pause
