import bz2
import http.client
import os
import sys
import tempfile
import threading
import time
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "windows"))

import fastdl  # noqa: E402


class FastDLTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.game, self.cache = base / "cstrike", base / "fastdl"
        (self.game / "maps").mkdir(parents=True)
        (self.game / "cfg").mkdir()
        (self.game / "materials" / "jb").mkdir(parents=True)
        lists = self.game / "addons" / "sourcemod" / "configs" / "jb_downloads"
        lists.mkdir(parents=True)
        self.map_data = os.urandom(50_000) + b"\0" * 200_000
        (self.game / "maps" / "jb_test.bsp").write_bytes(self.map_data)
        (self.game / "maps" / "jb_test.nav").write_bytes(b"nav")
        (self.game / "maps" / "not_in_cycle.bsp").write_bytes(b"x")
        (self.game / "materials" / "jb" / "wall.vtf").write_bytes(b"vtf" * 100)
        (self.game / "cfg" / "mapcycle.txt").write_text("// comment\njb_test\nmissing_map\n")
        (self.game / "cfg" / "server.cfg").write_text('rcon_password "secret"')
        (lists / "jb_test.txt").write_text("materials/jb/wall.vtf\ncfg/server.cfg\n../x.vtf\n")
        self.logs = []

    def tearDown(self):
        if hasattr(self, "httpd"):
            self.httpd.shutdown()
            self.httpd.server_close()
        self.tmp.cleanup()

    def start(self):
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), fastdl.make_handler(self.game, self.cache, self.logs.append))
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        return self.httpd.server_address[1]

    def get(self, port, path, method="GET"):
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        c.request(method, path)
        r = c.getresponse()
        body = r.read()
        c.close()
        return r.status, body

    def test_game_rel_allows_only_content(self):
        self.assertEqual(fastdl.game_rel("maps/jb.bsp"), "maps/jb.bsp")
        self.assertEqual(fastdl.game_rel("\\materials\\a\\b.vmt"), "materials/a/b.vmt")
        for bad in ("cfg/server.cfg", "maps/../cfg/x.bsp", "maps/jb.txt", "jb.bsp", "maps/c:x.bsp",
                    "addons/sourcemod/plugins/x.smx", "maps//x.bsp", "sound/./a.wav"):
            self.assertIsNone(fastdl.game_rel(bad), bad)

    def test_wanted_files_from_cycle_and_lists(self):
        self.assertEqual(fastdl.wanted_files(self.game),
                         ["maps/jb_test.bsp", "maps/jb_test.nav", "materials/jb/wall.vtf"])

    def test_build_compresses_and_skips_up_to_date(self):
        s = fastdl.build(self.game, self.cache, log=lambda m: None)
        self.assertEqual((s["files"], s["built"]), (3, 3))
        out = self.cache / "maps" / "jb_test.bsp.bz2"
        self.assertEqual(bz2.decompress(out.read_bytes()), self.map_data)
        self.assertLess(out.stat().st_size, len(self.map_data))
        self.assertFalse(list(self.cache.rglob("*.part")))
        self.assertEqual(fastdl.build(self.game, self.cache, log=lambda m: None)["built"], 0)
        # a changed map is compressed again
        time.sleep(0.05)
        (self.game / "maps" / "jb_test.bsp").write_bytes(b"new map")
        future = time.time() + 5
        os.utime(self.game / "maps" / "jb_test.bsp", (future, future))
        self.assertEqual(fastdl.build(self.game, self.cache, log=lambda m: None)["built"], 1)
        self.assertEqual(bz2.decompress(out.read_bytes()), b"new map")

    def test_serves_bz2_and_raw_fallback(self):
        port = self.start()
        # before compressing: no .bz2 yet, but the raw map is served
        self.assertEqual(self.get(port, "/maps/jb_test.bsp.bz2")[0], 404)
        status, body = self.get(port, "/maps/jb_test.bsp")
        self.assertEqual((status, body), (200, self.map_data))
        fastdl.build(self.game, self.cache, log=lambda m: None)
        status, body = self.get(port, "/maps/jb_test.bsp.bz2")
        self.assertEqual(status, 200)
        self.assertEqual(bz2.decompress(body), self.map_data)
        self.assertEqual(self.get(port, "/maps/jb_test.bsp.bz2", "HEAD"), (200, b""))
        self.assertTrue(any("sent /maps/jb_test.bsp.bz2" in m for m in self.logs))

    def test_second_copy_cannot_share_the_port(self):
        first = fastdl.ExclusiveServer(("127.0.0.1", 0), fastdl.make_handler(self.game, self.cache, self.logs.append))
        try:
            port = first.server_address[1]
            with self.assertRaises(OSError):
                fastdl.ExclusiveServer(("0.0.0.0", port), fastdl.make_handler(self.game, self.cache, self.logs.append))
            with self.assertRaises(OSError):
                fastdl.ExclusiveServer(("127.0.0.1", port), fastdl.make_handler(self.game, self.cache, self.logs.append))
        finally:
            first.server_close()

    def test_refuses_everything_else(self):
        port = self.start()
        fastdl.build(self.game, self.cache, log=lambda m: None)
        for path in ("/", "/maps/", "/cfg/server.cfg", "/cfg/server.cfg.bz2", "/maps/../cfg/server.cfg",
                     "/maps/%2e%2e/cfg/server.cfg", "/maps/..%5ccfg%5cserver.cfg", "/maps/jb_test.bsp.bz2.part",
                     "/maps/nothing.bsp", "/addons/sourcemod/configs/jb_downloads/jb_test.txt"):
            status, body = self.get(port, path)
            self.assertEqual(status, 404, path)
            self.assertNotIn(b"secret", body)
        self.assertEqual(self.get(port, "/maps/jb_test.bsp", "POST")[0], 501)


if __name__ == "__main__":
    unittest.main()
