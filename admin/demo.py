"""Demo mode: example data that behaves like a small jailbreak server, so the panel can be tried
(and screenshotted, and tested) on any computer without a real server. Nothing here touches the OS."""

from __future__ import annotations

import random
import sys
import threading
import time

from system import Jobs

STATUS_TMPL = """hostname: {host}
version : 9540945/24 9540945 secure
udp/ip  : 10.0.0.12:27015  (public ip: 203.0.113.10)
map     : {map} at: 0 x, 0 y, 0 z
players : {n} humans, {b} bots ({slots} max)

# userid name                uniqueid            connected ping loss state  adr
{rows}"""


class DemoSystem:
    demo = True
    platform = "linux"
    srcds_home = "/srv/srcds"

    def __init__(self):
        self.jobs = Jobs()
        self.settings: dict = {}
        self.lock = threading.Lock()
        self.started = time.time() - 3 * 3600 - 17 * 60
        self.active = True
        self.map = "ba_jail_electric_vip"
        self.bots = 0
        self.cfg = ('hostname "Crisp Jailbreak | ARM test server"\nsv_region 1\nsv_lan 0\nmp_timelimit 30\n'
                    "\n// added by srcds-arm jailbreak example\nexec jailbreak.cfg\n")
        self.log = [
            "Server is hibernating", "Executing dedicated server config file server.cfg",
            "VAC secure mode is activated.", "Connection to Steam servers successful.",
            '"alice<3><[U:1:1234567]><>" connected, address "198.51.100.23:27005"',
            "L 12/05/2026 - 19:02:11: [sm_hosties] Last request started: Knife Fight",
        ]
        self.players = [
            {"userid": 3, "name": "alice", "steamid": "[U:1:1234567]", "time": "41:02", "ping": 38, "ip": "198.51.100.23"},
            {"userid": 5, "name": "Warden Mike", "steamid": "[U:1:7654321]", "time": "1:12:44", "ping": 52, "ip": "198.51.100.77"},
            {"userid": 8, "name": "prisoner_jay", "steamid": "[U:1:2223334]", "time": "07:19", "ping": 71, "ip": "203.0.113.200"},
            {"userid": 9, "name": "Sam", "steamid": "[U:1:9998887]", "time": "22:51", "ping": 44, "ip": "192.0.2.44"},
        ]

    # ---- instances / service -------------------------------------------
    def instances(self):
        return [self.instance("jb")]

    def instance(self, name):
        if name != "jb":
            raise ValueError(f"no server called '{name}'")
        return {"NAME": "jb", "GAMEDIR": "/srv/srcds/jb", "ARCH": "x64", "PORT": "27015", "SLOTS": "32",
                "MAP": "ba_jail_electric_vip", "BOX64_PROFILE": "tuned", "FASTDL": "1", "FASTDL_PORT": "27080"}

    def service(self, name):
        since = time.strftime("%a %Y-%m-%d %H:%M:%S", time.localtime(self.started))
        return {"active": "active" if self.active else "inactive", "sub": "running" if self.active else "dead",
                "since": since if self.active else "", "restarts": 0, "pid": 4242 if self.active else 0,
                "last_exit": "0", "enabled": "enabled"}

    def service_action(self, name, action):
        with self.lock:
            if action == "stop":
                self.active = False
            else:
                self.active, self.started = True, time.time()
            self.log.append(f"srcds-arm: {action} requested from the admin panel")
        return f"{action} done"

    def process(self, pid):
        if not pid:
            return {}
        return {"cpu_pct": round(38 + 1.1 * len(self.players) + 0.9 * self.bots + random.uniform(-3, 3), 1), "rss_mb": 742}

    # ---- machine ---------------------------------------------------------
    def machine(self):
        return {"arch": "aarch64", "kernel": "6.8.0-1018-oracle", "cores": 2, "cpu": "Ampere Altra (Neoverse N1)",
                "os": "Ubuntu 24.04.1 LTS", "uptime_s": 9 * 86400 + 4 * 3600, "load": [0.62, 0.58, 0.51],
                "mem_total_mb": 11960, "mem_avail_mb": 10480, "swap_total_mb": 0, "swap_free_mb": 0,
                "disk_total_gb": 47.4, "disk_free_gb": 38.9, "cpu_busy_pct": 24.0, "net_rx_kbps": 41.2, "net_tx_kbps": 188.6}

    def box64(self):
        return {"installed": True, "version": "Box64 arm64 v0.4.4 with Dynarec", "rcfile": "/etc/srcds-arm/srcds.box64rc",
                "rc_exists": True, "dynacache_mb": 63.5}

    # ---- game ------------------------------------------------------------
    def _check_up(self):
        if not self.active:
            from srcds_query import QueryError
            raise QueryError("no answer from 127.0.0.1:27015 within 2s")

    def query(self, port):
        self._check_up()
        return {"name": "Crisp Jailbreak | ARM test server", "map": self.map, "folder": "cstrike",
                "game": "Counter-Strike: Source", "players": len(self.players) + self.bots, "max_players": 32,
                "bots": self.bots, "vac": True, "password": False, "version": "9540945", "ping_ms": 0.6}

    def query_players(self, port):
        self._check_up()
        return [{"name": p["name"], "score": 0, "duration_s": 60.0} for p in self.players]

    def rcon(self, name, port, command):
        if not self.active:
            from srcds_query import RconError
            raise RconError("cannot connect to 127.0.0.1:27015: connection refused")
        cmd = command.strip()
        with self.lock:
            if cmd == "status":
                rows = [f'#{p["userid"]:>6} "{p["name"]}"{" " * max(1, 18 - len(p["name"]))}{p["steamid"]:<19} '
                        f'{p["time"]:>8} {p["ping"]:>4}    0 active {p["ip"]}:27005' for p in self.players]
                rows += [f'#{20 + i:>6} "BOT {n}"{" " * 10}BOT                                     active'
                         for i, n in enumerate(["Gus", "Ivan", "Pat", "Rex", "Zed"][: self.bots])]
                return STATUS_TMPL.format(host="Crisp Jailbreak | ARM test server", map=self.map, n=len(self.players),
                                          b=self.bots, slots=32, rows="\n".join(rows))
            if cmd == "stats":
                fps = 66.6 - 0.15 * self.bots + random.uniform(-0.3, 0.2)
                return ("CPU    In (KB/s)  Out (KB/s)  Uptime  Map changes  FPS      Players  Connects\n"
                        f"41.20  12.40      61.80       197     6            {fps:.2f}    {len(self.players) + self.bots}        23\n")
            if cmd == "meta version":
                return "Metamod:Source version 1.12.0-dev+1231\nLoaded As: Valve Server Plugin\n"
            if cmd == "sm version":
                return " SourceMod Version Information:\n    SourceMod Version: 1.12.0.7264\n    SourcePawn Engine: Version 1.12\n"
            if cmd in ("sm plugins list", "sm plugins refresh"):
                return ('[SM] Listing 12 plugins:\n  01 "Admin File Reader" (1.12.0.7264) by AlliedModders LLC\n'
                        '  02 "Basic Commands" (1.12.0.7264) by AlliedModders LLC\n'
                        '  03 "SM_Hosties v2" (2.2.0) by databomb & dataviruset & comando\n'
                        '  04 "Admin Menu" (1.12.0.7264) by AlliedModders LLC\n'
                        '  05 "Anti-Flood" (1.12.0.7264) by AlliedModders LLC\n'
                        '  06 "Basic Ban Commands" (1.12.0.7264) by AlliedModders LLC\n'
                        '  07 "Basic Chat" (1.12.0.7264) by AlliedModders LLC\n'
                        '  08 "Basic Votes" (1.12.0.7264) by AlliedModders LLC\n'
                        '  09 "Client Preferences" (1.12.0.7264) by AlliedModders LLC\n'
                        '  10 "Fun Commands" (1.12.0.7264) by AlliedModders LLC\n'
                        '  11 "Nextmap" (1.12.0.7264) by AlliedModders LLC\n'
                        '  12 "Reserved Slots" (1.12.0.7264) by AlliedModders LLC\n')
            if cmd.startswith("changelevel "):
                self.map = cmd.split()[1]
                self.log.append(f"Started map \"{self.map}\"")
                return ""
            if cmd.startswith("say "):
                self.log.append(f"Console: {cmd[4:].strip(chr(34))}")
                return ""
            if cmd.startswith("kickid "):
                uid = int(cmd.split()[1])
                self.players = [p for p in self.players if p["userid"] != uid]
                self.log.append(f"Dropped player #{uid} from server (kicked by admin)")
                return ""
            if cmd.startswith("banid "):
                uid = int(cmd.split()[2])
                self.players = [p for p in self.players if p["userid"] != uid]
                self.log.append(f"Banned and kicked player #{uid}")
                return ""
            if cmd == "writeid":
                return "Writing banned_user.cfg.\n"
            if "bot_quota " in cmd:
                self.bots = min(5, int(cmd.split("bot_quota ")[1].split(";")[0]))
                return ""
            return f"Unknown command \"{cmd.split()[0]}\"\n"

    # ---- files and checks -------------------------------------------------
    def file_info(self, path):
        mode = "0o640" if path.endswith(".rcon") else "0o755"
        return {"exists": True, "mode": mode, "size": 1, "mtime": time.time(), "target": path, "target_exists": True}

    def dir_size_mb(self, path):
        return 2412.0

    def maps(self, gamedir):
        return ["ba_jail_blackops", "ba_jail_electric_vip", "ba_jail_sand_v3", "de_dust2", "jb_summer_jail_v2"]

    def read_text(self, path, limit=200_000):
        return self.cfg

    def write_config(self, path, text):
        self.cfg = text
        return path + time.strftime(".%Y%m%d-%H%M%S.bak")

    def firewall_open(self, proto, port):
        return True

    def listening(self, proto, port):
        return self.active

    def logs(self, name, lines=200):
        stamp = time.strftime("%Y-%m-%dT%H:%M:%S")
        return "\n".join(f"{stamp} jb srcds-start[4242]: {ln}" for ln in self.log[-int(lines):])

    def log_problems(self, name):
        return {"crash_lines": [], "crash_count": 0,
                "error_lines": ["Error: Material \"maps/ba_jail_electric_vip/glass_01\" uses unknown shader"],
                "error_count": 1}

    def get_settings(self, name):
        return dict(self.settings)

    def set_settings(self, name, values):
        self.settings.update(values)

    def query_public(self, address):
        if not self.active:
            from srcds_query import QueryError
            raise QueryError(f"no answer from {address}")
        return self.query(27015)

    def unit_active(self, unit):
        return "active"

    def ssh_password_login(self):
        return False

    def auto_updates(self):
        return True

    def time_synced(self):
        return True

    def reboot_required(self):
        return False

    def fastdl_files(self, name):
        return 214

    def start_job(self, kind, name):
        titles = {"update": "Update game files", "fastdl": "Compress maps for FastDL", "sourcemod": "Install or upgrade SourceMod"}
        if kind not in titles:
            raise ValueError("unknown job")
        code = ("import time\nfor i in range(1, 6):\n"
                "    print(f'demo step {i} of 5', flush=True)\n    time.sleep(0.6)\nprint('done')")
        return self.jobs.start(titles[kind] + " (demo)", [sys.executable, "-c", code])
