# ForeverPrices installer: run by "Install ForeverPrices.bat" (next to the ForeverPrices folder in the zip).
# Finds WoW Forever (or asks for the folder), puts ForeverPrices in its Interface\AddOns, and turns on
# auto-update (every 15 minutes, from github.com/jumjumgaming-cloud/ForeverPrices-addon - no account needed).
$ErrorActionPreference = 'Stop'
$Src = Split-Path -Parent $MyInvocation.MyCommand.Path   # the unzipped ForeverPrices folder

function Is-Game($dir) { return $dir -and (Test-Path $dir) -and ((Test-Path (Join-Path $dir 'Interface')) -or (Get-ChildItem $dir -Filter '*.exe' -ErrorAction SilentlyContinue | Select-Object -First 1)) }

function Find-Game {
    $found = @()
    $roots = Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Root }
    foreach ($r in $roots) {
        foreach ($rel in @('World of Warcraft\_forever_', 'Program Files (x86)\World of Warcraft\_forever_', 'Program Files\World of Warcraft\_forever_',
                           'Games\World of Warcraft\_forever_', 'Games\WoW Forever\_forever_', 'WoW Forever\_forever_', 'WoWForever\_forever_')) {
            $d = Join-Path $r $rel
            if (Is-Game $d) { $found += $d }
        }
    }
    if ($found.Count -eq 0) {
        # one or two folders down from each drive
        foreach ($r in $roots) {
            $hits = Get-ChildItem -Path $r -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                Get-ChildItem -Path $_.FullName -Directory -Filter '_forever_' -ErrorAction SilentlyContinue
                Get-ChildItem -Path $_.FullName -Directory -ErrorAction SilentlyContinue | ForEach-Object { Get-ChildItem -Path $_.FullName -Directory -Filter '_forever_' -ErrorAction SilentlyContinue }
            }
            foreach ($h in $hits) { if (Is-Game $h.FullName) { $found += $h.FullName } }
        }
    }
    return $found | Select-Object -Unique
}

function Ask-Game {
    Add-Type -AssemblyName System.Windows.Forms
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Where is WoW Forever? Choose the game folder called _forever_ (inside your World of Warcraft folder).'
    if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
    $d = $dlg.SelectedPath
    if ((Split-Path -Leaf $d) -ne '_forever_' -and (Test-Path (Join-Path $d '_forever_'))) { $d = Join-Path $d '_forever_' }
    return $d
}

try {
    Write-Host 'Installing ForeverPrices...'
    $parent = Split-Path -Parent $Src
    if ((Split-Path -Leaf $parent) -ieq 'AddOns') {
        $target = $Src  # unzipped straight into AddOns: already in place
    } else {
        $games = @(Find-Game)
        if ($games.Count -ge 1) {
            $game = $games[0]
            if ($games.Count -gt 1) { Write-Host "Found WoW Forever in several places - using $game" }
        } else {
            Write-Host "Couldn't find WoW Forever by itself - choose its folder in the window that opens."
            $game = Ask-Game
            if (-not $game) { throw 'no folder chosen' }
        }
        $addons = Join-Path $game 'Interface\AddOns'
        New-Item -ItemType Directory -Force -Path $addons | Out-Null
        $target = Join-Path $addons 'ForeverPrices'
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        Get-ChildItem -Path $Src -File | ForEach-Object { Copy-Item -Path $_.FullName -Destination (Join-Path $target $_.Name) -Force }
        Write-Host "Installed in $target"
    }
    # auto-update: every 15 minutes while you're logged in to Windows (hidden)
    $vbs = Join-Path $target 'ForeverPricesUpdate.vbs'
    $null = schtasks /Create /F /SC MINUTE /MO 15 /TN 'ForeverPrices auto-update' /TR "wscript.exe `"$vbs`"" 2>$null
    if ($LASTEXITCODE -eq 0) {
        Set-Content -Path (Join-Path $target 'autoupdate15.txt') -Value 'every 15 minutes'
        Write-Host 'Auto-update is on: new versions install by themselves, and the game tells you in chat to type /reload.'
    } else {
        Write-Host 'Auto-update could not be turned on - double-click "Update ForeverPrices.bat" in that folder now and then.'
    }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $target 'ForeverPricesUpdate.ps1')
    Write-Host ''
    Write-Host 'Done! Start WoW (or type /reload if it is running). In the character screen, under AddOns, ForeverPrices should be ticked.'
} catch {
    Write-Host "Install failed: $($_.Exception.Message)"
    Write-Host 'You can also unzip the ForeverPrices folder into ...\_forever_\Interface\AddOns yourself, and double-click "Turn on auto-update.bat" in it.'
    exit 1
}
