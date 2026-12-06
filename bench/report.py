#!/usr/bin/env python3
"""Turn bench.py CSV files into a markdown comparison table.

    report.py bench/results/*.csv > docs/perf/results.md
"""

from __future__ import annotations

import csv
import math
import statistics
import sys
from collections import defaultdict


def percentile(values: list[float], pct: float) -> float:
    """Nearest-rank percentile (pct in 0..100)."""
    if not values:
        return float("nan")
    s = sorted(values)
    k = max(0, min(len(s) - 1, math.ceil(pct / 100 * len(s)) - 1))
    return s[k]


def _rows(path: str):
    with open(path, newline="", encoding="utf-8") as f:
        lines = [ln for ln in f if not ln.startswith("#")]
    return list(csv.DictReader(lines))


def summarize_load(rows: list[dict]) -> list[dict]:
    groups: dict[tuple, list[dict]] = defaultdict(list)
    order: list[tuple] = []
    for r in rows:
        key = (r["label"], int(r["bots"]))
        if key not in groups:
            order.append(key)
        groups[key].append(r)
    out = []
    for key in order:
        g = groups[key]
        ok = [r for r in g if r["fps"] not in ("", None)]
        fps = [float(r["fps"]) for r in ok]
        cpu = [float(r["cpu_pct"]) for r in ok]
        rss = [float(r["rss_mb"]) for r in ok]
        out.append({
            "label": key[0], "bots": key[1], "samples": len(ok),
            "fps_mean": statistics.fmean(fps) if fps else float("nan"),
            "fps_p1": percentile(fps, 1),
            "cpu_mean": statistics.fmean(cpu) if cpu else float("nan"),
            "cpu_max": max(cpu) if cpu else float("nan"),
            "rss_max": max(rss) if rss else float("nan"),
            "errors": sum(1 for r in g if r["event"].startswith("error")),
            "restarts": sum(1 for r in g if r["event"] == "restart"),
        })
    return out


def summarize_boot(rows: list[dict]) -> list[dict]:
    groups: dict[str, list[float]] = defaultdict(list)
    for r in rows:
        groups[r["label"]].append(float(r["boot_s"]))
    return [{"label": k, "runs": len(v), "mean": statistics.fmean(v), "min": min(v), "max": max(v)}
            for k, v in groups.items()]


def render(load: list[dict], boot: list[dict]) -> str:
    out = []
    if load:
        out.append("| Setup | Bots | Server FPS (mean) | FPS 1% low | CPU % (mean) | CPU % (max) | RAM MB (max) | Errors | Restarts | Samples |")
        out.append("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
        for s in load:
            out.append(f"| {s['label']} | {s['bots']} | {s['fps_mean']:.1f} | {s['fps_p1']:.1f} | "
                       f"{s['cpu_mean']:.1f} | {s['cpu_max']:.1f} | {s['rss_max']:.0f} | "
                       f"{s['errors']} | {s['restarts']} | {s['samples']} |")
    if boot:
        if out:
            out.append("")
        out.append("| Setup | Boot to first answer, s (mean) | min | max | Runs |")
        out.append("|---|---:|---:|---:|---:|")
        for b in boot:
            out.append(f"| {b['label']} | {b['mean']:.1f} | {b['min']:.1f} | {b['max']:.1f} | {b['runs']} |")
    out.append("")
    out.append("CPU % is of one core (100 = one full core). FPS is the server frame rate from `stats`; "
               "1% low is over the 5-second samples.")
    return "\n".join(out) + "\n"


def main(paths: list[str]) -> int:
    if not paths:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    load_rows, boot_rows = [], []
    for p in paths:
        rows = _rows(p)
        if rows and "boot_s" in rows[0]:
            boot_rows += rows
        else:
            load_rows += rows
    sys.stdout.write(render(summarize_load(load_rows), summarize_boot(boot_rows)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
