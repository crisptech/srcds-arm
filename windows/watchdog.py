"""Watchdog for a CS:S server on Windows (set up by windows\\setup.ps1), so it can run for weeks
without anyone looking after it. Every 30 seconds it checks the server and:

- starts it when it is not running (after a reboot, or when its window was closed),
- restarts it when it stops answering for 2 minutes (frozen; a crash is already handled by the
  restart loop in start-server.cmd),
- starts helper windows again (FastDL and add-on windows such as Discord reports) if one died,
- installs a Valve game update when the server reports one, after warning players,
- restarts it once a day at a quiet hour when nobody is on, and starts a fresh console log.

It leaves the server alone while it is stopped on purpose (Stop in the admin panel, or
stop-server.cmd), which writes server\\stopped.flag. Only one watchdog runs per server; a second
copy exits at once. Everything it does goes to server\\watchdog.log.

    python windows\\watchdog.py --server server            # run (start-server.cmd does this)
    python windows\\watchdog.py --server server --stop     # stop the server on purpose
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "admin"))
sys.path.insert(0, str(HERE.parent / "tools"))

from watchdog_core import (UPDATE_RE, Watchdog, in_window, make_log,  # noqa: E402,F401 - re-exported
                           parse_hhmm, parse_humans)

HELPER_RE = re.compile(r'\bpython\S*\s+"([^"]+\.py)"', re.I)
CREATE_NO_WINDOW = 0x08000000


# ---------------------------------------------------------------------------
# Pure helpers (unit-tested on any OS)
# ---------------------------------------------------------------------------
def helper_scripts(cmd_texts: list[str]) -> list[str]:
    """Python scripts that the helper .cmd files start, in order, without duplicates."""
    out: list[str] = []
    for text in cmd_texts:
        for line in text.splitlines():
            if line.strip().lower().startswith("rem"):
                continue
            for m in HELPER_RE.finditer(line):
                if m.group(1) not in out:
                    out.append(m.group(1))
    return out


# ---------------------------------------------------------------------------
# The real environment on Windows
# ---------------------------------------------------------------------------
class WinEnv:
    def __init__(self, server_dir: Path):
        from winsys import WindowsSystem
        self.dir = server_dir
        self.ws = WindowsSystem(str(server_dir))
        self.cfg = json.loads((server_dir / "srcds-arm.json").read_text(encoding="utf-8-sig"))
        self.name = self.cfg.get("name", "css")
        self.port = int(self.cfg.get("port", 27015))
        self.console = Path(self.cfg["gamedir"]) / "cstrike" / "console.log"

    def flag_time(self) -> float | None:
        try:
            return self.ws.stop_flag.stat().st_mtime
        except OSError:
            return None

    def clear_flag(self) -> None:
        self.ws.stop_flag.unlink(missing_ok=True)

    def find(self):
        import winsys
        srcds, loop = self.ws._find()
        if srcds:
            t = winsys.process_times(srcds["pid"])
            srcds = {"pid": srcds["pid"], "created": t[0] if t else time.time()}
        return srcds, bool(loop)

    def start(self) -> None:
        self.ws.service_action(self.name, "start")

    def halt(self) -> None:
        self.ws.halt()
        time.sleep(2)

    def kill_srcds(self, pid: int) -> None:
        self.ws._kill(pid)

    def status(self) -> str:
        return self.ws.rcon(self.name, self.port, "status")

    def say(self, msg: str) -> None:
        try:
            self.ws.rcon(self.name, self.port, f"say {msg}")
        except Exception:  # noqa: BLE001
            pass

    def console_size(self) -> int:
        try:
            return self.console.stat().st_size
        except OSError:
            return 0

    def console_read(self, offset: int) -> str:
        with open(self.console, "rb") as f:
            f.seek(offset)
            return f.read(4_000_000).decode("utf-8", errors="replace")

    def rotate_console(self) -> None:
        if self.console.exists():
            try:
                os.replace(self.console, self.console.with_suffix(".log.1"))
            except OSError:
                pass

    def update_game(self) -> tuple[int, str]:
        steamcmd = self.dir / "steamcmd" / "steamcmd.exe"
        if not steamcmd.exists():
            return -1, f"{steamcmd} is missing"
        try:
            p = subprocess.run([str(steamcmd), "+force_install_dir", self.cfg["gamedir"], "+login", "anonymous",
                                "+app_update", "232330", "+quit"], capture_output=True, text=True,
                               errors="replace", timeout=3600, creationflags=CREATE_NO_WINDOW)
        except subprocess.TimeoutExpired:
            return -1, "SteamCMD took over an hour"
        lines = [ln.strip() for ln in (p.stdout or "").splitlines() if ln.strip()]
        result = [ln for ln in lines if re.search(r"Success!|Error!|ERROR", ln)] or lines
        return p.returncode, result[-1] if result else ""

    def helper_files(self) -> list[Path]:
        files = [self.dir / "start-helpers.cmd"]
        files += sorted((self.dir / "start-extras").glob("*.cmd"))
        return [f for f in files if f.exists()]

    def helper_scripts(self) -> list[str]:
        return helper_scripts([f.read_text(encoding="utf-8", errors="replace") for f in self.helper_files()])

    def python_cmdlines(self) -> list[str]:
        import winsys
        return [winsys.process_cmdline(p["pid"]) for p in winsys.list_processes()
                if p["name"].lower().startswith("python")]

    def run_helpers(self) -> None:
        # Helpers that still run exit at once (each one holds a lock or its port).
        helpers = self.dir / "start-helpers.cmd"
        if helpers.exists():
            subprocess.Popen(["cmd.exe", "/c", str(helpers)], cwd=str(self.dir), creationflags=CREATE_NO_WINDOW)


# ---------------------------------------------------------------------------
def single_instance(lock_path: Path):
    """Keep a lock on the file for as long as this process runs; None if another copy has it."""
    import msvcrt
    f = open(lock_path, "a+b")
    try:
        msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
    except OSError:
        f.close()
        return None
    return f


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Keeps a CS:S server set up by windows\\setup.ps1 running.")
    ap.add_argument("--server", required=True, help="the server folder (with srcds-arm.json)")
    ap.add_argument("--restart-at", help="daily restart time HH:MM, or 'off' (default: daily_restart in srcds-arm.json)")
    ap.add_argument("--stop", action="store_true", help="stop the server on purpose and exit")
    args = ap.parse_args(argv)
    server = Path(args.server).resolve()
    if not (server / "srcds-arm.json").exists():
        print(f"{server} has no srcds-arm.json. Run windows\\setup.ps1 first.", file=sys.stderr)
        return 2
    env = WinEnv(server)
    log = make_log(server / "watchdog.log")
    if args.stop:
        print(env.ws.service_action(env.name, "stop"))
        log("stopped on purpose (stop-server.cmd)")
        return 0
    try:
        restart_at = parse_hhmm(args.restart_at if args.restart_at is not None else env.cfg.get("daily_restart", "05:00"))
    except ValueError as e:
        print(e, file=sys.stderr)
        return 2
    lock = single_instance(server / "watchdog.lock")
    if lock is None:
        print("The watchdog is already running for this server.")
        return 0
    if os.name == "nt":
        os.system("title CS:S watchdog")
    log("watchdog started" + (f", daily restart at {restart_at[0]:02d}:{restart_at[1]:02d} when nobody is on"
                              if restart_at else ", daily restart off"))
    dog = Watchdog(env, restart_at, log)
    while True:
        try:
            dog.tick(time.time())
        except Exception as e:  # noqa: BLE001 - keep watching whatever happens
            log(f"watchdog error (still watching): {e.__class__.__name__}: {e}")
        time.sleep(30)


if __name__ == "__main__":
    raise SystemExit(main())
