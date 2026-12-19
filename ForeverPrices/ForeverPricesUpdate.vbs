' Runs ForeverPricesUpdate.ps1 with no window (the hourly auto-update).
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
CreateObject("WScript.Shell").Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & dir & "\ForeverPricesUpdate.ps1"" -Quiet", 0, False
