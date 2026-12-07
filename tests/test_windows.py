import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "admin"))
sys.path.insert(0, str(ROOT / "tools"))

import diagnostics  # noqa: E402
from demo import DemoSystem  # noqa: E402
from panel import ApiError, Panel  # noqa: E402

import winsys  # noqa: E402  (Win32 calls only happen inside functions, so this imports on any OS)

IS_WIN = os.name == "nt"

NETSTAT_UDP = """
Active Connections

  Proto  Local Address          Foreign Address        State           PID
  UDP    0.0.0.0:27005          *:*                                    4242
  UDP    0.0.0.0:27015          *:*                                    4242
  UDP    [::]:5353              *:*                                    1200
"""
NETSTAT_TCP = """
  Proto  Local Address          Foreign Address        State           PID
  TCP    0.0.0.0:27015          0.0.0.0:0              LISTENING       4242
  TCP    127.0.0.1:27099        127.0.0.1:50100        ESTABLISHED     900
"""
POWERCFG = """
    Power Setting GUID: 29f6c1db-86da-48c5-9fdb-f2b67b1f44da  (Sleep after)
      Possible Settings units: Seconds
    Current AC Power Setting Index: 0x00000708
    Current DC Power Setting Index: 0x00000384
"""


class ParserTest(unittest.TestCase):
    def test_netstat(self):
        self.assertTrue(winsys.parse_netstat(NETSTAT_UDP, "udp", 27015))
        self.assertFalse(winsys.parse_netstat(NETSTAT_UDP, "udp", 27016))
        self.assertFalse(winsys.parse_netstat(NETSTAT_UDP, "udp", 2701))  # no partial port match
        self.assertTrue(winsys.parse_netstat(NETSTAT_TCP, "tcp", 27015))
        self.assertFalse(winsys.parse_netstat(NETSTAT_TCP, "tcp", 27099))  # established, not listening

    def test_netstat_owner(self):
        self.assertEqual(winsys.netstat_owner(NETSTAT_UDP, "udp", 27015), 4242)
        self.assertIsNone(winsys.netstat_owner(NETSTAT_UDP, "udp", 27025))
        self.assertEqual(winsys.netstat_owner(NETSTAT_TCP, "tcp", 27015), 4242)
        self.assertIsNone(winsys.netstat_owner(NETSTAT_TCP, "tcp", 27099))

    def test_powercfg(self):
        self.assertEqual(winsys.parse_powercfg_minutes(POWERCFG), {"ac": 30, "dc": 15})
        self.assertEqual(winsys.parse_powercfg_minutes("Current AC Power Setting Index: 0x00000000"), {"ac": 0})

    def test_tail_lines(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "console.log"
            p.write_text("".join(f"line {i}\n" for i in range(5000)))
            lines = winsys.tail_lines(p, max_bytes=1000)
            self.assertEqual(lines[-1], "line 4999")
            self.assertTrue(all(ln.startswith("line ") for ln in lines))  # first partial line dropped
            self.assertEqual(winsys.tail_lines(Path(d) / "missing.log"), [])


class WindowsConfigTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        game = self.dir / "css" / "cstrike"
        (game / "maps").mkdir(parents=True)
        (game / "maps" / "de_dust2.bsp").write_bytes(b"x")
        (game / "maps" / "ba_jail_test.bsp").write_bytes(b"x")
        (game / "console.log").write_text("Server started\nError: missing sound\nAccess violation in engine.dll\n")
        (self.dir / "rcon-password.txt").write_text("abcdefghijklmnop")
        cfg = {"name": "css", "gamedir": str(self.dir / "css"), "port": 27015, "slots": 32, "map": "de_dust2",
               "arch": "x86", "lan_ip": "192.168.1.10"}
        (self.dir / "srcds-arm.json").write_text("﻿" + json.dumps(cfg), encoding="utf-8")  # PS 5.1 writes a BOM
        self.ws = winsys.WindowsSystem(str(self.dir))

    def tearDown(self):
        self.tmp.cleanup()

    def test_instance_from_setup_json(self):
        inst = self.ws.instance("css")
        self.assertEqual((inst["PORT"], inst["ARCH"], inst["LAN_IP"]), ("27015", "x86", "192.168.1.10"))
        self.assertEqual([i["NAME"] for i in self.ws.instances()], ["css"])
        with self.assertRaises(ValueError):
            self.ws.instance("other")

    def test_missing_setup(self):
        ws = winsys.WindowsSystem(str(self.dir / "nowhere"))
        self.assertEqual(ws.instances(), [])

    def test_settings_roundtrip(self):
        self.assertEqual(self.ws.get_settings("css"), {})
        self.ws.set_settings("css", {"public_address": "abc.ply.gg:1234"})
        self.assertEqual(self.ws.get_settings("css")["public_address"], "abc.ply.gg:1234")

    def test_maps_logs_password(self):
        self.assertEqual(self.ws.maps(str(self.dir / "css")), ["ba_jail_test", "de_dust2"])
        self.assertIn("Server started", self.ws.logs("css", 50))
        probs = self.ws.log_problems("css")
        self.assertEqual(probs["crash_count"], 1)
        self.assertEqual(probs["error_count"], 1)
        self.assertEqual(self.ws.rcon_password("css"), "abcdefghijklmnop")

    def test_restart_during_crash_loop_does_not_deadlock(self):
        # Regression: restart -> stop -> re-acquiring a non-reentrant lock froze the panel.
        import threading
        from unittest import mock
        (self.dir / "start-server.cmd").write_text("@echo off")
        ws = self.ws
        ws._find = lambda: (None, {"pid": 999, "ppid": 1, "name": "cmd.exe"})
        ws._kill = lambda pid, tree=False: None
        ws.port_conflicts = lambda: []
        result = {}
        with mock.patch.object(winsys.subprocess, "Popen") as popen, mock.patch.object(winsys.time, "sleep"):
            popen.return_value.pid = 1234
            t = threading.Thread(target=lambda: result.setdefault("msg", ws.service_action("css", "restart")), daemon=True)
            t.start()
            t.join(timeout=5)
        self.assertFalse(t.is_alive(), "service_action('restart') deadlocked")
        self.assertIn("Starting", result["msg"])

    def test_stop_marks_stopped_on_purpose_and_start_clears_it(self):
        from unittest import mock
        (self.dir / "start-server.cmd").write_text("@echo off")
        ws = self.ws
        ws._find = lambda: (None, None)
        ws._kill = lambda pid, tree=False: None
        ws.port_conflicts = lambda: []
        self.assertIn("stopped", ws.service_action("css", "stop"))
        self.assertTrue(ws.stop_flag.exists())
        ws.halt()                                   # the watchdog's own restarts never mark it
        self.assertTrue(ws.stop_flag.exists())
        with mock.patch.object(winsys.subprocess, "Popen") as popen:
            popen.return_value.pid = 1234
            ws.service_action("css", "start")
        self.assertFalse(ws.stop_flag.exists())
        ws.halt()
        self.assertFalse(ws.stop_flag.exists())

    @unittest.skipUnless(IS_WIN, "Windows only")
    def test_watchdog_info_sees_the_lock(self):
        import msvcrt
        info = self.ws.watchdog_info()
        self.assertFalse(info["running"])
        self.assertEqual(info["daily_restart"], "05:00")
        with open(self.dir / "watchdog.lock", "a+b") as f:
            msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
            self.assertTrue(self.ws.watchdog_info()["running"])
            msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)
        self.assertFalse(self.ws.watchdog_info()["running"])

    def test_start_refuses_when_port_taken(self):
        self.ws._find = lambda: (None, None)
        self.ws.port_conflicts = lambda: [{"message": "Port 27015/UDP (game port) is in use by your CS:S game"}]
        with self.assertRaises(RuntimeError) as ctx:
            self.ws.service_action("css", "start")
        self.assertIn("your CS:S game", str(ctx.exception))

    def test_config_write_keeps_backup(self):
        cfg = self.dir / "css" / "cstrike" / "server.cfg"
        cfg.write_text("old")
        backup = self.ws.write_config(str(cfg), "new")
        self.assertEqual(cfg.read_text(), "new")
        self.assertEqual(Path(backup).read_text(), "old")


