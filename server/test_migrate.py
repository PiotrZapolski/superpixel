import io
import json
import os
import shutil
import sqlite3
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import app  # noqa: E402
import migrate  # noqa: E402

COLS = ("received_at", "install", "version", "scan_id", "domain", "t", "level", "src", "msg")


def row(n, received_at="2026-12-16T10:00:00.000Z", **over):
    base = {
        "received_at": received_at, "install": "inst-1", "version": "0.1.7", "scan_id": f"scan-{n}",
        "domain": "example.com", "t": received_at, "level": "info", "src": "meta", "msg": f"msg {n}",
    }
    base.update(over)
    return tuple(base[c] for c in COLS)


class MigrateTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def path(self, name):
        return os.path.join(self.tmp, name)

    def make_db(self, name, rows=()):
        """A database with the app schema (WAL, as in production) and the given canonical rows."""
        store = app.Store(self.path(name))
        self.insert(store.db, rows)
        store.close()
        return self.path(name)

    def insert(self, db, rows):
        with db:
            db.executemany(
                "INSERT INTO entries (%s) VALUES (%s)" % (", ".join(COLS), ", ".join("?" * len(COLS))), rows
            )

    def run_cmd(self, *argv, stdin="", expect=0):
        out = io.StringIO()
        code = migrate.main(list(argv), stdin=io.StringIO(stdin), out=out)
        self.assertEqual(code, expect, out.getvalue())
        return out.getvalue()

    def stats(self, db, *extra):
        return json.loads(self.run_cmd("stats", "--db", db, *extra))

    def rows_of(self, db):
        conn = sqlite3.connect(db)
        try:
            return conn.execute("SELECT %s FROM entries ORDER BY id" % ", ".join(COLS)).fetchall()
        finally:
            conn.close()


class SnapshotTests(MigrateTestCase):
    def test_snapshot_is_consistent_and_standalone(self):
        src = self.make_db("src.db", [row(i) for i in range(5)])
        live = app.Store(src)
        # Committed but still in the WAL (never checkpointed): must be in the copy.
        self.insert(live.db, [row(5), row(6)])
        # A write transaction still open in another connection: must not be in the copy.
        writer = sqlite3.connect(src, isolation_level=None)
        writer.execute("BEGIN IMMEDIATE")
        writer.execute("INSERT INTO entries (msg) VALUES ('uncommitted')")

        printed = json.loads(self.run_cmd("snapshot", self.path("copy.db"), "--db", src))

        writer.execute("ROLLBACK")
        writer.close()
        live.close()
        # The copy is one self-contained file: moved alone, it still has every committed row.
        os.replace(self.path("copy.db"), self.path("moved.db"))
        self.assertFalse(os.path.exists(self.path("copy.db-wal")))
        self.assertEqual(self.rows_of(self.path("moved.db")), [row(i) for i in range(7)])
        self.assertEqual(printed, self.stats(src))
        self.assertEqual(printed["count"], 7)
        self.assertEqual(printed["max_id"], 7)


class RestoreTests(MigrateTestCase):
    def test_restore_replaces_a_live_database_in_place(self):
        seed = self.make_db("seed.db", [row(i) for i in range(4)])
        self.run_cmd("snapshot", self.path("seed-copy.db"), "--db", seed)
        live_path = self.make_db("live.db", [row(100), row(101)])
        live = app.Store(live_path)  # the running app keeps its connection open
        try:
            printed = json.loads(self.run_cmd("restore", self.path("seed-copy.db"), "--db", live_path))

            self.assertEqual(printed, self.stats(seed))
            self.assertEqual([e["msg"] for e in live.query()], ["msg %d" % i for i in range(4)])
            live.insert([row(5)])  # the app writes on, ids continue after the seed
            self.assertEqual(live.query()[-1]["id"], 5)
            self.assertEqual(live.db.execute("PRAGMA journal_mode").fetchone()[0], "wal")
        finally:
            live.close()
        self.assertEqual(self.rows_of(live_path), [row(i) for i in range(4)] + [row(5)])

    def test_restore_needs_both_databases(self):
        seed = self.make_db("seed.db", [row(1)])
        live = self.make_db("live.db", [row(2)])
        cases = [
            ("no seed", self.path("nope.db"), live),
            ("no target", seed, self.path("nope-target.db")),
        ]
        for name, src, dst in cases:
            with self.subTest(name):
                self.run_cmd("restore", src, "--db", dst, expect=1)
                self.assertFalse(os.path.exists(self.path("nope-target.db")))
        self.assertEqual(self.rows_of(live), [row(2)])


