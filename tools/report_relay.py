"""Posts !report reports from the game server to a Discord channel (webhook).

The JB Reports plugin writes one JSON line per report (and per admin action) to
addons/sourcemod/data/jb_reports/reports.jsonl. This relay follows that file and posts each new
line to Discord exactly once, in order. It remembers how far it got (a small state file next to
the reports), so restarts never post twice, and it keeps retrying when Discord is down or asks it
to slow down, so no report is lost.

The webhook link is read from a file (for example server\\discord-webhook.txt) and is never
printed or logged: anyone with it can post to your channel. Only real Discord webhook links are
accepted. If the file does not exist yet, the relay waits for it.

    python tools/report_relay.py --reports <reports.jsonl> --webhook-file <discord-webhook.txt>

Standard library only.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

WEBHOOK_RE = re.compile(r"^https://(?:(?:ptb|canary)\.)?discord(?:app)?\.com/api/webhooks/\d+/[A-Za-z0-9_-]+$")
USER_AGENT = "srcds-arm-report-relay (https://github.com/crisptech/srcds-arm, 1.0)"
MD_SPECIAL = re.compile(r"([\\*_~`|>\[\]()#])")
COLORS = {"Freekill": 0xE74C3C, "Cheating": 0x9B59B6, "Racism / harassment": 0xE67E22}
DEFAULT_COLOR = 0xF1C40F
ACTION_COLOR = 0x2ECC71


def valid_webhook(url: str) -> bool:
    return bool(WEBHOOK_RE.match(url))


def md(text) -> str:
    """Escape Discord markdown so player names cannot format or fake links."""
    return MD_SPECIAL.sub(r"\\\1", str(text))


def clip(text: str, n: int) -> str:
    return text if len(text) <= n else text[: n - 1] + "…"


def player_line(p: dict) -> str:
    name = md(p.get("name", "?"))
    sid = str(p.get("steamid", ""))
    if sid.isdigit():
        name = f"[{name}](https://steamcommunity.com/profiles/{sid})"
    state = []
    team = p.get("team", "?")
    state.append({"T": "prisoner (T)", "CT": "guard (CT)"}.get(team, team))
    if not p.get("online", True):
        state.append("left the server")
    elif p.get("alive") is not None:
        state.append("alive" if p.get("alive") else "dead")
    if p.get("rebel"):
        state.append("rebel")
    line = f"{name}\n{', '.join(state)}"
    if sid:
        line += f"\n`{sid.replace('`', '')}`"
    return line


def build_payload(event: dict) -> dict | None:
    """Discord webhook body for one line of reports.jsonl, or None for unknown lines."""
    kind = event.get("type")
    base = {"username": "Jailbreak reports", "allowed_mentions": {"parse": []}}
    ts = event.get("time")
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ts)) if isinstance(ts, (int, float)) else None

    if kind == "report":
        rid = event.get("id", "?")
        reason = str(event.get("reason", "?"))
        target, reporter = event.get("target", {}), event.get("reporter", {})
        desc = f"**{md(target.get('name', '?'))}** was reported by **{md(reporter.get('name', '?'))}**."
        if event.get("details"):
            desc += "\n> " + md(clip(str(event["details"]), 500)).replace("\n", " ")
        rt = int(event.get("round_time", 0) or 0)
        where = f"{md(event.get('map', '?'))}, round {event.get('round', '?')} ({rt // 60}:{rt % 60:02d} in)"
        if event.get("server"):
            where += f"\n{md(clip(str(event['server']), 100))}"
        evidence = [str(e).replace("`", "'") for e in event.get("evidence", [])]
        ev_text = clip("\n".join(evidence), 990) if evidence else "Nothing between them in the last 30 seconds."
        fields = [
            {"name": "Reported player", "value": clip(player_line(target), 1024), "inline": True},
            {"name": "Reported by", "value": clip(player_line(reporter), 1024), "inline": True},
            {"name": "Where", "value": clip(where, 1024), "inline": False},
            {"name": "Evidence (automatic)", "value": f"```\n{ev_text}\n```", "inline": False},
            {"name": "Admins online", "value": str(event.get("admins_online", 0)), "inline": True},
        ]
        embed = {"title": clip(f"Report #{rid}: {reason}", 256), "description": clip(desc, 4000),
                 "color": COLORS.get(reason, DEFAULT_COLOR), "fields": fields,
                 "footer": {"text": "Reply here with clips or screenshots. Handle it in game with !reports."}}
        if stamp:
            embed["timestamp"] = stamp
        return {**base, "embeds": [embed]}

    if kind == "action":
        rid = event.get("id", "?")
        embed = {"title": clip(f"Report #{rid}: {event.get('action', '?')}", 256),
                 "description": f"Handled by **{md(event.get('admin', '?'))}**.", "color": ACTION_COLOR}
        if stamp:
            embed["timestamp"] = stamp
        return {**base, "embeds": [embed]}
    return None


class Relay:
    def __init__(self, reports: Path, webhook_file: Path, state: Path | None = None,
                 validate=valid_webhook, log=print, sleep=time.sleep):
        self.reports = reports
        self.webhook_file = webhook_file
        self.state_path = state or reports.with_name(reports.name + ".relay.json")
        self.validate = validate
        self.log = log
        self.sleep = sleep
        self.offset = 0
        self.posted = 0
        self._warned = ""
        if self.state_path.is_file():
            try:
                s = json.loads(self.state_path.read_text())
                self.offset, self.posted = int(s.get("offset", 0)), int(s.get("posted", 0))
            except (ValueError, OSError):
                pass

    def save(self) -> None:
        tmp = self.state_path.with_name(self.state_path.name + ".tmp")
        tmp.write_text(json.dumps({"offset": self.offset, "posted": self.posted}))
        os.replace(tmp, self.state_path)

    def webhook(self) -> str | None:
        try:
            url = self.webhook_file.read_text(encoding="utf-8-sig").strip()
        except OSError:
            self._warn("nofile", f"Waiting for the Discord webhook file: {self.webhook_file}")
            return None
        if not self.validate(url):
            self._warn("bad", "The webhook file does not hold a Discord webhook link "
                              "(https://discord.com/api/webhooks/...). Reports wait until it does.")
            return None
        self._warned = ""
        return url

    def _warn(self, key: str, msg: str) -> None:
        if self._warned != key:
            self._warned = key
            self.log(msg)

    def post(self, url: str, payload: dict) -> tuple[bool, float]:
        """(posted, seconds to wait before trying again)."""
        req = urllib.request.Request(url, data=json.dumps(payload).encode(), method="POST",
                                     headers={"Content-Type": "application/json", "User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                return 200 <= r.status < 300, 0.0
        except urllib.error.HTTPError as e:
            if e.code == 429:
                try:
                    wait = float(json.loads(e.read() or b"{}").get("retry_after", 2))
                except ValueError:
                    wait = 2.0
                return False, max(wait, 0.5)
            if 400 <= e.code < 500:
                self.log(f"Discord refused the post (HTTP {e.code}). Check the webhook link; retrying in 60 s.")
                return False, 60.0
            return False, 10.0
        except (urllib.error.URLError, OSError) as e:
            self.log(f"Could not reach Discord ({type(e).__name__}); retrying in 10 s.")
            return False, 10.0

    def step(self) -> int:
        """Post what is new. Returns the number of lines posted (0 when idle or waiting)."""
        url = self.webhook()
        if url is None or not self.reports.is_file():
            return 0
        size = self.reports.stat().st_size
        if size < self.offset:   # file was replaced or cleared
            self.offset = 0
        if size == self.offset:
            return 0
        base = self.offset
        with open(self.reports, "rb") as f:
            f.seek(base)
            data = f.read()
        done = 0
        pos = 0
        while True:
            nl = data.find(b"\n", pos)
            if nl == -1:
                break   # a line still being written
            raw = data[pos:nl].strip()
            payload = None
            if raw:
                try:
                    payload = build_payload(json.loads(raw.decode("utf-8", "replace")))
                except ValueError:
                    self.log(f"Skipped a line that is not valid JSON at byte {base + pos}")
            if payload is not None:
                ok, wait = self.post(url, payload)
                if not ok:
                    self.sleep(wait)
                    return done   # offset stays at this line: it is posted next time
                self.posted += 1
                done += 1
                self.log(f"posted: {payload['embeds'][0]['title']}")
            pos = nl + 1
            self.offset = base + pos
            self.save()
        return done

    def run(self, interval: float = 2.0) -> None:
        self.log(f"Report relay: following {self.reports}")
        while True:
            self.step()
            self.sleep(interval)


def acquire_lock(path: Path):
    """Open and lock `path` so only one relay follows a reports file. Returns the open file
    (keep it open for as long as the lock is needed) or None if another relay holds it."""
    f = open(path, "a+b")
    try:
        if os.name == "nt":
            import msvcrt
            f.seek(0)
            msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
        else:
            import fcntl
            fcntl.flock(f.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        f.close()
        return None
    return f


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Post !report reports to a Discord webhook")
    p.add_argument("--reports", required=True, help="path to reports.jsonl")
    p.add_argument("--webhook-file", required=True, help="file that holds the Discord webhook link")
    p.add_argument("--state", help="state file (default: next to the reports)")
    p.add_argument("--once", action="store_true", help="post what is new, then exit")
    a = p.parse_args(argv)

    def log(msg: str) -> None:
        print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)

    relay = Relay(Path(a.reports), Path(a.webhook_file), Path(a.state) if a.state else None, log=log)
    relay.state_path.parent.mkdir(parents=True, exist_ok=True)
    lock = acquire_lock(relay.state_path.with_name(relay.state_path.name + ".lock"))
    if lock is None:
        print("Another report relay is already running for these reports.", file=sys.stderr)
        return 1
    if a.once:
        n = relay.step()
        log(f"{n} posted")
        return 0
    relay.run()
    return 0


if __name__ == "__main__":
    sys.exit(main())
