"""WindowsSystem: the admin panel's view of a CS:S server running on a Windows PC
(installed by windows\\setup.ps1), with the same methods as LinuxSystem.

The server runs in the console window opened by start-server.cmd, which restarts srcds if it
crashes. The panel starts and stops that window, reads cstrike\\console.log (srcds -condebug)
and uses only the standard library (ctypes for process and memory info).
"""

from __future__ import annotations

import ctypes
import json
import os
import platform
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
from ctypes import wintypes
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools"))
from srcds_query import Rcon, a2s_info, a2s_players  # noqa: E402
from system import NAME_RE, Jobs  # noqa: E402

CREATE_NEW_CONSOLE = 0x00000010
CREATE_NO_WINDOW = 0x08000000


# ---------------------------------------------------------------------------
# Pure parsers (unit-tested on any OS)
# ---------------------------------------------------------------------------
def parse_netstat(text: str, proto: str, port: int) -> bool:
    """True if `netstat -ano -p UDP|TCP` output shows something bound/listening on `port`."""
    for line in text.splitlines():
        cols = line.split()
        if len(cols) < 4 or cols[0].upper() != proto.upper():
            continue
        if not re.search(rf"[:.]{port}$", cols[1]):
            continue
        if proto.lower() == "tcp" and "LISTEN" not in line.upper():
            continue
        return True
    return False


def netstat_owner(text: str, proto: str, port: int) -> int | None:
    """PID bound to `port` in `netstat -ano -p UDP|TCP` output (TCP: listening only), else None."""
    for line in text.splitlines():
        cols = line.split()
        if len(cols) < 4 or cols[0].upper() != proto.upper() or not re.search(rf"[:.]{port}$", cols[1]):
            continue
        if proto.lower() == "tcp" and "LISTEN" not in line.upper():
            continue
        try:
            return int(cols[-1])
        except ValueError:
            return None
    return None


GAME_CLIENTS = {"cstrike.exe": "your CS:S game", "cstrike_win64.exe": "your CS:S game", "hl2.exe": "a Source game",
                "srcds.exe": "another CS:S server", "srcds_win64.exe": "another CS:S server"}


def parse_powercfg_minutes(text: str) -> dict:
    """Minutes until sleep from `powercfg /query SCHEME_CURRENT SUB_SLEEP STANDBYIDLE` (0 = never)."""
    out = {}
    for kind, key in (("AC", "ac"), ("DC", "dc")):
        m = re.search(rf"Current {kind} Power Setting Index:\s*0x([0-9a-fA-F]+)", text)
        if m:
            out[key] = int(m.group(1), 16) // 60
    return out


def tail_lines(path: Path, max_bytes: int = 400_000) -> list[str]:
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            f.seek(max(0, size - max_bytes))
            data = f.read()
    except OSError:
        return []
    lines = data.decode("utf-8", errors="replace").splitlines()
    return lines[1:] if size > max_bytes else lines


