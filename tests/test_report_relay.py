import json
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))

import report_relay  # noqa: E402

REPORT = {
    "type": "report", "id": 12, "time": 1765000000, "server": "CS:S Jailbreak", "map": "jb_lego_jail_v4",
    "round": 14, "round_time": 83, "reason": "Freekill", "details": "",
    "reporter": {"name": "alice", "steamid": "76561198000000001", "team": "T", "online": True, "alive": False, "rebel": False},
    "target": {"name": "bob", "steamid": "76561198000000002", "team": "CT", "online": True, "alive": True, "rebel": False},
    "evidence": ["bob (CT) killed alice (T) with usp, 12 s ago. alice was not a rebel."],
    "admins_online": 0,
}
ACTION = {"type": "action", "id": 12, "time": 1765000100, "admin": "Mod", "admin_steamid": "7656", "action": "CT banned for 1 day(s)"}


class FakeDiscord:
    """Webhook stand-in: records posts; can answer 429 or an error a set number of times."""

    def __init__(self):
        self.posts, self.fail = [], []   # fail: list of (status, body) to return first
        outer = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                body = self.rfile.read(int(self.headers["Content-Length"]))
                if outer.fail:
                    status, resp = outer.fail.pop(0)
                    self.send_response(status)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(resp)
                    return
                outer.posts.append((json.loads(body), self.headers.get("User-Agent")))
                self.send_response(204)
                self.end_headers()

            def log_message(self, *a):
                pass

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.httpd.server_address[1]}/api/webhooks/1/abc"

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()


class PayloadTest(unittest.TestCase):
    def test_report_embed(self):
        p = report_relay.build_payload(REPORT)
        e = p["embeds"][0]
        self.assertEqual(e["title"], "Report #12: Freekill")
        self.assertEqual(p["allowed_mentions"], {"parse": []})
        self.assertIn("https://steamcommunity.com/profiles/76561198000000002", e["fields"][0]["value"])
        self.assertIn("guard (CT), alive", e["fields"][0]["value"])
        self.assertIn("jb\\_lego\\_jail\\_v4, round 14 (1:23 in)", e["fields"][2]["value"])
        self.assertIn("bob (CT) killed alice", e["fields"][3]["value"])
        self.assertEqual(e["color"], 0xE74C3C)
        self.assertEqual(e["timestamp"], "2025-12-06T05:46:40Z")

    def test_player_text_cannot_ping_or_format(self):
        ev = dict(REPORT, details="@everyone **free** [link](http://x) ```",
                  target=dict(REPORT["target"], name="@here *bold* `x`"),
                  evidence=["```escape``` @everyone"])
        p = report_relay.build_payload(ev)
        e = p["embeds"][0]
        self.assertEqual(p["allowed_mentions"], {"parse": []})   # Discord will not ping anyone
        self.assertIn("\\*bold\\*", e["description"])
        self.assertIn("\\[link\\]\\(http:", e["description"])
        self.assertNotIn("```escape", e["fields"][3]["value"])   # cannot close the code block early
        self.assertTrue(e["fields"][3]["value"].startswith("```\n") and e["fields"][3]["value"].endswith("\n```"))

    def test_left_player_and_bot_ids(self):
        ev = dict(REPORT, target={"name": "BOT Gus", "steamid": "BOT_Gus", "team": "T", "online": False})
        v = report_relay.build_payload(ev)["embeds"][0]["fields"][0]["value"]
        self.assertIn("left the server", v)
        self.assertNotIn("steamcommunity", v)

    def test_limits(self):
        ev = dict(REPORT, evidence=["x" * 300] * 10, details="y" * 2000)
        e = report_relay.build_payload(ev)["embeds"][0]
        self.assertLessEqual(len(e["fields"][3]["value"]), 1024)
        self.assertLessEqual(len(e["description"]), 4096)
        total = len(e["title"]) + len(e["description"]) + sum(len(f["name"]) + len(f["value"]) for f in e["fields"])
        self.assertLess(total, 6000)

    def test_action_and_unknown(self):
        e = report_relay.build_payload(ACTION)["embeds"][0]
        self.assertEqual(e["title"], "Report #12: CT banned for 1 day(s)")
        self.assertIn("Mod", e["description"])
        self.assertIsNone(report_relay.build_payload({"type": "other"}))

    def test_webhook_validation(self):
        ok = ["https://discord.com/api/webhooks/123/abc_DEF-9", "https://discordapp.com/api/webhooks/1/x",
              "https://canary.discord.com/api/webhooks/1/x", "https://ptb.discord.com/api/webhooks/1/x"]
        bad = ["http://discord.com/api/webhooks/1/x", "https://evil.com/api/webhooks/1/x",
               "https://discord.com.evil.com/api/webhooks/1/x", "https://discord.com/api/webhooks/1/x/extra",
               "https://discord.com/api/webhooks/abc/x", "", "https://discord.com/api/webhooks/1/x?wait=1"]
        for u in ok:
            self.assertTrue(report_relay.valid_webhook(u), u)
        for u in bad:
            self.assertFalse(report_relay.valid_webhook(u), u)


class RelayTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        d = Path(self.tmp.name)
        self.reports, self.hook = d / "reports.jsonl", d / "discord-webhook.txt"
        self.discord = FakeDiscord()
        self.hook.write_text(self.discord.url + "\n")
        self.logs, self.sleeps = [], []

    def tearDown(self):
        self.discord.close()
        self.tmp.cleanup()

    def relay(self):
        return report_relay.Relay(self.reports, self.hook, validate=lambda u: u.startswith("http://127.0.0.1"),
                                  log=self.logs.append, sleep=self.sleeps.append)

    def write(self, *events, partial=""):
        with open(self.reports, "a", encoding="utf-8") as f:
            for e in events:
                f.write(json.dumps(e) + "\n")
            f.write(partial)

    def titles(self):
        return [p["embeds"][0]["title"] for p, _ in self.discord.posts]

    def test_posts_in_order_once_and_survives_restart(self):
        self.write(REPORT, ACTION)
        self.assertEqual(self.relay().step(), 2)
        self.assertEqual(self.titles(), ["Report #12: Freekill", "Report #12: CT banned for 1 day(s)"])
        self.assertTrue(self.discord.posts[0][1].startswith("srcds-arm-report-relay"))
        self.assertEqual(self.relay().step(), 0)   # a new relay (restart) posts nothing again
        self.write(dict(REPORT, id=13))
        self.assertEqual(self.relay().step(), 1)
        self.assertEqual(len(self.discord.posts), 3)

    def test_waits_for_a_whole_line(self):
        r = self.relay()
        line = json.dumps(dict(REPORT, id=20))
        self.write(partial=line[:40])
        self.assertEqual(r.step(), 0)
        with open(self.reports, "a", encoding="utf-8") as f:
            f.write(line[40:] + "\n")
        self.assertEqual(r.step(), 1)
        self.assertEqual(self.titles(), ["Report #20: Freekill"])

    def test_rate_limit_then_retry_without_loss(self):
        self.discord.fail = [(429, b'{"retry_after": 3}')]
        self.write(REPORT, dict(REPORT, id=13))
        r = self.relay()
        self.assertEqual(r.step(), 0)
        self.assertEqual(self.sleeps, [3.0])   # waits as long as Discord asks
        self.assertEqual(r.step(), 2)
        self.assertEqual(self.titles(), ["Report #12: Freekill", "Report #13: Freekill"])

    def test_bad_webhook_keeps_the_report(self):
        self.discord.fail = [(404, b'{"message": "Unknown Webhook"}')]
        self.write(REPORT)
        r = self.relay()
        self.assertEqual(r.step(), 0)
        self.assertEqual(self.sleeps, [60.0])
        self.assertTrue(any("HTTP 404" in m for m in self.logs))
        self.assertEqual(r.step(), 1)

    def test_skips_broken_lines(self):
        with open(self.reports, "w", encoding="utf-8") as f:
            f.write("not json\n" + json.dumps(REPORT) + "\n")
        self.assertEqual(self.relay().step(), 1)
        self.assertTrue(any("not valid JSON" in m for m in self.logs))

    def test_waits_for_webhook_and_never_logs_it(self):
        self.hook.unlink()
        self.write(REPORT)
        r = self.relay()
        self.assertEqual(r.step(), 0)
        self.hook.write_text("https://example.com/not-a-webhook")
        self.assertEqual(report_relay.Relay(self.reports, self.hook, log=self.logs.append).step(), 0)
        self.assertTrue(any("Waiting for the Discord webhook file" in m for m in self.logs))
        self.assertTrue(any("does not hold a Discord webhook link" in m for m in self.logs))
        self.hook.write_text(self.discord.url)
        self.assertEqual(r.step(), 1)
        self.assertFalse(any(self.discord.url in m for m in self.logs))

    def test_single_instance_lock(self):
        lock_path = Path(self.tmp.name) / "x.lock"
        first = report_relay.acquire_lock(lock_path)
        self.assertIsNotNone(first)
        self.assertIsNone(report_relay.acquire_lock(lock_path))
        first.close()
        again = report_relay.acquire_lock(lock_path)
        self.assertIsNotNone(again)
        again.close()


if __name__ == "__main__":
    unittest.main()
