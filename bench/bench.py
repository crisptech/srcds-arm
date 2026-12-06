#!/usr/bin/env python3
"""srcds-arm benchmark sampler. Runs on the server machine (Linux, reads /proc).

Load phases: for each bot count, fill the server with bots, wait for warm-up, then every
INTERVAL seconds record server FPS (RCON `stats`), process CPU % and RSS.

    bench.py load --label ours-tuned --bots 0,16,31 --duration 600 \
        --port 27015 --password-file /etc/srcds-arm/css.rcon --service srcds@css

    bench.py boot --label ours-tuned --restart "systemctl restart srcds@css" --port 27015

The target process can be picked with --service (systemd unit), --pid, or --process-name
(newest process with that name, e.g. for a Docker baseline: --process-name srcds_linux).
Output: CSV files in --out (default bench/results/), one per run.
"""

from __future__ import annotations

import argparse
import csv
import datetime as dt
import os
import platform
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "tools"))
from srcds_query import QueryError, Rcon, RconError, a2s_info, parse_stats  # noqa: E402

CLK_TCK = os.sysconf("SC_CLK_TCK") if hasattr(os, "sysconf") else 100


def find_pid(args) -> int:
    if args.pid:
        return args.pid
    if args.service:
        out = subprocess.run(["systemctl", "show", "-p", "MainPID", "--value", args.service],
                             capture_output=True, text=True, check=True).stdout.strip()
        pid = int(out or 0)
        if pid <= 0:
            raise SystemExit(f"service {args.service} is not running")
        return pid
    if args.process_name:
        out = subprocess.run(["pgrep", "-n", "-f", args.process_name],
                             capture_output=True, text=True).stdout.strip()
        if not out:
            raise SystemExit(f"no process matching {args.process_name}")
        return int(out.splitlines()[-1])
    raise SystemExit("pick the server process with --service, --pid or --process-name")


def proc_cpu_ticks(pid: int) -> int:
    with open(f"/proc/{pid}/stat", encoding="ascii") as f:
        fields = f.read().rsplit(")", 1)[1].split()
    # utime and stime are fields 14 and 15 overall; index 11 and 12 after the comm field.
    return int(fields[11]) + int(fields[12])


def proc_rss_mb(pid: int) -> float:
    with open(f"/proc/{pid}/status", encoding="ascii") as f:
        for line in f:
            if line.startswith("VmRSS:"):
                return int(line.split()[1]) / 1024
    return 0.0


def machine_info() -> dict:
    cpu = "unknown"
    try:
        with open("/proc/cpuinfo", encoding="ascii", errors="replace") as f:
            for line in f:
                if line.lower().startswith(("model name", "cpu part")):
                    cpu = line.split(":", 1)[1].strip()
                    break
    except OSError:
        pass
    box64 = subprocess.run(["sh", "-c", "box64 --version 2>/dev/null | head -n1"],
                           capture_output=True, text=True).stdout.strip()
    return {"host": platform.node(), "arch": platform.machine(), "cpus": os.cpu_count(),
            "cpu": cpu, "box64": box64 or "n/a", "kernel": platform.release()}


def rcon_cmd(args, cmd: str) -> str:
    with Rcon(args.host, args.port, args.password, timeout=10) as r:
        return r.command(cmd)


def run_load(args) -> Path:
    bots = [int(b) for b in args.bots.split(",")]
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    stamp = dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    path = out / f"load-{args.label}-{stamp}.csv"
    meta = machine_info()
    print(f"machine: {meta}")

    # Keep the map running for the whole test, let bots join without humans.
    rcon_cmd(args, "mp_timelimit 0; mp_maxrounds 0; mp_winlimit 0; mp_fraglimit 0; "
                   "bot_join_after_player 0; bot_quota_mode normal; bot_difficulty 2")

    with path.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["# " + " ".join(f"{k}={v}" for k, v in meta.items())])
        w.writerow(["label", "bots", "t_s", "fps", "cpu_pct", "rss_mb", "players", "event"])
        for n in bots:
            print(f"[{args.label}] bots={n}: warm-up {args.warmup}s")
            rcon_cmd(args, f"bot_kick; bot_quota {n}")
            time.sleep(args.warmup)
            pid = find_pid(args)
            prev_ticks, prev_t = proc_cpu_ticks(pid), time.monotonic()
            t_start = prev_t
            while time.monotonic() - t_start < args.duration:
                time.sleep(args.interval)
                now = time.monotonic()
                event = ""
                try:
                    cur_pid = find_pid(args)
                    if cur_pid != pid:
                        event, pid = "restart", cur_pid
                        prev_ticks = proc_cpu_ticks(pid)
                    ticks = proc_cpu_ticks(pid)
                    cpu = 100.0 * (ticks - prev_ticks) / CLK_TCK / (now - prev_t)
                    prev_ticks, prev_t = ticks, now
                    stats = parse_stats(rcon_cmd(args, "stats"))
                    w.writerow([args.label, n, round(now - t_start, 1), stats.get("fps", ""),
                                round(cpu, 1), round(proc_rss_mb(pid), 1),
                                int(stats.get("players", 0)), event])
                except (RconError, QueryError, OSError, ValueError, SystemExit) as e:
                    w.writerow([args.label, n, round(now - t_start, 1), "", "", "", "", f"error:{e}"])
                    prev_t = now
                f.flush()
        rcon_cmd(args, "bot_kick; bot_quota 0")
    print(f"wrote {path}")
    return path


def run_boot(args) -> Path:
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    path = out / f"boot-{args.label}-{dt.datetime.now().strftime('%Y%m%d-%H%M%S')}.csv"
    with path.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["label", "run", "boot_s"])
        for i in range(1, args.runs + 1):
            subprocess.run(args.restart, shell=True, check=True)
            t0 = time.monotonic()
            # Wait a moment so we do not answer from the old process still shutting down.
            time.sleep(1)
            while True:
                try:
                    a2s_info(args.host, args.port, timeout=1)
                    break
                except QueryError:
                    if time.monotonic() - t0 > args.timeout:
                        raise SystemExit(f"server did not answer within {args.timeout}s")
                    time.sleep(0.5)
            secs = round(time.monotonic() - t0, 1)
            print(f"[{args.label}] boot run {i}: {secs}s")
            w.writerow([args.label, i, secs])
            f.flush()
    print(f"wrote {path}")
    return path


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="mode", required=True)
    for mode in ("load", "boot"):
        sp = sub.add_parser(mode)
        sp.add_argument("--label", required=True)
        sp.add_argument("--host", default="127.0.0.1")
        sp.add_argument("--port", type=int, default=27015)
        sp.add_argument("--out", default=str(Path(__file__).resolve().parent / "results"))
    lp = sub.choices["load"]
    lp.add_argument("--password-file", required=True)
    lp.add_argument("--bots", default="0,16,31")
    lp.add_argument("--duration", type=int, default=600, help="seconds per bot count")
    lp.add_argument("--warmup", type=int, default=60)
    lp.add_argument("--interval", type=float, default=5.0)
    lp.add_argument("--service")
    lp.add_argument("--pid", type=int)
    lp.add_argument("--process-name")
    bp = sub.choices["boot"]
    bp.add_argument("--restart", required=True, help="shell command that (re)starts the server")
    bp.add_argument("--runs", type=int, default=3)
    bp.add_argument("--timeout", type=int, default=300)
    args = p.parse_args(argv)
    if args.mode == "load":
        with open(args.password_file, encoding="utf-8") as f:
            args.password = f.read().strip()
        run_load(args)
    else:
        run_boot(args)
    return 0


if __name__ == "__main__":
    sys.exit(main())
