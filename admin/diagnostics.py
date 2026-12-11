"""Full server health check, explained in plain language.

Every check returns:
  status   ok | warn | fail | info
  title    short name
  result   what we found, one line
  explain  what this is and why it matters, for someone who is not a server admin
  fix      what to do about it (only when it is not ok)
  detail   raw data, for the report or for someone helping you
"""

from __future__ import annotations

import re
import sys
import time
from datetime import datetime
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools"))
from srcds_query import parse_stats  # noqa: E402

GROUPS = ["Your game server", "Reachability", "The machine", "Add-ons", "Security and upkeep"]


def check(group, cid, title, status, result, explain, fix="", detail=""):
    return {"group": group, "id": cid, "title": title, "status": status, "result": result,
            "explain": explain, "fix": fix if status in ("warn", "fail") else "", "detail": detail}


def _dur(seconds: float) -> str:
    seconds = int(seconds)
    d, rem = divmod(seconds, 86400)
    h, rem = divmod(rem, 3600)
    m = rem // 60
    if d:
        return f"{d} day{'s' if d != 1 else ''}, {h} h"
    if h:
        return f"{h} h {m} min"
    return f"{m} min"


def _safe(fn, default=None):
    try:
        return fn(), None
    except Exception as e:  # noqa: BLE001 - every failure becomes a readable check result
        return default, str(e) or e.__class__.__name__


