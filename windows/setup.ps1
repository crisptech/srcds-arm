# srcds-arm for Windows: installs a CS:S dedicated server on this PC, optionally with
# Metamod:Source + SourceMod and the jailbreak setup (SM_Hosties, jailbreak.cfg, map cycle).
# Safe to re-run: it updates/validates instead of starting over and keeps your server.cfg.
#
#   powershell -ExecutionPolicy Bypass -File windows\setup.ps1 -Jailbreak
#
# No port forwarding needed when you use a tunnel such as playit.gg (see windows\README.md).
param(
    [string]$Dir = (Join-Path (Split-Path $PSScriptRoot -Parent) 'server'),
    # 27016, not 27015: a CS:S game running on the same PC takes 27015 when it starts first.
    [int]$Port = 27016,
    [int]$Slots = 32,
    [string]$Map = '',
    [ValidateSet('auto', 'x64', 'x86')][string]$Arch = 'auto',
    [switch]$Jailbreak,
    [switch]$NoSourceMod,
    [switch]$SkipGameUpdate,
    # Where players download custom maps (FastDL, windows\fastdl.py). Default: this PC's LAN address,
    # which works for players on this PC and network. For everyone else use a playit TCP tunnel URL.
    # 'off' turns FastDL off. Re-runs keep the last value.
    [string]$DownloadUrl = '',
    # GitHub repository (owner/name, served by GitHub Pages) that gets the website's stats.json
    # (jailbreak setup). Needs a token in server\github-token.txt. 'off' stops publishing.
    # Re-runs keep the last value.
    [string]$StatsRepo = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # makes Invoke-WebRequest much faster on PowerShell 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Repo = Split-Path $PSScriptRoot -Parent
$Downloads = Join-Path $Repo 'downloads'
$SteamCmdDir = Join-Path $Dir 'steamcmd'
$GameDir = Join-Path $Dir 'css'
$Cstrike = Join-Path $GameDir 'cstrike'

$Pins = @{
    SteamCmd = 'https://steamcdn-a.akamaihd.net/client/installer/steamcmd.zip'
    Mms      = 'https://mms.alliedmods.net/mmsdrop/1.12/mmsource-1.12.0-git1231-windows.zip'
    Sm       = 'https://sm.alliedmods.net/smdrop/1.12/sourcemod-1.12.0-git7264-windows.zip'
    Hosties  = 'https://github.com/dataviruset/sm-hosties/releases/download/v2.2.0/sm-hosties-2.2.0.zip'
}

function Write-Step($msg) { Write-Host "==> $msg" -ForegroundColor Cyan }
function Write-Warn($msg) { Write-Host "WARN: $msg" -ForegroundColor Yellow }

function Get-File([string]$Url) {
    New-Item -ItemType Directory -Force $Downloads | Out-Null
    $dest = Join-Path $Downloads ([IO.Path]::GetFileName($Url))
    if (-not (Test-Path $dest)) {
        Write-Step "downloading $([IO.Path]::GetFileName($Url))"
        Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile "$dest.part"
        Move-Item -Force "$dest.part" $dest
    }
    $hash = (Get-FileHash -Algorithm SHA256 $dest).Hash.ToLower()
    Write-Host "    $([IO.Path]::GetFileName($dest)) sha256=$hash ($([math]::Round((Get-Item $dest).Length / 1KB)) KB)"
    return $dest
}

function Expand-To([string]$Zip, [string]$Target) {
    $tmp = Join-Path $env:TEMP ("srcds-arm-" + [guid]::NewGuid().ToString('N'))
    Expand-Archive -Path $Zip -DestinationPath $tmp -Force
    return $tmp
}

# Copies $From into $To. Files under the given config folders are only copied if missing.
function Copy-Tree([string]$From, [string]$To, [string[]]$KeepExisting = @()) {
    Get-ChildItem -Path $From -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($From.Length).TrimStart('\')
        $dst = Join-Path $To $rel
        $keep = $false
        foreach ($k in $KeepExisting) { if ($rel -like "$k\*") { $keep = $true } }
        if ($keep -and (Test-Path $dst)) { return }
        New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
        Copy-Item -Force $_.FullName $dst
    }
}

New-Item -ItemType Directory -Force $Dir, $GameDir | Out-Null
$t0 = Get-Date

# Windows cannot replace files the running server has open.
$running = Get-Process srcds, srcds_win64 -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -and $_.Path.StartsWith((Resolve-Path $GameDir).Path, [StringComparison]::OrdinalIgnoreCase) }
if ($running) {
    throw "The server is running. Stop it first (Stop in the admin panel, or close the server window), then run setup again."
}

