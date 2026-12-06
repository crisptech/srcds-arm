import csv
import io
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "bench"))

import report  # noqa: E402


def write_csv(path: Path, header: list[str], rows: list[list], comment: str | None = None):
    with path.open("w", newline="", encoding="utf-8") as f:
        if comment:
            f.write(comment + "\n")
        w = csv.writer(f)
        w.writerow(header)
        w.writerows(rows)


LOAD_HEADER = ["label", "bots", "t_s", "fps", "cpu_pct", "rss_mb", "players", "event"]


class PercentileTest(unittest.TestCase):
    def test_nearest_rank(self):
        vals = list(range(1, 101))
        self.assertEqual(report.percentile(vals, 1), 1)
        self.assertEqual(report.percentile(vals, 50), 50)
        self.assertEqual(report.percentile(vals, 100), 100)
        self.assertEqual(report.percentile([5.0], 1), 5.0)


class SummaryTest(unittest.TestCase):
    def test_load_summary_groups_and_counts_errors(self):
        rows = [
            {"label": "a", "bots": "16", "fps": "66.0", "cpu_pct": "40", "rss_mb": "500", "event": ""},
            {"label": "a", "bots": "16", "fps": "64.0", "cpu_pct": "60", "rss_mb": "520", "event": "restart"},
            {"label": "a", "bots": "16", "fps": "", "cpu_pct": "", "rss_mb": "", "event": "error:timeout"},
            {"label": "b", "bots": "16", "fps": "66.6", "cpu_pct": "30", "rss_mb": "480", "event": ""},
        ]
        s = report.summarize_load(rows)
        self.assertEqual([x["label"] for x in s], ["a", "b"])
        a = s[0]
        self.assertEqual(a["samples"], 2)
        self.assertAlmostEqual(a["fps_mean"], 65.0)
        self.assertEqual(a["fps_p1"], 64.0)
        self.assertAlmostEqual(a["cpu_mean"], 50.0)
        self.assertEqual(a["cpu_max"], 60.0)
        self.assertEqual(a["rss_max"], 520.0)
        self.assertEqual((a["errors"], a["restarts"]), (1, 1))

    def test_end_to_end_files(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            write_csv(d / "load.csv", LOAD_HEADER,
                      [["ours", 31, 5, 66.6, 55.5, 610.2, 31, ""], ["ours", 31, 10, 66.4, 57.5, 612.0, 31, ""]],
                      comment="# host=vm arch=aarch64")
            write_csv(d / "boot.csv", ["label", "run", "boot_s"], [["ours", 1, 21.5], ["ours", 2, 18.5]])
            buf = io.StringIO()
            with redirect_stdout(buf):
                rc = report.main([str(d / "load.csv"), str(d / "boot.csv")])
            out = buf.getvalue()
        self.assertEqual(rc, 0)
        self.assertIn("| ours | 31 | 66.5 | 66.4 | 56.5 | 57.5 | 612 | 0 | 0 | 2 |", out)
        self.assertIn("| ours | 20.0 | 18.5 | 21.5 | 2 |", out)


if __name__ == "__main__":
    unittest.main()
