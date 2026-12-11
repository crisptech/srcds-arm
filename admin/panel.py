#!/usr/bin/env python3
"""srcds-arm admin panel: a small web app for running the server and checking its health.

It listens on 127.0.0.1 only. You reach it from your PC through an SSH tunnel
(admin/open-admin.cmd does that for you), so it is never exposed to the internet.

    sudo python3 panel.py                      # real server, token from /etc/srcds-arm/admin.token
    python3 panel.py --demo --port 27099       # demo data, no server needed (any OS)

Only the Python standard library is used.
"""

from __future__ import annotations

import argparse
import hmac
import json
import mimetypes
import platform
import re
import secrets
import sys
import time
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from diagnostics import Diagnostics, report  # noqa: E402
from system import MAP_RE, clean_text, parse_status  # noqa: E402

VERSION = "0.3.0"
STATIC = HERE / "static"
STATIC_FILES = {"/": "index.html", "/index.html": "index.html", "/app.js": "app.js", "/style.css": "style.css"}
MAX_BODY = 256 * 1024
PUBLIC_RE = re.compile(r"^[A-Za-z0-9.-]{1,253}:\d{1,5}$")


class ApiError(Exception):
    def __init__(self, message: str, status: int = 400):
        super().__init__(message)
        self.status = status


def audit(msg: str) -> None:
    print(time.strftime("%Y-%m-%d %H:%M:%S"), "admin:", msg, flush=True)


