import io
import json
import os
import shutil
import sqlite3
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import app  # noqa: E402
import triage  # noqa: E402

NOW = datetime(2026, 10, 5, 12, 0, 0, tzinfo=timezone.utc)
TOKEN = "read-token-secret-123"


def at(hours_ago):
    return app.iso(NOW - timedelta(hours=hours_ago))


class TriageCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.db = os.path.join(self.tmp, "logs.db")
        self.store = app.Store(self.db)

    def tearDown(self):
        self.store.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def add(self, hours_ago, scan, domain, level, src, msg, install="inst-1"):
        rec = at(hours_ago)
        # Raw insert: Store.insert would prune by the real clock, and NOW is fixed.
        with self.store.db:
            self.store.db.execute(
                "INSERT INTO entries (received_at, install, version, scan_id, domain, t, level, src, msg)"
                " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (rec, install, "0.2.0", scan, domain, rec, level, src, msg),
            )

    def run_triage(self, *argv):
        out = io.StringIO()
        code = triage.main(["--db", self.db, *argv], now=NOW, out=out)
        self.assertEqual(code, 0)
        return out.getvalue()


class TriageTest(TriageCase):
    def test_empty_window_prints_no_entries(self):
        self.add(30, "old", "old.com", "info", "scan", "too old")
        text = self.run_triage()
        self.assertIn("0 entries", text)
        self.assertTrue(text.rstrip().endswith("no entries"))
        self.assertNotIn("too old", text)

    def test_missing_db_exits_zero(self):
        out = io.StringIO()
        code = triage.main(["--db", os.path.join(self.tmp, "nope.db")], now=NOW, out=out)
        self.assertEqual(code, 0)
        self.assertIn("no entries", out.getvalue())
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "nope.db")))

    def test_summary_finish_table_and_scans(self):
        self.add(3, "s1", "aiagenthub.pl", "warn", "snap", "HTTP 429 adsapi.snapchat.com/v1/ads_library/ads/search")
        self.add(2.9, "s1", "aiagenthub.pl", "warn", "snap", "HTTP 429 adsapi.snapchat.com/v1/ads_library/ads/search")
        self.add(2.8, "s1", "aiagenthub.pl", "info", "snap", "Adapter finish: rate_limited, 0 ads, 3 requests, 20123ms")
        self.add(2.7, "s1", "aiagenthub.pl", "warn", "meta", "Adapter finish: changed, 0 ads, 1 requests, 9293ms")
        self.add(1, "s2", "example.com", "info", "meta", "Adapter finish: ok, 12 ads, 3 requests, 8000ms")
        self.add(0.5, "s3", "smoke.com", "error", "meta", "smoke only", install="claude-smoke")
        self.add(40, "s0", "old.com", "info", "meta", "Adapter finish: ok, 1 ads, 1 requests, 10ms")

        text = self.run_triage("--hours", "26")

        self.assertIn("superpixel triage: last 26h, 2026-10-04T10:00:00.000Z .. 2026-10-05T12:00:00.000Z", text)
        self.assertIn("5 entries, 2 scans\n", text)
        self.assertNotIn("installs", text)
        self.assertNotIn("smoke", text)
        self.assertNotIn("old.com", text)

        summary = text.split("== summary")[1].split("== adapter finish")[0]
        first = summary.splitlines()[1]
        self.assertEqual(first, "    2  [snap] WARN: HTTP # adsapi.snapchat.com/v#/ads_library/ads/search")
        self.assertIn(f"domains: aiagenthub.pl; first {at(3)}; last {at(2.9)}", summary)
        self.assertIn("[meta] INFO: Adapter finish: ok, # ads, # requests, #ms", summary)

        finish = text.split("== adapter finish by platform ==")[1].split("== entries by scan ==")[0]
        self.assertIn("meta: changed 1, ok 1", finish)
        self.assertIn("snap: rate_limited 1", finish)

        scans = text.split("== entries by scan ==")[1]
        self.assertIn("-- scan s1 domain aiagenthub.pl version 0.2.0 (4 entries)", scans)
        self.assertIn("-- scan s2 domain example.com", scans)
        self.assertLess(scans.index("HTTP 429"), scans.index("rate_limited"))
        self.assertIn(f"{at(2.7)} WARN [meta] Adapter finish: changed, 0 ads, 1 requests, 9293ms", scans)

    def test_domains_capped_at_five(self):
        for i in range(7):
            self.add(1, f"s{i}", f"d{i}.com", "warn", "bing", f"HTTP 500 {i}")
        text = self.run_triage()
        self.assertIn("    7  [bing] WARN: HTTP # #", text)
        self.assertIn("domains: d0.com, d1.com, d2.com, d3.com, d4.com +2 more;", text)


