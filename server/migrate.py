"""Move the superpixel log database between servers without losing rows.

Runs inside the log container (or a throwaway python container on the same
volume). Python stdlib only; the schema is the one in app.py and is never changed.

    python migrate.py snapshot DEST        consistent single-file copy (backup API), prints stats
    python migrate.py restore SRC          replaces the content in place with a seed copy (backup API)
    python migrate.py stats   [--after-id N] [--max-id N] [--since ISO]
    python migrate.py export  [--after-id N] [--since ISO]    JSON Lines on stdout, id order
    python migrate.py import  < lines      adds rows the database does not have yet
    python migrate.py missing < lines      counts rows the database does not have, writes nothing

Every command takes --db (default SUPERPIXEL_DB or /data/logs.db) and fails
instead of creating a database that does not exist.

Rows are compared by their canonical tuple (every column but id), because ids
differ between servers. Import and missing count copies: two identical input
lines need two identical rows, so a real duplicate in the source survives the
move and a second import of the same lines adds nothing.
"""

import argparse
import hashlib
import json
import os
import sqlite3
import sys
import tempfile
from datetime import datetime, timezone

COLS = ("received_at", "install", "version", "scan_id", "domain", "t", "level", "src", "msg")
DEFAULT_DB = os.environ.get("SUPERPIXEL_DB", "/data/logs.db")
BUSY_TIMEOUT = 30  # seconds to wait for the app's write lock


class Fail(Exception):
    pass


def canon(values):
    """One canonical text line per row: JSON keeps NULL apart from the text 'null'."""
    return json.dumps(list(values), ensure_ascii=False, separators=(",", ":"))


def canon_key(*values):
    return hashlib.sha256(canon(values).encode()).digest()


def connect(path, mode="ro"):
    if not os.path.isfile(path):
        raise Fail(f"no database at {path}")
    uri = "file:%s?mode=%s" % (path.replace("?", "%3f").replace("#", "%23"), mode)
    conn = sqlite3.connect(uri, uri=True, timeout=BUSY_TIMEOUT, isolation_level=None)
    conn.execute("SELECT 1 FROM entries LIMIT 1")  # fails early on a file that is no log database
    return conn


def where(after_id=None, max_id=None, since=None):
    parts, args = [], []
    for sql, val in (("id > ?", after_id), ("id <= ?", max_id), ("received_at >= ?", since)):
        if val is not None:
            parts.append(sql)
            args.append(val)
    return (" WHERE " + " AND ".join(parts) if parts else ""), args


def stats(conn, **filters):
    """Row count, highest id and a hash of the canonical rows, independent of ids and insert order."""
    sql, args = where(**filters)
    count, max_id = conn.execute("SELECT count(*), max(id) FROM entries" + sql, args).fetchone()
    digest = hashlib.sha256()
    order = ", ".join(COLS)
    for r in conn.execute(f"SELECT {order} FROM entries{sql} ORDER BY {order}", args):
        digest.update((canon(r) + "\n").encode())
    return {"count": count, "max_id": max_id, "sha256": digest.hexdigest()}


def dump(obj):
    return json.dumps(obj, sort_keys=True)


def cmd_snapshot(args, stdin, out):
    src = connect(args.db)
    dest = os.path.abspath(args.dest)
    fd, tmp = tempfile.mkstemp(prefix=".snapshot-", dir=os.path.dirname(dest))
    os.close(fd)
    try:
        copy = sqlite3.connect(tmp, isolation_level=None)
        try:
            # The backup API copies one consistent read view: committed rows (WAL included),
            # never an open transaction. DELETE journal mode makes the copy one standalone file.
            src.backup(copy)
            copy.execute("PRAGMA journal_mode=DELETE")
            result = stats(copy)
        finally:
            copy.close()
        os.replace(tmp, dest)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise
    finally:
        src.close()
    out.write(dump(result) + "\n")


