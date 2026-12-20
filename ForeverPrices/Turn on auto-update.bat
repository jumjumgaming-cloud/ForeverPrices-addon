@echo off
rem Checks for a new ForeverPrices every 15 minutes while you're logged in to Windows (hidden, no window),
rem and right now. Only downloads from github.com/jumjumgaming-cloud/ForeverPrices-addon.
rem Turn it off again with "Turn off auto-update.bat".
schtasks /Create /F /SC MINUTE /MO 15 /TN "ForeverPrices auto-update" /TR "wscript.exe \"%~dp0ForeverPricesUpdate.vbs\"" >nul
if errorlevel 1 (
  echo Could not set up the hourly check. You can still update by double-clicking "Update ForeverPrices.bat".
) else (
  echo Auto-update is on: ForeverPrices checks for a new version every 15 minutes.
  echo After an update, type /reload in the game ^(or restart it^) to load it.
)
echo.
echo Checking now...
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0ForeverPricesUpdate.ps1"
echo.
pause
