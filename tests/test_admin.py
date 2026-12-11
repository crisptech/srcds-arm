import http.client
import json
import sys
import threading
import time
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "admin"))
sys.path.insert(0, str(ROOT / "tools"))

import diagnostics  # noqa: E402
from demo import DemoSystem  # noqa: E402
from panel import Panel, make_handler  # noqa: E402
from system import clean_text, parse_status  # noqa: E402

STATUS_TEXT = """hostname: JB
version : 9540945/24 9540945 secure
udp/ip  : 10.0.0.12:27015  (public ip: 203.0.113.10)
map     : ba_jail_electric_vip at: 0 x, 0 y, 0 z
players : 2 humans, 1 bots (32 max)

# userid name                uniqueid            connected ping loss state  adr
#      3 "alice"             [U:1:1234567]          41:02   38    0 active 198.51.100.23:27005
#      4 "with spaces name"  [U:1:42]             1:12:44   52    1 spawning 198.51.100.77:27005
#     20 "BOT Gus"           BOT                                     active
"""


class SpySystem(DemoSystem):
    def __init__(self):
        super().__init__()
        self.sent = []

    def rcon(self, name, port, command):
        self.sent.append(command)
        return super().rcon(name, port, command)


class HelpersTest(unittest.TestCase):
    def test_parse_status(self):
        st = parse_status(STATUS_TEXT)
        self.assertEqual(st["hostname"], "JB")
        self.assertIn("public ip: 203.0.113.10", st["udp_ip"])
        p = st["players"]
        self.assertEqual([x["userid"] for x in p], [3, 4, 20])
        self.assertEqual(p[1]["name"], "with spaces name")
        self.assertEqual((p[0]["ping"], p[0]["loss"], p[0]["address"]), (38, 0, "198.51.100.23:27005"))
        self.assertTrue(p[2]["bot"])
        self.assertFalse(p[0]["bot"])

    def test_parse_status_with_slot_column(self):
        st = parse_status('#  3 2 "bob" [U:1:5] 01:00 40 0 active 1.2.3.4:27005')
        self.assertEqual(st["players"][0]["name"], "bob")
        self.assertEqual(st["players"][0]["userid"], 3)

    def test_clean_text_blocks_command_injection(self):
        self.assertEqual(clean_text('hi"; quit\nrcon_password x'), "hi quitrcon_password x")
        self.assertEqual(len(clean_text("a" * 500)), 200)

    def test_mask_hides_ips_and_passwords(self):
        out = diagnostics.mask('adr 198.51.100.23:27005 rcon_password "hunter2"')
        self.assertNotIn("100.23", out)
        self.assertIn("198.51.x.x", out)
        self.assertNotIn("hunter2", out)


