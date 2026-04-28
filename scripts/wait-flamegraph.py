#!/usr/bin/env python3
"""Generate a wait-event flame graph from pg_wait_sampling data.

Two modes:
  1. Live  — connects directly to Postgres, queries pg_wait_sampling_profile,
             generates folded output and an SVG flame graph.
  2. CSV   — reads a wait_sampling.csv from the collector output and does the
             same.

The flame graph "stack" is: <event_type> -> <event> -> <queryid_short> -> <query_first_words>
so you can see at a glance which wait event dominates and which query produced
it. Colors: blue for LWLock, red for Lock (heavyweight), grey for IO/Client
states, green for the rest.

Usage:
  ./scripts/wait-flamegraph.py --live   --out flame.svg
  ./scripts/wait-flamegraph.py --csv runs/.../observability/wait_sampling.csv \
                               --out flame.svg
  ./scripts/wait-flamegraph.py --csv .../wait_sampling.csv --folded > flame.folded
"""
from __future__ import annotations

import argparse
import csv
import html
import os
import sys
from collections import defaultdict
from typing import Dict, Iterable, List, Tuple


# (event_type, event) -> hex color
COLOR_MAP = {
    "LWLock":   "#3b78c2",
    "Lock":     "#c43b3b",
    "IO":       "#888888",
    "Client":   "#888888",
    "Timeout":  "#cccccc",
    "BufferPin":"#3b78c2",
    "Activity": "#bbbbbb",
    "IPC":      "#bbbbbb",
    "Extension":"#cc88aa",
}


def color_for(event_type: str, event: str) -> str:
    if event_type == "LWLock" and event == "LockManager":
        return "#e0301e"  # the headline
    return COLOR_MAP.get(event_type, "#5a8d3a")


def short_query(q: str, max_len: int = 60) -> str:
    if not q:
        return "<unknown>"
    q = " ".join(q.split())
    return q if len(q) <= max_len else q[:max_len - 1] + "…"


def short_qid(qid: str) -> str:
    if not qid or qid == "None":
        return "qid=?"
    return f"qid={qid[:6]}"


