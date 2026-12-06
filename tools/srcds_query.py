#!/usr/bin/env python3
"""Dependency-free Source engine query (A2S) and RCON client.

Library:
    from srcds_query import a2s_info, a2s_players, Rcon, parse_stats
    info = a2s_info("127.0.0.1", 27015)
    with Rcon("127.0.0.1", 27015, "secret") as r:
        print(r.command("status"))

CLI:
    srcds_query.py info 1.2.3.4:27015
    srcds_query.py players 1.2.3.4:27015
    srcds_query.py rcon 127.0.0.1:27015 "sm version" --password-file /etc/srcds-arm/css.rcon
    srcds_query.py stats 127.0.0.1:27015 --password-file /etc/srcds-arm/css.rcon
"""

from __future__ import annotations

import argparse
import json
import os
import select
import socket
import struct
import sys
import time

__all__ = ["a2s_info", "a2s_players", "Rcon", "RconError", "parse_stats", "QueryError"]

HEADER = b"\xff\xff\xff\xff"
A2S_INFO_REQ = HEADER + b"TSource Engine Query\x00"
A2S_PLAYER_REQ = HEADER + b"U"
CHALLENGE = 0x41  # 'A'


class QueryError(Exception):
    pass


class _Reader:
    def __init__(self, data: bytes):
        self.data = data
        self.pos = 0

    def byte(self) -> int:
        if self.pos >= len(self.data):
            raise QueryError("truncated packet")
        v = self.data[self.pos]
        self.pos += 1
        return v

    def unpack(self, fmt: str):
        size = struct.calcsize(fmt)
        if self.pos + size > len(self.data):
            raise QueryError("truncated packet")
        v = struct.unpack_from(fmt, self.data, self.pos)
        self.pos += size
        return v[0] if len(v) == 1 else v

    def string(self) -> str:
        end = self.data.find(b"\x00", self.pos)
        if end < 0:
            raise QueryError("unterminated string")
        s = self.data[self.pos:end].decode("utf-8", errors="replace")
        self.pos = end + 1
        return s

    def remaining(self) -> int:
        return len(self.data) - self.pos


def _udp_request(host: str, port: int, payload: bytes, timeout: float) -> bytes:
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.settimeout(timeout)
        s.sendto(payload, (host, port))
        try:
            data, _ = s.recvfrom(65535)
        except socket.timeout:
            raise QueryError(f"no answer from {host}:{port} within {timeout:.0f}s") from None
        except OSError as e:  # e.g. Windows reports an ICMP "port unreachable" as a reset
            raise QueryError(f"no server at {host}:{port} ({e.strerror or e})") from None
    if data[:4] == b"\xfe\xff\xff\xff":
        raise QueryError("split packets are not supported")
    if data[:4] != HEADER:
        raise QueryError("not a Source query response")
    return data[4:]


def parse_info(body: bytes) -> dict:
    """Parse an A2S_INFO response body (without the FF FF FF FF header)."""
    r = _Reader(body)
    if r.byte() != 0x49:
        raise QueryError("not an A2S_INFO response")
    info = {
        "protocol": r.byte(),
        "name": r.string(),
        "map": r.string(),
        "folder": r.string(),
        "game": r.string(),
        "app_id": r.unpack("<H"),
        "players": r.byte(),
        "max_players": r.byte(),
        "bots": r.byte(),
        "server_type": chr(r.byte()),
        "environment": chr(r.byte()),
        "password": bool(r.byte()),
        "vac": bool(r.byte()),
        "version": r.string(),
    }
    if r.remaining():
        edf = r.byte()
        if edf & 0x80:
            info["port"] = r.unpack("<H")
        if edf & 0x10:
            info["steam_id"] = r.unpack("<Q")
        if edf & 0x40:
            info["tv_port"] = r.unpack("<H")
            info["tv_name"] = r.string()
        if edf & 0x20:
            info["keywords"] = r.string()
        if edf & 0x01:
            info["game_id"] = r.unpack("<Q")
    return info


