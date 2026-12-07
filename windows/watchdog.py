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
from datetime import datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "admin"))
sys.path.insert(0, str(HERE.parent / "tools"))

# Whole lines only: chat and player names are logged too ('L 12/07/2026 - ...: "x" say "..."'), and a
# player must not be able to trigger an update restart by typing these words.
UPDATE_RE = re.compile(r"^\s*(?:MasterRequestRestart"
                       r"|Your server needs to be restarted in order to receive the latest update\.?"
                       r"|Your server is out of date\b.*)\s*$", re.I | re.M)
HUMANS_RE = re.compile(r"^players\s*:\s*(\d+)\s+humans", re.I | re.M)
HELPER_RE = re.compile(r'\bpython\S*\s+"([^"]+\.py)"', re.I)
CREATE_NO_WINDOW = 0x08000000


# ---------------------------------------------------------------------------
# Pure helpers (unit-tested on any OS)
# ---------------------------------------------------------------------------
def parse_humans(status: str) -> int | None:
    """Human players from rcon `status` ("players : 3 humans, 0 bots (32 max)"), None if unknown."""
    m = HUMANS_RE.search(status or "")
    return int(m.group(1)) if m else None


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


def parse_hhmm(value: str | None) -> tuple[int, int] | None:
    """'05:00' -> (5, 0); 'off', '' or None -> None."""
    if not value or str(value).lower() == "off":
        return None
    m = re.fullmatch(r"(\d{1,2}):(\d{2})", str(value).strip())
    if not m or int(m.group(1)) > 23 or int(m.group(2)) > 59:
        raise ValueError(f"daily restart time must look like 05:00 or be 'off', not {value!r}")
    return int(m.group(1)), int(m.group(2))


def in_window(now: float, at: tuple[int, int], hours: float) -> bool:
    """True if local time `now` is within `hours` after the daily time `at` (also across midnight)."""
    t = datetime.fromtimestamp(now)
    for day in (0, -1):
        start = (t + timedelta(days=day)).replace(hour=at[0], minute=at[1], second=0, microsecond=0)
        if start <= t < start + timedelta(hours=hours):
            return True
    return False


