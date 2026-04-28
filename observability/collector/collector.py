#!/usr/bin/env python3
"""Postgres observability snapshot collector for the pg-skip study.

Reads /db/observability/snapshot.sql, splits it into named blocks at
"-- snapshot:<name>" markers (the convention used by the DB engineer), and runs
each block on a fixed cadence. Each result row is appended to a per-block CSV
under OUTPUT_DIR.

Special handling:
  * The bgwriter and connections blocks have small result sets and run every
    interval.
  * The bloat block is expensive (pgstattuple full scan) — runs once every 12
    intervals (~60s with the default 5s cadence).
  * The pg_stat_statements blocks (top_by_total_time, top_by_io) run every 12
    intervals.
  * The skip_locked_probe runs every 6 intervals (~30s) and is wrapped in
    BEGIN; ... ROLLBACK so it does not actually reserve rows.
  * One-shot EXPLAIN (ANALYZE, BUFFERS) snapshots are written at run start and
    on shutdown to OUTPUT_DIR/explain_start.txt and explain_end.txt.

Bypasses pgbouncer — connects directly to Postgres so it does not pollute pool
metrics. Configured via env vars (see README at top of run-test.sh).
"""

from __future__ import annotations

import csv
import os
import re
import signal
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Dict, List, Tuple

import psycopg


SNAPSHOT_MARKER = re.compile(r"--\s*snapshot:([a-zA-Z0-9_]+)")
EXPLAIN_PROBE_SQL = """
SELECT id FROM shares
WHERE state = 0
ORDER BY id
LIMIT 100
FOR UPDATE SKIP LOCKED
""".strip()

# How often each block runs, expressed as a multiple of SAMPLE_INTERVAL_SEC.
BLOCK_CADENCE: Dict[str, int] = {
    "wal": 1,
    "table_stats": 1,
    "index_stats": 1,
    "locks": 1,
    "connections": 1,
    "bgwriter": 1,
    "checkpointer": 6,
    "bloat": 12,
    "top_by_total_time": 12,
    "top_by_io": 12,
    "skip_locked_probe": 6,
    "replication": 12,
    "wait_sampling": 6,  # pg_wait_sampling_profile is cumulative; 30s cadence is plenty
}


class Block:
    __slots__ = ("name", "sql", "wrap_in_txn", "is_explain")

    def __init__(self, name: str, sql: str):
        self.name = name
        self.sql = sql
        # The skip_locked_probe takes real row locks; wrap and roll back.
        self.wrap_in_txn = name == "skip_locked_probe"
        self.is_explain = "EXPLAIN" in sql.upper().split()


def parse_snapshot_file(path: Path) -> List[Block]:
    """Split the snapshot.sql into named blocks.

    A block runs from a `-- snapshot:<name>` marker until the next marker or EOF.
    Lines that are pure psql meta-commands (\\echo, \\set, \\if, \\else, \\endif)
    are stripped — they are not valid in psycopg's execute()."""
    blocks: List[Block] = []
    current_name: str | None = None
    current_lines: List[str] = []

    def flush():
        nonlocal current_name, current_lines
        if current_name is not None:
            sql = "\n".join(current_lines).strip()
            if sql:
                # Strip psql backslash directives.
                cleaned = "\n".join(
                    ln for ln in sql.splitlines() if not ln.lstrip().startswith("\\")
                )
                # Also drop DO $$ ... $$ guard blocks that are pure no-ops in the
                # snapshot script (they're informational; see the checkpointer block).
                cleaned = cleaned.strip()
                if cleaned:
                    blocks.append(Block(current_name, cleaned))
        current_name = None
        current_lines = []

    with path.open("r", encoding="utf-8") as fh:
        for line in fh:
            m = SNAPSHOT_MARKER.search(line)
            if m:
                flush()
                current_name = m.group(1)
                continue
            if current_name is not None:
                current_lines.append(line.rstrip("\n"))
    flush()
    return blocks


def split_statements(sql: str) -> List[str]:
    """Naive ; splitter that respects $$ dollar-quoted blocks."""
    statements: List[str] = []
    buf: List[str] = []
    in_dollar = False
    i = 0
    while i < len(sql):
        ch = sql[i]
        if ch == "$" and i + 1 < len(sql) and sql[i + 1] == "$":
            in_dollar = not in_dollar
            buf.append("$$")
            i += 2
            continue
        if ch == ";" and not in_dollar:
            piece = "".join(buf).strip()
            if piece:
                statements.append(piece)
            buf = []
            i += 1
            continue
        buf.append(ch)
        i += 1
    tail = "".join(buf).strip()
    if tail:
        statements.append(tail)
    return statements


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="milliseconds")


