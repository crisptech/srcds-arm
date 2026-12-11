"""Everything the admin panel needs to know about or do to the machine, behind one class.

`LinuxSystem` talks to the real server (systemd, /proc, iptables, RCON). Tests and the demo
mode swap in a fake with the same methods, so the panel and diagnostics never touch the OS
directly. Every command is run as an argument list (no shell), so input cannot inject commands.
"""

from __future__ import annotations

import glob
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools"))
from srcds_query import Rcon, a2s_info, a2s_players  # noqa: E402

ETC_DIR = Path(os.environ.get("ETC_DIR", "/etc/srcds-arm"))
OPT_DIR = Path(os.environ.get("OPT_DIR", "/opt/srcds-arm"))
SRCDS_HOME = Path(os.environ.get("SRCDS_HOME", "/srv/srcds"))
FASTDL_ROOT = Path("/srv/srcds-fastdl")

NAME_RE = re.compile(r"^[a-z0-9_-]{1,32}$")
MAP_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")


def read_env(path: Path) -> dict:
    env = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        env[k.strip()] = v.strip().strip('"')
    return env


def parse_status(text: str) -> dict:
    """Parse the `status` console command: server header fields and the player table."""
    out: dict = {"players": []}
    for line in text.splitlines():
        m = re.match(r"^(hostname|version|udp/ip|map|players)\s*:\s*(.*)$", line)
        if m:
            key = "player_count" if m.group(1) == "players" else m.group(1).replace("/", "_")
            out[key] = m.group(2).strip()
            continue
        m = re.match(r'^#\s*(\d+)\s+(?:\d+\s+)?"(.*)"\s+(\S+)\s*(.*)$', line)
        if not m:
            continue
        userid, name, uniqueid, rest = int(m.group(1)), m.group(2), m.group(3), m.group(4).split()
        p = {"userid": userid, "name": name, "steamid": uniqueid, "bot": uniqueid == "BOT",
             "connected": "", "ping": None, "loss": None, "state": "", "address": ""}
        if p["bot"]:
            p["state"] = rest[-1] if rest else ""
        elif len(rest) >= 4:
            p["connected"], p["ping"], p["loss"], p["state"] = rest[0], int(rest[1]), int(rest[2]), rest[3]
            p["address"] = rest[4] if len(rest) > 4 else ""
        out["players"].append(p)
    return out


def clean_text(s: str, limit: int = 200) -> str:
    """Make free text safe to put inside one console command: no quotes, separators or newlines."""
    s = re.sub(r'[";\r\n\x00]', "", s)
    return s.strip()[:limit]


def _run(args: list[str], timeout: float = 15) -> tuple[int, str]:
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout + p.stderr).strip()
    except FileNotFoundError:
        return 127, f"{args[0]}: not installed"
    except subprocess.TimeoutExpired:
        return 124, f"{args[0]}: timed out"


class Jobs:
    """Long-running actions (game update, FastDL sync) run in the background with live output."""

    def __init__(self):
        self._jobs: dict[str, dict] = {}
        self._lock = threading.Lock()

    def start(self, title: str, args: list[str]) -> str:
        def run(emit):
            p = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
            assert p.stdout is not None
            for line in p.stdout:
                emit(line)
            return p.wait()
        return self.start_fn(title, run)

    def start_fn(self, title: str, fn) -> str:
        """Run fn(emit) in the background; emit(text) appends to the job output, fn returns the exit code."""
        jid = uuid.uuid4().hex[:12]
        job = {"id": jid, "title": title, "running": True, "exit": None, "output": "", "started": time.time()}
        with self._lock:
            self._jobs[jid] = job

        def emit(text: str):
            with self._lock:
                job["output"] = (job["output"] + text)[-50000:]

        def work():
            try:
                job["exit"] = fn(emit)
            except Exception as e:  # noqa: BLE001
                emit(f"\n{e}\n")
                job["exit"] = -1
            job["running"] = False

        threading.Thread(target=work, daemon=True).start()
        return jid

    def get(self, jid: str) -> dict | None:
        with self._lock:
            j = self._jobs.get(jid)
            return dict(j) if j else None