class Panel:
    """API logic, independent of HTTP so it can be tested directly."""

    def __init__(self, system, bind: str = "127.0.0.1"):
        self.sys = system
        self.bind = bind

    def _inst(self, q: dict) -> dict:
        try:
            return self.sys.instance(q.get("name", ""))
        except ValueError as e:
            raise ApiError(str(e), 404) from None

    def _rcon(self, inst: dict, cmd: str) -> str:
        try:
            return self.sys.rcon(inst["NAME"], int(inst["PORT"]), cmd)
        except Exception as e:  # noqa: BLE001
            raise ApiError(f"The server did not accept the command: {e}", 502) from None

    # ---- GET ------------------------------------------------------------
    def instances(self, q):
        return {"instances": [{"name": i["NAME"], "port": i.get("PORT")} for i in self.sys.instances()],
                "version": VERSION, "demo": getattr(self.sys, "demo", False),
                "platform": getattr(self.sys, "platform", "linux")}

    def settings(self, q):
        name = self._inst(q)["NAME"]
        return self.sys.get_settings(name)

    def save_settings(self, body: dict):
        name = self._inst(body)["NAME"]
        addr = str(body.get("public_address", "")).strip()
        if addr and not PUBLIC_RE.match(addr):
            raise ApiError("Enter the address as host:port, for example something.ply.gg:12345")
        self.sys.set_settings(name, {"public_address": addr})
        audit(f"public address for {name} set to {addr or '(none)'}")
        return {"message": "Saved." if addr else "Public address removed."}

    def overview(self, q):
        inst = self._inst(q)
        name, port = inst["NAME"], int(inst["PORT"])
        out = {"name": name, "port": port, "slots": int(inst.get("SLOTS", 0)), "arch": inst.get("ARCH"),
               "box64_profile": inst.get("BOX64_PROFILE"), "fastdl": inst.get("FASTDL") == "1",
               "platform": getattr(self.sys, "platform", "linux"), "lan_ip": inst.get("LAN_IP", ""),
               "machine_arch": getattr(self.sys, "machine_arch", "") or platform.machine(),
               "public_address": (self.sys.get_settings(name) or {}).get("public_address", "")}
        try:
            out["service"] = self.sys.service(name)
        except Exception as e:  # noqa: BLE001
            out["service"] = {"active": "unknown", "error": str(e)}
        try:
            out["info"] = self.sys.query(port)
        except Exception as e:  # noqa: BLE001
            out["info"], out["info_error"] = None, str(e)
        try:
            st = parse_status(self.sys.rcon(name, port, "status"))
            out["players"], out["status"] = st.pop("players"), st
            stats = self.sys.rcon(name, port, "stats")
            from srcds_query import parse_stats
            out["stats"] = parse_stats(stats)
        except Exception as e:  # noqa: BLE001
            out["players"], out["rcon_error"] = None, str(e)
        try:
            out["maps"] = self.sys.maps(inst["GAMEDIR"])
        except Exception:  # noqa: BLE001
            out["maps"] = []
        return out

    def diagnostics(self, q):
        d = Diagnostics(self.sys, self._inst(q)["NAME"], outside=q.get("outside"), panel_bind=self.bind)
        checks = d.run()
        summary = {s: sum(1 for c in checks if c["status"] == s) for s in ("ok", "warn", "fail", "info")}
        return {"checks": checks, "summary": summary, "elapsed": d.elapsed}

    def report(self, q):
        name = self._inst(q)["NAME"]
        d = Diagnostics(self.sys, name, outside=q.get("outside"), panel_bind=self.bind)
        return report(d.run(), name, d.elapsed)

    def logs(self, q):
        inst = self._inst(q)
        try:
            lines = int(q.get("lines", 200))
        except ValueError:
            lines = 200
        return {"text": self.sys.logs(inst["NAME"], lines)}

    def config(self, q):
        inst = self._inst(q)
        path = f"{inst['GAMEDIR']}/cstrike/cfg/server.cfg"
        try:
            return {"path": path, "text": self.sys.read_text(path)}
        except OSError:
            return {"path": path, "text": ""}

    def job(self, q):
        j = self.sys.jobs.get(q.get("id", ""))
        if not j:
            raise ApiError("no such job", 404)
        return j

    # ---- POST -----------------------------------------------------------
    def action(self, body: dict):
        inst = self._inst(body)
        name, act = inst["NAME"], body.get("action", "")
        if act in ("start", "stop", "restart"):
            audit(f"{act} {name}")
            try:
                return {"message": self.sys.service_action(name, act)}
            except Exception as e:  # noqa: BLE001
                raise ApiError(str(e), 500) from None
        if act == "changelevel":
            m = str(body.get("map", ""))
            if not MAP_RE.match(m) or m not in self.sys.maps(inst["GAMEDIR"]):
                raise ApiError("That map is not on the server.")
            audit(f"changelevel {name} {m}")
            self._rcon(inst, f"changelevel {m}")
            return {"message": f"Changing map to {m}. Players reconnect automatically."}
        if act == "say":
            msg = clean_text(str(body.get("message", "")))
            if not msg:
                raise ApiError("Type a message first.")
            audit(f"say {name}: {msg}")
            self._rcon(inst, f'say "{msg}"')
            return {"message": "Message sent to all players."}
        if act in ("kick", "ban"):
            try:
                uid = int(body.get("userid"))
            except (TypeError, ValueError):
                raise ApiError("bad player id") from None
            reason = clean_text(str(body.get("reason", "")), 80) or ("Kicked by admin" if act == "kick" else "Banned by admin")
            if act == "kick":
                audit(f"kick {name} userid={uid} reason={reason}")
                self._rcon(inst, f'kickid {uid} "{reason}"')
                return {"message": "Player kicked."}
            try:
                minutes = max(0, int(body.get("minutes", 0)))
            except (TypeError, ValueError):
                raise ApiError("bad ban length") from None
            audit(f"ban {name} userid={uid} minutes={minutes} reason={reason}")
            self._rcon(inst, f"banid {minutes} {uid} kick")
            self._rcon(inst, "writeid")
            return {"message": "Player banned" + (" permanently." if minutes == 0 else f" for {minutes} minutes.")}
        if act == "bots":
            try:
                n = int(body.get("count"))
            except (TypeError, ValueError):
                raise ApiError("bad bot count") from None
            if not 0 <= n <= int(inst.get("SLOTS", 64)):
                raise ApiError("Bot count must be between 0 and the max players.")
            audit(f"bots {name} {n}")
            # bot_join_after_player 0: otherwise CS:S keeps bots out until a human joins.
            self._rcon(inst, "bot_quota 0; bot_kick" if n == 0 else f"bot_join_after_player 0; bot_quota {n}")
            return {"message": f"Bot count set to {n}."}
        if act == "rcon":
            cmd = str(body.get("command", "")).strip()
            if not cmd or len(cmd) > 500 or "\n" in cmd or "\r" in cmd:
                raise ApiError("Enter one console command (max 500 characters).")
            audit(f"rcon {name}: {cmd}")
            return {"output": self._rcon(inst, cmd)}
        if act == "sm_refresh":
            audit(f"sm plugins refresh {name}")
            return {"output": self._rcon(inst, "sm plugins refresh")}
        if act == "job":
            kind = str(body.get("kind", ""))
            audit(f"job {kind} {name}")
            try:
                return {"job": self.sys.start_job(kind, name)}
            except ValueError as e:
                raise ApiError(str(e)) from None
        raise ApiError("unknown action")

    def save_config(self, body: dict):
        inst = self._inst(body)
        text = body.get("text")
        if not isinstance(text, str) or len(text) > 100_000:
            raise ApiError("config text missing or too large")
        if "rcon_password" in text.lower():
            raise ApiError("Do not put rcon_password in server.cfg: srcds-arm manages it for you.")
        path = f"{inst['GAMEDIR']}/cstrike/cfg/server.cfg"
        backup = self.sys.write_config(path, text.replace("\r\n", "\n"))
        audit(f"server.cfg saved for {inst['NAME']} (backup {backup or 'none'})")
        return {"message": "Saved. Settings apply on the next map change or restart.", "backup": backup}