def primary_ip() -> str:
    """The LAN address Windows uses for internet traffic. A UDP connect sends no packets."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1", 9))
            return s.getsockname()[0]
    except OSError:
        return ""


# ---------------------------------------------------------------------------
# Win32 helpers
# ---------------------------------------------------------------------------
class _PROCESSENTRY32W(ctypes.Structure):
    _fields_ = [("dwSize", wintypes.DWORD), ("cntUsage", wintypes.DWORD), ("th32ProcessID", wintypes.DWORD),
                ("th32DefaultHeapID", ctypes.c_size_t), ("th32ModuleID", wintypes.DWORD),
                ("cntThreads", wintypes.DWORD), ("th32ParentProcessID", wintypes.DWORD),
                ("pcPriClassBase", ctypes.c_long), ("dwFlags", wintypes.DWORD), ("szExeFile", wintypes.WCHAR * 260)]


class _MEMORYSTATUSEX(ctypes.Structure):
    _fields_ = [("dwLength", wintypes.DWORD), ("dwMemoryLoad", wintypes.DWORD), ("ullTotalPhys", ctypes.c_ulonglong),
                ("ullAvailPhys", ctypes.c_ulonglong), ("ullTotalPageFile", ctypes.c_ulonglong),
                ("ullAvailPageFile", ctypes.c_ulonglong), ("ullTotalVirtual", ctypes.c_ulonglong),
                ("ullAvailVirtual", ctypes.c_ulonglong), ("ullAvailExtendedVirtual", ctypes.c_ulonglong)]


class _PROCESS_MEMORY_COUNTERS(ctypes.Structure):
    _fields_ = [("cb", wintypes.DWORD), ("PageFaultCount", wintypes.DWORD), ("PeakWorkingSetSize", ctypes.c_size_t),
                ("WorkingSetSize", ctypes.c_size_t), ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
                ("QuotaPagedPoolUsage", ctypes.c_size_t), ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
                ("QuotaNonPagedPoolUsage", ctypes.c_size_t), ("PagefileUsage", ctypes.c_size_t),
                ("PeakPagefileUsage", ctypes.c_size_t)]


def _k32():
    k = ctypes.WinDLL("kernel32", use_last_error=True)
    k.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
    k.OpenProcess.restype = wintypes.HANDLE
    k.GetTickCount64.restype = ctypes.c_ulonglong
    return k


def list_processes() -> list[dict]:
    k = _k32()
    snap = k.CreateToolhelp32Snapshot(0x2, 0)
    out = []
    entry = _PROCESSENTRY32W()
    entry.dwSize = ctypes.sizeof(entry)
    try:
        ok = k.Process32FirstW(snap, ctypes.byref(entry))
        while ok:
            out.append({"pid": entry.th32ProcessID, "ppid": entry.th32ParentProcessID, "name": entry.szExeFile})
            ok = k.Process32NextW(snap, ctypes.byref(entry))
    finally:
        k.CloseHandle(snap)
    return out


def _open(pid: int):
    return _k32().OpenProcess(0x1000 | 0x0400, False, pid)  # QUERY_LIMITED_INFORMATION | QUERY_INFORMATION


def process_path(pid: int) -> str:
    k = _k32()
    h = _open(pid)
    if not h:
        return ""
    try:
        buf = ctypes.create_unicode_buffer(1024)
        size = wintypes.DWORD(1024)
        return buf.value if k.QueryFullProcessImageNameW(h, 0, buf, ctypes.byref(size)) else ""
    finally:
        k.CloseHandle(h)


class _UNICODE_STRING(ctypes.Structure):
    _fields_ = [("Length", ctypes.c_ushort), ("MaximumLength", ctypes.c_ushort), ("Buffer", ctypes.c_void_p)]


def process_cmdline(pid: int) -> str:
    """Full command line of a process ("" if it is gone or not ours). Windows 8.1 or newer."""
    h = _open(pid)
    if not h:
        return ""
    try:
        nt = ctypes.WinDLL("ntdll")
        nt.NtQueryInformationProcess.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p,
                                                 wintypes.ULONG, ctypes.POINTER(wintypes.ULONG)]
        size = wintypes.ULONG(0)
        nt.NtQueryInformationProcess(h, 60, None, 0, ctypes.byref(size))   # 60 = ProcessCommandLineInformation
        if not size.value:
            return ""
        buf = ctypes.create_string_buffer(size.value)
        if nt.NtQueryInformationProcess(h, 60, buf, size, ctypes.byref(size)) != 0:
            return ""
        us = _UNICODE_STRING.from_buffer(buf)
        return ctypes.wstring_at(us.Buffer, us.Length // 2) if us.Buffer else ""
    finally:
        _k32().CloseHandle(h)


def process_times(pid: int) -> tuple[float, float] | None:
    """(creation time as unix seconds, total CPU seconds)."""
    k = _k32()
    h = _open(pid)
    if not h:
        return None
    try:
        c, e, kt, ut = (wintypes.FILETIME() for _ in range(4))
        if not k.GetProcessTimes(h, ctypes.byref(c), ctypes.byref(e), ctypes.byref(kt), ctypes.byref(ut)):
            return None
        ft = lambda f: (f.dwHighDateTime << 32) | f.dwLowDateTime  # noqa: E731
        created = ft(c) / 1e7 - 11644473600
        return created, (ft(kt) + ft(ut)) / 1e7
    finally:
        k.CloseHandle(h)


def process_rss_mb(pid: int) -> float:
    h = _open(pid)
    if not h:
        return 0.0
    try:
        pmc = _PROCESS_MEMORY_COUNTERS()
        pmc.cb = ctypes.sizeof(pmc)
        ok = ctypes.WinDLL("psapi").GetProcessMemoryInfo(h, ctypes.byref(pmc), pmc.cb)
        return pmc.WorkingSetSize / 1048576 if ok else 0.0
    finally:
        _k32().CloseHandle(h)


def system_cpu_busy(interval: float = 1.0) -> float:
    k = _k32()

    def snap():
        i, kt, ut = wintypes.FILETIME(), wintypes.FILETIME(), wintypes.FILETIME()
        k.GetSystemTimes(ctypes.byref(i), ctypes.byref(kt), ctypes.byref(ut))
        v = lambda f: (f.dwHighDateTime << 32) | f.dwLowDateTime  # noqa: E731
        return v(i), v(kt) + v(ut)   # kernel time includes idle time

    i0, t0 = snap()
    time.sleep(interval)
    i1, t1 = snap()
    return round(100 * (1 - (i1 - i0) / max(1, t1 - t0)), 1)


# ---------------------------------------------------------------------------
class WindowsSystem:
    demo = False
    platform = "windows"

    def __init__(self, server_dir: str):
        self.dir = Path(server_dir).resolve()
        self.cfg_file = self.dir / "srcds-arm.json"
        self.settings_file = self.dir / "admin-settings.json"
        self.srcds_home = str(self.dir)
        self.jobs = Jobs()
        # Re-entrant: restart calls stop while already holding the lock.
        self._lock = threading.RLock()

    # ---- config ----------------------------------------------------------
    def _cfg(self) -> dict:
        try:
            return json.loads(self.cfg_file.read_text(encoding="utf-8-sig"))
        except (OSError, ValueError):
            raise ValueError(f"No server set up in {self.dir}. Run windows\\setup.ps1 first.") from None

    def instances(self) -> list[dict]:
        try:
            return [self.instance(self._cfg().get("name", "css"))]
        except ValueError:
            return []

    def instance(self, name: str) -> dict:
        c = self._cfg()
        if not NAME_RE.match(name or "") or name != c.get("name", "css"):
            raise ValueError(f"no server called '{name}'")
        return {"NAME": c.get("name", "css"), "GAMEDIR": c["gamedir"], "ARCH": c.get("arch", "x86"),
                "PORT": str(c.get("port", 27015)), "SLOTS": str(c.get("slots", 32)), "MAP": c.get("map", ""),
                "LAN_IP": c.get("lan_ip", ""),
                "FASTDL": "0", "BOX64_PROFILE": "n/a", "PLATFORM": "windows"}

    def get_settings(self, name: str) -> dict:
        try:
            return json.loads(self.settings_file.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return {}

    def set_settings(self, name: str, values: dict) -> None:
        s = self.get_settings(name)
        s.update(values)
        self.settings_file.write_text(json.dumps(s, indent=2), encoding="utf-8")

    # ---- processes ---------------------------------------------------------
    def _find(self) -> tuple[dict | None, dict | None]:
        """(srcds process of this install, the start-server.cmd loop that owns it)."""
        gamedir = str(Path(self._cfg()["gamedir"]).resolve()).lower()
        procs = list_processes()
        by_pid = {p["pid"]: p for p in procs}
        srcds = None
        for p in procs:
            if p["name"].lower().startswith("srcds") and process_path(p["pid"]).lower().startswith(gamedir):
                srcds = p
                break
        loop = None
        if srcds:
            parent = by_pid.get(srcds["ppid"])
            if parent and parent["name"].lower() == "cmd.exe":
                loop = parent
        elif getattr(self, "_loop_pid", None) and self._loop_pid in by_pid and by_pid[self._loop_pid]["name"].lower() == "cmd.exe":
            loop = by_pid[self._loop_pid]
        return srcds, loop

    def service(self, name: str) -> dict:
        srcds, loop = self._find()
        if not srcds:
            return {"active": "activating" if loop else "inactive", "sub": "", "since": "", "restarts": 0,
                    "pid": 0, "last_exit": "", "enabled": "", "autorestart": bool(loop)}
        t = process_times(srcds["pid"])
        since = time.strftime("%a %Y-%m-%d %H:%M:%S", time.localtime(t[0])) if t else ""
        return {"active": "active", "sub": "running", "since": since, "restarts": 0, "pid": srcds["pid"],
                "last_exit": "", "enabled": "", "autorestart": bool(loop)}

    def _kill(self, pid: int, tree: bool = False) -> None:
        args = ["taskkill", "/PID", str(pid), "/F"] + (["/T"] if tree else [])
        subprocess.run(args, capture_output=True, creationflags=CREATE_NO_WINDOW)

    @property
    def stop_flag(self) -> Path:
        """Exists while the server was stopped on purpose; the watchdog leaves it stopped then."""
        return self.dir / "stopped.flag"

    def halt(self) -> None:
        """Stop the start-server.cmd loop and srcds without marking it as stopped on purpose."""
        with self._lock:
            srcds, loop = self._find()
            if loop:
                self._kill(loop["pid"], tree=True)
            if srcds:
                self._kill(srcds["pid"])

    def service_action(self, name: str, action: str) -> str:
        if action not in ("start", "stop", "restart"):
            raise ValueError("bad action")
        with self._lock:
            if action == "stop":
                try:
                    self.stop_flag.write_text(time.strftime("%Y-%m-%d %H:%M:%S"), encoding="utf-8")
                except OSError:
                    pass
                self.halt()
                return "Server stopped."
            self.stop_flag.unlink(missing_ok=True)
            srcds, loop = self._find()
            if action == "restart" and srcds and loop:
                self._kill(srcds["pid"])   # the start-server.cmd loop starts it again in ~5 s
                return "Restarting. The server is back in about 10 seconds."
            if srcds or loop:
                if action == "start":
                    return "The server is already running."
                self.halt()
                time.sleep(1)
            busy = self.port_conflicts()
            if busy:
                raise RuntimeError(busy[0]["message"])
            start = self.dir / "start-server.cmd"
            if not start.exists():
                raise RuntimeError(f"{start} is missing. Run windows\\setup.ps1 again.")
            si = subprocess.STARTUPINFO()
            si.dwFlags |= subprocess.STARTF_USESHOWWINDOW
            si.wShowWindow = 7  # SW_SHOWMINNOACTIVE: minimized, does not steal focus
            p = subprocess.Popen(["cmd.exe", "/c", str(start)], cwd=str(self.dir),
                                 creationflags=CREATE_NEW_CONSOLE, startupinfo=si)
            self._loop_pid = p.pid
            return "Starting. The server is ready in a few seconds."

    def process(self, pid: int) -> dict:
        if pid <= 0:
            return {}
        a = process_times(pid)
        t0 = time.monotonic()
        time.sleep(0.5)
        b = process_times(pid)
        if not a or not b:
            return {}
        cpu = 100 * (b[1] - a[1]) / (time.monotonic() - t0)
        return {"cpu_pct": round(cpu, 1), "rss_mb": round(process_rss_mb(pid))}

    # ---- machine -----------------------------------------------------------
    def machine(self) -> dict:
        info: dict = {"arch": platform.machine(), "cores": os.cpu_count(), "kernel": platform.version()}
        try:
            import winreg
            with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, r"HARDWARE\DESCRIPTION\System\CentralProcessor\0") as k:
                info["cpu"] = winreg.QueryValueEx(k, "ProcessorNameString")[0].strip()
        except OSError:
            info["cpu"] = platform.processor() or "unknown"
        build = int(platform.version().split(".")[-1]) if platform.version().split(".")[-1].isdigit() else 0
        info["os"] = f"Windows {'11' if build >= 22000 else platform.release()} (build {build})"
        k = _k32()
        info["uptime_s"] = int(k.GetTickCount64() / 1000)
        ms = _MEMORYSTATUSEX()
        ms.dwLength = ctypes.sizeof(ms)
        k.GlobalMemoryStatusEx(ctypes.byref(ms))
        info["mem_total_mb"], info["mem_avail_mb"] = ms.ullTotalPhys // 1048576, ms.ullAvailPhys // 1048576
        du = shutil.disk_usage(self.dir)
        info["disk_total_gb"], info["disk_free_gb"] = round(du.total / 1e9, 1), round(du.free / 1e9, 1)
        info["cpu_busy_pct"] = system_cpu_busy(1.0)
        info["load"] = None
        return info

    def box64(self) -> dict:
        return {"installed": False, "not_needed": True}

    # ---- game ------------------------------------------------------------
    def _lan(self) -> str:
        # srcds ignores queries from 127.0.0.1, so ask on the LAN address like playit does.
        return self._cfg().get("lan_ip") or primary_ip() or "127.0.0.1"

    def query(self, port: int) -> dict:
        return a2s_info(self._lan(), port, timeout=2)

    def query_players(self, port: int) -> list[dict]:
        return a2s_players(self._lan(), port, timeout=2)

    def query_public(self, address: str) -> dict:
        host, _, port = address.rpartition(":")
        return a2s_info(host, int(port), timeout=4)

    def rcon_password(self, name: str) -> str:
        return (self.dir / "rcon-password.txt").read_text(encoding="utf-8-sig").strip()

    def rcon(self, name: str, port: int, command: str) -> str:
        with Rcon("127.0.0.1", port, self.rcon_password(name), timeout=5) as r:
            return r.command(command)

    # ---- files ---------------------------------------------------------------
    def file_info(self, path: str) -> dict:
        p = Path(path)
        if not p.exists():
            return {"exists": False}
        st = p.stat()
        return {"exists": True, "mode": "", "size": st.st_size, "mtime": st.st_mtime, "target": str(p), "target_exists": True}

    def dir_size_mb(self, path: str) -> float:
        total = 0
        for root, _, files in os.walk(path):
            for f in files:
                try:
                    total += os.path.getsize(os.path.join(root, f))
                except OSError:
                    pass
        return round(total / 1048576, 1)

    def maps(self, gamedir: str) -> list[str]:
        return sorted(p.stem for p in (Path(gamedir) / "cstrike" / "maps").glob("*.bsp"))

    def read_text(self, path: str, limit: int = 200_000) -> str:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read(limit)

    def write_config(self, path: str, text: str) -> str:
        p = Path(path)
        backup = p.with_name(p.name + time.strftime(".%Y%m%d-%H%M%S.bak"))
        if p.exists():
            shutil.copy2(p, backup)
        tmp = p.with_name(p.name + ".tmp")
        tmp.write_text(text, encoding="utf-8")
        os.replace(tmp, p)
        return str(backup) if backup.exists() else ""

    # ---- network ---------------------------------------------------------------
    def listening(self, proto: str, port: int) -> bool:
        out = subprocess.run(["netstat", "-ano", "-p", proto.upper()], capture_output=True, text=True,
                             creationflags=CREATE_NO_WINDOW).stdout
        return parse_netstat(out, proto, port)

    def port_owner(self, proto: str, port: int) -> dict | None:
        out = subprocess.run(["netstat", "-ano", "-p", proto.upper()], capture_output=True, text=True,
                             creationflags=CREATE_NO_WINDOW).stdout
        pid = netstat_owner(out, proto, port)
        if pid is None:
            return None
        name = next((p["name"] for p in list_processes() if p["pid"] == pid), "unknown")
        return {"pid": pid, "name": name, "path": process_path(pid)}

    def port_conflicts(self) -> list[dict]:
        """Ports the server needs that another program holds (not our own srcds)."""
        c = self._cfg()
        gamedir = str(Path(c["gamedir"]).resolve()).lower()
        port = int(c.get("port", 27015))
        out = []
        for proto, p, what in (("udp", port, "game port"), ("tcp", port, "admin port"),
                               ("udp", int(c.get("client_port", port + 10)), "client port")):
            o = self.port_owner(proto, p)
            if not o or o["path"].lower().startswith(gamedir):
                continue
            who = GAME_CLIENTS.get(o["name"].lower(), o["name"])
            hint = (" Close the game (or leave its local server) and press Start again. To play on your own "
                    "server, join it with connect instead of using Create Server."
                    if "game" in who else " Close that program and press Start again.")
            out.append({**o, "proto": proto, "port": p, "who": who,
                        "message": f"Port {p}/{proto.upper()} ({what}) is in use by {who} ({o['name']}).{hint}"})
        return out

    def firewall_open(self, proto: str, port: int):
        return None  # not needed: playit reaches the server from inside the PC

    def current_lan_ip(self) -> str:
        return primary_ip()

    def playit_running(self) -> bool:
        return any("playit" in p["name"].lower() for p in list_processes())

    def watchdog_info(self) -> dict:
        """Is windows\\watchdog.py running for this server (it holds watchdog.lock), and its settings."""
        running = False
        lock = self.dir / "watchdog.lock"
        if lock.exists():
            import msvcrt
            try:
                with open(lock, "a+b") as f:
                    try:
                        msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
                        msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)
                    except OSError:
                        running = True
            except OSError:
                pass
        c = self._cfg()
        last = tail_lines(self.dir / "watchdog.log", 4000)
        return {"running": running, "autostart": c.get("autostart", "off") == "on",
                "daily_restart": c.get("daily_restart", "05:00"), "stopped_on_purpose": self.stop_flag.exists(),
                "last": last[-1] if last else ""}

    def sleep_minutes(self) -> dict:
        out = subprocess.run(["powercfg", "/query", "SCHEME_CURRENT", "SUB_SLEEP", "STANDBYIDLE"],
                             capture_output=True, text=True, creationflags=CREATE_NO_WINDOW).stdout
        return parse_powercfg_minutes(out)

    # ---- logs ------------------------------------------------------------------
    def _console_log(self) -> Path:
        return Path(self._cfg()["gamedir"]) / "cstrike" / "console.log"

    def logs(self, name: str, lines: int = 200) -> str:
        lines = max(10, min(int(lines), 2000))
        got = tail_lines(self._console_log())
        return "\n".join(got[-lines:]) if got else "(no log yet: start the server once)"

    def log_problems(self, name: str) -> dict:
        lines = tail_lines(self._console_log(), 2_000_000)
        crash = [ln for ln in lines if re.search(r"crash|exception|access violation|minidump", ln, re.I)]
        errors = [ln for ln in lines if re.search(r"\berror\b|failed|could not|can't", ln, re.I)]
        return {"crash_lines": crash[-5:], "crash_count": len(crash), "error_lines": errors[-8:],
                "error_count": len(errors), "scope": "recent server log"}

    # ---- unused Linux checks ---------------------------------------------------
    def unit_active(self, unit):
        return "n/a"

    def ssh_password_login(self):
        return None

    def auto_updates(self):
        return None

    def time_synced(self):
        return None

    def reboot_required(self):
        return False

    def fastdl_files(self, name):
        return 0

    # ---- jobs ---------------------------------------------------------------------
    def start_job(self, kind: str, name: str) -> str:
        if kind not in ("update", "sourcemod"):
            raise ValueError("unknown job")
        c = self._cfg()
        setup = Path(c.get("repo", self.dir.parent)) / "windows" / "setup.ps1"
        args = ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(setup),
                "-Dir", str(self.dir), "-Port", str(c.get("port", 27015)), "-Slots", str(c.get("slots", 32))]
        if kind == "sourcemod":
            args.append("-SkipGameUpdate")
        title = "Update game files" if kind == "update" else "Install or upgrade SourceMod"

        def run(emit):
            was_running = self.service(name)["active"] == "active"
            if was_running:
                emit("Stopping the server (Windows cannot update files that are in use)...\n")
                self.service_action(name, "stop")
                time.sleep(2)
            p = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                 errors="replace", creationflags=CREATE_NO_WINDOW)
            assert p.stdout is not None
            for line in p.stdout:
                if line.strip():
                    emit(line)
            code = p.wait()
            if was_running:
                emit("Starting the server again...\n")
                self.service_action(name, "start")
            return code

        return self.jobs.start_fn(title, run)
