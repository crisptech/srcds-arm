"""FastDL for the Windows server: fast custom map downloads over HTTP.

Without FastDL, players download custom maps from the game server itself, which sends them in
small packets capped by the player's rate setting (about 30-80 KB/s, so a 30 MB map takes
minutes). With sv_downloadurl pointing here, the game downloads them over HTTP instead, at the
full speed of the connection, and as .bz2 files that are about half the size.

    python windows\\fastdl.py serve --game server\\css\\cstrike --cache server\\fastdl --port 27080
    python windows\\fastdl.py build --game server\\css\\cstrike --cache server\\fastdl

`serve` compresses what players may need (maps in the map cycle, plus files listed for the JB
Downloads plugin) into the cache folder in the background, checks for new maps every minute,
and serves:
  - /maps/NAME.bsp.bz2 and other content .bz2 files from the cache, and
  - the uncompressed file from the game folder while its .bz2 is not ready yet.
Only map and content files (maps, materials, models, sound, particles; whitelisted extensions)
are ever served. Everything else, including directory listings, is a 404. Every download is
logged to fastdl.log in the cache folder.

Standard library only.
"""

from __future__ import annotations

import argparse
import bz2
import os
import shutil
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import unquote, urlsplit

ROOTS = ("maps", "materials", "models", "sound", "particles")
EXTS = (".bsp", ".nav", ".vmt", ".vtf", ".mdl", ".vvd", ".vtx", ".phy", ".ani", ".wav", ".mp3", ".pcf")
CHUNK = 1 << 20


def game_rel(path: str) -> str | None:
    """Clean relative path of a servable game file ("maps/x.bsp"), or None if not allowed."""
    path = path.replace("\\", "/").strip("/")
    parts = path.split("/")
    if len(parts) < 2 or parts[0].lower() not in ROOTS:
        return None
    if any(p in ("", ".", "..") or ":" in p for p in parts):
        return None
    if not path.lower().endswith(EXTS):
        return None
    return path


def wanted_files(game: Path) -> list[str]:
    """Files players may download: maps in the map cycle (with .nav) and JB Downloads lists."""
    out: list[str] = []
    cycle = game / "cfg" / "mapcycle.txt"
    if cycle.is_file():
        for line in cycle.read_text(errors="replace").splitlines():
            name = line.split("//")[0].strip()
            if name:
                out += [f"maps/{name}.bsp", f"maps/{name}.nav"]
    lists = game / "addons" / "sourcemod" / "configs" / "jb_downloads"
    if lists.is_dir():
        for f in sorted(lists.glob("*.txt")):
            for line in f.read_text(errors="replace").splitlines():
                rel = game_rel(line.split("//")[0].strip())
                if rel:
                    out.append(rel)
    seen, result = set(), []
    for rel in out:
        rel = game_rel(rel)
        if rel and rel.lower() not in seen and (game / rel).is_file():
            seen.add(rel.lower())
            result.append(rel)
    return result


def compress(src: Path, dst: Path) -> None:
    """Write src as bzip2 to dst atomically (a half-written .bz2 is never served)."""
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(dst.name + ".part")
    with open(src, "rb") as fi, bz2.open(tmp, "wb", compresslevel=9) as fo:
        shutil.copyfileobj(fi, fo, CHUNK)
    os.utime(tmp, (src.stat().st_atime, src.stat().st_mtime))
    os.replace(tmp, dst)


def build(game: Path, cache: Path, log=print) -> dict:
    """Compress every wanted file whose .bz2 is missing or older than the source."""
    stats = {"files": 0, "built": 0, "bytes_in": 0, "bytes_out": 0}
    for rel in wanted_files(game):
        src, dst = game / rel, cache / (rel + ".bz2")
        stats["files"] += 1
        if dst.is_file() and dst.stat().st_mtime >= src.stat().st_mtime:
            continue
        t = time.time()
        compress(src, dst)
        a, b = src.stat().st_size, dst.stat().st_size
        stats["built"] += 1
        stats["bytes_in"] += a
        stats["bytes_out"] += b
        log(f"compressed {rel}: {a / 1e6:.1f} MB -> {b / 1e6:.1f} MB ({b / a * 100:.0f}%) in {time.time() - t:.1f} s")
    return stats


