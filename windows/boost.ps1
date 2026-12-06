# Keeps Windows from slowing the game server down. start-server.cmd runs this every time it starts srcds.
#
# Windows 11 power saving (EcoQoS and timer throttling) slows programs whose window is minimized or in
# the background. For srcds that meant about 20 server frames and 18 updates per second to players
# instead of 66, which feels like heavy lag. This turns that off for srcds only and raises its priority.
# Measured on the live server: median 20 -> 61 fps, 17.6 -> 50.7 updates/s. No admin rights needed.
param(
    [string]$Exe = '',          # wait for a new srcds started from this file
    [int]$ProcessId = 0,        # or apply to this running process
    [int]$WaitSeconds = 60
)

$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class SrcdsBoost {
    [StructLayout(LayoutKind.Sequential)]
    public struct PPTS { public uint Version; public uint ControlMask; public uint StateMask; }
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetProcessInformation(IntPtr h, int cls, ref PPTS info, int size);
    // ProcessPowerThrottling = 4. ControlMask EXECUTION_SPEED (0x1) | IGNORE_TIMER_RESOLUTION (0x4),
    // StateMask 0 = never throttle this process.
    public static int NoThrottle(IntPtr h) {
        var s = new PPTS { Version = 1, ControlMask = 0x1 | 0x4, StateMask = 0 };
        return SetProcessInformation(h, 4, ref s, Marshal.SizeOf(s)) ? 0 : Marshal.GetLastWin32Error();
    }
}
'@

$started = (Get-Date).AddSeconds(-5)
$p = $null
if ($ProcessId) {
    $p = Get-Process -Id $ProcessId
} elseif ($Exe) {
    $full = [IO.Path]::GetFullPath($Exe)
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while (-not $p -and (Get-Date) -lt $deadline) {
        $p = Get-Process srcds -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -eq $full -and $_.StartTime -ge $started } | Select-Object -First 1
        if (-not $p) { Start-Sleep -Milliseconds 500 }
    }
}
if (-not $p) { Write-Host 'boost: no srcds process found'; exit 1 }

$err = [SrcdsBoost]::NoThrottle($p.Handle)
try { $p.PriorityClass = 'High' } catch { }
Write-Host ("boost: srcds pid {0}: power throttling off ({1}), priority {2}" -f $p.Id, $(if ($err) { "error $err" } else { 'ok' }), (Get-Process -Id $p.Id).PriorityClass)
