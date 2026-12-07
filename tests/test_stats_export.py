import base64
import json
import socket
import sqlite3
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import stats_export as se  # noqa: E402
from fakes import FakeA2S  # noqa: E402

OFFLINE = {"online": False, "map": "", "players": 0, "max_players": 0}


def player(con, steamid, name, playtime=0, rounds=0, warden=0, rebels=0, guards=0, lr=0, hidden=0):
    con.execute("INSERT INTO players (steamid, name, playtime, rounds, warden_rounds, rebels_killed, "
                "guards_killed, lr_won, hidden) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (steamid, name, playtime, rounds, warden, rebels, guards, lr, hidden))


class StatsExportTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.db = self.dir / "jb_stats.sq3"
        con = sqlite3.connect(self.db)
        con.executescript(se.SCHEMA)
        player(con, "76561198000000001", "alice", playtime=36000, rounds=120, warden=30, rebels=50, guards=4, lr=7)
        player(con, "76561198000000002", "bob <b>&amp;", playtime=7200, rounds=40, warden=41, rebels=0, guards=20, lr=1)
        player(con, "76561198000000003", "hidden guy", playtime=99999, rounds=500, warden=99, rebels=99, guards=99, lr=99, hidden=1)
        player(con, "BOT_Harold", "Harold", playtime=50000, rounds=300, warden=80, rebels=80, guards=80, lr=80)
        player(con, "76561198000000004", "newbie", playtime=120)   # 0.03 h: rounds to 0.0, left out
        con.execute("INSERT INTO maps VALUES ('jb_lego_jail_v4', 30, 18, 12), ('ba_iplay_jail', 50, 20, 30), ('jb_empty', 0, 0, 0)")
        con.commit()
        con.close()

    def tearDown(self):
        self.tmp.cleanup()

    def build(self, **kw):
        return se.build(self.db, None, now=1765036800, status=OFFLINE, **kw)

    def test_shape_matches_the_website_contract(self):
        d = self.build()
        self.assertEqual(list(d), ["updated", "server", "leaderboards", "maps", "totals"])
        self.assertEqual(d["updated"], "2025-12-06T16:00:00Z")
        self.assertEqual(list(d["leaderboards"]), ["warden", "guard", "prisoner", "lr", "playtime"])
        for entries in d["leaderboards"].values():
            for e in entries:
                self.assertEqual(list(e), ["name", "steamid64", "value", "label"])
        self.assertEqual(list(d["maps"][0]), ["name", "rounds", "guard_wins", "prisoner_wins"])
        self.assertEqual(list(d["totals"]), ["players_seen", "rounds", "hours_played"])

    def test_sorted_with_labels_and_hours(self):
        lb = self.build()["leaderboards"]
        self.assertEqual([(e["name"], e["value"]) for e in lb["warden"]], [("bob <b>&amp;", 41), ("alice", 30)])
        self.assertEqual(lb["warden"][0]["label"], "rounds as warden")
        self.assertEqual([e["value"] for e in lb["playtime"]], [10.0, 2.0])
        self.assertEqual(lb["playtime"][0]["label"], "hours played")
        self.assertEqual(lb["lr"][0], {"name": "alice", "steamid64": "76561198000000001", "value": 7, "label": "last requests won"})

    def test_zero_values_left_out(self):
        lb = self.build()["leaderboards"]
        self.assertEqual([e["name"] for e in lb["guard"]], ["alice"])          # bob has 0 rebel kills
        self.assertNotIn("newbie", [e["name"] for e in lb["playtime"]])       # 2 minutes = 0.0 h

    def test_hidden_players_off_boards_but_in_totals(self):
        d = self.build()
        names = {e["name"] for entries in d["leaderboards"].values() for e in entries}
        self.assertNotIn("hidden guy", names)
        self.assertEqual(d["totals"]["players_seen"], 4)   # alice, bob, hidden guy, newbie (no bot)

    def test_bots_left_out_unless_asked(self):
        d = self.build()
        names = {e["name"] for entries in d["leaderboards"].values() for e in entries}
        self.assertNotIn("Harold", names)
        self.assertEqual(self.build(include_bots=True)["leaderboards"]["warden"][0]["name"], "Harold")

    def test_limit(self):
        con = sqlite3.connect(self.db)
        for i in range(25):
            player(con, f"7656119900000{i:04d}", f"p{i}", rounds=1, warden=i + 1)
        con.commit()
        con.close()
        lb = self.build()["leaderboards"]["warden"]
        self.assertEqual(len(lb), 10)
        self.assertEqual(lb[0]["value"], 41)
        self.assertEqual(len(self.build(limit=3)["leaderboards"]["warden"]), 3)

    def test_maps_and_totals(self):
        d = self.build()
        self.assertEqual([m["name"] for m in d["maps"]], ["ba_iplay_jail", "jb_lego_jail_v4"])   # 0-round map left out
        self.assertEqual(d["maps"][0], {"name": "ba_iplay_jail", "rounds": 50, "guard_wins": 20, "prisoner_wins": 30})
        self.assertEqual(d["totals"]["rounds"], 80)
        self.assertEqual(d["totals"]["hours_played"], round((36000 + 7200 + 99999 + 120) / 3600))

    def test_missing_database_means_empty_stats(self):
        d = se.build(self.dir / "nope.sq3", None, now=0, status=OFFLINE)
        self.assertEqual(d["leaderboards"]["warden"], [])
        self.assertEqual(d["totals"], {"players_seen": 0, "rounds": 0, "hours_played": 0})
        self.assertFalse((self.dir / "nope.sq3").exists())   # read-only: never creates it

    def test_database_is_not_modified(self):
        before = self.db.read_bytes()
        self.build()
        self.assertEqual(self.db.read_bytes(), before)

    def test_names_kept_as_text_in_valid_json(self):
        out = self.dir / "site" / "stats.json"
        se.write_atomic(out, self.build())
        data = json.loads(out.read_text(encoding="utf-8"))
        self.assertEqual(data["leaderboards"]["warden"][0]["name"], "bob <b>&amp;")
        self.assertFalse((self.dir / "site" / "stats.json.part").exists())

    def test_live_status_from_a2s_without_bots(self):
        srv = FakeA2S()
        srv.start()
        try:
            s = se.server_status(f"127.0.0.1:{srv.port}", timeout=2)
        finally:
            srv.close()
        self.assertEqual(s, {"online": True, "map": "ba_jail_electric_vip", "players": 2, "max_players": 32})

    def test_offline_server(self):
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
        sock.close()   # nothing listens there now
        self.assertEqual(se.server_status(f"127.0.0.1:{port}", timeout=0.5), OFFLINE)
        self.assertEqual(se.server_status(None), OFFLINE)
        self.assertEqual(se.server_status("not-an-address"), OFFLINE)

    def test_cli_once(self):
        out = self.dir / "stats.json"
        rc = se.main(["--db", str(self.db), "--out", str(out), "--once"])
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(out.read_text(encoding="utf-8"))["server"], OFFLINE)


