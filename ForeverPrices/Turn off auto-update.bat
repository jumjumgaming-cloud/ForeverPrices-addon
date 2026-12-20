@echo off
schtasks /Delete /F /TN "ForeverPrices auto-update" >nul 2>&1
del "%~dp0autoupdate15.txt" >nul 2>&1
echo Auto-update is off. You can still update by double-clicking "Update ForeverPrices.bat".
rem (tells the game too: its "new update" message then says to run the update)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0ForeverPricesUpdate.ps1" -Quiet
echo.
pause
