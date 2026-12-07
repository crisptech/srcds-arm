"""Writes stats.json for the server's website from the JB Stats database.

The JB Stats plugin records stats per player and per map in SQLite
(addons/sourcemod/data/sqlite/jb_stats.sq3). This tool reads that file (read-only, it never
changes it), asks the game server for its live status, and writes one stats.json in the format
the website expects: live status, five top-10 leaderboards, per-map win counts and totals.

Players who typed !hidestats are left off the leaderboards (they still count in the totals).
Bots are left out unless --include-bots is given (testing only).

    python tools/stats_export.py --db <jb_stats.sq3> --out <stats.json> --server 192.168.1.10:27016
    python tools/stats_export.py ... --once        # write once and exit

The file is replaced atomically, so a website or upload never sees half a file.

With --github-repo and --github-token-file it also puts stats.json into a GitHub repository
(served by GitHub Pages) through the GitHub API: one normal commit per update, when the stats
changed (at most every 10 minutes) and at least every 15 minutes so the page sees fresh data.
The token is read from the file and never printed. If the file is missing, it waits for it.

Standard library only.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import sqlite3
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import srcds_query  # noqa: E402

# Must match CreateTables() in plugins/jb_stats.sp (used by the tests).
SCHEMA = """
CREATE TABLE IF NOT EXISTS players (
    steamid TEXT PRIMARY KEY, name TEXT NOT NULL DEFAULT '',
    first_seen INTEGER NOT NULL DEFAULT 0, last_seen INTEGER NOT NULL DEFAULT 0,
    playtime INTEGER NOT NULL DEFAULT 0, rounds INTEGER NOT NULL DEFAULT 0,
    warden_rounds INTEGER NOT NULL DEFAULT 0, rebels_killed INTEGER NOT NULL DEFAULT 0,
    guards_killed INTEGER NOT NULL DEFAULT 0, lr_won INTEGER NOT NULL DEFAULT 0,
    hidden INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS maps (
    name TEXT PRIMARY KEY, rounds INTEGER NOT NULL DEFAULT 0,
    guard_wins INTEGER NOT NULL DEFAULT 0, prisoner_wins INTEGER NOT NULL DEFAULT 0);
"""

# (leaderboard key, column, label). Playtime is converted from seconds to hours.
BOARDS = [
    ("warden", "warden_rounds", "rounds as warden"),
    ("guard", "rebels_killed", "rebels killed"),
    ("prisoner", "guards_killed", "guards killed"),
    ("lr", "lr_won", "last requests won"),
    ("playtime", "playtime", "hours played"),
]


def utc_iso(ts: float) -> str:
    return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_stats(db_path: Path, limit: int = 10, include_bots: bool = False) -> dict:
    """Leaderboards, maps and totals from the database. A missing database means no stats yet."""
    empty = {"leaderboards": {key: [] for key, _, _ in BOARDS}, "maps": [],
             "totals": {"players_seen": 0, "rounds": 0, "hours_played": 0}}
    if not db_path.is_file():
        return empty
    con = sqlite3.connect(f"file:{db_path.as_posix()}?mode=ro", uri=True, timeout=10)
    try:
        con.row_factory = sqlite3.Row
        bots = "" if include_bots else "AND steamid NOT LIKE 'BOT\\_%' ESCAPE '\\'"
        out = empty
        for key, col, label in BOARDS:
            rows = con.execute(
                f"SELECT name, steamid, {col} AS v FROM players "
                f"WHERE hidden = 0 AND {col} > 0 {bots} "
                f"ORDER BY {col} DESC, playtime DESC, steamid LIMIT ?", (limit,)).fetchall()
            entries = []
            for r in rows:
                value = round(r["v"] / 3600.0, 1) if col == "playtime" else int(r["v"])
                if value == 0:
                    continue
                entries.append({"name": r["name"], "steamid64": r["steamid"], "value": value, "label": label})
            out["leaderboards"][key] = entries
        out["maps"] = [
            {"name": r["name"], "rounds": r["rounds"], "guard_wins": r["guard_wins"], "prisoner_wins": r["prisoner_wins"]}
            for r in con.execute("SELECT * FROM maps WHERE rounds > 0 ORDER BY rounds DESC, name")
        ]
        t = con.execute(f"SELECT COUNT(*) AS n, COALESCE(SUM(playtime), 0) AS s FROM players WHERE 1 = 1 {bots}").fetchone()
        rounds = con.execute("SELECT COALESCE(SUM(rounds), 0) FROM maps").fetchone()[0]
        out["totals"] = {"players_seen": t["n"], "rounds": int(rounds), "hours_played": int(round(t["s"] / 3600.0))}
        return out
    finally:
        con.close()


def server_status(addr: str | None, timeout: float = 3.0) -> dict:
    """Live status over A2S. Bots are not counted as players."""
    offline = {"online": False, "map": "", "players": 0, "max_players": 0}
    if not addr:
        return offline
    host, _, port = addr.rpartition(":")
    try:
        info = srcds_query.a2s_info(host, int(port), timeout=timeout)
    except (OSError, ValueError, srcds_query.QueryError):
        return offline
    return {"online": True, "map": info.get("map", ""),
            "players": max(0, int(info.get("players", 0)) - int(info.get("bots", 0))),
            "max_players": int(info.get("max_players", 0))}


def build(db_path: Path, server: str | None, now: float | None = None, limit: int = 10,
          include_bots: bool = False, status: dict | None = None) -> dict:
    stats = read_stats(db_path, limit, include_bots)
    return {
        "updated": utc_iso(time.time() if now is None else now),
        "server": status if status is not None else server_status(server),
        "leaderboards": stats["leaderboards"],
        "maps": stats["maps"],
        "totals": stats["totals"],
    }


REPO_RE = re.compile(r"^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$")
TOKEN_RE = re.compile(r"^(github_pat_|ghp_)[A-Za-z0-9_]+$")
USER_AGENT = "srcds-arm-stats-export"


class GitHubPublisher:
    """Puts stats.json into a GitHub repository (for GitHub Pages) through the Contents API.

    No git checkout and no force push: each update is one normal commit that replaces the file,
    based on the file's current sha. The token (fine-grained, Contents read/write on that one
    repository) is read from a file and never printed or logged.

    Publishes when the stats changed (everything except "updated") and at least min_interval
    seconds passed since the last publish, and in any case every max_age seconds so the page
    can tell the data is fresh.
    """

    def __init__(self, repo: str, token_file: Path, path: str = "stats.json", branch: str | None = None,
                 api: str = "https://api.github.com", min_interval: float = 600, max_age: float = 900,
                 log=print, clock=time.time):
        if not REPO_RE.match(repo):
            raise ValueError(f"not a GitHub repository name (owner/name): {repo}")
        self.repo, self.token_file, self.path, self.branch = repo, Path(token_file), path, branch
        self.api, self.min_interval, self.max_age = api.rstrip("/"), min_interval, max_age
        self.log, self.clock = log, clock
        self.sha: str | None = None
        self.last_time = 0.0
        self.last_key: str | None = None
        self.published = 0
        self._warned = ""

    def _warn(self, key: str, msg: str) -> None:
        if self._warned != key:
            self._warned = key
            self.log(msg)

    def token(self) -> str | None:
        try:
            tok = self.token_file.read_text(encoding="utf-8-sig").strip()
        except OSError:
            self._warn("nofile", f"Waiting for the GitHub token file: {self.token_file}")
            return None
        if not TOKEN_RE.match(tok):
            self._warn("bad", "The GitHub token file does not hold a GitHub token (github_pat_...). "
                              "Stats are not published until it does.")
            return None
        return tok

    @staticmethod
    def key(data: dict) -> str:
        return json.dumps({k: v for k, v in data.items() if k != "updated"}, sort_keys=True)

    def due(self, data: dict) -> bool:
        age = self.clock() - self.last_time
        if age >= self.max_age:
            return True
        return self.key(data) != self.last_key and age >= self.min_interval

    def _request(self, method: str, token: str, body: dict | None = None) -> tuple[int, dict]:
        url = f"{self.api}/repos/{self.repo}/contents/{self.path}"
        if method == "GET" and self.branch:
            url += "?ref=" + urllib.parse.quote(self.branch)
        req = urllib.request.Request(url, method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={"Authorization": f"Bearer {token}",
                                              "Accept": "application/vnd.github+json",
                                              "X-GitHub-Api-Version": "2022-11-28",
                                              "Content-Type": "application/json",
                                              "User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                return r.status, json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            try:
                return e.code, json.loads(e.read() or b"{}")
            except ValueError:
                return e.code, {}

    def _current_sha(self, token: str) -> tuple[bool, str | None]:
        status, body = self._request("GET", token)
        if status == 200:
            return True, body.get("sha")
        if status == 404:
            return True, None   # the file does not exist yet (or no access: the PUT will say)
        self._explain(status)
        return False, None

    def _explain(self, status: int) -> None:
        if status == 401:
            self.log("GitHub refused the token (HTTP 401): it is wrong or expired. Make a new one.")
        elif status == 403:
            self.log("GitHub refused (HTTP 403): the token needs Contents read/write on "
                     f"{self.repo}, or GitHub is rate limiting.")
        elif status == 404:
            self.log(f"GitHub says {self.repo} does not exist or the token cannot see it (HTTP 404).")
        else:
            self.log(f"GitHub answered HTTP {status}; trying again next time.")

    def publish(self, data: dict) -> bool:
        """Publish when due. True when a new version was committed."""
        if not self.due(data):
            return False
        token = self.token()
        if token is None:
            return False
        self._warned = ""
        content = base64.b64encode((json.dumps(data, ensure_ascii=False, indent=1) + "\n").encode()).decode()
        try:
            if self.sha is None:
                ok, self.sha = self._current_sha(token)
                if not ok:
                    return False
            for attempt in (1, 2):
                body = {"message": "Update server stats", "content": content}
                if self.sha:
                    body["sha"] = self.sha
                if self.branch:
                    body["branch"] = self.branch
                status, resp = self._request("PUT", token, body)
                if status in (200, 201):
                    self.sha = (resp.get("content") or {}).get("sha")
                    self.last_time = self.clock()
                    self.last_key = self.key(data)
                    self.published += 1
                    return True
                if status in (409, 422) and attempt == 1:
                    # Someone else changed the file (or our sha is old): fetch it again and retry once.
                    ok, self.sha = self._current_sha(token)
                    if not ok:
                        return False
                    continue
                self._explain(status)
                return False
        except (urllib.error.URLError, OSError, ValueError) as e:
            self.log(f"Could not reach GitHub ({type(e).__name__}); trying again next time.")
        return False


def write_atomic(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".part")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Write the website's stats.json from the JB Stats database.")
    p.add_argument("--db", required=True, help="jb_stats.sq3 (addons/sourcemod/data/sqlite/)")
    p.add_argument("--out", required=True, help="where to write stats.json")
    p.add_argument("--server", help="game server address for live status, e.g. 192.168.1.10:27016")
    p.add_argument("--interval", type=float, default=300, help="seconds between updates (default 300)")
    p.add_argument("--limit", type=int, default=10, help="entries per leaderboard (default 10)")
    p.add_argument("--include-bots", action="store_true", help="count bots (testing only)")
    p.add_argument("--once", action="store_true", help="write (and publish) once and exit")
    g = p.add_argument_group("publish to GitHub Pages (optional)")
    g.add_argument("--github-repo", help="owner/name of the repository that serves stats.json")
    g.add_argument("--github-token-file", help="file that holds a fine-grained token (Contents read/write, that repo only)")
    g.add_argument("--github-path", default="stats.json", help="path in the repository (default stats.json)")
    g.add_argument("--github-branch", help="branch (default: the repository's default branch)")
    g.add_argument("--publish-every", type=float, default=600, help="seconds between publishes when stats change (default 600)")
    g.add_argument("--publish-max-age", type=float, default=900, help="publish at least this often (default 900)")
    g.add_argument("--github-api", default="https://api.github.com", help=argparse.SUPPRESS)
    a = p.parse_args(argv)

    def log(msg: str) -> None:
        print(time.strftime("%Y-%m-%d %H:%M:%S"), msg, flush=True)

    db, out = Path(a.db), Path(a.out)
    publisher = None
    if a.github_repo:
        if not a.github_token_file:
            p.error("--github-repo needs --github-token-file")
        try:
            publisher = GitHubPublisher(a.github_repo, Path(a.github_token_file), a.github_path, a.github_branch,
                                        a.github_api, a.publish_every, a.publish_max_age, log=log)
        except ValueError as e:
            p.error(str(e))
    out.parent.mkdir(parents=True, exist_ok=True)
    lock = None if a.once else _acquire_lock(out.with_name(out.name + ".lock"))
    if not a.once and lock is None:
        print("Another stats exporter is already writing this file.", file=sys.stderr)
        return 1

    while True:
        wait = a.interval
        try:
            data = build(db, a.server, limit=a.limit, include_bots=a.include_bots)
            if a.server and not data["server"]["online"]:
                wait = min(a.interval, 60)   # starting up or restarting: look again soon
            write_atomic(out, data)
            log(f"wrote {out} (server {'online' if data['server']['online'] else 'offline'}, "
                f"{data['totals']['players_seen']} players, {data['totals']['rounds']} rounds"
                f"{'' if db.is_file() else ', no database yet'})")
            if publisher and publisher.publish(data):
                log(f"published to {a.github_repo}/{a.github_path}")
        except (OSError, sqlite3.Error) as e:
            log(f"could not write stats: {e}")
            if a.once:
                return 1
        if a.once:
            return 0
        time.sleep(wait)


def _acquire_lock(path: Path):
    """Lock `path` so only one exporter writes and publishes a file. None if another holds it."""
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


if __name__ == "__main__":
    sys.exit(main())