class FakeLogApi(BaseHTTPRequestHandler):
    """GET /v1/logs like app.py with after_id: rows of one SQLite file, id > after_id, ascending."""

    def do_GET(self):
        url = urlsplit(self.path)
        q = {k: v[-1] for k, v in parse_qs(url.query).items()}
        self.server.requests.append(q)
        if self.headers.get("Authorization") != "Bearer " + self.server.token:
            return self.reply(401, {"error": "unauthorized"})
        db = sqlite3.connect(self.server.db)
        db.row_factory = sqlite3.Row
        rows = db.execute(
            "SELECT * FROM entries WHERE id > ? AND received_at >= ? ORDER BY id LIMIT ?",
            (int(q["after_id"]), app.parse_since(q["since"]), int(q["limit"])),
        ).fetchall()
        db.close()
        self.reply(200, {"entries": [dict(r) for r in rows]})

    def reply(self, status, body):
        raw = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, *args):
        pass


class TriageUrlTest(TriageCase):
    def setUp(self):
        super().setUp()
        self.api = ThreadingHTTPServer(("127.0.0.1", 0), FakeLogApi)
        self.api.db, self.api.token, self.api.requests = self.db, TOKEN, []
        threading.Thread(target=self.api.serve_forever, daemon=True).start()
        self.url = "http://127.0.0.1:%d/" % self.api.server_address[1]

    def tearDown(self):
        self.api.shutdown()
        self.api.server_close()
        super().tearDown()

    def run_url(self, token=TOKEN, url=None):
        out = io.StringIO()
        env = {k: v for k, v in os.environ.items() if k != "SUPERPIXEL_READ_TOKEN"}
        if token is not None:
            env["SUPERPIXEL_READ_TOKEN"] = token
        with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(triage, "PAGE_SIZE", 2):
            code = triage.main(["--url", url or self.url, "--hours", "26"], now=NOW, out=out)
        return code, out.getvalue()

    def test_url_pages_with_after_id_and_matches_db_report(self):
        self.add(3, "s1", "a.com", "warn", "snap", "HTTP 429 x")
        self.add(2, "s1", "a.com", "info", "snap", "Adapter finish: ok, 1 ads, 1 requests, 5ms")
        self.add(1.5, "s9", "smoke.com", "error", "meta", "smoke only", install="claude-smoke")
        self.add(1, "s2", "b.com", "info", "meta", "Adapter finish: changed, 0 ads, 1 requests, 9ms")
        self.add(40, "s0", "old.com", "info", "meta", "too old")

        code, text = self.run_url()

        self.assertEqual(code, 0)
        self.assertEqual(text, self.run_triage("--hours", "26"))
        self.assertEqual([r["after_id"] for r in self.api.requests], ["0", "2", "4"])
        self.assertEqual({r["limit"] for r in self.api.requests}, {"2"})
        self.assertEqual({r["since"] for r in self.api.requests}, {at(26)})
        self.assertNotIn(TOKEN, text)

    def test_url_failures_exit_1_without_printing_the_token(self):
        self.add(1, "s1", "a.com", "info", "meta", "x")
        cases = [
            ("no token in env", None, None),
            ("wrong token", "wrong-token-456", None),
            ("server down", TOKEN, "http://127.0.0.1:9/"),
        ]
        for name, token, url in cases:
            with self.subTest(name):
                code, text = self.run_url(token=token, url=url)
                self.assertEqual(code, 1)
                self.assertIn("cannot read", text)
                self.assertNotIn(TOKEN, text)
                if token:
                    self.assertNotIn(token, text)


if __name__ == "__main__":
    unittest.main()