class LinuxSystem:
    demo = False
    platform = "linux"
    srcds_home = str(SRCDS_HOME)

    def get_settings(self, name: str) -> dict:
        try:
            import json
            return json.loads((ETC_DIR / f"{name}.admin.json").read_text())
        except (OSError, ValueError):
            return {}

    def set_settings(self, name: str, values: dict) -> None:
        import json
        s = self.get_settings(name)
        s.update(values)
        (ETC_DIR / f"{name}.admin.json").write_text(json.dumps(s, indent=2))

    def query_public(self, address: str) -> dict:
        host, _, port = address.rpartition(":")
        return a2s_info(host, int(port), timeout=4)

    def __init__(self):
        self.jobs = Jobs()

    # ---- instances -------------------------------------------------------
    def instances(self) -> list[dict]:
        out = []
        for f in sorted(ETC_DIR.glob("*.env")):
            env = read_env(f)
            if NAME_RE.match(env.get("NAME", "")):
                out.append(env)
        return out

    def instance(self, name: str) -> dict:
        if not NAME_RE.match(name or ""):
            raise ValueError("bad instance name")
        f = ETC_DIR / f"{name}.env"
        if not f.exists():
            raise ValueError(f"no server called '{name}'")
        return read_env(f)

    # ---- service ---------------------------------------------------------
    def service(self, name: str) -> dict:
        props = "ActiveState,SubState,ActiveEnterTimestamp,NRestarts,MainPID,ExecMainStatus,UnitFileState"
        code, out = _run(["systemctl", "show", f"srcds@{name}", "-p", props])
        d = dict(line.split("=", 1) for line in out.splitlines() if "=" in line)
        return {"active": d.get("ActiveState", "unknown"), "sub": d.get("SubState", ""),
                "since": d.get("ActiveEnterTimestamp", ""), "restarts": int(d.get("NRestarts", "0") or 0),
                "pid": int(d.get("MainPID", "0") or 0), "last_exit": d.get("ExecMainStatus", ""),
                "enabled": d.get("UnitFileState", "")}

    def service_action(self, name: str, action: str) -> str:
        if action not in ("start", "stop", "restart"):
            raise ValueError("bad action")
        code, out = _run(["systemctl", action, f"srcds@{name}"], timeout=60)
        if code != 0:
            raise RuntimeError(out or f"systemctl {action} failed")
        return f"{action} done"

    def process(self, pid: int) -> dict:
        if pid <= 0:
            return {}
        try:
            def ticks():
                with open(f"/proc/{pid}/stat", encoding="ascii") as f:
                    fields = f.read().rsplit(")", 1)[1].split()
                return int(fields[11]) + int(fields[12])
            t0, c0 = time.monotonic(), ticks()
            time.sleep(0.5)
            t1, c1 = time.monotonic(), ticks()
            rss = 0.0
            with open(f"/proc/{pid}/status", encoding="ascii") as f:
                for line in f:
                    if line.startswith("VmRSS:"):
                        rss = int(line.split()[1]) / 1024
            hz = os.sysconf("SC_CLK_TCK")
            return {"cpu_pct": round(100 * (c1 - c0) / hz / (t1 - t0), 1), "rss_mb": round(rss)}
        except (OSError, ValueError, IndexError):
            return {}

    # ---- machine ---------------------------------------------------------
    def machine(self) -> dict:
        info: dict = {"arch": os.uname().machine, "kernel": os.uname().release, "cores": os.cpu_count()}
        try:   # Oracle Cloud marks its machines; used for Oracle-only advice
            tag = Path("/sys/class/dmi/id/chassis_asset_tag").read_text().strip()
        except OSError:
            tag = ""
        info["cloud"] = "oracle" if tag == "OracleCloud.com" or "oracle" in info["kernel"] else ""
        try:
            with open("/proc/cpuinfo", encoding="ascii", errors="replace") as f:
                txt = f.read()
            m = re.search(r"^model name\s*:\s*(.+)$", txt, re.M)
            part = re.search(r"^CPU part\s*:\s*(\S+)", txt, re.M)
            names = {"0xd0c": "Ampere Altra (Neoverse N1)", "0xd40": "Neoverse V1", "0xd4f": "Neoverse V2",
                     "0xac3": "AmpereOne", "0xd0b": "Cortex-A76", "0xd08": "Cortex-A72"}
            info["cpu"] = m.group(1) if m else names.get(part.group(1), part.group(1)) if part else "unknown"
        except OSError:
            info["cpu"] = "unknown"
        info["os"] = "Linux"
        try:
            for line in Path("/etc/os-release").read_text().splitlines():
                if line.startswith("PRETTY_NAME="):
                    info["os"] = line.split("=", 1)[1].strip('"')
        except OSError:
            pass
        with open("/proc/uptime") as f:
            info["uptime_s"] = int(float(f.read().split()[0]))
        info["load"] = list(os.getloadavg())
        mem = {}
        with open("/proc/meminfo") as f:
            for line in f:
                k, v = line.split(":", 1)
                mem[k] = int(v.split()[0]) // 1024
        info["mem_total_mb"], info["mem_avail_mb"] = mem.get("MemTotal", 0), mem.get("MemAvailable", 0)
        info["swap_total_mb"], info["swap_free_mb"] = mem.get("SwapTotal", 0), mem.get("SwapFree", 0)
        path = SRCDS_HOME if SRCDS_HOME.exists() else Path("/")
        du = shutil.disk_usage(path)
        info["disk_total_gb"], info["disk_free_gb"] = round(du.total / 1e9, 1), round(du.free / 1e9, 1)
        info["cpu_busy_pct"], info["net_rx_kbps"], info["net_tx_kbps"] = self._sample_cpu_net()
        return info

    def _sample_cpu_net(self) -> tuple[float, float, float]:
        def snap():
            with open("/proc/stat") as f:
                v = [int(x) for x in f.readline().split()[1:]]
            idle, total = v[3] + v[4], sum(v)
            rx = tx = 0
            with open("/proc/net/dev") as f:
                for line in f.readlines()[2:]:
                    iface, data = line.split(":", 1)
                    if iface.strip() == "lo":
                        continue
                    cols = data.split()
                    rx, tx = rx + int(cols[0]), tx + int(cols[8])
            return idle, total, rx, tx, time.monotonic()
        a = snap(); time.sleep(1); b = snap()
        busy = 100 * (1 - (b[0] - a[0]) / max(1, b[1] - a[1]))
        dt = b[4] - a[4]
        return round(busy, 1), round((b[2] - a[2]) / 1024 / dt, 1), round((b[3] - a[3]) / 1024 / dt, 1)

    # ---- box64 -----------------------------------------------------------
    def box64(self) -> dict:
        code, out = _run(["box64", "--version"])
        cache = SRCDS_HOME / ".cache" / "box64"
        size = sum(f.stat().st_size for f in cache.rglob("*") if f.is_file()) if cache.exists() else 0
        return {"installed": code == 0, "version": out.splitlines()[0] if code == 0 and out else "",
                "rcfile": str(ETC_DIR / "srcds.box64rc"), "rc_exists": (ETC_DIR / "srcds.box64rc").exists(),
                "dynacache_mb": round(size / 1048576, 1)}

    # ---- game queries ----------------------------------------------------
    @staticmethod
    def local_address() -> str:
        """This machine's own address on its main network (srcds ignores server-browser queries
        that come from 127.0.0.1). Connecting a UDP socket sends nothing; it only picks the route."""
        import socket
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                s.connect(("1.1.1.1", 53))
                return s.getsockname()[0]
        except OSError:
            return "127.0.0.1"

    def query(self, port: int) -> dict:
        return a2s_info(self.local_address(), port, timeout=2)

    def query_players(self, port: int) -> list[dict]:
        return a2s_players(self.local_address(), port, timeout=2)

    def rcon_password(self, name: str) -> str:
        return (ETC_DIR / f"{name}.rcon").read_text().strip()

    def rcon(self, name: str, port: int, command: str) -> str:
        with Rcon("127.0.0.1", port, self.rcon_password(name), timeout=5) as r:
            return r.command(command)

    # ---- files -----------------------------------------------------------
    def file_info(self, path: str) -> dict:
        p = Path(path)
        if not p.exists():
            return {"exists": False}
        st = p.stat()
        target = os.path.realpath(p)
        return {"exists": True, "mode": oct(st.st_mode & 0o777), "size": st.st_size, "mtime": st.st_mtime,
                "target": target, "target_exists": os.path.exists(target)}

    def dir_size_mb(self, path: str) -> float:
        code, out = _run(["du", "-sm", path], timeout=30)
        try:
            return float(out.split()[0]) if code == 0 else 0.0
        except (ValueError, IndexError):
            return 0.0

    def maps(self, gamedir: str) -> list[str]:
        return sorted(Path(p).stem for p in glob.glob(os.path.join(gamedir, "cstrike", "maps", "*.bsp")))

    def read_text(self, path: str, limit: int = 200_000) -> str:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read(limit)

    def write_config(self, path: str, text: str) -> str:
        p = Path(path)
        backup = p.with_name(p.name + time.strftime(".%Y%m%d-%H%M%S.bak"))
        if p.exists():
            shutil.copy2(p, backup)
        tmp = p.with_name(p.name + ".tmp")
        tmp.write_text(text, encoding="utf-8")
        if p.exists():
            st = p.stat()
            os.chown(tmp, st.st_uid, st.st_gid)
        os.replace(tmp, p)
        return str(backup) if backup.exists() else ""

    # ---- network ---------------------------------------------------------
    def firewall_open(self, proto: str, port: int) -> bool | None:
        code, out = _run(["ufw", "status"])
        if code == 0 and "Status: active" in out:
            return bool(re.search(rf"^{port}/{proto}\s+ALLOW", out, re.M))
        code, out = _run(["iptables", "-S", "INPUT"])
        if code != 0:
            return None
        if re.search(r"^-P INPUT ACCEPT", out, re.M) and not re.search(r"-j (REJECT|DROP)", out):
            return True
        return bool(re.search(rf"-p {proto} .*--dport {port}\b.*-j ACCEPT", out))

    def listening(self, proto: str, port: int) -> bool:
        flag = "-uln" if proto == "udp" else "-tln"
        code, out = _run(["ss", flag])
        return code == 0 and bool(re.search(rf"[:.]{port}\s", out))

    # ---- logs ------------------------------------------------------------
    def logs(self, name: str, lines: int = 200) -> str:
        lines = max(10, min(int(lines), 2000))
        return _run(["journalctl", "-u", f"srcds@{name}", "-n", str(lines), "--no-pager", "-o", "short-iso"])[1]

    def log_problems(self, name: str) -> dict:
        _, out = _run(["journalctl", "-u", f"srcds@{name}", "--since", "-24h", "--no-pager", "-o", "cat"], timeout=30)
        crash = [ln for ln in out.splitlines() if re.search(r"segmentation fault|sigsegv|core dumped|signal 11|crash", ln, re.I)]
        errors = [ln for ln in out.splitlines() if re.search(r"\berror\b|failed|could not|can't", ln, re.I)]
        return {"crash_lines": crash[-5:], "crash_count": len(crash), "error_lines": errors[-8:], "error_count": len(errors)}

    # ---- misc system checks ---------------------------------------------
    def unit_active(self, unit: str) -> str:
        return _run(["systemctl", "is-active", unit])[1] or "unknown"

    def ssh_password_login(self) -> bool | None:
        code, out = _run(["sshd", "-T"])
        if code != 0:
            return None
        m = re.search(r"^passwordauthentication (\w+)", out, re.M)
        return (m.group(1) == "yes") if m else None

    def auto_updates(self) -> bool | None:
        p = Path("/etc/apt/apt.conf.d/20auto-upgrades")
        if not p.exists():
            return False
        return bool(re.search(r'Unattended-Upgrade\s+"1"', p.read_text()))

    def time_synced(self) -> bool | None:
        code, out = _run(["timedatectl", "show", "-p", "NTPSynchronized", "--value"])
        return (out.strip() == "yes") if code == 0 else None

    def reboot_required(self) -> bool:
        return Path("/var/run/reboot-required").exists()

    def fastdl_files(self, name: str) -> int:
        root = FASTDL_ROOT / name
        return sum(1 for _ in root.rglob("*.bz2")) if root.exists() else 0

    # ---- long jobs -------------------------------------------------------
    def start_job(self, kind: str, name: str) -> str:
        scripts = {"update": ("Update game files", "update.sh"),
                   "fastdl": ("Compress maps for FastDL", "fastdl-sync.sh"),
                   "sourcemod": ("Install or upgrade SourceMod", "sourcemod.sh")}
        if kind not in scripts:
            raise ValueError("unknown job")
        title, script = scripts[kind]
        return self.jobs.start(title, [str(OPT_DIR / "scripts" / script), name])