def cmd_restore(args, stdin, out):
    """Replace every row of the database in place with the seed, through the backup API.

    The target stays the same file and keeps WAL mode, so a running app can keep its
    connection open: one write transaction swaps the content, readers never see a mix."""
    src = connect(args.src, "ro")
    try:
        dest = connect(args.db, "rw")
        try:
            dest.execute("PRAGMA busy_timeout = %d" % (BUSY_TIMEOUT * 1000))
            src.backup(dest)
            result = stats(dest)
        finally:
            dest.close()
    finally:
        src.close()
    out.write(dump(result) + "\n")


def cmd_stats(args, stdin, out):
    conn = connect(args.db)
    try:
        out.write(dump(stats(conn, after_id=args.after_id, max_id=args.max_id, since=args.since)) + "\n")
    finally:
        conn.close()


def cmd_export(args, stdin, out):
    conn = connect(args.db)
    try:
        sql, params = where(after_id=args.after_id, since=args.since)
        for r in conn.execute("SELECT %s FROM entries%s ORDER BY id" % (", ".join(COLS), sql), params):
            out.write(json.dumps(dict(zip(COLS, r)), ensure_ascii=False) + "\n")
    finally:
        conn.close()


def read_lines(stdin):
    """Validated canonical tuples from JSON Lines; any bad line fails the whole input."""
    for n, line in enumerate(stdin, 1):
        if not line.strip():
            continue
        try:
            obj = json.loads(line)
        except ValueError:
            raise Fail(f"line {n}: not JSON")
        if not isinstance(obj, dict) or set(obj) != set(COLS):
            raise Fail(f"line {n}: need an object with exactly the keys {', '.join(COLS)}")
        values = tuple(obj[c] for c in COLS)
        if any(v is not None and not isinstance(v, str) for v in values):
            raise Fail(f"line {n}: values must be strings or null")
        yield values


def load_input(conn, stdin):
    """Validate stdin and load it into scratch.inp; returns the line count.

    Works in SQLite, not in Python memory, so a large input fits a small container,
    and touches only the scratch database, so the live app is never blocked here.
    """
    cols = ", ".join(COLS)
    insert = "INSERT INTO scratch.inp (k, %s) VALUES (%s)" % (cols, ", ".join("?" * (len(COLS) + 1)))
    conn.execute("BEGIN")
    try:
        conn.execute("CREATE TABLE scratch.inp (seq INTEGER PRIMARY KEY, k BLOB, %s)" % cols)
        batch = []
        for values in read_lines(stdin):
            batch.append((canon_key(*values),) + values)
            if len(batch) >= 1000:
                conn.executemany(insert, batch)
                batch = []
        conn.executemany(insert, batch)
        conn.execute("COMMIT")
    except BaseException:
        conn.execute("ROLLBACK")
        raise
    return conn.execute("SELECT count(*) FROM scratch.inp").fetchone()[0]


def compare(conn):
    """Put the input lines the target lacks into scratch.miss (input order); returns their count.

    Call inside a transaction, so the target is read in one consistent view.
    """
    conn.create_function("canon_key", len(COLS), canon_key, deterministic=True)
    # Only target rows that can match: same received_at as some input line (indexed).
    conn.execute(
        "CREATE TABLE scratch.have AS SELECT canon_key(%s) AS k, count(*) AS c FROM main.entries"
        " WHERE received_at IN (SELECT received_at FROM scratch.inp WHERE received_at IS NOT NULL)"
        " OR (received_at IS NULL AND EXISTS (SELECT 1 FROM scratch.inp WHERE received_at IS NULL))"
        " GROUP BY 1" % ", ".join(COLS)
    )
    conn.execute("CREATE INDEX scratch.have_k ON have(k)")
    # The n-th copy of a row is missing when the target has fewer than n copies.
    conn.execute(
        "CREATE TABLE scratch.miss AS SELECT i.* FROM ("
        " SELECT inp.*, row_number() OVER (PARTITION BY k ORDER BY seq) AS rn FROM scratch.inp) i"
        " LEFT JOIN scratch.have h ON h.k = i.k WHERE i.rn > coalesce(h.c, 0) ORDER BY i.seq"
    )
    return conn.execute("SELECT count(*) FROM scratch.miss").fetchone()[0]