def make_handler(panel: Panel, token: str, port: int):
    allowed_hosts = {f"127.0.0.1:{port}", f"localhost:{port}", f"[::1]:{port}"}
    get_routes = {"/api/instances": panel.instances, "/api/overview": panel.overview,
                  "/api/diagnostics": panel.diagnostics, "/api/logs": panel.logs,
                  "/api/config": panel.config, "/api/job": panel.job, "/api/settings": panel.settings}
    post_routes = {"/api/action": panel.action, "/api/config": panel.save_config, "/api/settings": panel.save_settings}

    class Handler(BaseHTTPRequestHandler):
        server_version = "srcds-arm-admin"
        sys_version = ""

        def log_message(self, fmt, *args):  # quiet: only audit lines go to the journal
            pass

        def _headers(self, status: int, ctype: str, length: int, extra: dict | None = None):
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(length))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("X-Frame-Options", "DENY")
            self.send_header("Content-Security-Policy",
                             "default-src 'self'; style-src 'self'; script-src 'self'; frame-ancestors 'none'")
            for k, v in (extra or {}).items():
                self.send_header(k, v)
            self.end_headers()

        def _json(self, status: int, obj):
            data = json.dumps(obj).encode()
            self._headers(status, "application/json", len(data))
            self.wfile.write(data)

        def _guard(self) -> bool:
            # Blocks DNS-rebinding (wrong Host) and any request without the secret token.
            if self.headers.get("Host", "") not in allowed_hosts:
                self._json(HTTPStatus.FORBIDDEN, {"error": "wrong host"})
                return False
            sent = self.headers.get("X-Panel-Token", "")
            if not hmac.compare_digest(sent.encode(), token.encode()):
                self._json(HTTPStatus.UNAUTHORIZED, {"error": "Not signed in. Open the panel with open-admin.cmd."})
                return False
            return True

        def do_GET(self):
            url = urlparse(self.path)
            if url.path in STATIC_FILES:
                f = STATIC / STATIC_FILES[url.path]
                data = f.read_bytes()
                ctype = mimetypes.guess_type(f.name)[0] or "application/octet-stream"
                if ctype.startswith("text/") or ctype.endswith("javascript"):
                    ctype += "; charset=utf-8"
                self._headers(200, ctype, len(data))
                self.wfile.write(data)
                return
            if not url.path.startswith("/api/"):
                self._json(404, {"error": "not found"})
                return
            if not self._guard():
                return
            q = {k: v[0] for k, v in parse_qs(url.query).items()}
            try:
                if url.path == "/api/report":
                    data = panel.report(q).encode()
                    fname = f"srcds-diagnostic-{q.get('name', 'server')}-{time.strftime('%Y%m%d-%H%M')}.md"
                    self._headers(200, "text/markdown; charset=utf-8", len(data),
                                  {"Content-Disposition": f'attachment; filename="{fname}"'})
                    self.wfile.write(data)
                    return
                fn = get_routes.get(url.path)
                if not fn:
                    raise ApiError("not found", 404)
                self._json(200, fn(q))
            except ApiError as e:
                self._json(e.status, {"error": str(e)})
            except Exception as e:  # noqa: BLE001
                self._json(500, {"error": f"Internal error: {e}"})

        def do_POST(self):
            url = urlparse(self.path)
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                length = -1
            if length < 0 or length > MAX_BODY:
                self.close_connection = True
                self._json(413, {"error": "request too large"})
                return
            # Always read the body before answering, so a rejected request still gets a clean reply.
            raw = self.rfile.read(length) if length else b""
            if not self._guard():
                return
            if not self.headers.get("Content-Type", "").startswith("application/json"):
                self._json(415, {"error": "JSON only"})
                return
            try:
                body = json.loads(raw or b"{}")
                if not isinstance(body, dict):
                    raise ApiError("bad request")
                fn = post_routes.get(url.path)
                if not fn:
                    raise ApiError("not found", 404)
                self._json(200, fn(body))
            except json.JSONDecodeError:
                self._json(400, {"error": "bad JSON"})
            except ApiError as e:
                self._json(e.status, {"error": str(e)})
            except Exception as e:  # noqa: BLE001
                self._json(500, {"error": f"Internal error: {e}"})

    return Handler


