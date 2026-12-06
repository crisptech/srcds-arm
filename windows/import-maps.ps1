# Adds custom maps to the Windows server from downloaded archives (.zip, .rar, .7z) or folders.
#
#   powershell -ExecutionPolicy Bypass -File windows\import-maps.ps1 -From C:\path\to\downloads
#
# For each archive it:
#   1. unpacks it into its own folder (Windows' built-in tar; nothing from the archive is run),
#   2. copies only map and content files (.bsp, .nav, materials, models, sounds, particles) into
#      the server, never overwriting a file that is already there,
#   3. skips maps over 64 MB, because players cannot download those in game,
#   4. writes the map's list of extra files for the JB Downloads plugin, so players download only
#      what the map they join needs,
#   5. adds the map to the map cycle (and so to the end-of-map vote).
# Stop the server first; new maps show up after it starts again.
param(
    [Parameter(Mandatory = $true)][string]$From,
    [string]$Dir = '',   # default: <repo>\server
    [switch]$AllowLarge   # install maps over 64 MB anyway (needs FastDL for players to get them)
)

$ErrorActionPreference = 'Stop'
# $PSScriptRoot is empty inside param() defaults on Windows PowerShell 5.1, so resolve it here.
$Repo = Split-Path $PSScriptRoot -Parent
if (-not $Dir) { $Dir = Join-Path $Repo 'server' }
$Cstrike = Join-Path $Dir 'css\cstrike'
$ListDir = Join-Path $Cstrike 'addons\sourcemod\configs\jb_downloads'
$Cycle = Join-Path $Cstrike 'cfg\mapcycle.txt'
$Work = Join-Path $Repo 'downloads\extracted'
$MaxBsp = 64MB   # net_maxfilesize can go no higher

# Only these file types are ever copied into the server.
$ContentExt = @('.vmt', '.vtf', '.mdl', '.vvd', '.vtx', '.phy', '.ani', '.wav', '.mp3', '.pcf')
$Roots = @('materials', 'models', 'sound', 'particles')

function Write-Step($msg) { Write-Host "==> $msg" -ForegroundColor Cyan }
function Write-Warn($msg) { Write-Host "WARN: $msg" -ForegroundColor Yellow }

if (-not (Test-Path $Cstrike)) { throw "No server at $Dir. Run windows\setup.ps1 first." }
if (Get-Process srcds -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$Dir*" }) {
    throw "The server is running. Stop it first (close its window or use the admin panel), then run this again."
}
$tar = Join-Path $env:SystemRoot 'System32\tar.exe'
if (-not (Test-Path $tar)) { throw "tar.exe not found (it ships with Windows 10 1803 and later)." }
New-Item -ItemType Directory -Force $ListDir, $Work | Out-Null

# Path inside cstrike\ for a file from an archive, or $null if it is not something we install.
function Get-GamePath([string]$rel) {
    $parts = $rel -split '[\\/]'
    $name = $parts[-1]
    $ext = [IO.Path]::GetExtension($name).ToLower()
    if ($ext -eq '.bsp' -or $ext -eq '.nav') { return "maps\$name" }
    if ($ContentExt -notcontains $ext) { return $null }
    for ($i = 0; $i -lt $parts.Count - 1; $i++) {
        if ($Roots -contains $parts[$i].ToLower()) { return ($parts[$i..($parts.Count - 1)] -join '\').ToLower() }
    }
    return $null   # a texture or model with no folder: we cannot tell where it belongs
}

$sources = @(Get-ChildItem -Path $From -Recurse -File | Where-Object { $_.Extension -in '.zip', '.rar', '.7z' })
if (-not $sources) { throw "No .zip, .rar or .7z files under $From" }

$report = @()
$cycleNames = @()
if (Test-Path $Cycle) { $cycleNames = @(Get-Content $Cycle | ForEach-Object { ($_ -split '//')[0].Trim() } | Where-Object { $_ }) }

foreach ($src in $sources) {
    $out = Join-Path $Work ([IO.Path]::GetFileNameWithoutExtension($src.Name) + '_' + $src.Directory.Name)
    if (Test-Path $out) { Remove-Item -Recurse -Force $out }
    New-Item -ItemType Directory -Force $out | Out-Null
    & $tar -xf $src.FullName -C $out 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Warn "$($src.Name): could not unpack (tar exit $LASTEXITCODE)"; $report += [pscustomobject]@{ Archive = $src.Name; Map = '-'; MB = ''; Extra = ''; Result = 'could not unpack' }; continue }

    $files = @(Get-ChildItem -Path $out -Recurse -File)
    $bsps = @($files | Where-Object { $_.Extension -eq '.bsp' })
    if (-not $bsps) { $report += [pscustomobject]@{ Archive = $src.Name; Map = '-'; MB = ''; Extra = ''; Result = 'no .bsp inside' }; continue }

    # Extra content in this archive (shared by every map in it).
    $content = @()
    $skipped = 0
    foreach ($f in $files) {
        if ($f.Extension -in '.bsp', '.nav') { continue }
        $rel = $f.FullName.Substring($out.Length).TrimStart('\')
        $game = Get-GamePath $rel
        if (-not $game) { $skipped++; continue }
        $dst = Join-Path $Cstrike $game
        if (Test-Path $dst) {
            if ((Get-Item $dst).Length -ne $f.Length) { Write-Warn "$($src.Name): $game already exists with different content; keeping the existing one" }
        } else {
            New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
            Copy-Item $f.FullName $dst
        }
        $content += ($game -replace '\\', '/')
    }

    foreach ($bsp in $bsps) {
        $map = [IO.Path]::GetFileNameWithoutExtension($bsp.Name).ToLower()
        $mb = [math]::Round($bsp.Length / 1MB, 1)
        if ($bsp.Length -gt $MaxBsp -and -not $AllowLarge) {
            $report += [pscustomobject]@{ Archive = $src.Name; Map = $map; MB = $mb; Extra = $content.Count; Result = 'SKIPPED: over 64 MB' }
            continue
        }
        $dst = Join-Path $Cstrike "maps\$map.bsp"
        if (-not (Test-Path $dst)) { Copy-Item $bsp.FullName $dst }
        $nav = $files | Where-Object { $_.Name -ieq "$map.nav" } | Select-Object -First 1
        if ($nav -and -not (Test-Path (Join-Path $Cstrike "maps\$map.nav"))) { Copy-Item $nav.FullName (Join-Path $Cstrike "maps\$map.nav") }
        $list = Join-Path $ListDir "$map.txt"
        if ($content) {
            Set-Content -Encoding ascii $list (@("// extra files for $map, from $($src.Name)") + ($content | Sort-Object -Unique))
        } elseif (Test-Path $list) { Remove-Item $list }
        if ($cycleNames -notcontains $map) { $cycleNames += $map }
        $report += [pscustomobject]@{ Archive = $src.Name; Map = $map; MB = $mb; Extra = $content.Count; Result = 'installed' }
    }
    if ($skipped) { Write-Host "    $($src.Name): ignored $skipped file(s) that are not map content (readmes, images, etc.)" }
}

Set-Content -Encoding ascii $Cycle $cycleNames
$report | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$ok = @($report | Where-Object { $_.Result -eq 'installed' }).Count
Write-Step "$ok map(s) installed. Map cycle: $($cycleNames.Count) maps. Start the server to use them."
