"""Tests for windows/watchdog.py: the decisions, with a fake server (runs on any OS)."""

import sys
import unittest
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "windows"))
import watchdog  # noqa: E402
from watchdog import Watchdog, helper_scripts, in_window, parse_hhmm, parse_humans  # noqa: E402

STATUS = "hostname: Test\nmap     : ba_test at: 0 x, 0 y, 0 z\nplayers : {n} humans, 0 bots (32 max)\n"


def ts(h, m=0, day=7):
    return datetime(2026, 12, day, h, m).timestamp()


class FakeEnv:
    def __init__(self):
        self.flag = None
        self.srcds = None          # {"pid", "created"}
        self.loop = False
        self.answer = True
        self.humans = 0
        self.console = b""
        self.scripts = [r"C:\repo\windows\fastdl.py", r"C:\addon\tools\report_relay.py"]
        self.cmdlines = [r'python "C:\repo\windows\fastdl.py" serve', r'python "C:\addon\tools\report_relay.py" --x']
        self.calls = []
        self.start_error = None

    # environment API used by Watchdog
    def flag_time(self): return self.flag
    def clear_flag(self): self.calls.append("clear_flag"); self.flag = None
    def find(self): return self.srcds, self.loop

    def start(self):
        self.calls.append("start")
        if self.start_error:
            raise RuntimeError(self.start_error)
        self.srcds, self.loop = {"pid": 2, "created": self.now}, True

    def halt(self): self.calls.append("halt"); self.srcds, self.loop = None, False
    def kill_srcds(self, pid): self.calls.append(f"kill {pid}"); self.srcds = None

    def status(self):
        if not self.answer:
            raise TimeoutError("no answer")
        return STATUS.format(n=self.humans)

    def say(self, msg): self.calls.append("say")
    def console_size(self): return len(self.console)
    def console_read(self, offset): return self.console[offset:].decode()
    def rotate_console(self): self.calls.append("rotate"); self.console = b""
    def update_game(self): self.calls.append("update"); return 0, "Success! App '232330' fully installed."
    def helper_scripts(self): return self.scripts
    def python_cmdlines(self): return self.cmdlines
    def run_helpers(self): self.calls.append("helpers")


class Base(unittest.TestCase):
    def setUp(self):
        self.env = FakeEnv()
        self.lines = []
        self.dog = Watchdog(self.env, (5, 0), self.lines.append)

    def tick(self, now):
        self.env.now = now
        return self.dog.tick(now)

    def running(self, since):
        self.env.srcds, self.env.loop = {"pid": 1, "created": since}, True


class PureTest(unittest.TestCase):
    def test_parse_humans(self):
        self.assertEqual(parse_humans(STATUS.format(n=3)), 3)
        self.assertEqual(parse_humans("players : 0 humans, 4 bots (32 max)"), 0)
        self.assertIsNone(parse_humans("garbage"))

    def test_helper_scripts(self):
        a = ('@echo off\nrem python "C:\\x\\old.py"\n'
             'where python >nul 2>nul && start "CS:S FastDL" /min python "C:\\r\\windows\\fastdl.py" serve --port 1\n')
        b = 'where python >nul 2>nul && start "R" /min python "C:\\a\\tools\\report_relay.py" --reports "%~dp0..\\x.jsonl"\n'
        self.assertEqual(helper_scripts([a, b, a]), ["C:\\r\\windows\\fastdl.py", "C:\\a\\tools\\report_relay.py"])

    def test_parse_hhmm(self):
        self.assertEqual(parse_hhmm("05:00"), (5, 0))
        self.assertEqual(parse_hhmm("23:30"), (23, 30))
        self.assertIsNone(parse_hhmm("off"))
        self.assertIsNone(parse_hhmm(""))
        for bad in ("24:00", "5", "05:60", "noon"):
            with self.assertRaises(ValueError):
                parse_hhmm(bad)

    def test_in_window_across_midnight(self):
        self.assertTrue(in_window(ts(5, 0), (5, 0), 6))
        self.assertTrue(in_window(ts(10, 59), (5, 0), 6))
        self.assertFalse(in_window(ts(11, 0), (5, 0), 6))
        self.assertFalse(in_window(ts(4, 59), (5, 0), 6))
        self.assertTrue(in_window(ts(2, 0, day=8), (23, 0), 6))   # 23:00 + 6 h covers 02:00 next day
        self.assertFalse(in_window(ts(22, 0), (23, 0), 6))


class StartTest(Base):
    def test_starts_when_not_running_then_waits_before_retry(self):
        self.env.start_error = "Port 27016/UDP (game port) is in use by your CS:S game"
        self.assertEqual(self.tick(1000), "start-failed")
        self.assertEqual(self.tick(1030), "waiting")
        self.assertEqual(self.tick(1061), "start-failed")
        self.assertEqual(len([ln for ln in self.lines if "could not start" in ln]), 1)   # logged once, not every minute
        self.env.start_error = None
        self.assertEqual(self.tick(1122), "start")
        self.assertIn("was not running: started it", self.lines[-1])

    def test_leaves_server_stopped_on_purpose(self):
        self.env.flag = 500.0
        for t in range(1000, 1300, 30):
            self.assertEqual(self.tick(t), "stopped")
        self.assertNotIn("start", self.env.calls)
        self.assertEqual(len(self.lines), 1)

    def test_server_started_by_hand_after_stop_clears_flag(self):
        self.env.flag = 500.0
        self.running(since=900)
        self.assertEqual(self.tick(1000), "ok")
        self.assertIn("clear_flag", self.env.calls)

    def test_old_server_still_shutting_down_keeps_flag(self):
        self.env.flag = 500.0
        self.running(since=100)
        self.assertEqual(self.tick(1000), "stopped")

    def test_loop_without_srcds_gets_restarted_after_grace(self):
        self.env.loop = True
        self.assertEqual(self.tick(1000), "restarting")
        self.assertEqual(self.tick(1060), "restarting")
        self.assertEqual(self.tick(1091), "start")
        self.assertEqual(self.env.calls, ["halt", "start"])


