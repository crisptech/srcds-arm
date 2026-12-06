import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import srcds_query as q  # noqa: E402
from fakes import STATS_CLASSIC, FakeA2S, FakeRcon, build_info  # noqa: E402


class ParseInfoTest(unittest.TestCase):
    def test_parses_all_fields_and_edf(self):
        info = q.parse_info(build_info(players=7, max_players=40, bots=2, port=27016))
        self.assertEqual(info["name"], "Test JB")
        self.assertEqual(info["map"], "ba_jail_electric_vip")
        self.assertEqual(info["folder"], "cstrike")
        self.assertEqual(info["app_id"], 240)
        self.assertEqual((info["players"], info["max_players"], info["bots"]), (7, 40, 2))
        self.assertEqual(info["environment"], "l")
        self.assertTrue(info["vac"])
        self.assertFalse(info["password"])
        self.assertEqual(info["port"], 27016)
        self.assertEqual(info["keywords"], "jailbreak")
        self.assertEqual(info["game_id"], 240)

    def test_rejects_wrong_type(self):
        with self.assertRaises(q.QueryError):
            q.parse_info(b"\x44\x00")

    def test_truncated(self):
        with self.assertRaises(q.QueryError):
            q.parse_info(build_info()[:12])


class A2SNetworkTest(unittest.TestCase):
    def setUp(self):
        self.srv = FakeA2S()
        self.srv.start()

    def tearDown(self):
        self.srv.close()

    def test_info_with_challenge(self):
        info = q.a2s_info("127.0.0.1", self.srv.port, timeout=2)
        self.assertEqual(info["map"], "ba_jail_electric_vip")
        self.assertEqual(self.srv.requests, 2)  # challenge round trip happened
        self.assertIn("ping_ms", info)

    def test_players_with_challenge(self):
        players = q.a2s_players("127.0.0.1", self.srv.port, timeout=2)
        self.assertEqual([p["name"] for p in players], ["alice", "bob"])
        self.assertEqual(players[0]["score"], 5)
        self.assertAlmostEqual(players[0]["duration_s"], 120.5)

    def test_timeout_is_query_error(self):
        self.srv.close()
        with self.assertRaises(q.QueryError):
            q.a2s_info("127.0.0.1", self.srv.port, timeout=0.3)


class RconTest(unittest.TestCase):
    def setUp(self):
        self.long = "".join(f"line {i:05d} {'x' * 60}\n" for i in range(400))  # ~27 KB, 7 packets
        self.srv = FakeRcon(responses={"stats": STATS_CLASSIC, "cvarlist": self.long, "sm version": "SM 1.12\n"})
        self.srv.start()

    def tearDown(self):
        self.srv.close()

    def test_command(self):
        with q.Rcon("127.0.0.1", self.srv.port, "secret", timeout=2) as r:
            self.assertEqual(r.command("sm version"), "SM 1.12\n")

    def test_multi_packet_response_and_followup_stays_in_sync(self):
        with q.Rcon("127.0.0.1", self.srv.port, "secret", timeout=2) as r:
            self.assertEqual(r.command("cvarlist"), self.long)
            self.assertEqual(r.command("sm version"), "SM 1.12\n")
            self.assertEqual(r.command("cvarlist"), self.long)
        self.assertEqual(self.srv.commands, ["cvarlist", "sm version", "cvarlist"])

    def test_bad_password(self):
        with self.assertRaises(q.RconError) as ctx:
            q.Rcon("127.0.0.1", self.srv.port, "wrong", timeout=2).connect()
        self.assertIn("rejected", str(ctx.exception))

    def test_connection_refused(self):
        port = self.srv.port
        self.srv.close()
        with self.assertRaises(q.RconError):
            q.Rcon("127.0.0.1", port, "secret", timeout=1).connect()

    def test_packet_roundtrip(self):
        pkt = q.encode_packet(7, 2, "status")
        self.assertEqual(q.decode_packet(pkt[4:]), (7, 2, "status"))


class StatsTest(unittest.TestCase):
    def test_classic(self):
        s = q.parse_stats(STATS_CLASSIC)
        self.assertAlmostEqual(s["fps"], 66.67)
        self.assertEqual(s["players"], 17)
        self.assertAlmostEqual(s["cpu"], 12.5)
        self.assertAlmostEqual(s["in_kbps"], 3.1)
        self.assertEqual(s["map_changes"], 1)

    def test_newer_layout(self):
        text = ("CPU   In_(KB/s)  Out_(KB/s)  Uptime  Map_changes  FPS      Players  Svms    +-ms   ~tick   Connects\n"
                "7.00  1.20       4.50        10      0            66.65    12       0.81    0.12   0.50    3\n")
        s = q.parse_stats(text)
        self.assertAlmostEqual(s["fps"], 66.65)
        self.assertAlmostEqual(s["svms"], 0.81)
        self.assertAlmostEqual(s["jitter_ms"], 0.12)
        self.assertAlmostEqual(s["tick"], 0.5)

    def test_garbage(self):
        with self.assertRaises(ValueError):
            q.parse_stats("Unknown command")


class CliTest(unittest.TestCase):
    def test_info_cli(self):
        srv = FakeA2S()
        srv.start()
        try:
            self.assertEqual(q.main(["info", f"127.0.0.1:{srv.port}", "--timeout", "2"]), 0)
        finally:
            srv.close()

    def test_unreachable_returns_1(self):
        srv = FakeA2S()
        port = srv.port
        srv.close()
        self.assertEqual(q.main(["info", f"127.0.0.1:{port}", "--timeout", "0.3"]), 1)


if __name__ == "__main__":
    unittest.main()
