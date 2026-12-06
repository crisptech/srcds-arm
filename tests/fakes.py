"""Fake Source servers (A2S over UDP, RCON over TCP) for tests. Bind to 127.0.0.1 only."""

from __future__ import annotations

import socket
import struct
import threading

HEADER = b"\xff\xff\xff\xff"

STATS_CLASSIC = (
    "CPU    In (KB/s)  Out (KB/s)  Uptime  Map changes  FPS      Players  Connects\n"
    "12.50  3.10       9.80        42      1            66.67    17       25\n"
)


def build_info(name="Test JB", map_="ba_jail_electric_vip", players=3, max_players=32, bots=1,
               port=27015, keywords="jailbreak") -> bytes:
    b = bytearray(b"\x49\x11")
    for s in (name, map_, "cstrike", "Counter-Strike: Source"):
        b += s.encode() + b"\x00"
    b += struct.pack("<H", 240)
    b += bytes([players, max_players, bots, ord("d"), ord("l"), 0, 1])
    b += b"9540945\x00"
    b += bytes([0x80 | 0x20 | 0x01])
    b += struct.pack("<H", port)
    b += keywords.encode() + b"\x00"
    b += struct.pack("<Q", 240)
    return bytes(b)


def build_players(players: list[tuple[str, int, float]]) -> bytes:
    b = bytearray(b"\x44") + bytes([len(players)])
    for name, score, dur in players:
        b += b"\x00" + name.encode() + b"\x00" + struct.pack("<lf", score, dur)
    return bytes(b)


class FakeA2S(threading.Thread):
    """Answers A2S_INFO/A2S_PLAYER, requiring a challenge like real servers since 2020."""

    CHALLENGE = b"\x0a\x0b\x0c\x0d"

    def __init__(self, players=None):
        super().__init__(daemon=True)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(("127.0.0.1", 0))
        self.port = self.sock.getsockname()[1]
        self.players = players or [("alice", 5, 120.5), ("bob", 2, 33.0)]
        self.requests = 0

    def run(self):
        while True:
            try:
                data, addr = self.sock.recvfrom(2048)
            except OSError:
                return
            self.requests += 1
            if data.startswith(HEADER + b"TSource Engine Query\x00"):
                if data.endswith(self.CHALLENGE):
                    self.sock.sendto(HEADER + build_info(), addr)
                else:
                    self.sock.sendto(HEADER + b"A" + self.CHALLENGE, addr)
            elif data.startswith(HEADER + b"U"):
                if data[5:9] == self.CHALLENGE:
                    self.sock.sendto(HEADER + build_players(self.players), addr)
                else:
                    self.sock.sendto(HEADER + b"A" + self.CHALLENGE, addr)

    def close(self):
        self.sock.close()


def _packet(req_id: int, ptype: int, body: bytes) -> bytes:
    payload = struct.pack("<ii", req_id, ptype) + body + b"\x00\x00"
    return struct.pack("<i", len(payload)) + payload


class FakeRcon(threading.Thread):
    """Minimal Source RCON server. `responses` maps command -> output text.
    Long outputs are split across several packets like the real server does."""

    def __init__(self, password="secret", responses=None, chunk=4000):
        super().__init__(daemon=True)
        self.srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.srv.bind(("127.0.0.1", 0))
        self.srv.listen(4)
        self.port = self.srv.getsockname()[1]
        self.password = password
        self.responses = responses or {"stats": STATS_CLASSIC}
        self.chunk = chunk
        self.commands: list[str] = []

    def run(self):
        while True:
            try:
                conn, _ = self.srv.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _recv(self, conn, n):
        buf = b""
        while len(buf) < n:
            c = conn.recv(n - len(buf))
            if not c:
                raise ConnectionError
            buf += c
        return buf

    def _serve(self, conn):
        authed = False
        try:
            while True:
                (size,) = struct.unpack("<i", self._recv(conn, 4))
                data = self._recv(conn, size)
                req_id, ptype = struct.unpack_from("<ii", data)
                body = data[8:-2].decode()
                if ptype == 3:
                    conn.sendall(_packet(req_id, 0, b""))
                    authed = body == self.password
                    conn.sendall(_packet(req_id if authed else -1, 2, b""))
                    if not authed:
                        return
                elif ptype == 2 and authed:
                    self.commands.append(body)
                    out = self.responses.get(body, f"Unknown command \"{body}\"\n").encode()
                    for i in range(0, max(len(out), 1), self.chunk):
                        conn.sendall(_packet(req_id, 0, out[i:i + self.chunk]))
                elif ptype == 0 and authed:
                    # Mirror the empty marker, then the odd trailing packet real servers send.
                    conn.sendall(_packet(req_id, 0, b""))
                    conn.sendall(_packet(req_id, 0, b"\x00\x01\x00\x00"))
        except (ConnectionError, OSError, struct.error):
            pass
        finally:
            conn.close()

    def close(self):
        self.srv.close()