def fetch_live(host: str, port: int, db: str, user: str, password: str) -> Iterable[dict]:
    import psycopg
    conn = psycopg.connect(host=host, port=port, dbname=db, user=user, password=password)
    try:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT
                    p.event_type,
                    p.event,
                    p.queryid::text     AS queryid,
                    SUM(p.count)::bigint AS samples,
                    LEFT(COALESCE(s.query, '<no pg_stat_statements row>'), 240) AS query
                FROM pg_wait_sampling_profile p
                LEFT JOIN pg_stat_statements s ON p.queryid = s.queryid
                GROUP BY p.event_type, p.event, p.queryid, s.query
                ORDER BY samples DESC
                LIMIT 200
            """)
            cols = [d[0] for d in cur.description]
            for row in cur:
                yield dict(zip(cols, row))
    finally:
        conn.close()


def fetch_csv(path: str) -> Iterable[dict]:
    with open(path, newline="") as fh:
        reader = csv.DictReader(fh)
        for row in reader:
            # Normalise the column subset we use.
            yield {
                "event_type": row.get("event_type", ""),
                "event":      row.get("event", ""),
                "queryid":    row.get("queryid", ""),
                "samples":    int(row.get("samples", 0) or 0),
                "query":      row.get("query", ""),
            }


def fold(rows: Iterable[dict]) -> List[Tuple[str, int]]:
    """Aggregate to a folded list: 'event_type;event;qid=<n>;<query>' -> count."""
    bucket: Dict[str, int] = defaultdict(int)
    for r in rows:
        et = r.get("event_type") or "unknown"
        ev = r.get("event") or "unknown"
        qid = short_qid(r.get("queryid") or "")
        q = short_query(r.get("query") or "")
        # Replace ';' in query so the folded format isn't ambiguous.
        q = q.replace(";", ",")
        key = f"{et};{ev};{qid};{q}"
        bucket[key] += int(r.get("samples") or 0)
    return sorted(bucket.items(), key=lambda kv: kv[1], reverse=True)


def render_svg(folded: List[Tuple[str, int]], out_path: str | None) -> str:
    """Tiny self-contained flame-graph SVG. Brendan Gregg compatible enough.

    Each row is one stack level. Width is proportional to count. Hover shows the
    full label and count.
    """
    width = 1400
    row_h = 18
    pad = 4

    # Figure out the depth (max stack levels) and total samples.
    max_depth = 0
    total = 0
    parsed = []  # list of (levels: list[str], count: int)
    for key, count in folded:
        levels = key.split(";")
        max_depth = max(max_depth, len(levels))
        total += count
        parsed.append((levels, count))

    if total == 0:
        sys.stderr.write("no samples — flame graph would be empty\n")
        return ""

    height = row_h * (max_depth + 2) + 40
    parts = [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
        'font-family="Verdana, sans-serif" font-size="11">',
        f'<rect x="0" y="0" width="{width}" height="{height}" fill="#fafafa"/>',
        f'<text x="{width//2}" y="20" text-anchor="middle" font-size="14" font-weight="bold">'
        f'pg_wait_sampling — wait-event flame graph ({total:,} samples)</text>',
    ]

    # Build stacks: for each unique prefix at each depth, sum counts and place a rect.
    # Group the parsed rows so siblings share the same parent.
    # We do this by recursively bucketing on the level-N prefix.

    def bucket(rows, depth):
        # Returns ordered list of (label, count, sub_rows) for this depth.
        groups: Dict[str, List[tuple]] = defaultdict(list)
        order: List[str] = []
        for levels, cnt in rows:
            label = levels[depth] if depth < len(levels) else "(leaf)"
            if label not in groups:
                order.append(label)
            groups[label].append((levels, cnt))
        out = []
        for lbl in order:
            sub = groups[lbl]
            cnt = sum(c for _, c in sub)
            out.append((lbl, cnt, sub))
        return out

    def draw_level(rows, depth, x_start, x_end, y):
        if not rows or x_end - x_start <= 0 or depth >= max_depth:
            return
        groups = bucket(rows, depth)
        sub_total = sum(g[1] for g in groups)
        if sub_total == 0:
            return
        cx = x_start
        for label, count, sub in groups:
            w = (x_end - x_start) * count / sub_total
            if w < 0.5:
                cx += w
                continue
            # Pick color from the top-of-stack event_type if depth==0 or 1.
            # Walk up to find event_type.
            levels0 = sub[0][0]
            event_type = levels0[0] if levels0 else "?"
            event = levels0[1] if len(levels0) > 1 else "?"
            color = color_for(event_type, event)
            tooltip = f"{label} — {count:,} samples ({100.0 * count / total:.1f}%)"
            txt = label if w > 60 else (label[:max(0, int(w/7)-1)] + "…" if w > 12 else "")
            parts.append(
                f'<g><title>{html.escape(tooltip)}</title>'
                f'<rect x="{cx:.1f}" y="{y}" width="{w:.1f}" height="{row_h - 1}" '
                f'fill="{color}" stroke="#fff" stroke-width="0.5"/>'
                f'<text x="{cx + 4:.1f}" y="{y + row_h - 5}" fill="#fff">'
                f'{html.escape(txt)}</text></g>'
            )
            draw_level(sub, depth + 1, cx, cx + w, y + row_h)
            cx += w

    draw_level(parsed, 0, pad, width - pad, 30)
    parts.append("</svg>")
    svg = "\n".join(parts)

    if out_path:
        with open(out_path, "w") as fh:
            fh.write(svg)
        sys.stderr.write(f"wrote {out_path} ({len(svg):,} bytes)\n")
    return svg


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    grp = ap.add_mutually_exclusive_group(required=True)
    grp.add_argument("--live", action="store_true", help="query Postgres directly")
    grp.add_argument("--csv", help="read wait_sampling.csv from a collector run")
    ap.add_argument("--out", help="write SVG flame graph to this path")
    ap.add_argument("--folded", action="store_true",
                    help="emit folded text to stdout (for piping to flamegraph.pl)")
    ap.add_argument("--host", default=os.getenv("PG_HOST", "localhost"))
    ap.add_argument("--port", type=int, default=int(os.getenv("PG_PORT", 5432)))
    ap.add_argument("--db",   default=os.getenv("PG_DB", "pgskip"))
    ap.add_argument("--user", default=os.getenv("PG_USER", "pgskip"))
    ap.add_argument("--password", default=os.getenv("PG_PASS", "pgskip"))
    args = ap.parse_args()

    rows = fetch_live(args.host, args.port, args.db, args.user, args.password) \
           if args.live else fetch_csv(args.csv)
    folded = fold(rows)

    if args.folded:
        for key, count in folded:
            print(f"{key} {count}")

    if args.out:
        render_svg(folded, args.out)
    elif not args.folded:
        # Default: print top-20 to stdout for a quick eyeball.
        print(f"{'samples':>10}  {'event_type':<10}  {'event':<24}  {'queryid':<10}  query")
        print("-" * 110)
        for key, count in folded[:20]:
            parts = key.split(";")
            et = parts[0] if len(parts) > 0 else ""
            ev = parts[1] if len(parts) > 1 else ""
            qid = parts[2] if len(parts) > 2 else ""
            q = parts[3] if len(parts) > 3 else ""
            print(f"{count:>10}  {et:<10}  {ev:<24}  {qid:<10}  {q}")


if __name__ == "__main__":
    main()
