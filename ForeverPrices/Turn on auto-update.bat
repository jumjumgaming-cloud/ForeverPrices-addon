@echo off
rem Checks for a new ForeverPrices every 15 minutes while you're logged in to Windows (hidden, no window;
rem it keeps doing that after a restart), and right now. Only downloads from
rem github.com/jumjumgaming-cloud/ForeverPrices-addon. Turn it off again with "Turn off auto-update.bat".
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0ForeverPricesUpdate.ps1" -Register
echo When a new version is out, the game tells you in chat to type /reload.
echo.
pause