def a2s_info(host: str, port: int, timeout: float = 3.0) -> dict:
    """Query server info. Handles the A2S challenge added by Valve in 2020."""
    t0 = time.perf_counter()
    body = _udp_request(host, port, A2S_INFO_REQ, timeout)
    if body[:1] == bytes([CHALLENGE]):
        body = _udp_request(host, port, A2S_INFO_REQ + body[1:5], timeout)
    info = parse_info(body)
    info["ping_ms"] = round((time.perf_counter() - t0) * 1000, 1)
    return info


def parse_players(body: bytes) -> list[dict]:
    r = _Reader(body)
    if r.byte() != 0x44:
        raise QueryError("not an A2S_PLAYER response")
    count = r.byte()
    players = []
    for _ in range(count):
        if not r.remaining():
            break
        r.byte()  # index, always 0 in practice
        players.append({
            "name": r.string(),
            "score": r.unpack("<l"),
            "duration_s": round(r.unpack("<f"), 1),
        })
    return players


def a2s_players(host: str, port: int, timeout: float = 3.0) -> list[dict]:
    body = _udp_request(host, port, A2S_PLAYER_REQ + HEADER, timeout)
    if body[:1] == bytes([CHALLENGE]):
        body = _udp_request(host, port, A2S_PLAYER_REQ + body[1:5], timeout)
    return parse_players(body)


# ---------------------------------------------------------------------------
# RCON (Source RCON protocol over TCP)
# ---------------------------------------------------------------------------
SERVERDATA_AUTH = 3
SERVERDATA_AUTH_RESPONSE = 2
SERVERDATA_EXECCOMMAND = 2
SERVERDATA_RESPONSE_VALUE = 0


class RconError(Exception):
    pass


def encode_packet(req_id: int, ptype: int, body: str) -> bytes:
    payload = struct.pack("<ii", req_id, ptype) + body.encode("utf-8") + b"\x00\x00"
    return struct.pack("<i", len(payload)) + payload


def decode_packet(data: bytes) -> tuple[int, int, str]:
    """Decode one packet payload (without the 4-byte size prefix)."""
    if len(data) < 10:
        raise RconError("short RCON packet")
    req_id, ptype = struct.unpack_from("<ii", data)
    body = data[8:-2].decode("utf-8", errors="replace")
    return req_id, ptype, body


class Rcon:
    def __init__(self, host: str, port: int, password: str, timeout: float = 5.0):
        self.host, self.port, self.password, self.timeout = host, port, password, timeout
        self.sock: socket.socket | None = None
        self._next_id = 1

    def __enter__(self) -> "Rcon":
        self.connect()
        return self

    def __exit__(self, *exc) -> None:
        self.close()

    def _id(self) -> int:
        self._next_id += 1
        return self._next_id

    def _recv_exact(self, n: int) -> bytes:
        assert self.sock is not None
        buf = b""
        while len(buf) < n:
            try:
                chunk = self.sock.recv(n - len(buf))
            except socket.timeout:
                raise RconError("RCON timed out") from None
            if not chunk:
                raise RconError("RCON connection closed by server")
            buf += chunk
        return buf

    def _read(self) -> tuple[int, int, str]:
        (size,) = struct.unpack("<i", self._recv_exact(4))
        if size < 10 or size > 4110 * 16:
            raise RconError(f"bad RCON packet size {size}")
        return decode_packet(self._recv_exact(size))

    def connect(self) -> None:
        try:
            self.sock = socket.create_connection((self.host, self.port), timeout=self.timeout)
        except OSError as e:
            raise RconError(f"cannot connect to {self.host}:{self.port}: {e}") from None
        auth_id = self._id()
        self.sock.sendall(encode_packet(auth_id, SERVERDATA_AUTH, self.password))
        while True:
            req_id, ptype, _ = self._read()
            if ptype == SERVERDATA_AUTH_RESPONSE:
                if req_id == -1:
                    self.close()
                    raise RconError("RCON password rejected")
                return

    def command(self, cmd: str) -> str:
        if self.sock is None:
            self.connect()
        assert self.sock is not None
        cmd_id, end_id = self._id(), self._id()
        # The empty RESPONSE_VALUE after the command is echoed back after the full
        # (possibly multi-packet) answer, which tells us where the answer ends.
        self.sock.sendall(encode_packet(cmd_id, SERVERDATA_EXECCOMMAND, cmd)
                          + encode_packet(end_id, SERVERDATA_RESPONSE_VALUE, ""))
        parts = []
        while True:
            req_id, ptype, body = self._read()
            if req_id == end_id:
                break
            if req_id == cmd_id and ptype == SERVERDATA_RESPONSE_VALUE:
                parts.append(body)
        # Real servers send one extra packet after the end marker. Drain whole packets
        # (never partial bytes) so the next command starts on a packet boundary.
        while select.select([self.sock], [], [], 0.05)[0]:
            self._read()
        return "".join(parts)

    def close(self) -> None:
        if self.sock is not None:
            try:
                self.sock.close()
            finally:
                self.sock = None