class CsvSink:
    """Append rows to OUTPUT_DIR/<block>.csv. Header written on first row.

    Each row is prefixed with sampled_at_iso, run_id."""

    def __init__(self, out_dir: Path, run_id: str):
        self.out_dir = out_dir
        self.run_id = run_id
        self._writers: Dict[str, csv.writer] = {}
        self._handles: Dict[str, "object"] = {}
        self._headers_written: Dict[str, bool] = {}

    def append(self, block: str, columns: List[str], rows: List[Tuple]):
        if not rows:
            return
        if block not in self._writers:
            path = self.out_dir / f"{block}.csv"
            handle = path.open("a", newline="", encoding="utf-8")
            writer = csv.writer(handle)
            self._handles[block] = handle
            self._writers[block] = writer
            self._headers_written[block] = path.stat().st_size > 0
        writer = self._writers[block]
        if not self._headers_written[block]:
            writer.writerow(["sampled_at_iso", "run_id", *columns])
            self._headers_written[block] = True
        sampled_at = now_iso()
        for row in rows:
            writer.writerow([sampled_at, self.run_id, *(_serialise(v) for v in row)])
        self._handles[block].flush()

    def close(self):
        for h in self._handles.values():
            try:
                h.close()
            except Exception:
                pass


def _serialise(v):
    if v is None:
        return ""
    if isinstance(v, (bytes, bytearray)):
        return v.hex()
    if isinstance(v, datetime):
        return v.isoformat()
    return str(v)


def run_block(conn: psycopg.Connection, block: Block, sink: CsvSink) -> None:
    statements = split_statements(block.sql)
    for stmt in statements:
        if not stmt:
            continue
        try:
            if block.wrap_in_txn:
                with conn.transaction(force_rollback=True):
                    _exec_one(conn, stmt, block.name, sink)
            else:
                _exec_one(conn, stmt, block.name, sink)
        except psycopg.Error as exc:
            sys.stderr.write(
                f"[collector] block={block.name} statement failed: {exc}\n"
            )
            try:
                conn.rollback()
            except Exception:
                pass


def _exec_one(conn: psycopg.Connection, stmt: str, block_name: str, sink: CsvSink):
    with conn.cursor() as cur:
        cur.execute(stmt)
        if cur.description is None:
            return
        columns = [d.name for d in cur.description]
        rows = cur.fetchall()
        sink.append(block_name, columns, rows)


