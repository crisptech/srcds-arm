"""Tests for scripts/srcds-watchdog (the Linux watchdog's environment), with systemctl/journalctl faked."""

import importlib.machinery
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
_loader = importlib.machinery.SourceFileLoader("srcds_watchdog", str(ROOT / "scripts" / "srcds-watchdog"))
_spec = importlib.util.spec_from_loader("srcds_watchdog", _loader)
lw = importlib.util.module_from_spec(_spec)
_loader.exec_module(lw)

from watchdog_core import Watchdog  # noqa: E402


class FakeSystem:
    """Answers the systemctl and journalctl calls LinuxEnv makes."""

    def __init__(self):
        self.state, self.pid = "active", 4242
        self.journal: list[str] = []     # lines written by the server so far
        self.calls: list[list[str]] = []

    def run(self, cmd, timeout=60):
        self.calls.append(cmd)
        if cmd[:2] == ["systemctl", "show"]:
            return 0, f"ActiveState={self.state}\nMainPID={self.pid}\n"
        if cmd[0] == "journalctl":
            if "--after-cursor" in cmd:
                seen = int(cmd[cmd.index("--after-cursor") + 1])
                new = self.journal[seen:]
            else:                                   # -n 0: nothing, just where "now" is
                new = []
            body = "".join(line + "\n" for line in new)
            return 0, f"{body}-- cursor: {len(self.journal)}"
        if cmd[:2] in (["systemctl", "start"], ["systemctl", "stop"]):
            self.state = "active" if cmd[1] == "start" else "inactive"
            return 0, ""
        return 0, ""


class LinuxEnvTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        etc = Path(self.tmp.name)
        (etc / "css.env").write_text("# comment\nNAME=css\nPORT=27015\nARCH=x86\nGAMEDIR=/srv/srcds/css\n"
                                     "DAILY_RESTART=05:00\n", encoding="utf-8")
        self._etc, lw.ETC_DIR = lw.ETC_DIR, etc
        self.sys = FakeSystem()
        self._run, lw.run = lw.run, self.sys.run
        self.env = lw.LinuxEnv("css")

    def tearDown(self):
        lw.ETC_DIR, lw.run = self._etc, self._run
        self.tmp.cleanup()

    def test_reads_instance_settings(self):
        self.assertEqual(self.env.port, 27015)
        self.assertEqual(self.env.cfg["DAILY_RESTART"], "05:00")

    def test_journal_is_read_as_one_growing_text(self):
        self.sys.journal = ["old line from before the watchdog"]
        start = self.env.console_size()               # first read only finds "now"
        self.sys.journal += ["map de_dust2", "MasterRequestRestart"]
        size = self.env.console_size()
        self.assertGreater(size, start)
        self.assertEqual(self.env.console_read(start), "map de_dust2\nMasterRequestRestart\n")
        self.assertEqual(self.env.console_size(), size)   # nothing new: same size
        self.assertNotIn("old line", self.env.console_read(0))

    def test_stopped_on_purpose_only_when_systemd_is_not_running_it(self):
        self.assertIsNone(self.env.flag_time())
        self.sys.state = "activating"                 # crashed, systemd restarting it
        self.assertIsNone(self.env.flag_time())
        self.sys.state = "inactive"                   # systemctl stop / admin panel Stop
        self.assertIsNotNone(self.env.flag_time())

    def test_find_reports_restart_in_progress(self):
        self.sys.state, self.sys.pid = "activating", 0
        self.assertEqual(self.env.find(), (None, True))
        self.sys.state = "inactive"
        self.assertEqual(self.env.find(), (None, False))

    def test_update_line_in_journal_leads_to_update_and_start(self):
        steps = []
        self.env.update_game = lambda: (steps.append("update"), (0, "done"))[1]
        self.env.status = lambda: "players : 0 humans, 0 bots (32 max)\n"
        dog = Watchdog(self.env, None, lambda _msg: None)
        self.assertEqual(dog.tick(1000.0), "ok")
        self.sys.journal.append("MasterRequestRestart")
        self.assertEqual(dog.tick(1030.0), "start")
        self.assertEqual(steps, ["update"])
        self.assertIn(["systemctl", "stop", "srcds@css"], self.sys.calls)
        self.assertEqual(self.sys.calls[-1], ["systemctl", "start", "srcds@css"])

    def test_main_refuses_unknown_instance(self):
        self.assertEqual(lw.main(["nope"]), 2)
        self.assertEqual(lw.main([]), 2)


if __name__ == "__main__":
    unittest.main()
