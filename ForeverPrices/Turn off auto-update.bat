@echo off
schtasks /Delete /F /TN "ForeverPrices auto-update" >nul 2>&1
echo Auto-update is off. You can still update by double-clicking "Update ForeverPrices.bat".
echo.
pause