TOKEN = "github_pat_11TESTTOKEN_abcdefghijklmnopqrstuvwxyz0123456789"


class FakeGitHub:
    """Contents API stand-in for one file: GET returns the sha, PUT needs the current sha."""

    def __init__(self):
        self.sha, self.content, self.puts, self.gets = None, None, [], 0
        self.fail = []          # statuses to answer (once each) before behaving normally
        self.auth = []
        outer = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def _send(self, status, body):
                data = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                outer.gets += 1
                outer.auth.append(self.headers.get("Authorization"))
                if outer.fail:
                    return self._send(outer.fail.pop(0), {"message": "nope"})
                if outer.sha is None:
                    return self._send(404, {"message": "Not Found"})
                self._send(200, {"sha": outer.sha})

            def do_PUT(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                outer.auth.append(self.headers.get("Authorization"))
                outer.puts.append(body)
                if outer.fail:
                    return self._send(outer.fail.pop(0), {"message": "nope"})
                if body.get("sha") != outer.sha:
                    return self._send(409, {"message": "sha mismatch"})
                outer.content = base64.b64decode(body["content"]).decode()
                outer.sha = f"sha{len(outer.puts)}"
                self._send(201 if body.get("sha") is None else 200, {"content": {"sha": outer.sha}})

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}"
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def close(self):
        self.srv.shutdown()
        self.srv.server_close()


class GitHubPublishTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.token = self.dir / "github-token.txt"
        self.token.write_text(TOKEN + "\n", encoding="utf-8")
        self.gh = FakeGitHub()
        self.now = 1_000_000.0
        self.logs = []
        self.pub = se.GitHubPublisher("crisptech/jailbreak-data", self.token, api=self.gh.url,
                                      log=self.logs.append, clock=lambda: self.now)

    def tearDown(self):
        self.gh.close()
        self.tmp.cleanup()

    @staticmethod
    def data(rounds=1, updated="2026-12-06T18:00:00Z"):
        return {"updated": updated, "server": OFFLINE, "leaderboards": {}, "maps": [],
                "totals": {"players_seen": 0, "rounds": rounds, "hours_played": 0}}

    def test_first_publish_creates_the_file(self):
        self.assertTrue(self.pub.publish(self.data()))
        self.assertEqual(len(self.gh.puts), 1)
        self.assertNotIn("sha", self.gh.puts[0])
        self.assertEqual(self.gh.puts[0]["message"], "Update server stats")
        self.assertEqual(json.loads(self.gh.content)["totals"]["rounds"], 1)
        self.assertEqual(self.gh.auth[0], f"Bearer {TOKEN}")

    def test_updates_use_the_current_sha(self):
        self.gh.sha = "existing"
        self.assertTrue(self.pub.publish(self.data()))
        self.assertEqual(self.gh.puts[0]["sha"], "existing")
        self.now += 600
        self.assertTrue(self.pub.publish(self.data(rounds=2)))
        self.assertEqual(self.gh.puts[1]["sha"], "sha1")   # from the previous PUT, no extra GET
        self.assertEqual(self.gh.gets, 1)

    def test_cadence(self):
        self.assertTrue(self.pub.publish(self.data(rounds=1)))
        self.now += 300
        self.assertFalse(self.pub.publish(self.data(rounds=2)))                  # changed, but < 10 min
        self.now += 300
        self.assertTrue(self.pub.publish(self.data(rounds=2)))                   # changed, 10 min
        self.now += 600
        self.assertFalse(self.pub.publish(self.data(rounds=2, updated="later")))  # only "updated" changed
        self.now += 300
        self.assertTrue(self.pub.publish(self.data(rounds=2, updated="later")))   # 15 min heartbeat
        self.assertEqual(len(self.gh.puts), 3)

    def test_sha_conflict_refetches_and_retries_once(self):
        self.assertTrue(self.pub.publish(self.data()))
        self.gh.sha = "changed-elsewhere"
        self.now += 900
        self.assertTrue(self.pub.publish(self.data(rounds=5)))
        self.assertEqual(self.gh.puts[-1]["sha"], "changed-elsewhere")
        self.assertEqual(json.loads(self.gh.content)["totals"]["rounds"], 5)

    def test_refused_token_is_explained_and_never_logged(self):
        self.gh.fail = [401]
        self.assertFalse(self.pub.publish(self.data()))
        self.assertTrue(any("401" in m for m in self.logs))
        self.gh.fail = [403]
        self.assertFalse(self.pub.publish(self.data()))
        self.assertTrue(any("403" in m and "Contents read/write" in m for m in self.logs))
        self.assertTrue(self.pub.publish(self.data()))   # retried next time, works again
        self.assertFalse(any(TOKEN in m or "TESTTOKEN" in m for m in self.logs))

    def test_waits_for_token_file(self):
        self.token.unlink()
        self.assertFalse(self.pub.publish(self.data()))
        self.assertFalse(self.pub.publish(self.data()))
        self.assertEqual(len([m for m in self.logs if "Waiting" in m]), 1)   # said once
        self.assertEqual(self.gh.gets + len(self.gh.puts), 0)
        self.token.write_text("https://not-a-token\n", encoding="utf-8")
        self.assertFalse(self.pub.publish(self.data()))
        self.assertTrue(any("does not hold a GitHub token" in m for m in self.logs))
        self.token.write_text(TOKEN, encoding="utf-8")
        self.assertTrue(self.pub.publish(self.data()))

    def test_unreachable_api(self):
        self.gh.close()
        self.assertFalse(self.pub.publish(self.data()))
        self.assertTrue(any("Could not reach GitHub" in m for m in self.logs))
        self.gh = FakeGitHub()   # for tearDown

    def test_bad_repo_name_rejected(self):
        with self.assertRaises(ValueError):
            se.GitHubPublisher("not a repo", self.token)

    def test_cli_once_publishes(self):
        db = self.dir / "jb_stats.sq3"
        con = sqlite3.connect(db)
        con.executescript(se.SCHEMA)
        con.close()
        out = self.dir / "stats.json"
        rc = se.main(["--db", str(db), "--out", str(out), "--once", "--github-repo", "crisptech/jailbreak-data",
                      "--github-token-file", str(self.token), "--github-api", self.gh.url])
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(self.gh.content), json.loads(out.read_text(encoding="utf-8")))


class SchemaMatchesPluginTest(unittest.TestCase):
    def test_columns_match_jb_stats_plugin(self):
        src = (ROOT / "plugins" / "jb_stats.sp").read_text(encoding="utf-8")
        con = sqlite3.connect(":memory:")
        con.executescript(se.SCHEMA)
        for table in ("players", "maps"):
            for row in con.execute(f"PRAGMA table_info({table})"):
                self.assertIn(row[1], src, f"{table}.{row[1]} is not in jb_stats.sp")


if __name__ == "__main__":
    unittest.main()