class PanelHttpTest(unittest.TestCase):
    TOKEN = "t0ken-for-tests"

    def setUp(self):
        self.sys = SpySystem()
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(Panel(self.sys), self.TOKEN, 0))
        self.port = self.httpd.server_address[1]
        # Rebuild the handler now that we know the port (Host header check needs it).
        self.httpd.RequestHandlerClass = make_handler(Panel(self.sys), self.TOKEN, self.port)
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def tearDown(self):
        self.httpd.shutdown()
        self.httpd.server_close()

    def req(self, method, path, body=None, token=TOKEN, host=None, ctype="application/json"):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        headers = {"Host": host or f"127.0.0.1:{self.port}"}
        if token is not None:
            headers["X-Panel-Token"] = token
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = ctype
        c.request(method, path, body=data, headers=headers)
        r = c.getresponse()
        raw = r.read()
        c.close()
        try:
            return r.status, json.loads(raw), r
        except json.JSONDecodeError:
            return r.status, raw.decode(), r

    def action(self, **body):
        return self.req("POST", "/api/action", {"name": "jb", **body})

    # ---- security --------------------------------------------------------
    def test_requires_token(self):
        self.assertEqual(self.req("GET", "/api/instances", token=None)[0], 401)
        self.assertEqual(self.req("GET", "/api/instances", token="wrong")[0], 401)
        self.assertEqual(self.req("GET", "/api/instances")[0], 200)

    def test_rejects_foreign_host_header(self):
        # DNS rebinding: an attacker page reaching the tunnel would send its own Host.
        self.assertEqual(self.req("GET", "/api/instances", host="evil.example:27099")[0], 403)

    def test_post_requires_json(self):
        st, _, _ = self.req("POST", "/api/action", {"name": "jb", "action": "stop"}, ctype="text/plain")
        self.assertEqual(st, 415)
        self.assertTrue(self.sys.active)

    def test_static_page_has_security_headers(self):
        st, body, r = self.req("GET", "/", token=None)
        self.assertEqual(st, 200)
        self.assertIn("<title>Server Admin</title>", body)
        self.assertIn("default-src 'self'", r.getheader("Content-Security-Policy"))
        self.assertEqual(r.getheader("X-Frame-Options"), "DENY")

    def test_unknown_instance(self):
        self.assertEqual(self.req("GET", "/api/overview?name=nope")[0], 404)
        self.assertEqual(self.req("GET", "/api/overview?name=../etc")[0], 404)

    # ---- overview and actions --------------------------------------------
    def test_overview(self):
        st, o, _ = self.req("GET", "/api/overview?name=jb")
        self.assertEqual(st, 200)
        self.assertEqual(o["service"]["active"], "active")
        self.assertEqual(o["info"]["map"], "ba_jail_electric_vip")
        self.assertEqual(len([p for p in o["players"] if not p["bot"]]), 4)
        self.assertGreater(o["stats"]["fps"], 60)
        self.assertIn("de_dust2", o["maps"])
        self.assertEqual(o["machine_arch"], "aarch64")   # the page names the machine from this, not a guess

    def test_say_is_sanitized(self):
        st, r, _ = self.action(action="say", message='hello"; quit')
        self.assertEqual(st, 200)
        self.assertEqual(self.sys.sent[-1], 'say "hello quit"')

    def test_changelevel_only_to_known_maps(self):
        self.assertEqual(self.action(action="changelevel", map="de_nuke")[0], 400)
        self.assertEqual(self.action(action="changelevel", map="de_dust2; quit")[0], 400)
        self.assertEqual(self.action(action="changelevel", map="de_dust2")[0], 200)
        self.assertEqual(self.sys.map, "de_dust2")

    def test_kick_and_ban(self):
        self.assertEqual(self.action(action="kick", userid="3; quit")[0], 400)
        self.assertEqual(self.action(action="kick", userid=3, reason="spam")[0], 200)
        self.assertEqual(self.sys.sent[-1], 'kickid 3 "spam"')
        st, r, _ = self.action(action="ban", userid=5, minutes=60)
        self.assertEqual(st, 200)
        self.assertEqual(self.sys.sent[-2:], ["banid 60 5 kick", "writeid"])
        self.assertEqual([p["userid"] for p in self.sys.players], [8, 9])

    def test_bots_range(self):
        self.assertEqual(self.action(action="bots", count=99)[0], 400)
        self.assertEqual(self.action(action="bots", count=-1)[0], 400)
        self.assertEqual(self.action(action="bots", count=3)[0], 200)
        self.assertEqual(self.sys.bots, 3)

    def test_raw_rcon(self):
        self.assertEqual(self.action(action="rcon", command="status\nquit")[0], 400)
        st, r, _ = self.action(action="rcon", command="sm version")
        self.assertEqual(st, 200)
        self.assertIn("1.12.0.7264", r["output"])

    def test_stop_then_overview_and_diagnostics(self):
        self.assertEqual(self.action(action="stop")[0], 200)
        _, o, _ = self.req("GET", "/api/overview?name=jb")
        self.assertEqual(o["service"]["active"], "inactive")
        self.assertIsNone(o["info"])
        _, d, _ = self.req("GET", "/api/diagnostics?name=jb")
        by_id = {c["id"]: c for c in d["checks"]}
        self.assertEqual(by_id["service"]["status"], "fail")
        self.assertTrue(by_id["service"]["fix"])
        self.assertEqual(by_id["port_udp"]["status"], "fail")
        self.assertEqual(self.action(action="start")[0], 200)

    def test_config_roundtrip_and_password_guard(self):
        st, r, _ = self.req("POST", "/api/config", {"name": "jb", "text": 'rcon_password "x"'})
        self.assertEqual(st, 400)
        st, r, _ = self.req("POST", "/api/config", {"name": "jb", "text": 'hostname "New"\r\n'})
        self.assertEqual(st, 200)
        self.assertTrue(r["backup"].endswith(".bak"))
        _, c, _ = self.req("GET", "/api/config?name=jb")
        self.assertEqual(c["text"], 'hostname "New"\n')

    def test_job_runs_to_completion(self):
        st, r, _ = self.action(action="job", kind="fastdl")
        self.assertEqual(st, 200)
        deadline = time.time() + 15
        while time.time() < deadline:
            _, j, _ = self.req("GET", f"/api/job?id={r['job']}")
            if not j["running"]:
                break
            time.sleep(0.3)
        self.assertEqual(j["exit"], 0)
        self.assertIn("demo step 5 of 5", j["output"])
        self.assertEqual(self.action(action="job", kind="rm -rf")[0], 400)

    # ---- diagnostics -----------------------------------------------------
    def test_diagnostics_healthy_demo(self):
        st, d, _ = self.req("GET", "/api/diagnostics?name=jb&outside=ok")
        self.assertEqual(st, 200)
        self.assertEqual(d["summary"]["fail"], 0, [c for c in d["checks"] if c["status"] == "fail"])
        ids = {c["id"] for c in d["checks"]}
        for expected in ("service", "answer", "rcon", "fps", "port_udp", "outside", "box64", "load",
                         "memory", "disk", "sourcemod", "plugins", "sshpw", "panel"):
            self.assertIn(expected, ids)
        for c in d["checks"]:
            self.assertTrue(c["explain"], f"{c['id']} has no explanation")
            if c["status"] in ("warn", "fail"):
                self.assertTrue(c["fix"], f"{c['id']} has no fix")

    def test_outside_fail_is_explained(self):
        _, d, _ = self.req("GET", "/api/diagnostics?name=jb&outside=fail")
        c = next(c for c in d["checks"] if c["id"] == "outside")
        self.assertEqual(c["status"], "fail")
        self.assertIn("Security List", c["fix"])

    def test_report_is_shareable(self):
        st, text, r = self.req("GET", "/api/report?name=jb")
        self.assertEqual(st, 200)
        self.assertIn("attachment", r.getheader("Content-Disposition"))
        self.assertIn("# srcds-arm diagnostic report: jb", text)
        self.assertNotIn("198.51.100.23", text)
        self.assertNotIn("203.0.113.10", text)