def make_handler(game: Path, cache: Path, log=print):
    game, cache = game.resolve(), cache.resolve()

    class Handler(BaseHTTPRequestHandler):
        server_version = "srcds-arm-fastdl"
        sys_version = ""

        def _resolve(self) -> Path | None:
            path = unquote(urlsplit(self.path).path)
            if path.lower().endswith(".bz2"):
                rel, base = game_rel(path[:-4]), cache
                if rel:
                    rel += ".bz2"
            else:
                rel, base = game_rel(path), game
            if not rel:
                return None
            f = (base / rel).resolve()
            if base not in f.parents or not f.is_file():
                return None
            return f

        def _send(self, body: bool) -> None:
            f = self._resolve()
            if f is None:
                self.send_error(404)
                return
            size = f.stat().st_size
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(size))
            self.send_header("Cache-Control", "public, max-age=3600")
            self.end_headers()
            if not body:
                return
            t = time.time()
            with open(f, "rb") as fh:
                shutil.copyfileobj(fh, self.wfile, CHUNK)
            dt = max(time.time() - t, 0.001)
            log(f"sent {self.path} {size / 1e6:.1f} MB in {dt:.1f} s ({size / 1e6 / dt:.1f} MB/s) to {self.client_address[0]}")

        def do_GET(self):  # noqa: N802
            try:
                self._send(True)
            except (ConnectionError, OSError):
                pass  # player cancelled or disconnected

        def do_HEAD(self):  # noqa: N802
            self._send(False)

        def log_message(self, fmt, *args):
            if " 404" in (fmt % args):
                log(f"404 {self.path}")

    return Handler


class ExclusiveServer(ThreadingHTTPServer):
    """HTTP server that owns its port. Python's default (SO_REUSEADDR) lets a second copy listen on
    the same port on Windows, so starting the server twice gave two FastDL processes."""

    allow_reuse_address = False
    daemon_threads = True

    def server_bind(self):
        if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):  # Windows
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        super().server_bind()


def serve(game: Path, cache: Path, port: int, bind: str = "0.0.0.0", rescan: float = 60.0) -> None:
    cache.mkdir(parents=True, exist_ok=True)
    logfile = cache / "fastdl.log"
    lock = threading.Lock()

    def log(msg: str) -> None:
        line = time.strftime("%Y-%m-%d %H:%M:%S ") + msg
        print(line, flush=True)
        with lock:
            try:
                if logfile.is_file() and logfile.stat().st_size > 5_000_000:
                    os.replace(logfile, logfile.with_suffix(".log.old"))
                with open(logfile, "a", encoding="utf-8") as fh:
                    fh.write(line + "\n")
            except OSError:
                pass

    httpd = ExclusiveServer((bind, port), make_handler(game, cache, log))

    def builder():
        while True:
            try:
                s = build(game, cache, log)
                if s["built"]:
                    log(f"ready: {s['files']} files")
            except Exception as e:  # keep serving even if one file fails
                log(f"compress error: {e}")
            time.sleep(rescan)

    threading.Thread(target=builder, daemon=True).start()
    log(f"FastDL serving {game} on port {port} (compressed copies in {cache}). Keep this window open.")
    httpd.serve_forever()


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="FastDL (HTTP map downloads) for a CS:S server")
    p.add_argument("command", choices=["serve", "build"])
    p.add_argument("--game", required=True, help="the cstrike folder")
    p.add_argument("--cache", required=True, help="folder for the compressed .bz2 copies")
    p.add_argument("--port", type=int, default=27080)
    p.add_argument("--bind", default="0.0.0.0")
    a = p.parse_args(argv)
    game, cache = Path(a.game), Path(a.cache)
    if not (game / "maps").is_dir():
        print(f"No maps folder in {game}", file=sys.stderr)
        return 1
    if a.command == "build":
        s = build(game, cache)
        print(f"{s['files']} files, {s['built']} compressed")
        return 0
    try:
        serve(game, cache, a.port, a.bind)
    except OSError as e:
        print(f"Could not listen on port {a.port}: {e} (is FastDL already running?)", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
