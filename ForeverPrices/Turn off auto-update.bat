@echo off
rem (runs from a copy in your temp folder, so an update can replace this file safely while it runs)
if "%~1"=="--run" goto run
copy /y "%~f0" "%TEMP%\ForeverPrices-%~nx0" >nul
"%TEMP%\ForeverPrices-%~nx0" --run "%~dp0"
:run
set "FP=%~2"
schtasks /Delete /F /TN "ForeverPrices auto-update" >nul 2>&1
del "%FP%autoupdate15.txt" >nul 2>&1
echo Auto-update is off. You can still update by double-clicking "Update ForeverPrices.bat".
rem (tells the game too: its "new update" message then says to run the update)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%FP%ForeverPricesUpdate.ps1" -Quiet
echo.
pause