class FakeSys(DemoSystem):
    """Demo system with knobs for unhealthy states."""

    def __init__(self, fps=66.6, mem_avail=8000, sm_loads=True, plugin_error=False, x86_vps=False, watchdog="active"):
        super().__init__()
        self.fps, self.mem_avail, self.sm_loads, self.plugin_error = fps, mem_avail, sm_loads, plugin_error
        self.x86_vps, self.watchdog = x86_vps, watchdog

    def unit_active(self, unit):
        return self.watchdog if unit.startswith("srcds-watchdog@") else super().unit_active(unit)

    def box64(self):
        if self.x86_vps:
            return {"installed": False}
        return super().box64()

    def rcon(self, name, port, command):
        if command == "stats":
            return ("CPU    In (KB/s)  Out (KB/s)  Uptime  Map changes  FPS      Players  Connects\n"
                    f"90.0   1.0        1.0         10      1            {self.fps:.2f}    20       3\n")
        if command in ("meta version", "sm version") and not self.sm_loads:
            return f'Unknown command "{command.split()[0]}"\n'
        if command == "sm plugins list" and self.plugin_error:
            return '[SM] Listing 2 plugins:\n  01 "Admin" (1.12) by AM\n  02 <Error> "hosties.smx": native not bound\n'
        return super().rcon(name, port, command)

    def machine(self):
        m = super().machine()
        m["mem_avail_mb"] = self.mem_avail
        if self.x86_vps:
            m.update(arch="x86_64", kernel="6.8.0-90-generic", cloud="", cpu="AMD EPYC-Genoa Processor")
        return m


class DiagnosticsLogicTest(unittest.TestCase):
    def run_checks(self, **kw):
        return {c["id"]: c for c in diagnostics.Diagnostics(FakeSys(**kw), "jb").run()}

    def test_fps_thresholds(self):
        self.assertEqual(self.run_checks(fps=66.0)["fps"]["status"], "ok")
        self.assertEqual(self.run_checks(fps=50.0)["fps"]["status"], "warn")
        self.assertEqual(self.run_checks(fps=30.0)["fps"]["status"], "fail")

    def test_low_memory(self):
        self.assertEqual(self.run_checks(mem_avail=600)["memory"]["status"], "fail")

    def test_sourcemod_installed_but_not_loading(self):
        c = self.run_checks(sm_loads=False)["sourcemod"]
        self.assertEqual(c["status"], "fail")
        self.assertIn("architecture", c["fix"])

    def test_plugin_error(self):
        c = self.run_checks(plugin_error=True)["plugins"]
        self.assertEqual(c["status"], "fail")
        self.assertIn("hosties.smx", c["detail"])

    def test_x86_vps_has_no_box64_or_oracle_checks(self):
        checks = self.run_checks(x86_vps=True)
        self.assertNotIn("box64", checks)                 # was a false "Problem: Not installed"
        self.assertNotIn("idle", checks)                  # Oracle-only advice
        self.assertIn("normal x86", checks["hw"]["explain"])
        self.assertNotIn("Oracle", checks["disk"]["fix"])
        self.assertEqual([c for c in checks.values() if c["status"] == "fail"], [])

    def test_arm_oracle_keeps_box64_and_idle_checks(self):
        checks = self.run_checks()
        self.assertEqual(checks["box64"]["status"], "ok")
        self.assertIn("idle", checks)
        self.assertIn("ARM", checks["hw"]["explain"])

    def test_watchdog_check(self):
        self.assertEqual(self.run_checks()["watchdog"]["status"], "ok")
        c = self.run_checks(watchdog="inactive")["watchdog"]
        self.assertEqual(c["status"], "warn")
        self.assertIn("srcds-watchdog@jb", c["fix"])

    def test_local_address_is_an_ipv4_address(self):
        from system import LinuxSystem
        self.assertRegex(LinuxSystem.local_address(), r"^\d{1,3}(\.\d{1,3}){3}$")

    def test_report_format(self):
        checks = diagnostics.Diagnostics(FakeSys(fps=30), "jb").run()
        text = diagnostics.report(checks, "jb", 1.2)
        self.assertIn("[FAIL] Server speed (FPS)", text)
        self.assertIn("Fix:", text)


if __name__ == "__main__":
    unittest.main()