class StatsTests(MigrateTestCase):
    def test_stats_equal_after_copy_and_independent_of_ids(self):
        rows = [row(1), row(2, domain=None), row(3), row(3)]
        src = self.make_db("src.db", rows)
        self.run_cmd("snapshot", self.path("copy.db"), "--db", src)
        reordered = self.make_db("reordered.db", list(reversed(rows)))
        base = self.stats(src)
        self.assertEqual(self.stats(self.path("copy.db")), base)

        cases = [
            ("same rows, other order and ids", reordered, True),
            ("one row less", self.make_db("less.db", rows[:3]), False),
            ("one row changed", self.make_db("changed.db", rows[:3] + [row(3, msg="other")]), False),
            ("NULL instead of the text null", self.make_db("null.db", [row(1), row(2, domain="null")] + rows[2:]), False),
        ]
        for name, db, same in cases:
            with self.subTest(name):
                self.assertEqual(self.stats(db)["sha256"] == base["sha256"], same)

    def test_stats_filters(self):
        db = self.make_db("db.db", [
            row(1, received_at="2026-11-01T00:00:00.000Z"),
            row(2, received_at="2026-12-01T00:00:00.000Z"),
            row(3, received_at="2026-12-10T00:00:00.000Z"),
            row(4, received_at="2026-12-15T00:00:00.000Z"),
        ])
        cases = [
            ((), 4, 4),
            (("--after-id", "2"), 2, 4),
            (("--max-id", "3"), 3, 3),
            (("--since", "2026-12-01T00:00:00Z"), 3, 4),
            (("--since", "2026-12-01T00:00:00Z", "--max-id", "3"), 2, 3),
            (("--after-id", "4"), 0, None),
        ]
        for args, count, max_id in cases:
            with self.subTest(args=args):
                got = self.stats(db, *args)
                self.assertEqual((got["count"], got["max_id"]), (count, max_id))


class ExportImportTests(MigrateTestCase):
    def test_export_after_id_returns_only_newer_rows_in_id_order(self):
        rows = [row(i) for i in range(6)]
        db = self.make_db("db.db", rows)
        cases = [
            (("--after-id", "0"), rows),
            (("--after-id", "4"), rows[4:]),
            (("--after-id", "6"), []),
        ]
        for args, want in cases:
            with self.subTest(args=args):
                lines = self.run_cmd("export", "--db", db, *args).splitlines()
                got = [json.loads(line) for line in lines]
                self.assertEqual([tuple(e[c] for c in COLS) for e in got], want)
                self.assertTrue(all(set(e) == set(COLS) for e in got))

    def test_export_since(self):
        db = self.make_db("db.db", [row(1, received_at="2026-11-01T00:00:00.000Z"), row(2)])
        lines = self.run_cmd("export", "--db", db, "--since", "2026-12-01T00:00:00Z").splitlines()
        self.assertEqual([json.loads(line)["msg"] for line in lines], ["msg 2"])

    def test_import_is_idempotent_by_canonical_row(self):
        # S has the copy (rows up to M0) and a tail; N has the copy and its own new rows.
        copy = [row(i) for i in range(3)]
        tail = [row(10), row(10), row(11, scan_id=None, domain=None)]  # a real duplicate pair, NULLs
        src = self.make_db("s.db", copy + tail)
        dst = self.make_db("n.db", copy + [row(20)])
        exported = self.run_cmd("export", "--db", src, "--after-id", "3")
        self.assertEqual(len(exported.splitlines()), 3)

        runs = [
            ("first import", {"inserted": 3, "skipped": 0}),
            ("same tail again", {"inserted": 0, "skipped": 3}),
        ]
        for name, want in runs:
            with self.subTest(name):
                self.assertEqual(json.loads(self.run_cmd("import", "--db", dst, stdin=exported)), want)
                self.assertEqual(self.rows_of(dst), copy + [row(20)] + tail)

    def test_missing_before_and_after_import(self):
        copy = [row(i) for i in range(3)]
        src = self.make_db("s.db", copy + [row(10), row(10)])
        dst = self.make_db("n.db", copy + [row(10)])
        full = self.run_cmd("export", "--db", src)
        before = self.stats(dst)

        self.assertEqual(json.loads(self.run_cmd("missing", "--db", dst, stdin=full)), {"missing": 1, "input": 5})
        self.assertEqual(self.stats(dst), before)  # missing never writes
        self.run_cmd("import", "--db", dst, stdin=full)
        self.assertEqual(json.loads(self.run_cmd("missing", "--db", dst, stdin=full)), {"missing": 0, "input": 5})

    def test_bad_import_line_writes_nothing(self):
        dst = self.make_db("n.db", [row(1)])
        good = json.dumps(dict(zip(COLS, row(2))))
        bad_lines = [
            "not json",
            json.dumps(["a", "list"]),
            json.dumps({"msg": "missing columns"}),
            json.dumps(dict(zip(COLS, row(3)), msg=5)),
        ]
        for bad in bad_lines:
            with self.subTest(bad=bad):
                for cmd in ("import", "missing"):
                    out = self.run_cmd(cmd, "--db", dst, stdin=good + "\n" + bad + "\n", expect=1)
                    self.assertIn("line 2", out)
                self.assertEqual(self.rows_of(dst), [row(1)])

    def test_read_commands_never_create_a_database(self):
        nope = self.path("nope.db")
        for argv in (("stats",), ("export",), ("missing",), ("import",), ("snapshot", self.path("x.db")),
                     ("restore", self.path("x.db"))):
            with self.subTest(argv=argv):
                self.run_cmd(*argv, "--db", nope, expect=1)
                self.assertFalse(os.path.exists(nope))


if __name__ == "__main__":
    unittest.main()