def write_explain(conn: psycopg.Connection, out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    try:
        with conn.transaction(force_rollback=True):
            with conn.cursor() as cur:
                cur.execute("SET LOCAL lock_timeout = '500ms'")
                try:
                    cur.execute(f"EXPLAIN (ANALYZE, BUFFERS) {EXPLAIN_PROBE_SQL}")
                    rows = cur.fetchall()
                except psycopg.Error as exc:
                    rows = [[f"EXPLAIN failed: {exc}"]]
        with out_path.open("w", encoding="utf-8") as fh:
            fh.write(f"# captured_at: {now_iso()}\n")
            fh.write(f"# probe: {EXPLAIN_PROBE_SQL}\n\n")
            for r in rows:
                fh.write(str(r[0]) + "\n")
    except psycopg.Error as exc:
        sys.stderr.write(f"[collector] explain capture failed: {exc}\n")


def _resolve_db_password(env_pass: str) -> tuple[str, str | None]:
    """Phase 1: when PG_PASS_SECRET_NAME (or _ARN) is set, fetch the secret
    from AWS Secrets Manager. Returns (password, override_username_or_None).
    Falls back to env_pass when the env var is unset (Phase 0).

    boto3 is imported lazily so Phase 0 keeps cold-cache cheap. Failure to
    import boto3 (e.g. a slim Phase 0 image without it) is logged and the
    fallback is used.
    """
    secret_name = (
        os.environ.get("PG_PASS_SECRET_NAME")
        or os.environ.get("PG_PASS_SECRET_ARN")
    )
    if not secret_name:
        return env_pass, None
    try:
        import boto3  # noqa: WPS433 — intentional lazy import
    except ImportError as exc:  # pragma: no cover
        sys.stderr.write(f"[collector] boto3 missing, using env PG_PASS: {exc}\n")
        return env_pass, None
    region = os.environ.get("AWS_REGION") or os.environ.get("AWS_DEFAULT_REGION")
    client = boto3.client("secretsmanager", region_name=region) if region else boto3.client("secretsmanager")
    resp = client.get_secret_value(SecretId=secret_name)
    import json as _json
    payload = _json.loads(resp["SecretString"])
    # Collector typically authenticates as the master user (it needs
    # pg_stat_statements_reset privilege). Fall back to "password" if
    # the master row is the only entry.
    pwd = payload.get("password") or payload.get("app_password")
    user_override = payload.get("username")
    return pwd, user_override


def main() -> int:
    pg_host = os.environ.get("PG_HOST", "postgres")
    pg_port = int(os.environ.get("PG_PORT", "5432"))
    pg_db = os.environ.get("PG_DB", "pgskip")
    pg_user = os.environ.get("PG_USER", "pgskip")
    pg_pass_env = os.environ.get("PG_PASS", "pgskip")
    pg_pass, user_override = _resolve_db_password(pg_pass_env)
    if user_override and not os.environ.get("PG_USER"):
        # When the secret carries the master username and the env doesn't
        # explicitly override, honour it. This matches the AWS run script
        # which leaves PG_USER unset and lets the secret drive.
        pg_user = user_override
    interval = max(1, int(os.environ.get("SAMPLE_INTERVAL_SEC", "5")))
    out_dir = Path(os.environ.get("OUTPUT_DIR", "/results"))
    run_id = os.environ.get("RUN_ID", "adhoc")
    snapshot_sql_path = Path(
        os.environ.get("SNAPSHOT_SQL_PATH", "/db/observability/snapshot.sql")
    )
    reset_on_exit = os.environ.get("RESET_STATS_ON_EXIT", "false").lower() == "true"

    out_dir.mkdir(parents=True, exist_ok=True)

    blocks = parse_snapshot_file(snapshot_sql_path)
    sys.stderr.write(
        f"[collector] parsed {len(blocks)} blocks from {snapshot_sql_path}: "
        f"{[b.name for b in blocks]}\n"
    )

    conninfo = (
        f"host={pg_host} port={pg_port} dbname={pg_db} "
        f"user={pg_user} password={pg_pass} application_name=pgskip-collector "
        f"connect_timeout=10"
    )

    stop = {"flag": False}

    def _handler(signum, _frame):
        sys.stderr.write(f"[collector] caught signal {signum}, shutting down\n")
        stop["flag"] = True

    signal.signal(signal.SIGTERM, _handler)
    signal.signal(signal.SIGINT, _handler)

    sink = CsvSink(out_dir, run_id)

    with psycopg.connect(conninfo, autocommit=True) as conn:
        # Reset stats at run start so deltas are clean.
        try:
            with conn.cursor() as cur:
                cur.execute("SELECT pg_stat_statements_reset()")
                cur.execute("SELECT pg_stat_reset()")
        except psycopg.Error as exc:
            sys.stderr.write(f"[collector] stats reset skipped: {exc}\n")

        write_explain(conn, out_dir / "explain_start.txt")

        tick = 0
        while not stop["flag"]:
            tick_start = time.monotonic()
            for block in blocks:
                if stop["flag"]:
                    break
                cadence = BLOCK_CADENCE.get(block.name, 1)
                if tick % cadence != 0:
                    continue
                run_block(conn, block, sink)
            tick += 1
            elapsed = time.monotonic() - tick_start
            sleep_for = max(0.0, interval - elapsed)
            # Sleep in small chunks so SIGTERM is responsive.
            slept = 0.0
            while slept < sleep_for and not stop["flag"]:
                step = min(0.5, sleep_for - slept)
                time.sleep(step)
                slept += step

        write_explain(conn, out_dir / "explain_end.txt")

        if reset_on_exit:
            try:
                with conn.cursor() as cur:
                    cur.execute("SELECT pg_stat_statements_reset()")
            except psycopg.Error:
                pass

    sink.close()
    sys.stderr.write("[collector] clean exit\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
