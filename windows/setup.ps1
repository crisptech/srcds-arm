# srcds-arm for Windows: installs a CS:S dedicated server on this PC, optionally with
# Metamod:Source + SourceMod, fast map downloads and the admin panel.
# Safe to re-run: it updates/validates instead of starting over and keeps your server.cfg.
# Add-ons (for example a jailbreak setup) install on top with their own installer and can start
# helper programs with the server through server\start-extras\*.cmd.
#
#   powershell -ExecutionPolicy Bypass -File windows\setup.ps1
#
# No port forwarding needed when you use a tunnel such as playit.gg (see windows\README.md).
param(
    [string]$Dir = (Join-Path (Split-Path $PSScriptRoot -Parent) 'server'),
    # 27016, not 27015: a CS:S game running on the same PC takes 27015 when it starts first.
    [int]$Port = 27016,
    [int]$Slots = 32,
    [string]$Map = '',
    [ValidateSet('auto', 'x64', 'x86')][string]$Arch = 'auto',
    [switch]$NoSourceMod,
    [switch]$SkipGameUpdate,
    # Where players download custom maps (FastDL, windows\fastdl.py). Default: this PC's LAN address,
    # which works for players on this PC and network. For everyone else use a playit TCP tunnel URL.
    # 'off' turns FastDL off. Re-runs keep the last value.
    [string]$DownloadUrl = '',
    # The watchdog restarts the server once a day at this time (HH:MM) when nobody is on, or 'off'.
    # Default 05:00. Re-runs keep the last value.
    [string]$DailyRestart = '',
    # 'on' starts the server (through the watchdog) when you sign in to Windows, 'off' stops that.
    # Default off. Re-runs keep the last value.
    [ValidateSet('', 'on', 'off')][string]$Autostart = '',
    # 'off' keeps the server off Steam's public server list (which shows the PC's home IP address,
    # even behind a tunnel like playit.gg). But srcds then also stops answering server info queries,
    # so websites, the admin panel and Steam favorites see it as offline; players can still join.
    # Default on. Re-runs keep the last value.
    [ValidateSet('', 'on', 'off')][string]$SteamList = ''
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
    throw "The server is running. Stop it first (server\stop-server.cmd or Stop in the admin panel), then run setup again."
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

# ---- 4. our plugins + start map ---------------------------------------------------------
if (-not $NoSourceMod) {
    # Our own plugins (plugins\*.sp, e.g. JB Downloads for per-map downloads), compiled with the
    # SourceMod compiler that came with SourceMod.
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
}

# Start map: -Map, else the last one if it is still there, else the first map of the map cycle
# that is on the server (add-ons and import-maps.ps1 fill the cycle), else de_dust2.
$oldJson = Join-Path $Dir 'srcds-arm.json'
$old = $null
if (Test-Path $oldJson) { $old = Get-Content $oldJson -Raw | ConvertFrom-Json }
if (-not $Map -and $old -and $old.map -and ($old.map -eq 'de_dust2' -or (Test-Path (Join-Path $Cstrike "maps\$($old.map).bsp")))) {
    $Map = $old.map
}
$serverCycle = Join-Path $Cstrike 'cfg\mapcycle.txt'
if (-not $Map -and (Test-Path $serverCycle)) {
    foreach ($line in Get-Content $serverCycle) {
        $m = ($line -split '//')[0].Trim()
        if ($m -and (Test-Path (Join-Path $Cstrike "maps\$m.bsp"))) { $Map = $m; break }
    }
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
if (-not $DownloadUrl -and $old -and $old.PSObject.Properties.Name -contains 'download_url') { $DownloadUrl = $old.download_url }
if (-not $DownloadUrl) { $DownloadUrl = "http://${lan}:$FastDLPort/" }
if ($DownloadUrl -ne 'off' -and -not $DownloadUrl.EndsWith('/')) { $DownloadUrl += '/' }
# Settings kept between runs unless given again.
function Get-Kept([string]$Value, [string]$Key, [string]$Default) {
    if ($Value) { return $Value }
    if ($old -and $old.PSObject.Properties.Name -contains $Key -and $old.$Key) { return [string]$old.$Key }
    return $Default
}
$DailyRestart = Get-Kept $DailyRestart 'daily_restart' '05:00'
if ($DailyRestart -ne 'off' -and $DailyRestart -notmatch '^([01]?\d|2[0-3]):[0-5]\d$') { throw "-DailyRestart must look like 05:00, or be 'off'." }
$Autostart = Get-Kept $Autostart 'autostart' 'off'
$SteamList = Get-Kept $SteamList 'steam_list' 'on'

$cfgLines = @('// Written by windows\setup.ps1. Do not edit: re-run the setup.', "rcon_password `"$pw`"")
if ($DownloadUrl -ne 'off') { $cfgLines += "sv_downloadurl `"$DownloadUrl`"" } else { $cfgLines += 'sv_downloadurl ""' }
# Steam's public list shows the address Steam sees, which is your home IP even behind a tunnel. With 0,
# srcds also ignores server info queries (A2S). (Valve spells the setting "adverisement".)
$cfgLines += "sv_allow_server_adverisement_to_master_server $(if ($SteamList -eq 'on') { 1 } else { 0 })"
Set-Content -Encoding ascii (Join-Path $cfgDir 'srcds-arm.cfg') $cfgLines
$serverCfg = Join-Path $cfgDir 'server.cfg'
if (-not (Test-Path $serverCfg)) {
    Set-Content -Encoding ascii $serverCfg @(
        '// Starter server.cfg from srcds-arm. Edit freely; setup will not overwrite it.',
        'hostname "CS:S server"',
        'sv_region 255', 'sv_lan 0', 'sv_cheats 0', 'sv_pure 0', 'sv_allowupload 1',
        'sv_minrate 20000', 'sv_maxrate 0', 'sv_mincmdrate 66', 'sv_minupdaterate 66',
        'mp_timelimit 30', 'log on'
    )
}

# ---- 6. start, stop and helper scripts -----------------------------------------------
$start = Join-Path $Dir 'start-server.cmd'
$helpers = Join-Path $Dir 'start-helpers.cmd'
$watchdog = "python `"$Repo\windows\watchdog.py`" --server `"%~dp0.`""
$fastdlLines = @()
if ($DownloadUrl -ne 'off') {
    # A second start while FastDL runs just exits (port taken), so this never runs twice.
    $fastdlLines = @(
        ('where python >nul 2>nul && start "CS:S FastDL (port ' + $FastDLPort + ')" /min python "' + $Repo + '\windows\fastdl.py" serve --game "%~dp0css\cstrike" --cache "%~dp0fastdl" --port ' + $FastDLPort),
        'where python >nul 2>nul || echo Python 3 is not installed: players download maps slowly from the game server instead of FastDL.'
    )
}
# Add-ons drop .cmd files into server\start-extras to start their own helper windows with the server.
$extrasLines = @(
    'if exist "%~dp0start-extras\*.cmd" for %%f in ("%~dp0start-extras\*.cmd") do call "%%~f"'
)
# Helper windows. The watchdog runs this file again when one of them died; copies that still run exit.
Set-Content -Encoding ascii $helpers (@(
    '@echo off',
    'rem Written by windows\setup.ps1. Starts the helper windows (FastDL, add-ons).'
) + $fastdlLines + $extrasLines)
Set-Content -Encoding ascii (Join-Path $Dir 'stop-server.cmd') @(
    '@echo off',
    'rem Stops the CS:S server on purpose: the watchdog leaves it stopped until you start it again.',
    "where python >nul 2>nul && $watchdog --stop || echo Python 3 is not installed: close the CS:S server window instead.",
    'timeout /t 5 >nul'
)
Set-Content -Encoding ascii $start (@(
    '@echo off',
    'rem Starts the CS:S server. To stop it, use stop-server.cmd or Stop in the admin panel. If you close',
    'rem this window instead, the watchdog starts the server again within a minute.',
    'cd /d "%~dp0css"',
    "title CS:S server (port $Port)",
    'call "%~dp0start-helpers.cmd"',
    # cmd /c start: the watchdog must not be part of this window's process tree, or stopping the
    # server would stop the watchdog too. A second watchdog exits at once.
    "where python >nul 2>nul && cmd /c start `"CS:S watchdog`" /min $watchdog"
) + @(
    ":loop",
    # Windows 11 slows background programs to ~20 server fps; boost.ps1 turns that off for each new srcds.
    "start `"`" /b powershell -NoProfile -ExecutionPolicy Bypass -File `"$Repo\windows\boost.ps1`" -Exe `"%~dp0css\$Exe`"",
    # -ip 0.0.0.0: without it srcds may pick a virtual adapter (WSL, Hyper-V, VPN) and be unreachable.
    "`"%~dp0css\$Exe`" -console -game cstrike -ip 0.0.0.0 -port $Port +clientport $($Port + 10) -nohltv +maxplayers $Slots +map $Map -nocrashdialog -strictportbind -condebug +exec srcds-arm.cfg",
    'echo Server stopped. Restarting in 5 seconds...',
    'timeout /t 5 >nul',
    'goto loop'
))

# ---- 7. admin panel config + launcher ---------------------------------------------
$cfgJson = [ordered]@{
    name = 'css'; gamedir = $GameDir; port = $Port; slots = $Slots; map = $Map; arch = $Arch
    lan_ip = $lan; repo = $Repo
    # Not 27005: the CS:S game takes it. SourceTV is off (-nohltv): its port 27020 clashes with the game
    # and the alternatives clash with Steam (27031-27036).
    client_port = $Port + 10
    download_url = $DownloadUrl; fastdl_port = $FastDLPort
    daily_restart = $DailyRestart; autostart = $Autostart; steam_list = $SteamList
}
# Keep settings that add-ons stored here; 'jailbreak' was the old built-in jailbreak switch.
if ($old) {
    foreach ($p in $old.PSObject.Properties) {
        if (-not $cfgJson.Contains($p.Name) -and $p.Name -ne 'jailbreak') { $cfgJson[$p.Name] = $p.Value }
    }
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

# ---- 8. start with Windows ------------------------------------------------------------
# A file in your Startup folder (no admin rights needed) that starts the watchdog when you sign in;
# the watchdog then starts the server, unless it was stopped on purpose.
$startupDir = [Environment]::GetFolderPath('Startup')
$startupFile = Join-Path $startupDir "CS-S server ($([IO.Path]::GetFileName($Dir))).cmd"
if ($Autostart -eq 'on') {
    Set-Content -Encoding ascii $startupFile @(
        '@echo off',
        "rem Written by srcds-arm windows\setup.ps1 -Autostart on. Remove with -Autostart off.",
        "start `"CS:S watchdog`" /min python `"$Repo\windows\watchdog.py`" --server `"$Dir`""
    )
} elseif (Test-Path $startupFile) {
    Remove-Item -Force $startupFile
}

$mins = [math]::Round(((Get-Date) - $t0).TotalMinutes, 1)
Write-Host ""
Write-Host "Done in $mins min." -ForegroundColor Green
Write-Host "  start:     $start"
Write-Host "  stop:      $(Join-Path $Dir 'stop-server.cmd') (the watchdog keeps it running otherwise)"
Write-Host "  watchdog:  daily restart $DailyRestart, start with Windows $Autostart, Steam server list $SteamList (log: $(Join-Path $Dir 'watchdog.log'))"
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