@unittest.skipUnless(IS_WIN, "Windows only")
class Win32LiveTest(unittest.TestCase):
    def test_process_helpers_on_self(self):
        pid = os.getpid()
        procs = winsys.list_processes()
        me = next(p for p in procs if p["pid"] == pid)
        self.assertTrue(me["name"].lower().startswith("python"))
        self.assertTrue(winsys.process_path(pid).lower().endswith(".exe"))
        created, cpu = winsys.process_times(pid)
        self.assertGreater(created, 1_600_000_000)
        self.assertGreaterEqual(cpu, 0)
        self.assertGreater(winsys.process_rss_mb(pid), 5)

    def test_machine(self):
        with tempfile.TemporaryDirectory() as d:
            m = winsys.WindowsSystem(d).machine()
        self.assertGreater(m["mem_total_mb"], 1000)
        self.assertGreater(m["disk_total_gb"], 1)
        self.assertTrue(0 <= m["cpu_busy_pct"] <= 100)
        self.assertTrue(m["os"].startswith("Windows"))

    def test_primary_ip(self):
        ip = winsys.primary_ip()
        self.assertRegex(ip, r"^\d+\.\d+\.\d+\.\d+$")


class FakeWinSys(DemoSystem):
    """Demo data presented as a Windows host, with knobs for the Windows-only checks."""
    platform = "windows"

    def __init__(self, playit=True, lan_now="192.168.1.10", sleep_ac=0, public_ok=True, conflicts=()):
        super().__init__()
        self.playit, self.lan_now, self.sleep_ac, self.public_ok = playit, lan_now, sleep_ac, public_ok
        self.conflicts = list(conflicts)

    def port_conflicts(self):
        return self.conflicts

    def instance(self, name):
        i = super().instance(name)
        i.update({"LAN_IP": "192.168.1.10", "FASTDL": "0", "ARCH": "x86", "PLATFORM": "windows"})
        return i

    def service(self, name):
        s = super().service(name)
        s["autorestart"] = True
        return s

    def current_lan_ip(self):
        return self.lan_now

    def playit_running(self):
        return self.playit

    def sleep_minutes(self):
        return {"ac": self.sleep_ac}

    def query_public(self, address):
        if not self.public_ok:
            from srcds_query import QueryError
            raise QueryError("no answer")
        return super().query_public(address)

    def rcon_password(self, name):
        return "abcdefghijklmnop"


