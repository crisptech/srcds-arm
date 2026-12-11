"""The watchdog's decisions, shared by Windows (windows/watchdog.py) and Linux
(scripts/srcds-watchdog). The environment is passed in, so tests can fake it."""

from __future__ import annotations

import os
import re
import time
from datetime import datetime, timedelta
from pathlib import Path

# Whole lines only: chat and player names are logged too ('L 12/07/2026 - ...: "x" say "..."'), and a
# player must not be able to trigger an update restart by typing these words.
UPDATE_RE = re.compile(r"^\s*(?:MasterRequestRestart"
                       r"|Your server needs to be restarted in order to receive the latest update\.?"
                       r"|Your server is out of date\b.*)\s*$", re.I | re.M)
HUMANS_RE = re.compile(r"^players\s*:\s*(\d+)\s+humans", re.I | re.M)


def parse_humans(status: str) -> int | None:
    """Human players from rcon `status` ("players : 3 humans, 0 bots (32 max)"), None if unknown."""
    m = HUMANS_RE.search(status or "")
    return int(m.group(1)) if m else None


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