class Diagnostics:
    def __init__(self, system, name: str, outside: str | None = None, panel_bind: str = "127.0.0.1"):
        self.sys, self.name, self.outside, self.panel_bind = system, name, outside, panel_bind

    # ------------------------------------------------------------------
    def run(self) -> list[dict]:
        t0 = time.monotonic()
        self.win = getattr(self.sys, "platform", "linux") == "windows"
        inst = self.sys.instance(self.name)
        self.port = int(inst.get("PORT", 27015))
        self.inst = inst
        svc, _ = _safe(lambda: self.sys.service(self.name), {})
        info, info_err = _safe(lambda: self.sys.query(self.port))
        stats_txt, rcon_err = _safe(lambda: self.sys.rcon(self.name, self.port, "stats"))
        machine, mach_err = _safe(self.sys.machine, {})
        proc, _ = _safe(lambda: self.sys.process(svc.get("pid", 0)), {})
        out: list[dict] = []
        out += self._server(svc, info, info_err, stats_txt, rcon_err, proc)
        out += self._reach(machine)
        out += self._machine(machine, mach_err)
        out += self._addons(rcon_err is None)
        out += self._security()
        self.elapsed = round(time.monotonic() - t0, 1)
        return out

    # ------------------------------------------------------------------
    def _server(self, svc, info, info_err, stats_txt, rcon_err, proc):
        G, n, port = GROUPS[0], self.name, self.port
        out = []
        active = svc.get("active", "unknown")
        if self.win:
            out.append(self._win_service(svc))
        elif active == "active":
            since = svc.get("since", "")
            out.append(check(G, "service", "Server program", "ok", f"Running (started {since})" if since else "Running",
                             f"The game server runs in the background as a service called srcds@{n}. It starts "
                             "by itself when the machine boots and restarts by itself if it crashes.",
                             detail=str(svc)))
        elif active in ("activating", "reloading"):
            out.append(check(G, "service", "Server program", "warn", "Starting up",
                             "The server program is starting. This takes 10 to 60 seconds.",
                             "Wait a minute and run the check again.", str(svc)))
        else:
            out.append(check(G, "service", "Server program", "fail", f"Not running ({active})",
                             f"The game server program (srcds@{n}) is not running, so nobody can join.",
                             "Press Start on the Overview page. If it stops again right away, open the "
                             "Console log page: the last lines usually say why.", str(svc)))

        restarts = svc.get("restarts", 0)
        st = "ok" if restarts == 0 else "warn" if restarts <= 3 else "fail"
        if not self.win:
            out.append(check(G, "restarts", "Crash restarts", st,
                         "No crashes since it was started" if restarts == 0 else f"Crashed and restarted {restarts} time(s)",
                         "Counts how often the server crashed and was restarted automatically since it was "
                         "last started by hand or by a reboot. A crash kicks everyone off for about 10 seconds.",
                         "Look at the Console log around the time of the crash. A plugin you added recently is "
                         "the most common cause; try removing it."))
            dog, _ = _safe(lambda: self.sys.unit_active(f"srcds-watchdog@{n}"), "unknown")
            out.append(check(G, "watchdog", "Watchdog", "ok" if dog == "active" else "warn",
                             "Running" if dog == "active" else f"Not running ({dog})",
                             "The watchdog restarts the server when it freezes, installs Valve game updates after "
                             "warning players, and restarts it once a day when nobody is on. Its log is in "
                             f"/var/log/srcds-arm/watchdog-{n}.log.",
                             f"Run: sudo systemctl enable --now srcds-watchdog@{n} (re-running install.sh also "
                             "sets it up)."))

        if info:
            bots = f", {info['bots']} bots" if info.get("bots") else ""
            out.append(check(G, "answer", "Answers players", "ok",
                             f"\"{info['name']}\" on {info['map']}, {info['players']}/{info['max_players']} players{bots}",
                             "The server answers the same question the CS:S server browser asks. If this works, "
                             "the server is up and loaded a map.", detail=str(info)))
        else:
            out.append(check(G, "answer", "Answers players", "fail" if active == "active" else "info",
                             "No answer to a server-browser query",
                             "The server browser asks every server for its name, map and player count. Ours did "
                             "not answer, so players cannot see or join it.",
                             "If the server just started, wait a minute (it is loading the map). Otherwise "
                             "restart it and check the Console log.", info_err or ""))

        if rcon_err is None:
            out.append(check(G, "rcon", "Admin connection (RCON)", "ok", "Connected and logged in",
                             "RCON is the remote admin console this panel uses to change maps, kick players and "
                             "read server stats. It is protected by a password only this machine knows."))
        else:
            out.append(check(G, "rcon", "Admin connection (RCON)", "fail" if active == "active" else "info",
                             "Could not log in" if "rejected" in rcon_err else "Could not connect",
                             "RCON is the remote admin console this panel uses. Without it the panel can still "
                             "start and stop the server, but cannot change maps or manage players.",
                             "If the password was rejected, re-run install.sh (it rewrites the password config). "
                             "If it cannot connect, the server is probably not fully started yet.", rcon_err))

        fps = None
        if stats_txt:
            parsed, _ = _safe(lambda: parse_stats(stats_txt), {})
            fps = parsed.get("fps") if isinstance(parsed.get("fps"), float) else None
        if fps is not None:
            st = "ok" if fps >= 60 else "warn" if fps >= 45 else "fail"
            out.append(check(G, "fps", "Server speed (FPS)", st, f"{fps:.1f} updates per second",
                             "How many times per second the server updates the game world. CS:S servers run at "
                             "about 66. Below 60 the server cannot keep up, and players feel it as lag or "
                             "\"rubber-banding\" even with a good connection.",
                             ("The PC is too busy. Close heavy programs, lower the max players or remove heavy plugins."
                              if self.win else
                              "The machine is too busy. Lower the max players, remove heavy plugins, or give the "
                              "VM more CPU cores (Oracle free tier allows up to 4)."), stats_txt.strip()))

        if proc:
            cpu = proc.get("cpu_pct", 0)
            st = "ok" if cpu < 70 else "warn" if cpu < 90 else "fail"
            out.append(check(G, "proc", "Server CPU and memory use", st, f"CPU {cpu:.0f}% of one core, memory {proc.get('rss_mb', 0)} MB",
                             "The game logic runs on one CPU core, so 100% here means the server is maxed out even if "
                             "the machine has more cores."
                             + ("" if self.win else " On ARM the CPU use is higher than on a normal PC because "
                                "box64 translates the game's x86 code as it runs."),
                             "Same as for low FPS: fewer players or plugins, or a faster/bigger VM.", str(proc)))

        probs, err = _safe(lambda: self.sys.log_problems(n), {})
        if probs:
            c = probs.get("crash_count", 0)
            when = "in the recent server log" if self.win else "in the last 24 hours"
            out.append(check(G, "crashlog", f"Crashes {when}", "ok" if c == 0 else "fail",
                             "None found in the log" if c == 0 else f"{c} crash message(s) in the log",
                             "Scans the server log for crash messages from the last day.",
                             "Open the Console log page and look just above the crash lines. Note what happened "
                             "(map change, a plugin, a player joining) and include the diagnostic report if you ask "
                             "for help.", "\n".join(probs.get("crash_lines", []))))
            e = probs.get("error_count", 0)
            out.append(check(G, "errlog", f"Error messages {when}", "ok" if e == 0 else "info",
                             "None" if e == 0 else f"{e} line(s) mention an error",
                             "Game servers print many harmless error lines (missing sounds, models from maps). This "
                             "is only useful when something does not work: the lines below may say why.",
                             detail="\n".join(probs.get("error_lines", []))))

        gamedir = self.inst.get("GAMEDIR", "")
        if self.win:
            binname = "srcds_win64.exe" if self.inst.get("ARCH") == "x64" else "srcds.exe"
        else:
            binname = "srcds_linux64" if self.inst.get("ARCH", "x64") == "x64" else "srcds_linux"
        b, _ = _safe(lambda: self.sys.file_info(f"{gamedir}/{binname}"), {})
        size, _ = _safe(lambda: self.sys.dir_size_mb(gamedir), 0)
        if b.get("exists"):
            out.append(check(G, "files", "Game files", "ok", f"Installed, {size / 1024:.1f} GB in {gamedir}",
                             "The CS:S server files downloaded from Steam.", detail=str(b)))
        else:
            out.append(check(G, "files", "Game files", "fail", f"{binname} is missing in {gamedir}",
                             "The CS:S server files are missing or incomplete, so the server cannot start.",
                             "Press \"Update game files\" on the Overview page. It downloads anything missing.", str(b)))
        if self.win:
            return out
        sdk = "sdk64" if binname.endswith("64") else "sdk32"
        sc, _ = _safe(lambda: self.sys.file_info(f"{self.sys.srcds_home}/.steam/{sdk}/steamclient.so"), {})
        if sc:
            ok = sc.get("exists") and sc.get("target_exists")
            out.append(check(G, "steamclient", "Steam connection library", "ok" if ok else "fail",
                             "Present" if ok else "Missing or broken link",
                             "A small Steam library the server needs to talk to Steam (for VAC and the server list).",
                             "Re-run install.sh with the same options; it puts the library back.", str(sc)))
        return out

    # ------------------------------------------------------------------
    def _win_service(self, svc):
        G, active = GROUPS[0], svc.get("active", "unknown")
        explain = ("The game server runs in a console window opened by start-server.cmd or by the Start "
                   "button here. If the game crashes, that window starts it again by itself.")
        if active == "active" and svc.get("autorestart"):
            return check(G, "service", "Server program", "ok", f"Running with auto-restart (started {svc.get('since')})",
                         explain, detail=str(svc))
        if active == "active":
            return check(G, "service", "Server program", "warn", "Running, but without auto-restart",
                         explain + " Right now srcds was started some other way, so a crash would leave it offline.",
                         "Press Stop, then Start, on the Overview page.", str(svc))
        if active == "activating":
            return check(G, "service", "Server program", "warn", "Starting up (or restarting after a crash)", explain,
                         "Wait a few seconds and run the check again.", str(svc))
        return check(G, "service", "Server program", "fail", "Not running",
                     "The game server is not running, so nobody can join.",
                     "Press Start on the Overview page. If it stops again right away, open the Console page: "
                     "the last lines usually say why.", str(svc))

    def _outside(self, G, port):
        """Reachability from the internet: the opener's test result, or a query to the public address."""
        public = (self.sys.get_settings(self.name) or {}).get("public_address", "") if hasattr(self.sys, "get_settings") else ""
        if not self.outside and public:
            res, err = _safe(lambda: self.sys.query_public(public))
            self.outside = "ok" if res else "fail"
            self.outside_detail = err or str(res)
        if self.outside == "ok":
            how = (f"The panel asked {public} for the server info, the same way a player's game does, and got "
                   "an answer through the internet." if public and self.win else
                   "The Windows opener asked the server for its info from your PC, the same way a player's game "
                   "does. This proves both firewalls are open.")
            return check(G, "outside", "Reachable from the internet", "ok",
                         f"Players can reach {public}" if public else "Your PC reached the server over the internet",
                         how, detail=getattr(self, "outside_detail", ""))
        if self.outside == "fail":
            if self.win:
                return check(G, "outside", "Reachable from the internet", "fail", f"No answer from {public}",
                             f"The panel tried to reach your public playit address ({public}) the way a player would, "
                             "and got no answer.",
                             f"Check that the playit program is running and that its UDP tunnel points to local "
                             f"address {self.inst.get('LAN_IP') or 'your LAN IP'}, port {port}. Also check the "
                             "address in Settings matches the one playit shows.", getattr(self, "outside_detail", ""))
            return check(G, "outside", "Reachable from the internet", "fail", "Your PC could not reach the server",
                         "The Windows opener tried to reach the game port from your PC, the way a player would, "
                         "and got no answer.",
                         f"If the checks above are green, Oracle's Security List is missing a rule: add UDP {port} "
                         f"and TCP {port} from 0.0.0.0/0 (docs/oracle-setup.md, step 4).")
        if self.win:
            return check(G, "outside", "Reachable from the internet", "info", "Not tested yet",
                         "To test this, paste your playit address (like something.ply.gg:12345) into the "
                         "Settings page. The health check then tries it the way a player would.")
        return check(G, "outside", "Reachable from the internet", "info", "Not tested",
                     "This can only be tested from outside the server. Open the panel with the Windows "
                     "opener (open-admin.cmd) and it tests this from your PC automatically.")

    def _win_reach(self):
        G, port, out = GROUPS[1], self.port, []
        conflicts, _ = _safe(lambda: self.sys.port_conflicts(), [])
        for c in conflicts or []:
            out.append(check(G, f"conflict_{c['proto']}_{c['port']}", f"Port {c['port']}/{c['proto'].upper()} is taken",
                             "fail", f"Used by {c['who']} ({c['name']})",
                             "The server needs this port for itself. While another program holds it, the server "
                             "cannot start (it starts and stops again right away).",
                             c["message"].split(").", 1)[-1].strip() or "Close that program and press Start again.",
                             f"pid {c['pid']}: {c.get('path', '')}"))
        for proto, what in (("udp", "game traffic"), ("tcp", "admin connection")):
            lis, _ = _safe(lambda p=proto: self.sys.listening(p, port), None)
            out.append(check(G, f"port_{proto}", f"Port {port}/{proto.upper()} ({what})",
                             "ok" if lis else "fail", "Server is listening" if lis else "Nothing is listening on this port",
                             f"The game server listens on port {port}. playit forwards players to this port.",
                             "The server is not running. Press Start on the Overview page."))
        cfg_ip, now_ip = self.inst.get("LAN_IP", ""), _safe(self.sys.current_lan_ip, "")[0]
        same = bool(cfg_ip) and cfg_ip == now_ip
        out.append(check(G, "lanip", "PC network address unchanged", "ok" if same else "warn",
                         f"{now_ip}" if same else f"Set up for {cfg_ip or '?'}, but the PC now uses {now_ip or '?'}",
                         "Your router gives this PC a local address (like 192.168.1.10). The playit tunnel points to "
                         "it, so if the router hands out a different one, players cannot get in.",
                         f"In the playit website, change the tunnel's local address to {now_ip}, then run "
                         "windows\\setup.ps1 -SkipGameUpdate. To stop it changing, give the PC a fixed "
                         "address in your router (often called DHCP reservation)."))
        pl, _ = _safe(self.sys.playit_running, None)
        if pl is not None:
            out.append(check(G, "playit", "playit.gg program", "ok" if pl else "fail",
                             "Running" if pl else "Not running",
                             "playit gives your server a public address without port forwarding. It only works while "
                             "the playit program is running on this PC.",
                             "Start the playit program (it may be in the Start menu or the system tray)."))
        out.append(self._outside(G, port))
        return out

    def _reach(self, machine):
        G, port = GROUPS[1], self.port
        if self.win:
            return self._win_reach()
        out = []
        for proto, what in (("udp", "game traffic"), ("tcp", "RCON and server queries")):
            lis, _ = _safe(lambda p=proto: self.sys.listening(p, port), None)
            fw, _ = _safe(lambda p=proto: self.sys.firewall_open(p, port), None)
            if lis is False:
                st, res = "fail", "Nothing is listening on this port"
            elif fw is False:
                st, res = "fail", "Listening, but the machine's own firewall blocks it"
            elif fw is None:
                st, res = "info", "Listening; could not read the firewall rules"
            else:
                st, res = "ok", "Listening and allowed by the machine's firewall"
            out.append(check(G, f"port_{proto}", f"Port {port}/{proto.upper()} ({what})", st, res,
                             f"Players connect to port {port}. It has to be open in the firewall inside this "
                             "machine (checked here) and, on some clouds, in the provider's firewall too, such as "
                             "Oracle's Security List (checked by the outside test below).",
                             "If nothing is listening, the server is not running. If the firewall blocks it, run: "
                             f"sudo /opt/srcds-arm/scripts/firewall.sh {proto}:{port}"))

        out.append(self._outside(G, port))

        if machine and machine.get("cloud") == "oracle":
            cpu, mem_used = machine.get("cpu_busy_pct", 0), 100 - 100 * machine.get("mem_avail_mb", 0) / max(1, machine.get("mem_total_mb", 1))
            low = cpu < 20 and mem_used < 20
            out.append(check(G, "idle", "Oracle idle-reclaim risk (right now)", "warn" if low else "ok",
                             f"CPU {cpu:.0f}% busy, memory {mem_used:.0f}% used",
                             "Oracle can take back a free VM that looks idle for 7 days: CPU, network and memory "
                             "all under 20%. This is a snapshot of right now, not the 7-day average.",
                             "Not urgent: busy evenings usually lift the average. To be safe, make the VM smaller "
                             "(e.g. 6 GB memory instead of 12 GB so memory use is a bigger share) or upgrade the "
                             "account to Pay As You Go, which Oracle does not idle-reclaim."))

        if self.inst.get("FASTDL") == "1":
            fport = int(self.inst.get("FASTDL_PORT", 27080))
            nginx, _ = _safe(lambda: self.sys.unit_active("nginx"), "unknown")
            files, _ = _safe(lambda: self.sys.fastdl_files(self.name), 0)
            ok = nginx == "active"
            out.append(check(G, "fastdl", "Fast map downloads (FastDL)", "ok" if ok else "fail",
                             f"Web server {nginx}, {files} compressed file(s) on port {fport}",
                             "When players join with a map they do not have, they download it. FastDL serves the "
                             "files over the web, which is much faster than through the game connection.",
                             "Run: sudo systemctl restart nginx. After adding maps, press \"Compress maps for FastDL\"."))
        return out

    # ------------------------------------------------------------------
    def _machine(self, m, err):
        G = GROUPS[2]
        if not m:
            return [check(G, "machine", "Machine info", "info", "Could not read", "", detail=err or "")]
        if self.win:
            return self._win_machine(m)
        out = []
        cores = m.get("cores", 1) or 1
        arm = m.get("arch", "") in ("aarch64", "arm64")
        out.append(check(G, "hw", "Hardware", "info",
                         f"{m.get('cpu', 'unknown')}, {cores} cores, {m.get('arch', '')}, {m.get('os', '')}",
                         "This is an ARM computer. CS:S was made for normal (x86) PCs, so a translator called box64 "
                         "converts the game's code on the fly. That is what makes the free Oracle VM usable." if arm
                         else "This is a normal x86 computer, the kind CS:S was made for, so the game server runs "
                         "as it is, with no translator in between."))
        b, _ = _safe(self.sys.box64, {}) if arm else ({}, None)
        prof = self.inst.get("BOX64_PROFILE", "tuned")
        if not arm:
            pass
        elif b.get("installed"):
            out.append(check(G, "box64", "box64 translator", "ok",
                             f"{b.get('version')}; settings: {prof}; translation cache {b.get('dynacache_mb', 0)} MB",
                             "box64 runs the x86 game on ARM. \"tuned\" means srcds-arm's settings for game servers "
                             "are used. The translation cache stores already-converted code so restarts are faster.",
                             detail=str(b)))
        else:
            out.append(check(G, "box64", "box64 translator", "fail", "Not installed",
                             "Without box64 the game server cannot run on this ARM machine.",
                             "Re-run install.sh; it builds and installs box64.", str(b)))
        l1, l5, l15 = m.get("load", [0, 0, 0])
        ratio = l5 / cores
        st = "ok" if ratio < 0.7 else "warn" if ratio < 1.0 else "fail"
        out.append(check(G, "load", "How busy the CPU is (load)", st,
                         f"{l1:.2f} / {l5:.2f} / {l15:.2f} (1 / 5 / 15 min) on {cores} cores",
                         f"Load is how much work is waiting for the CPU. 1.0 means one core fully busy. With {cores} "
                         f"cores, staying under {cores * 0.7:.1f} leaves comfortable headroom.",
                         "Something is using a lot of CPU. If it is the game server, see \"Server speed\". If "
                         "not, a game update or another program may be running; it should pass."))
        total, avail = m.get("mem_total_mb", 1), m.get("mem_avail_mb", 0)
        pct = 100 * avail / max(1, total)
        st = "ok" if pct > 20 else "warn" if pct > 10 else "fail"
        out.append(check(G, "memory", "Memory (RAM)", st, f"{avail / 1024:.1f} GB free of {total / 1024:.1f} GB",
                         "Working memory. If it runs out, Linux kills the biggest program, which is usually the "
                         "game server.", "Restart the server to free memory, or give the VM more memory."))
        free = m.get("disk_free_gb", 0)
        st = "ok" if free > 5 else "warn" if free > 2 else "fail"
        out.append(check(G, "disk", "Disk space", st, f"{free:.1f} GB free of {m.get('disk_total_gb', 0):.1f} GB",
                         "Storage for the game, maps, logs and updates. Game updates need a few GB of room.",
                         "Delete old maps or demo recordings, or grow the disk: "
                         + ("in the Oracle console (free tier allows up to 200 GB total)." if m.get("cloud") == "oracle"
                            else "pick a bigger plan in your VPS provider's control panel.")))
        out.append(check(G, "uptime", "Machine uptime", "info", _dur(m.get("uptime_s", 0)),
                         "How long since the machine last rebooted."))
        rr, _ = _safe(self.sys.reboot_required, False)
        if rr:
            out.append(check(G, "reboot", "Reboot needed", "warn", "System updates are waiting for a reboot",
                             "Ubuntu installed security updates that only take effect after a restart.",
                             "Pick a quiet time and run: sudo reboot. The game server starts again by itself."))
        ts, _ = _safe(self.sys.time_synced, None)
        if ts is not None:
            out.append(check(G, "time", "Clock in sync", "ok" if ts else "warn", "Yes" if ts else "No",
                             "A correct clock keeps logs readable and Steam happy.",
                             "Run: sudo timedatectl set-ntp true"))
        return out

    def _win_machine(self, m):
        G, out = GROUPS[2], []
        cores = m.get("cores", 1) or 1
        out.append(check(G, "hw", "Hardware", "info", f"{m.get('cpu', 'unknown')}, {cores} threads, {m.get('os', '')}",
                         "The PC the server runs on. CS:S servers are light: one CPU core is plenty for a full "
                         "server, so you can usually play on the same PC."))
        busy = m.get("cpu_busy_pct", 0)
        st = "ok" if busy < 70 else "warn" if busy < 90 else "fail"
        out.append(check(G, "cpu", "How busy the CPU is", st, f"{busy:.0f}% of the whole PC",
                         "How much of the PC's processing power is in use right now, by everything (games, browser, "
                         "the server). If it is nearly full, the server slows down.",
                         "Close heavy programs while people are playing, or lower the max players."))
        total, avail = m.get("mem_total_mb", 1), m.get("mem_avail_mb", 0)
        pct = 100 * avail / max(1, total)
        st = "ok" if pct > 15 else "warn" if pct > 7 else "fail"
        out.append(check(G, "memory", "Memory (RAM)", st, f"{avail / 1024:.1f} GB free of {total / 1024:.1f} GB",
                         "Working memory. The server needs about 200 to 500 MB. If the PC runs out, everything slows "
                         "down and the server can crash.", "Close programs you are not using."))
        free = m.get("disk_free_gb", 0)
        st = "ok" if free > 5 else "warn" if free > 2 else "fail"
        out.append(check(G, "disk", "Disk space", st, f"{free:.1f} GB free of {m.get('disk_total_gb', 0):.1f} GB",
                         "Storage on the drive with the server. Game updates need a few GB of room.",
                         "Free up space: empty the Recycle Bin, or uninstall things you do not use."))
        out.append(check(G, "uptime", "PC uptime", "info", _dur(m.get("uptime_s", 0)),
                         "How long since the PC was last restarted or turned on."))
        sl, _ = _safe(self.sys.sleep_minutes, {})
        if sl:
            ac = sl.get("ac", 0)
            out.append(check(G, "sleep", "PC goes to sleep", "ok" if ac == 0 else "warn",
                             "Never (when plugged in)" if ac == 0 else f"After {ac} minutes without mouse or keyboard use",
                             "A sleeping PC takes the server offline for everyone, even if people are playing.",
                             "Settings > System > Power > Screen and sleep: set \"When plugged in, put my device to "
                             "sleep after\" to Never. Turning off only the screen is fine.", str(sl)))
        wd_fn = getattr(self.sys, "watchdog_info", None)
        wd, _ = _safe(wd_fn, {}) if wd_fn else ({}, None)
        if wd:
            if wd.get("stopped_on_purpose"):
                st, found = "info", "Leaving the server stopped (it was stopped on purpose)"
            elif wd.get("running"):
                st, found = "ok", "Running" + (f", daily restart at {wd['daily_restart']} when nobody is on"
                                               if wd.get("daily_restart", "off") != "off" else "")
            else:
                st, found = "warn", "Not running"
            out.append(check(G, "watchdog", "Watchdog", st, found,
                             "A small window (CS:S watchdog) that keeps the server running while nobody looks after "
                             "it: it starts it again if it freezes or its window is closed, restarts helper windows, "
                             "installs Valve updates and restarts it once a day when it is empty. Its log is "
                             "server\\watchdog.log.",
                             "Start the server with server\\start-server.cmd; it starts the watchdog too.",
                             wd.get("last", "")))
            out.append(check(G, "autostart", "Starts with Windows", "ok" if wd.get("autostart") else "warn",
                             "Yes, when you sign in" if wd.get("autostart") else "No",
                             "After a Windows update restart or a power cut, the server only comes back by itself "
                             "if it starts with Windows.",
                             "Run windows\\setup.ps1 -SkipGameUpdate -Autostart on (no admin rights needed)."))
        return out

    def _win_security(self):
        G, out = GROUPS[4], []
        pw, _ = _safe(lambda: self.sys.rcon_password(self.name), "")
        out.append(check(G, "rconpw", "RCON password", "ok" if pw and len(pw) >= 12 else "warn",
                         "Set (long random password)" if pw and len(pw) >= 12 else "Missing or short",
                         "The RCON password gives full control of the game server. It is kept in "
                         "server\\rcon-password.txt: never share that file or post its contents.",
                         "Delete server\\rcon-password.txt and run windows\\setup.ps1 -SkipGameUpdate "
                         "to make a new one."))
        private = self.panel_bind in ("127.0.0.1", "::1", "localhost")
        out.append(check(G, "panel", "This admin panel is private", "ok" if private else "warn",
                         "Only reachable from this PC" if private else f"Listening on {self.panel_bind}",
                         "The panel only listens inside this PC and needs a secret sign-in link, so other people on "
                         "your network or the internet cannot open it.",
                         "Restart the panel without --bind so it listens on 127.0.0.1 only."))
        return out

    # ------------------------------------------------------------------
    def _addons(self, rcon_ok: bool):
        G, out = GROUPS[3], []
        gamedir = self.inst.get("GAMEDIR", "")
        sm_dir, _ = _safe(lambda: self.sys.file_info(f"{gamedir}/cstrike/addons/sourcemod"), {})
        installed = bool(sm_dir.get("exists"))
        if not rcon_ok:
            return [check(G, "addons", "Metamod and SourceMod", "info",
                          "Installed, cannot check while RCON is down" if installed else "Not installed",
                          "SourceMod is the plugin system most CS:S servers use (admin tools, jailbreak, stats).")]
        if not installed:
            return [check(G, "addons", "Metamod and SourceMod", "info", "Not installed (optional)",
                          "SourceMod is the plugin system most CS:S servers use (admin tools, jailbreak, stats). "
                          "Install it with the \"Install or upgrade SourceMod\" button.")]
        meta, _ = _safe(lambda: self.sys.rcon(self.name, self.port, "meta version"), "")
        sm, _ = _safe(lambda: self.sys.rcon(self.name, self.port, "sm version"), "")
        mm = re.search(r"Metamod:Source version ([\w.\-]+)", meta or "")
        smm = re.search(r"SourceMod Version:\s*([\w.\-]+)", sm or "")
        both = bool(mm and smm)
        out.append(check(G, "sourcemod", "Metamod and SourceMod", "ok" if both else "fail",
                         f"Metamod {mm.group(1) if mm else 'not loaded'}, SourceMod {smm.group(1) if smm else 'not loaded'}",
                         "Metamod loads SourceMod, and SourceMod loads the plugins.",
                         "They are installed but not loading. The usual cause is a build for the wrong "
                         "architecture: re-run the SourceMod install, or install the server with --arch x86.",
                         f"{meta}\n{sm}".strip()))
        if not smm:
            return out
        pl, _ = _safe(lambda: self.sys.rcon(self.name, self.port, "sm plugins list"), "")
        lines = [ln for ln in (pl or "").splitlines() if re.match(r'^\s*\d+', ln) or "<" in ln]
        bad = [ln.strip() for ln in lines if re.search(r"<(Error|Failed)>|\(Error\)|Failed", ln)]
        count = len([ln for ln in lines if re.match(r'^\s*\d+', ln)])
        out.append(check(G, "plugins", "Plugins", "ok" if not bad else "fail",
                         f"{count} loaded" + (f", {len(bad)} with errors" if bad else ""),
                         "Plugins add features like admin menus or jailbreak rules. A plugin with an error does "
                         "nothing until it is fixed.",
                         "Run \"sm plugins info <number>\" in the Console page to see the error. Often the plugin "
                         "needs a newer version or another plugin it depends on.", "\n".join(bad) or pl or ""))
        return out

    # ------------------------------------------------------------------
    def _security(self):
        if self.win:
            return self._win_security()
        G, out = GROUPS[4], []
        rf, _ = _safe(lambda: self.sys.file_info(f"/etc/srcds-arm/{self.name}.rcon"), {})
        if rf.get("exists"):
            ok = rf.get("mode") in ("0o640", "0o600")
            out.append(check(G, "rconfile", "RCON password file", "ok" if ok else "warn",
                             f"Protected ({rf.get('mode')})" if ok else f"Readable by others ({rf.get('mode')})",
                             "The RCON password gives full control of the game server, so only the server and admins "
                             "may read it.", f"Run: sudo chmod 640 /etc/srcds-arm/{self.name}.rcon"))
        pw, _ = _safe(self.sys.ssh_password_login, None)
        if pw is not None:
            out.append(check(G, "sshpw", "SSH password logins", "warn" if pw else "ok",
                             "Allowed" if pw else "Off (key only)",
                             "SSH is how you log in to the machine. With passwords allowed, bots on the internet "
                             "can try to guess one all day. Key-only login stops that.",
                             "Set PasswordAuthentication no in /etc/ssh/sshd_config, then: sudo systemctl restart ssh"))
        au, _ = _safe(self.sys.auto_updates, None)
        if au is not None:
            out.append(check(G, "autoupd", "Automatic security updates", "ok" if au else "warn",
                             "On" if au else "Off",
                             "Ubuntu can install security fixes by itself every day.",
                             "Run: sudo dpkg-reconfigure -plow unattended-upgrades"))
        private = self.panel_bind in ("127.0.0.1", "::1", "localhost")
        out.append(check(G, "panel", "This admin panel is private", "ok" if private else "warn",
                         "Only reachable through your SSH tunnel" if private else f"Listening on {self.panel_bind}",
                         "The panel only listens inside the machine. You reach it through an encrypted SSH tunnel "
                         "from your PC, so nobody else on the internet can even see it.",
                         "Restart the panel without --bind so it listens on 127.0.0.1 only."))
        return out