class HangTest(Base):
    def test_frozen_server_is_killed_after_four_missed_checks(self):
        self.running(since=0)
        self.env.answer = False
        results = [self.tick(1000 + 30 * i) for i in range(4)]
        self.assertEqual(results, ["ok", "ok", "ok", "hang"])
        self.assertEqual(self.env.calls, ["kill 1"])

    def test_one_slow_answer_does_not_count(self):
        self.running(since=0)
        for i in range(10):
            self.env.answer = i % 3 != 0     # misses every third check, never 4 in a row
            self.assertNotEqual(self.tick(1000 + 30 * i), "hang")

    def test_loading_server_gets_boot_grace(self):
        self.running(since=1000)
        self.env.answer = False
        results = [self.tick(1000 + 30 * i) for i in range(7)]   # up to 180 s: not counted
        self.assertNotIn("hang", results)

    def test_frozen_server_without_loop_is_started_again(self):
        self.env.srcds, self.env.loop = {"pid": 7, "created": 0}, False
        self.env.answer = False
        for i in range(3):
            self.tick(1000 + 30 * i)
        self.assertEqual(self.tick(1090), "start")
        self.assertEqual(self.env.calls, ["kill 7", "start"])


class UpdateTest(Base):
    def test_update_line_installs_update_right_away_when_empty(self):
        self.running(since=0)
        self.env.console = b"old line MasterRequestRestart\n"      # before the watchdog started: ignored
        self.assertEqual(self.tick(1000), "ok")
        self.env.console += b"MasterRequestRestart\nYour server needs to be restarted in order to receive the latest update.\n"
        self.assertEqual(self.tick(1030), "start")
        self.assertEqual(self.env.calls, ["halt", "update", "start"])
        self.assertTrue(any("exit code 0" in ln for ln in self.lines))

    def test_players_cannot_trigger_an_update_from_chat_or_names(self):
        self.running(since=0)
        self.tick(1000)
        self.env.console += (b'L 12/07/2026 - 16:40:00: "x<2><[U:1:5]><TERRORIST>" say "MasterRequestRestart"\n'
                             b'MasterRequestRestart : hello\n'
                             b'Console: Your server needs to be restarted in order to receive the latest update.\n')
        self.assertEqual(self.tick(1030), "ok")
        self.assertFalse(self.dog.update_pending)

    def test_update_waits_two_minutes_after_warning_players(self):
        self.running(since=0)
        self.env.humans = 5
        self.tick(1000)
        self.env.console += b"MasterRequestRestart\n"
        self.assertEqual(self.tick(1030), "update-warned")
        self.assertEqual(self.tick(1060), "update-waiting")
        self.assertEqual(self.tick(1120), "update-waiting")
        self.assertEqual(self.tick(1151), "start")
        self.assertEqual(self.env.calls, ["say", "halt", "update", "start"])


class DailyTest(Base):
    def test_daily_restart_when_empty_in_window(self):
        self.running(since=ts(4, 0, day=6))       # up 25 h at 05:00 on the 7th
        self.assertEqual(self.tick(ts(4, 59)), "ok")
        self.assertEqual(self.tick(ts(5, 0)), "start")
        self.assertEqual(self.env.calls, ["halt", "rotate", "start"])
        self.assertEqual(self.tick(ts(5, 1)), "ok")   # the new server is young: once a day only

    def test_daily_restart_waits_for_players_to_leave(self):
        self.running(since=ts(4, 0, day=6))
        self.env.humans = 2
        self.assertEqual(self.tick(ts(5, 0)), "ok")
        self.env.humans = 0
        self.assertEqual(self.tick(ts(9, 30)), "start")

    def test_no_daily_restart_after_window_or_when_off_or_unknown(self):
        self.running(since=ts(4, 0, day=6))
        self.assertEqual(self.tick(ts(11, 30)), "ok")
        self.env.answer = False                        # player count unknown: never restart
        self.assertEqual(self.tick(ts(5, 0)), "ok")
        off = Watchdog(self.env, None, self.lines.append)
        self.env.answer = True
        self.env.now = ts(5, 0)
        self.assertEqual(off.tick(ts(5, 0)), "ok")
        self.assertNotIn("halt", self.env.calls)


class HelperTest(Base):
    def test_restarts_helpers_when_one_died(self):
        self.running(since=0)
        self.assertEqual(self.tick(1000), "ok")
        self.env.cmdlines = self.env.cmdlines[:1]          # Discord relay died
        self.assertEqual(self.tick(1030), "ok")            # checked every 5 minutes
        self.assertEqual(self.tick(1300), "helpers")
        self.assertIn("report_relay.py", self.lines[-1])

    def test_no_helper_check_right_after_start(self):
        self.running(since=1000)
        self.env.cmdlines = []
        self.assertEqual(self.tick(1030), "ok")


class ErrorTest(unittest.TestCase):
    def test_main_refuses_folder_without_setup(self):
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(watchdog.main(["--server", d]), 2)


if __name__ == "__main__":
    unittest.main()