def with_scratch(args, stdin, mode, work):
    conn = connect(args.db, mode)
    try:
        with tempfile.TemporaryDirectory(prefix="superpixel-migrate-") as tmp:
            conn.execute("ATTACH DATABASE ? AS scratch", (os.path.join(tmp, "scratch.db"),))
            try:
                return work(conn, load_input(conn, stdin))
            finally:
                conn.execute("DETACH DATABASE scratch")
    finally:
        conn.close()


def cmd_missing(args, stdin, out):
    def work(conn, total):
        conn.execute("BEGIN")
        try:
            missing = compare(conn)
        finally:
            conn.execute("ROLLBACK")
        return {"missing": missing, "input": total}

    out.write(dump(with_scratch(args, stdin, "ro", work)) + "\n")


def cmd_import(args, stdin, out):
    def work(conn, total):
        # Hold the write lock from the comparison to the insert, so the live app cannot add a
        # matching row in between. Only the comparison runs under it: app writes wait (their
        # busy timeout is 5 s), a tail of minutes takes well under a second.
        conn.execute("BEGIN IMMEDIATE")
        try:
            missing = compare(conn)
            conn.execute(
                "INSERT INTO main.entries (%s) SELECT %s FROM scratch.miss ORDER BY seq"
                % (", ".join(COLS), ", ".join(COLS))
            )
            conn.execute("COMMIT")
        except BaseException:
            conn.execute("ROLLBACK")
            raise
        return {"inserted": missing, "skipped": total - missing}

    out.write(dump(with_scratch(args, stdin, "rw", work)) + "\n")


def build_parser():
    parser = argparse.ArgumentParser(description="Move the superpixel log database without losing rows.")
    sub = parser.add_subparsers(dest="cmd", required=True)

    def add(name, func, help_text):
        p = sub.add_parser(name, help=help_text)
        p.add_argument("--db", default=DEFAULT_DB, help="SQLite path (default /data/logs.db)")
        p.set_defaults(func=func)
        return p

    p = add("snapshot", cmd_snapshot, "consistent single-file copy, prints its stats")
    p.add_argument("dest")
    p = add("restore", cmd_restore, "replace the database content with a seed copy, in place, prints its stats")
    p.add_argument("src")
    p = add("stats", cmd_stats, "count, max id and canonical hash as JSON")
    p.add_argument("--after-id", type=int)
    p.add_argument("--max-id", type=int)
    p.add_argument("--since", help="ISO time, compared with received_at")
    p = add("export", cmd_export, "rows as JSON Lines in id order (no id)")
    p.add_argument("--after-id", type=int)
    p.add_argument("--since", help="ISO time, compared with received_at")
    add("import", cmd_import, "add JSON Lines rows from stdin the database does not have")
    add("missing", cmd_missing, "count JSON Lines rows from stdin the database does not have")
    return parser


def normalize_since(value):
    """Same fixed format as app.py, so string comparison with received_at orders by time."""
    if value is None:
        return None
    try:
        dt = datetime.fromisoformat(value)
    except ValueError:
        raise Fail("--since must be an ISO time")
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    dt = dt.astimezone(timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%S.") + f"{dt.microsecond // 1000:03d}Z"


def main(argv=None, stdin=None, out=None, err=None):
    """Exit code 0 or 1. Errors go to stderr, or to `out` when only that is given (tests)."""
    err = err or out or sys.stderr
    out = out or sys.stdout
    stdin = stdin or sys.stdin
    args = build_parser().parse_args(argv)
    try:
        if hasattr(args, "since"):
            args.since = normalize_since(args.since)
        args.func(args, stdin, out)
    except Fail as e:
        err.write(f"migrate: {e}\n")
        return 1
    except sqlite3.Error as e:
        err.write(f"migrate: sqlite: {e}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
