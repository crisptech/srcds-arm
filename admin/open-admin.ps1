# Opens the srcds-arm admin panel from Windows:
#  1. tests from this PC whether players can reach the game port,
#  2. opens an encrypted SSH tunnel to the server,
#  3. opens the panel in your browser, already signed in.
# Double-click open-admin.cmd to run it. Settings are saved in %APPDATA%\srcds-arm\admin.json.
param([switch]$Reset)

$ErrorActionPreference = 'Stop'
$PanelPort = 27099
$ConfigDir = Join-Path $env:APPDATA 'srcds-arm'
$ConfigFile = Join-Path $ConfigDir 'admin.json'

function Write-Step($msg) { Write-Host "  $msg" -ForegroundColor Cyan }
function Stop-WithError($msg) {
    Write-Host ""
    Write-Host "  Problem: $msg" -ForegroundColor Red
    Write-Host ""
    Read-Host "  Press Enter to close" | Out-Null
    exit 1
}

# ---- settings -------------------------------------------------------------
if ($Reset -and (Test-Path $ConfigFile)) { Remove-Item $ConfigFile }
$cfg = $null
if (Test-Path $ConfigFile) {
    $cfg = Get-Content $ConfigFile -Raw | ConvertFrom-Json
    if (-not "$($cfg.host)".Trim()) { $cfg = $null }   # saved without an address: ask again
}
if (-not $cfg) {
    Write-Host ""
    Write-Host "  First time setup (saved for next time)" -ForegroundColor Yellow
    do {
        $ip = Read-Host "  Server public IP address (from your VPS provider or the Oracle instance page)"
        if (-not $ip.Trim()) { Write-Host "  The address is needed, for example 203.0.113.10." -ForegroundColor Yellow }
    } until ($ip.Trim())
    $user = Read-Host "  SSH user name [ubuntu]"
    if (-not $user) { $user = 'ubuntu' }
    $defKey = Join-Path $env:USERPROFILE '.ssh\oracle_css'
    $key = Read-Host "  SSH private key file [$defKey]"
    if (-not $key) { $key = $defKey }
    $gport = Read-Host "  Game port [27015]"
    if (-not $gport) { $gport = '27015' }
    $cfg = [pscustomobject]@{ host = $ip.Trim(); user = $user.Trim(); key = $key.Trim(); gamePort = [int]$gport }
    New-Item -ItemType Directory -Force $ConfigDir | Out-Null
    $cfg | ConvertTo-Json | Set-Content -Encoding utf8 $ConfigFile
}
if (-not (Test-Path $cfg.key)) { Stop-WithError "SSH key not found: $($cfg.key). Run open-admin.cmd -Reset to change it." }
if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) {
    Stop-WithError "ssh is not installed. In Windows Settings > System > Optional features, add 'OpenSSH Client'."
}

Write-Host ""
Write-Host "  srcds-arm admin: $($cfg.user)@$($cfg.host)" -ForegroundColor Green
Write-Host ""

# ---- 1. outside reachability test (A2S_INFO over UDP, like the game's server browser) ----------
function Test-GamePort([string]$h, [int]$p) {
    $udp = New-Object System.Net.Sockets.UdpClient
    $udp.Client.ReceiveTimeout = 3000
    try {
        $req = [byte[]](0xFF, 0xFF, 0xFF, 0xFF) + [Text.Encoding]::ASCII.GetBytes("TSource Engine Query") + [byte[]](0)
        $udp.Connect($h, $p)
        [void]$udp.Send($req, $req.Length)
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        $resp = $udp.Receive([ref]$ep)
        if ($resp.Length -ge 9 -and $resp[4] -eq 0x41) {
            $req2 = $req + $resp[5..8]
            [void]$udp.Send($req2, $req2.Length)
            $resp = $udp.Receive([ref]$ep)
        }
        return ($resp.Length -gt 5 -and $resp[4] -eq 0x49)
    } catch {
        return $false
    } finally {
        $udp.Close()
    }
}
Write-Step "Testing whether players can reach port $($cfg.gamePort) from the internet..."
$outside = if (Test-GamePort $cfg.host $cfg.gamePort) { 'ok' } else { 'fail' }
if ($outside -eq 'ok') { Write-Step "Reachable." } else { Write-Host "  Not reachable (the Health check page explains why)." -ForegroundColor Yellow }

# ---- 2. token + tunnel ------------------------------------------------------
$sshBase = @('-i', $cfg.key, '-o', 'StrictHostKeyChecking=accept-new', '-o', 'ConnectTimeout=10')
Write-Step "Signing in over SSH..."
$token = & ssh @sshBase -o BatchMode=yes "$($cfg.user)@$($cfg.host)" 'sudo cat /etc/srcds-arm/admin.token' 2>$null
if ($LASTEXITCODE -ne 0 -or -not $token) {
    Stop-WithError "Could not log in over SSH or read the panel token. Check the IP and key (open-admin.cmd -Reset), and that install.sh finished on the server."
}
$token = $token.Trim()

$busy = Get-NetTCPConnection -LocalPort $PanelPort -State Listen -ErrorAction SilentlyContinue
if ($busy) { Stop-WithError "Port $PanelPort on this PC is already in use (is another admin window open?)." }

Write-Step "Opening the secure tunnel..."
$tunnelArgs = $sshBase + @('-N', '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=30',
    '-L', "${PanelPort}:127.0.0.1:${PanelPort}", "$($cfg.user)@$($cfg.host)")
$tunnel = Start-Process ssh -ArgumentList $tunnelArgs -PassThru -WindowStyle Hidden

$ready = $false
for ($i = 0; $i -lt 40 -and -not $ready; $i++) {
    Start-Sleep -Milliseconds 250
    if ($tunnel.HasExited) { break }
    try { $c = New-Object System.Net.Sockets.TcpClient('127.0.0.1', $PanelPort); $c.Close(); $ready = $true } catch { }
}
if (-not $ready) {
    if (-not $tunnel.HasExited) { Stop-Process -Id $tunnel.Id -Force }
    Stop-WithError "The tunnel did not come up. Is the panel running on the server? (sudo systemctl status srcds-admin)"
}

# ---- 3. browser -------------------------------------------------------------
Start-Process "http://127.0.0.1:${PanelPort}/#token=$token&outside=$outside"
Write-Host ""
Write-Host "  The admin panel is open in your browser." -ForegroundColor Green
Write-Host "  Keep this window open while you use it."
Write-Host ""
Read-Host "  Press Enter to disconnect" | Out-Null
if (-not $tunnel.HasExited) { Stop-Process -Id $tunnel.Id -Force }
