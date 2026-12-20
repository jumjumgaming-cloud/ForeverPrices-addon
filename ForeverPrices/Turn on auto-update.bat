@echo off
rem (runs from a copy in your temp folder, so an update can replace this file safely while it runs)
if "%~1"=="--run" goto run
copy /y "%~f0" "%TEMP%\ForeverPrices-%~nx0" >nul
"%TEMP%\ForeverPrices-%~nx0" --run "%~dp0"
:run
set "FP=%~2"
rem Checks for a new ForeverPrices every 15 minutes while you're logged in to Windows (hidden, no window;
rem it keeps doing that after a restart), and right now. Only downloads from
rem github.com/jumjumgaming-cloud/ForeverPrices-addon. Turn it off again with "Turn off auto-update.bat".
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%FP%ForeverPricesUpdate.ps1" -Register
echo When a new version is out, the game tells you in chat to type /reload.
echo.
pause