# ---- 1. SteamCMD + game files -------------------------------------------------
if (-not (Test-Path (Join-Path $SteamCmdDir 'steamcmd.exe'))) {
    $zip = Get-File $Pins.SteamCmd
    New-Item -ItemType Directory -Force $SteamCmdDir | Out-Null
    Expand-Archive -Path $zip -DestinationPath $SteamCmdDir -Force
}
if (-not $SkipGameUpdate) {
    Write-Step "downloading/validating the CS:S server (app 232330). First time: about 2 GB."
    $steamcmd = Join-Path $SteamCmdDir 'steamcmd.exe'
    for ($try = 1; $try -le 3; $try++) {
        & $steamcmd +force_install_dir $GameDir +login anonymous +app_update 232330 validate +quit
        if (Test-Path (Join-Path $GameDir 'srcds.exe')) { break }
        Write-Warn "SteamCMD finished without the server files (attempt $try), retrying..."
    }
    if (-not (Test-Path (Join-Path $GameDir 'srcds.exe'))) { throw "SteamCMD did not install the server into $GameDir" }
}

# ---- 2. Metamod:Source + SourceMod --------------------------------------------
if (-not $NoSourceMod) {
    foreach ($u in @($Pins.Mms, $Pins.Sm)) {
        $tmp = Expand-To (Get-File $u)
        Copy-Tree $tmp $Cstrike -KeepExisting @('cfg', 'addons\sourcemod\configs')
        Remove-Item -Recurse -Force $tmp
    }
    Write-Step "installed Metamod:Source + SourceMod 1.12"
}

# ---- 3. pick 64-bit or 32-bit ---------------------------------------------------
$has64 = Test-Path (Join-Path $GameDir 'srcds_win64.exe')
$sm64 = $NoSourceMod -or (Test-Path (Join-Path $Cstrike 'addons\sourcemod\bin\x64\sourcemod.2.css.dll'))
if ($Arch -eq 'auto') { $Arch = if ($has64 -and $sm64) { 'x64' } else { 'x86' } }
$Exe = if ($Arch -eq 'x64') { 'srcds_win64.exe' } else { 'srcds.exe' }
if (-not (Test-Path (Join-Path $GameDir $Exe))) { throw "$Exe not found in $GameDir" }
Write-Step "server build: $Arch ($Exe)"

# ---- 4. jailbreak ---------------------------------------------------------------
$jbDir = Join-Path $Repo 'examples\jailbreak'
if ($Jailbreak) {
    if ($NoSourceMod) { throw "-Jailbreak needs SourceMod (remove -NoSourceMod)" }
    $tmp = Expand-To (Get-File $Pins.Hosties)
    $root = (Get-ChildItem $tmp -Recurse -Directory -Filter addons | Select-Object -First 1).Parent.FullName
    Copy-Tree $root $Cstrike -KeepExisting @('cfg')
    Remove-Item -Recurse -Force $tmp
    Copy-Item -Force (Join-Path $jbDir 'cfg\jailbreak.cfg') (Join-Path $Cstrike 'cfg\jailbreak.cfg')
    Write-Step "installed SM_Hosties 2.2.0 and jailbreak.cfg"

    # Our own plugins: compiled from plugins\*.sp with the SourceMod compiler that came with SourceMod.
    $scripting = Join-Path $Cstrike 'addons\sourcemod\scripting'
    $spcomp = Join-Path $scripting 'spcomp.exe'
    $built = @()
    foreach ($sp in Get-ChildItem (Join-Path $Repo 'plugins') -Filter *.sp -ErrorAction SilentlyContinue) {
        $smx = Join-Path $Cstrike "addons\sourcemod\plugins\$($sp.BaseName).smx"
        $out = & $spcomp $sp.FullName "-i$(Join-Path $scripting 'include')" "-o$smx" 2>&1
        if ($LASTEXITCODE -ne 0) { $out | Write-Host; throw "plugin $($sp.Name) did not compile" }
        $built += $sp.BaseName
    }
    if ($built.Count) { Write-Step "compiled plugins: $($built -join ', ')" }

    # Map cycle: the example list, plus maps already in the server's cycle (added with
    # import-maps.ps1), keeping only maps that are actually on the server.
    $present = @(); $missing = @()
    $serverCycle = Join-Path $Cstrike 'cfg\mapcycle.txt'
    $wanted = @(Get-Content (Join-Path $jbDir 'mapcycle.txt'))
    if (Test-Path $serverCycle) { $wanted += @(Get-Content $serverCycle) }
    foreach ($line in $wanted) {
        $m = ($line -split '//')[0].Trim()
        if (-not $m -or $present -contains $m) { continue }
        if (Test-Path (Join-Path $Cstrike "maps\$m.bsp")) { $present += $m } elseif ($missing -notcontains $m) { $missing += $m }
    }
    if ($present.Count) {
        Set-Content -Encoding ascii (Join-Path $Cstrike 'cfg\mapcycle.txt') $present
        if (-not $Map) { $Map = $present[0] }
        Write-Step "map cycle: $($present -join ', ')"
    } else {
        Write-Warn "no jailbreak maps found yet; using de_dust2 until you add some (see windows\README.md)"
    }
    if ($missing.Count) { Write-Warn "not on the server yet (copy the .bsp into $Cstrike\maps): $($missing -join ', ')" }
}
if (-not $Map) { $Map = 'de_dust2' }