# ---------------------------------------------------------------------------
# The decisions (the environment is passed in, so tests can fake it)
# ---------------------------------------------------------------------------
class Watchdog:
    HANG_FAILS = 4                # 4 missed checks 30 s apart = not answering for 2 minutes
    BOOT_GRACE = 180              # a new server gets 3 minutes to load before it counts as frozen
    LOOP_GRACE = 90               # the restart loop should bring srcds back within this
    START_RETRY = 60
    HELPER_EVERY = 300
    HELPER_GRACE = 60
    UPDATE_WARN = 120             # players get this long after the warning
    DAILY_MIN_UPTIME = 20 * 3600  # never restart a server that came up recently
    DAILY_WINDOW_H = 6            # restart within 6 hours after the daily time, once nobody is on

    def __init__(self, env, restart_at: tuple[int, int] | None, log):
        self.env, self.restart_at, self.log = env, restart_at, log
        self.fails = 0
        self.loop_only_since: float | None = None
        self.last_start_try = -1e18
        self.last_start_error = ""
        self.last_helper_check = -1e18
        self.console_offset: int | None = None
        self.update_pending = False
        self.update_warned_at: float | None = None
        self.stopped_logged = False

    def _start(self, now: float, why: str) -> str:
        self.last_start_try = now
        try:
            self.env.start()
        except Exception as e:  # noqa: BLE001 - any failure is reported and retried
            msg = str(e) or e.__class__.__name__
            if msg != self.last_start_error:
                self.log(f"{why}, but it could not start: {msg} (trying again every minute)")
            self.last_start_error = msg
            return "start-failed"
        self.last_start_error = ""
        self.fails, self.loop_only_since = 0, None
        self.log(f"{why}: started it")
        return "start"

    def tick(self, now: float) -> str:
        env = self.env
        flag = env.flag_time()
        srcds, loop = env.find()
        if flag is not None:
            if srcds and srcds["created"] > flag:
                env.clear_flag()
                self.log("the server was started by hand: watching it again")
                self.stopped_logged = False
            else:
                if not self.stopped_logged:
                    self.log("the server was stopped on purpose: leaving it stopped until it is started again")
                    self.stopped_logged = True
                self.fails, self.loop_only_since, self.update_pending = 0, None, False
                return "stopped"
        self.stopped_logged = False

        if not srcds and not loop:
            if now - self.last_start_try < self.START_RETRY:
                return "waiting"
            return self._start(now, "the server was not running")
        if not srcds:
            self.loop_only_since = self.loop_only_since or now
            if now - self.loop_only_since > self.LOOP_GRACE:
                env.halt()
                return self._start(now, f"the server did not come back within {self.LOOP_GRACE} s")
            return "restarting"
        self.loop_only_since = None
        age = now - srcds["created"]

        # Is it answering? rcon goes through the server's main loop, so a frozen server misses it.
        humans = None
        try:
            humans = parse_humans(env.status())
            self.fails = 0
        except Exception:  # noqa: BLE001
            if age > self.BOOT_GRACE:
                self.fails += 1
        if self.fails >= self.HANG_FAILS:
            self.log(f"the server has not answered for {self.HANG_FAILS * 30 // 60} minutes (frozen): restarting it")
            self.fails = 0
            env.kill_srcds(srcds["pid"])
            if not loop:
                return self._start(now, "restarted the frozen server")
            return "hang"

        # Valve update? srcds prints it to the console log.
        size = env.console_size()
        if self.console_offset is None or size < self.console_offset:
            self.console_offset = size if self.console_offset is None else 0
        if size > self.console_offset:
            text = env.console_read(self.console_offset)
            self.console_offset = size
            if not self.update_pending and UPDATE_RE.search(text):
                self.update_pending = True
                self.log("Valve released a game update")
        if self.update_pending:
            if humans:
                if self.update_warned_at is None:
                    env.say("This server installs a game update in 2 minutes. It will be back shortly.")
                    self.update_warned_at = now
                    self.log(f"{humans} player(s) online: warned them, updating in {self.UPDATE_WARN} s")
                    return "update-warned"
                if now - self.update_warned_at < self.UPDATE_WARN:
                    return "update-waiting"
            self.log("installing the game update (the server is down meanwhile)")
            env.halt()
            code, tail = env.update_game()
            self.log(f"game update finished with exit code {code}" + (f": {tail}" if tail else ""))
            self.update_pending, self.update_warned_at, self.console_offset = False, None, None
            return self._start(now, "after the game update")

        # Daily restart at a quiet time.
        if (self.restart_at and humans == 0 and age > self.DAILY_MIN_UPTIME
                and in_window(now, self.restart_at, self.DAILY_WINDOW_H)):
            self.log(f"daily restart (up {age / 3600:.0f} h, nobody online)")
            env.halt()
            env.rotate_console()
            self.console_offset = None
            return self._start(now, "daily restart")

        # Helper windows (FastDL, add-ons) still running?
        if age > self.HELPER_GRACE and now - self.last_helper_check >= self.HELPER_EVERY:
            self.last_helper_check = now
            running = " ".join(env.python_cmdlines()).lower()
            missing = [s for s in env.helper_scripts() if s.lower() not in running]
            if missing:
                self.log("helper not running: " + ", ".join(Path(s).name for s in missing) + ": starting it again")
                env.run_helpers()
                return "helpers"
        return "ok"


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
def make_log(path: Path):
    def log(msg: str) -> None:
        line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}"
        print(line, flush=True)
        try:
            if path.exists() and path.stat().st_size > 1_000_000:
                os.replace(path, path.with_suffix(".log.1"))
            with open(path, "a", encoding="utf-8") as f:
                f.write(line + "\n")
        except OSError:
            pass
    return log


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