def parse_stats(text: str) -> dict:
    """Parse the output of the `stats` console command into a dict of floats.

    Handles both the classic layout (CPU In Out Uptime Map_changes FPS Players Connects)
    and newer ones with extra columns (Svms, +-ms, ~tick).
    """
    lines = [ln for ln in text.splitlines() if ln.strip()]
    for i, line in enumerate(lines):
        if "FPS" in line and i + 1 < len(lines):
            header = (line.replace("In (KB/s)", "In_(KB/s)")
                          .replace("Out (KB/s)", "Out_(KB/s)")
                          .replace("Map changes", "Map_changes"))
            keys = [k.lower().replace("_(kb/s)", "_kbps").replace("+-ms", "jitter_ms")
                     .replace("~tick", "tick").replace("map_changes", "map_changes")
                    for k in header.split()]
            values = lines[i + 1].split()
            if len(values) < len(keys):
                break
            out = {}
            for k, v in zip(keys, values):
                try:
                    out[k] = float(v)
                except ValueError:
                    out[k] = v
            return out
    raise ValueError("no stats table found in output")


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
def _hostport(s: str) -> tuple[str, int]:
    host, _, port = s.rpartition(":")
    if not host:
        return s, 27015
    return host, int(port)


def _password(args) -> str:
    if args.password_file:
        with open(args.password_file, encoding="utf-8") as f:
            return f.read().strip()
    pw = os.environ.get("SRCDS_RCON_PASSWORD", "")
    if not pw:
        sys.exit("RCON password needed: --password-file FILE or SRCDS_RCON_PASSWORD")
    return pw


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Source engine A2S query and RCON client")
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("info", "players"):
        sp = sub.add_parser(name)
        sp.add_argument("server")
        sp.add_argument("--timeout", type=float, default=3.0)
    for name in ("rcon", "stats"):
        sp = sub.add_parser(name)
        sp.add_argument("server")
        if name == "rcon":
            sp.add_argument("command")
        sp.add_argument("--password-file")
        sp.add_argument("--timeout", type=float, default=5.0)
    args = p.parse_args(argv)
    host, port = _hostport(args.server)
    try:
        if args.cmd == "info":
            print(json.dumps(a2s_info(host, port, args.timeout), indent=2))
        elif args.cmd == "players":
            print(json.dumps(a2s_players(host, port, args.timeout), indent=2))
        elif args.cmd == "rcon":
            with Rcon(host, port, _password(args), args.timeout) as r:
                print(r.command(args.command), end="")
        elif args.cmd == "stats":
            with Rcon(host, port, _password(args), args.timeout) as r:
                print(json.dumps(parse_stats(r.command("stats")), indent=2))
    except (QueryError, RconError, OSError, ValueError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