# ---- 5. config ------------------------------------------------------------------
$cfgDir = Join-Path $Cstrike 'cfg'
New-Item -ItemType Directory -Force $cfgDir | Out-Null
$rconFile = Join-Path $Dir 'rcon-password.txt'
if (-not (Test-Path $rconFile) -or -not (Get-Content $rconFile -Raw).Trim()) {
    $chars = [char[]]'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $bytes = New-Object byte[] 24
    $rng.GetBytes($bytes)
    $pw = -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
    Set-Content -NoNewline -Encoding ascii $rconFile $pw
}
$pw = (Get-Content $rconFile -Raw).Trim()

# srcds ignores query packets from 127.0.0.1, so tunnels must point at the PC's LAN address.
$lan = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
    Sort-Object { $_.RouteMetric + $_.InterfaceMetric } |
    ForEach-Object { Get-NetIPAddress -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue } |
    Select-Object -First 1 -ExpandProperty IPAddress
if (-not $lan) { $lan = '<your PC LAN IP>' }

# FastDL: keep the last URL unless a new one is given.
$FastDLPort = 27080
$oldJson = Join-Path $Dir 'srcds-arm.json'
if (-not $DownloadUrl -and (Test-Path $oldJson)) {
    $old = Get-Content $oldJson -Raw | ConvertFrom-Json
    if ($old.PSObject.Properties.Name -contains 'download_url') { $DownloadUrl = $old.download_url }
}
if (-not $DownloadUrl) { $DownloadUrl = "http://${lan}:$FastDLPort/" }
if (-not $StatsRepo -and (Test-Path $oldJson)) {
    $old = Get-Content $oldJson -Raw | ConvertFrom-Json
    if ($old.PSObject.Properties.Name -contains 'stats_repo') { $StatsRepo = $old.stats_repo }
}
if (-not $StatsRepo) { $StatsRepo = 'off' }
if ($StatsRepo -ne 'off' -and $StatsRepo -notmatch '^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$') {
    throw "-StatsRepo must look like owner/name (for example crisptech/jailbreak-data), or 'off'."
}
if ($DownloadUrl -ne 'off' -and -not $DownloadUrl.EndsWith('/')) { $DownloadUrl += '/' }
$cfgLines = @('// Written by windows\setup.ps1. Do not edit: re-run the setup.', "rcon_password `"$pw`"")
if ($DownloadUrl -ne 'off') { $cfgLines += "sv_downloadurl `"$DownloadUrl`"" } else { $cfgLines += 'sv_downloadurl ""' }
Set-Content -Encoding ascii (Join-Path $cfgDir 'srcds-arm.cfg') $cfgLines
$serverCfg = Join-Path $cfgDir 'server.cfg'
if (-not (Test-Path $serverCfg)) {
    Set-Content -Encoding ascii $serverCfg @(
        '// Starter server.cfg from srcds-arm. Edit freely; setup will not overwrite it.',
        'hostname "CS:S Jailbreak"',
        'sv_region 255', 'sv_lan 0', 'sv_cheats 0', 'sv_pure 0', 'sv_allowupload 1',
        'sv_minrate 20000', 'sv_maxrate 0', 'sv_mincmdrate 66', 'sv_minupdaterate 66',
        'mp_timelimit 30', 'log on'
    )
}
if ($Jailbreak -and -not (Select-String -Quiet -Path $serverCfg -Pattern '^exec jailbreak.cfg')) {
    Add-Content -Encoding ascii $serverCfg @('', '// added by srcds-arm jailbreak setup', 'exec jailbreak.cfg')
}

# ---- 6. start script --------------------------------------------------------------
$start = Join-Path $Dir 'start-server.cmd'
$fastdlLines = @()
if ($DownloadUrl -ne 'off') {
    # A second start while FastDL runs just exits (port taken), so this never runs twice.
    $fastdlLines = @(
        ('where python >nul 2>nul && start "CS:S FastDL (port ' + $FastDLPort + ')" /min python "' + $Repo + '\windows\fastdl.py" serve --game "%~dp0css\cstrike" --cache "%~dp0fastdl" --port ' + $FastDLPort),
        'where python >nul 2>nul || echo Python 3 is not installed: players download maps slowly from the game server instead of FastDL.'
    )
}
$relayLines = @()
if ($Jailbreak) {
    # Posts !report reports to Discord once server\discord-webhook.txt exists. A second copy exits
    # (lock file), so reports are never posted twice.
    $relayLines = @(
        ('where python >nul 2>nul && start "CS:S Discord reports" /min python "' + $Repo + '\tools\report_relay.py" --reports "%~dp0css\cstrike\addons\sourcemod\data\jb_reports\reports.jsonl" --webhook-file "%~dp0discord-webhook.txt"')
    )
    # Writes server\stats\stats.json for the website every 5 minutes and, with -StatsRepo, puts it
    # on GitHub once server\github-token.txt exists. A second copy exits (lock file).
    $publish = ''
    if ($StatsRepo -ne 'off') { $publish = ' --github-repo ' + $StatsRepo + ' --github-token-file "%~dp0github-token.txt"' }
    $relayLines += ('where python >nul 2>nul && start "CS:S website stats" /min python "' + $Repo + '\tools\stats_export.py" --db "%~dp0css\cstrike\addons\sourcemod\data\sqlite\jb_stats.sq3" --out "%~dp0stats\stats.json" --server ' + $lan + ':' + $Port + $publish)
}
Set-Content -Encoding ascii $start (@(
    '@echo off',
    'rem Starts the CS:S server. Close this window (or type quit in it) to stop the server.',
    'cd /d "%~dp0css"',
    "title CS:S server (port $Port)"
) + $fastdlLines + $relayLines + @(
    ":loop",
    # Windows 11 slows background programs to ~20 server fps; boost.ps1 turns that off for each new srcds.
    "start `"`" /b powershell -NoProfile -ExecutionPolicy Bypass -File `"$Repo\windows\boost.ps1`" -Exe `"%~dp0css\$Exe`"",
    # -ip 0.0.0.0: without it srcds may pick a virtual adapter (WSL, Hyper-V, VPN) and be unreachable.
    "`"%~dp0css\$Exe`" -console -game cstrike -ip 0.0.0.0 -port $Port +clientport $($Port + 10) -nohltv +maxplayers $Slots +map $Map -nocrashdialog -strictportbind -condebug +exec srcds-arm.cfg",
    'echo Server stopped. Restarting in 5 seconds (close this window to stop for good)...',
    'timeout /t 5 >nul',
    'goto loop'
))

# ---- 7. admin panel config + launcher ---------------------------------------------
$cfgJson = [ordered]@{
    name = 'css'; gamedir = $GameDir; port = $Port; slots = $Slots; map = $Map; arch = $Arch
    lan_ip = $lan; jailbreak = [bool]$Jailbreak; repo = $Repo
    # Not 27005: the CS:S game takes it. SourceTV is off (-nohltv): its port 27020 clashes with the game
    # and the alternatives clash with Steam (27031-27036).
    client_port = $Port + 10
    download_url = $DownloadUrl; fastdl_port = $FastDLPort
    stats_repo = $StatsRepo
}
$cfgJson | ConvertTo-Json | Set-Content -Encoding utf8 (Join-Path $Dir 'srcds-arm.json')
Set-Content -Encoding ascii (Join-Path $Dir 'admin-panel.cmd') @(
    '@echo off',
    'rem Opens the admin panel in your browser. Keep this window open while you use it.',
    'title CS:S admin panel',
    'where python >nul 2>nul || (echo Python 3 is needed for the admin panel: https://www.python.org/downloads/ & pause & exit /b 1)',
    "python `"$Repo\admin\panel.py`" --windows `"%~dp0.`" --open",
    'pause'
)

$mins = [math]::Round(((Get-Date) - $t0).TotalMinutes, 1)
Write-Host ""
Write-Host "Done in $mins min." -ForegroundColor Green
Write-Host "  start:     $start"
Write-Host "  admin:     $(Join-Path $Dir 'admin-panel.cmd')"
Write-Host "  game dir:  $GameDir"
Write-Host "  RCON pass: $rconFile"
Write-Host "  check:     python tools\srcds_query.py info ${lan}:$Port"
Write-Host "  public:    make a playit.gg UDP tunnel to local address $lan, port $Port (windows\README.md)"
if ($DownloadUrl -ne 'off') {
    Write-Host "  map downloads (FastDL): $DownloadUrl"
    Write-Host "             for players outside your network: a playit.gg TCP tunnel to $lan, port $FastDLPort,"
    Write-Host "             then run setup again with -DownloadUrl http://<tunnel address>/"
}
if ($Jailbreak) {
    Write-Host "  website stats: $(Join-Path $Dir 'stats\stats.json') (every 5 minutes)"
    if ($StatsRepo -ne 'off') {
        Write-Host "             published to GitHub repo $StatsRepo once $(Join-Path $Dir 'github-token.txt') exists"
    }
}