def load_token(path: str) -> str:
    p = Path(path)
    if p.exists() and p.read_text().strip():
        return p.read_text().strip()
    tok = secrets.token_urlsafe(24)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(tok)
    p.chmod(0o600)
    return tok


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="srcds-arm admin panel")
    ap.add_argument("--bind", default="127.0.0.1", help="address to listen on (keep 127.0.0.1)")
    ap.add_argument("--port", type=int, default=27099)
    ap.add_argument("--token-file", default="/etc/srcds-arm/admin.token")
    ap.add_argument("--demo", action="store_true", help="example data, no real server needed")
    ap.add_argument("--windows", metavar="SERVER_DIR", help="manage the Windows server set up by windows\\setup.ps1 in SERVER_DIR")
    ap.add_argument("--open", action="store_true", help="open the panel in the browser, signed in")
    args = ap.parse_args(argv)

    if args.demo:
        from demo import DemoSystem
        system, token = DemoSystem(), "demo"
    elif args.windows:
        from winsys import WindowsSystem
        system = WindowsSystem(args.windows)
        token = load_token(str(Path(args.windows) / "admin-token.txt"))
    else:
        from system import LinuxSystem
        system, token = LinuxSystem(), load_token(args.token_file)

    panel = Panel(system, bind=args.bind)
    try:
        httpd = ThreadingHTTPServer((args.bind, args.port), make_handler(panel, token, args.port))
    except OSError:
        print(f"Port {args.port} is already in use. Is the admin panel already open in another window?", flush=True)
        if args.open:
            import webbrowser
            webbrowser.open(f"http://127.0.0.1:{args.port}/#token={token}")
        return 1
    url = f"http://127.0.0.1:{args.port}/#token={token}"
    print(f"srcds-arm admin panel {VERSION} on {args.bind}:{args.port}", flush=True)
    if args.demo or args.windows:
        print(f"Open: {url}", flush=True)
    if args.windows:
        print("Keep this window open while you use the panel. Closing it does not stop the game server.", flush=True)
    if args.open:
        import webbrowser
        webbrowser.open(url)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
