# ForeverPrices updater (for the public download - no GitHub account, no sign-in, nothing uploaded).
# Lives in the addon's own folder (...\Interface\AddOns\ForeverPrices) and updates that folder from
#   https://github.com/jumjumgaming-cloud/ForeverPrices-addon
# It only downloads: version.txt (the newest version's name) and, when that changed, the zip.
# Your prices and history are not in this folder (they're in WTF\...\SavedVariables): never touched.
param([switch]$Quiet, [switch]$Register)
$ErrorActionPreference = 'Stop'
$Addon = Split-Path -Parent $MyInvocation.MyCommand.Path
$Base  = 'https://raw.githubusercontent.com/jumjumgaming-cloud/ForeverPrices-addon/main'
$Log   = Join-Path $Addon 'update.log'

function Say([string]$m) {
    $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm')  $m"
    Add-Content -Path $Log -Value $line -Encoding UTF8
    if (-not $Quiet) { Write-Host $m }
}

# Tell the game whether this PC updates by itself (Version.lua, read at login/reload): then its "a new
# update is available" message says /reload, else to run the update. An hourly task from an older version
# of this file becomes every 15 minutes.
$Task = 'ForeverPrices auto-update'
$Marker = Join-Path $Addon 'autoupdate15.txt'
# The Windows task: every 15 minutes while you're logged in (it stays through restarts), also on a laptop
# on battery, and a check missed while the PC was off runs right after you log in. No admin needed.
function Register-Auto {
    $vbs = Join-Path $Addon 'ForeverPricesUpdate.vbs'
    $arg = [Security.SecurityElement]::Escape('"' + $vbs + '"')
    $xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>ForeverPrices: checks for a new version (github.com/jumjumgaming-cloud/ForeverPrices-addon). Turn off: "Turn off auto-update.bat" in the addon folder.</Description></RegistrationInfo>
  <Triggers>
    <TimeTrigger>
      <Repetition><Interval>PT15M</Interval><StopAtDurationEnd>false</StopAtDurationEnd></Repetition>
      <StartBoundary>2026-01-01T00:00:00</StartBoundary>
      <Enabled>true</Enabled>
    </TimeTrigger>
  </Triggers>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <RunOnlyIfNetworkAvailable>true</RunOnlyIfNetworkAvailable>
    <ExecutionTimeLimit>PT10M</ExecutionTimeLimit>
    <Enabled>true</Enabled>
  </Settings>
  <Actions Context="Author">
    <Exec><Command>wscript.exe</Command><Arguments>$arg</Arguments></Exec>
  </Actions>
</Task>
"@
    $file = Join-Path $env:TEMP 'ForeverPricesTask.xml'
    [IO.File]::WriteAllText($file, $xml, [Text.Encoding]::Unicode)
    $null = schtasks /Create /F /TN $Task /XML $file 2>$null
    $ok = ($LASTEXITCODE -eq 0)
    Remove-Item $file -Force -ErrorAction SilentlyContinue
    if (-not $ok) {
        # (the plain way, if this Windows won't take the settings above)
        $null = schtasks /Create /F /SC MINUTE /MO 15 /TN $Task /TR "wscript.exe `"$vbs`"" 2>$null
        $ok = ($LASTEXITCODE -eq 0)
    }
    if ($ok) { Set-Content -Path $Marker -Value '2' }
    return $ok
}
# a .bat from before they could update themselves (they now start with a hand-over to a temp copy)
function Test-OldBat([string]$f) {
    (Test-Path $f) -and -not (Select-String -Path $f -Pattern '--run' -SimpleMatch -Quiet)
}
function Set-AutoFlag {
    $null = schtasks /Query /TN $Task 2>$null
    $on = ($LASTEXITCODE -eq 0)
    # a task from an older version (hourly, or plugged-in only): made again with the settings above
    if ($on -and ((-not (Test-Path $Marker)) -or ((Get-Content $Marker -Raw).Trim() -ne '2'))) { $null = Register-Auto }
    $vf = Join-Path $Addon 'Version.lua'
    if (-not (Test-Path $vf)) { return }
    $lines = @(Get-Content $vf | Where-Object { $_ -notmatch '^ForeverPricesBuild\.auto' })
    if ($on) { $lines += 'ForeverPricesBuild.auto = 15' }
    $text = ($lines -join "`r`n") + "`r`n"
    if ($text -ne ((Get-Content $vf -Raw) -replace "`r?`n", "`r`n")) { Set-Content -Path $vf -Value $text -NoNewline -Encoding ASCII }
}

if ($Register) {
    if (Register-Auto) { Write-Host 'Auto-update is on: ForeverPrices checks for a new version every 15 minutes (it keeps doing that after a restart).' }
    else { Write-Host 'Could not set up the automatic check. You can still update by double-clicking "Update ForeverPrices.bat".' }
}

try {
    if (-not (Test-Path (Join-Path $Addon 'ForeverPrices.toc'))) { throw "this isn't the ForeverPrices addon folder ($Addon)" }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $latest = (Invoke-WebRequest -UseBasicParsing -Uri "$Base/version.txt" -Headers @{ 'Cache-Control' = 'no-cache' }).Content.Trim()
    if ($latest -notmatch '^[A-Za-z0-9._-]+$') { throw "unexpected version name from GitHub: '$latest'" }
    $cur = ''
    $vf = Join-Path $Addon 'version.txt'
    if (Test-Path $vf) { $cur = (Get-Content $vf -Raw).Trim() }
    # .bat files from before they could be updated: fetch this version again to replace them
    if ($latest -eq $cur -and @(Get-ChildItem -Path $Addon -Filter *.bat | Where-Object { Test-OldBat $_.FullName }).Count) { $cur = '' }
    if ($latest -eq $cur) { Say "Up to date ($cur)."; Set-AutoFlag; exit 0 }

    $tmp = Join-Path $env:TEMP ('ForeverPrices-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        Invoke-WebRequest -UseBasicParsing -Uri "$Base/ForeverPrices-addon.zip" -OutFile (Join-Path $tmp 'fp.zip')
        Expand-Archive -Path (Join-Path $tmp 'fp.zip') -DestinationPath $tmp -Force
        $src = Join-Path $tmp 'ForeverPrices'
        if (-not (Test-Path (Join-Path $src 'ForeverPrices.toc')) -or -not (Test-Path (Join-Path $src 'ForeverPrices.lua'))) {
            throw 'the download looks wrong (no ForeverPrices.toc / ForeverPrices.lua) - nothing was changed'
        }
        # every file of the new version, the .bat files too: new-style ones run from a copy in the temp
        # folder, so replacing them is safe even while one is open. An old-style one may be the very file
        # that started this update (Windows reads a running .bat line by line, so swapping it now would
        # scramble the rest of it): that one is replaced right after its window closes.
        $parent = $null
        try { $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" | ForEach-Object { Get-CimInstance Win32_Process -Filter "ProcessId=$($_.ParentProcessId)" } } catch { }
        $fromBat = ($parent -and $parent.Name -ieq 'cmd.exe')
        $later = @()
        Get-ChildItem -Path $src -File | ForEach-Object {
            $dest = Join-Path $Addon $_.Name
            if ($fromBat -and $_.Extension -ieq '.bat' -and (Test-OldBat $dest)) { $later += $_; return }
            Copy-Item -Path $_.FullName -Destination $dest -Force
        }
        if ($later.Count) {
            $stage = Join-Path $env:TEMP ('ForeverPrices-bats-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $stage | Out-Null
            $later | ForEach-Object { Copy-Item -Path $_.FullName -Destination $stage }
            $q = { param($p) "'" + $p.Replace("'", "''") + "'" }
            $cmd = "Wait-Process -Id $($parent.ProcessId) -ErrorAction SilentlyContinue; " +
                   "Copy-Item -Path (Join-Path $(& $q $stage) '*.bat') -Destination $(& $q $Addon) -Force; " +
                   "Remove-Item -Path $(& $q $stage) -Recurse -Force"
            $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
            Start-Process -FilePath powershell.exe -WindowStyle Hidden -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $enc
        }
        Say "Updated ForeverPrices: $cur -> $latest. Type /reload in the game (or restart it) to load it."
    } finally {
        Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
} catch {
    Say "Update failed: $($_.Exception.Message)"
    exit 1
} finally {
    try { Set-AutoFlag } catch { }
}
