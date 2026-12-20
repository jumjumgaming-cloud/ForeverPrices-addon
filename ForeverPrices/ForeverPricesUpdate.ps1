# ForeverPrices updater (for the public download - no GitHub account, no sign-in, nothing uploaded).
# Lives in the addon's own folder (...\Interface\AddOns\ForeverPrices) and updates that folder from
#   https://github.com/jumjumgaming-cloud/ForeverPrices-addon
# It only downloads: version.txt (the newest version's name) and, when that changed, the zip.
# Your prices and history are not in this folder (they're in WTF\...\SavedVariables): never touched.
param([switch]$Quiet)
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
function Set-AutoFlag {
    $null = schtasks /Query /TN $Task 2>$null
    $on = ($LASTEXITCODE -eq 0)
    if ($on -and -not (Test-Path (Join-Path $Addon 'autoupdate15.txt'))) {
        $vbs = Join-Path $Addon 'ForeverPricesUpdate.vbs'
        $null = schtasks /Create /F /SC MINUTE /MO 15 /TN $Task /TR "wscript.exe `"$vbs`"" 2>$null
        if ($LASTEXITCODE -eq 0) { Set-Content -Path (Join-Path $Addon 'autoupdate15.txt') -Value 'every 15 minutes' }
    }
    $vf = Join-Path $Addon 'Version.lua'
    if (-not (Test-Path $vf)) { return }
    $lines = @(Get-Content $vf | Where-Object { $_ -notmatch '^ForeverPricesBuild\.auto' })
    if ($on) { $lines += 'ForeverPricesBuild.auto = 15' }
    $text = ($lines -join "`r`n") + "`r`n"
    if ($text -ne ((Get-Content $vf -Raw) -replace "`r?`n", "`r`n")) { Set-Content -Path $vf -Value $text -NoNewline -Encoding ASCII }
}

try {
    if (-not (Test-Path (Join-Path $Addon 'ForeverPrices.toc'))) { throw "this isn't the ForeverPrices addon folder ($Addon)" }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $latest = (Invoke-WebRequest -UseBasicParsing -Uri "$Base/version.txt" -Headers @{ 'Cache-Control' = 'no-cache' }).Content.Trim()
    if ($latest -notmatch '^[A-Za-z0-9._-]+$') { throw "unexpected version name from GitHub: '$latest'" }
    $cur = ''
    $vf = Join-Path $Addon 'version.txt'
    if (Test-Path $vf) { $cur = (Get-Content $vf -Raw).Trim() }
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
        # every file of the new version; a .bat that's already here stays (Windows reads a running .bat
        # as it goes - replacing it mid-run can break it; they rarely change)
        Get-ChildItem -Path $src -File | ForEach-Object {
            $dest = Join-Path $Addon $_.Name
            if ($_.Extension -ieq '.bat' -and (Test-Path $dest)) { return }
            Copy-Item -Path $_.FullName -Destination $dest -Force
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