class WindowsDiagnosticsTest(unittest.TestCase):
    def checks(self, public="", **kw):
        s = FakeWinSys(**kw)
        if public:
            s.set_settings("jb", {"public_address": public})
        return {c["id"]: c for c in diagnostics.Diagnostics(s, "jb").run()}

    def test_healthy(self):
        c = self.checks(public="abc.ply.gg:1234")
        for cid in ("service", "port_udp", "lanip", "playit", "outside", "cpu", "memory", "sleep", "rconpw", "panel"):
            self.assertEqual(c[cid]["status"], "ok", (cid, c[cid]))
        for linux_only in ("box64", "load", "sshpw", "steamclient", "idle", "restarts"):
            self.assertNotIn(linux_only, c)

    def test_problems_are_explained(self):
        c = self.checks(public="abc.ply.gg:1234", playit=False, lan_now="192.168.1.50", sleep_ac=30, public_ok=False)
        self.assertEqual(c["playit"]["status"], "fail")
        self.assertEqual(c["lanip"]["status"], "warn")
        self.assertIn("192.168.1.50", c["lanip"]["fix"])
        self.assertEqual(c["sleep"]["status"], "warn")
        self.assertIn("30 minutes", c["sleep"]["result"])
        self.assertEqual(c["outside"]["status"], "fail")
        self.assertIn("playit", c["outside"]["fix"])

    def test_port_taken_by_game_client(self):
        msg = ("Port 27015/UDP (game port) is in use by your CS:S game (cstrike_win64.exe). Close the game (or leave "
               "its local server) and press Start again.")
        c = self.checks(conflicts=[{"pid": 2912, "name": "cstrike_win64.exe", "path": "C:\\Steam\\cstrike_win64.exe",
                                    "proto": "udp", "port": 27015, "who": "your CS:S game", "message": msg}])
        chk = c["conflict_udp_27015"]
        self.assertEqual(chk["status"], "fail")
        self.assertIn("your CS:S game", chk["result"])
        self.assertIn("Close the game", chk["fix"])

    def test_no_public_address_yet(self):
        c = self.checks()
        self.assertEqual(c["outside"]["status"], "info")
        self.assertIn("Settings", c["outside"]["explain"])


class SettingsApiTest(unittest.TestCase):
    def test_public_address_validation(self):
        p = Panel(DemoSystem())
        with self.assertRaises(ApiError):
            p.save_settings({"name": "jb", "public_address": "not an address"})
        with self.assertRaises(ApiError):
            p.save_settings({"name": "jb", "public_address": "evil.com:80/x"})
        p.save_settings({"name": "jb", "public_address": "abc.ply.gg:1234"})
        self.assertEqual(p.settings({"name": "jb"})["public_address"], "abc.ply.gg:1234")
        self.assertEqual(p.overview({"name": "jb"})["public_address"], "abc.ply.gg:1234")
        p.save_settings({"name": "jb", "public_address": ""})
        self.assertEqual(p.settings({"name": "jb"})["public_address"], "")


if __name__ == "__main__":
    unittest.main()