# ----------------------------------------------------------------------
IPV4 = re.compile(r"\b(\d{1,3})\.(\d{1,3})\.\d{1,3}\.\d{1,3}\b")


def mask(text: str) -> str:
    """Hide most of every IPv4 address and anything that looks like a password."""
    text = IPV4.sub(lambda m: f"{m.group(1)}.{m.group(2)}.x.x", text)
    text = re.sub(r'(rcon_password\s*"?)[^"\s]+', r"\1***", text, flags=re.I)
    return text


def report(checks: list[dict], name: str, elapsed: float | None = None) -> str:
    icon = {"ok": "OK  ", "warn": "WARN", "fail": "FAIL", "info": "INFO"}
    counts = {s: sum(1 for c in checks if c["status"] == s) for s in icon}
    lines = [f"# srcds-arm diagnostic report: {name}",
             f"Generated {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}"
             + (f" in {elapsed}s" if elapsed is not None else ""),
             f"Summary: {counts['ok']} ok, {counts['warn']} warnings, {counts['fail']} problems, {counts['info']} info",
             "IP addresses are partly hidden and no passwords are included, so this is safe to share.", ""]
    for g in GROUPS:
        group = [c for c in checks if c["group"] == g]
        if not group:
            continue
        lines.append(f"## {g}")
        for c in group:
            lines.append(f"- [{icon[c['status']]}] {c['title']}: {c['result']}")
            if c["fix"]:
                lines.append(f"  - Fix: {c['fix']}")
            if c["detail"]:
                lines.append("  ```")
                lines += [f"  {ln}" for ln in c["detail"].splitlines()[:40]]
                lines.append("  ```")
        lines.append("")
    return mask("\n".join(lines))
