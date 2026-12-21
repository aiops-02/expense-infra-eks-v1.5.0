"""SQLite state on the PVC (spec §4.2 restart safety). All timestamps are UTC ISO-8601 strings.

One process, one connection, guarded by a lock: the agent is a single replica (Recreate)."""

from __future__ import annotations

import json
import sqlite3
import threading
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Any

ACTIVE_STATES = ("COLLECTING", "INVESTIGATING", "MONITORING", "FOLLOW_UP_COLLECTING", "FOLLOW_UP_INVESTIGATING")

SCHEMA = """
CREATE TABLE IF NOT EXISTS incidents (
  id TEXT PRIMARY KEY,
  state TEXT NOT NULL,
  status TEXT NOT NULL,
  severity TEXT NOT NULL DEFAULT 'none',
  title TEXT NOT NULL DEFAULT '',
  opened_at TEXT NOT NULL,
  collect_until TEXT,
  rca_posted_at TEXT,
  watch_until TEXT,
  closed_at TEXT,
  followups INTEGER NOT NULL DEFAULT 0,
  path TEXT,
  rca_json TEXT,
  followups_json TEXT NOT NULL DEFAULT '[]',
  model TEXT,
  parent_id TEXT,
  slack_ts TEXT,                           -- the incident's Slack root message (thread); 'webhook' = no thread
  slack_cursor INTEGER NOT NULL DEFAULT 0  -- last timeline rowid already posted to the thread
);
CREATE TABLE IF NOT EXISTS alerts (
  fingerprint TEXT NOT NULL,
  starts_at TEXT NOT NULL,
  incident_id TEXT,
  alertname TEXT NOT NULL,
  status TEXT NOT NULL,
  severity TEXT NOT NULL DEFAULT 'none',
  namespace TEXT NOT NULL DEFAULT '',
  labels TEXT NOT NULL,
  annotations TEXT NOT NULL,
  received_at TEXT NOT NULL,
  ends_at TEXT,
  pending INTEGER NOT NULL DEFAULT 1,      -- 1 = not yet covered by an investigation
  PRIMARY KEY (fingerprint, starts_at)
);
CREATE TABLE IF NOT EXISTS timeline (
  incident_id TEXT NOT NULL, ts TEXT NOT NULL, event TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS evidence (
  incident_id TEXT NOT NULL, ts TEXT NOT NULL, tool TEXT NOT NULL, args TEXT NOT NULL,
  duration_ms INTEGER NOT NULL, size INTEGER NOT NULL, error TEXT
);
CREATE TABLE IF NOT EXISTS sent (
  incident_id TEXT NOT NULL, kind TEXT NOT NULL, ts TEXT NOT NULL, PRIMARY KEY (incident_id, kind)
);
CREATE TABLE IF NOT EXISTS counters (name TEXT PRIMARY KEY, value INTEGER NOT NULL);
"""

# Columns added after 1.0: (table, column, definition). Applied on start to databases created earlier.
MIGRATIONS = [
    ("incidents", "slack_ts", "TEXT"),
    ("incidents", "slack_cursor", "INTEGER NOT NULL DEFAULT 0"),
]


def iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse(ts: str | None) -> datetime | None:
    if not ts:
        return None
    return datetime.fromisoformat(ts.replace("Z", "+00:00"))


@dataclass
class Incident:
    id: str
    state: str
    status: str
    severity: str
    title: str
    opened_at: str
    collect_until: str | None = None
    rca_posted_at: str | None = None
    watch_until: str | None = None
    closed_at: str | None = None
    followups: int = 0
    path: str | None = None
    rca_json: str | None = None
    followups_json: str = "[]"
    model: str | None = None
    parent_id: str | None = None
    slack_ts: str | None = None
    slack_cursor: int = 0

    @property
    def rca(self) -> dict[str, Any] | None:
        return json.loads(self.rca_json) if self.rca_json else None

    @property
    def followup_list(self) -> list[dict[str, Any]]:
        return json.loads(self.followups_json or "[]")


@dataclass
class Alert:
    fingerprint: str
    starts_at: str
    alertname: str
    status: str
    severity: str
    namespace: str
    labels: dict[str, str]
    annotations: dict[str, str]
    received_at: str
    ends_at: str | None = None
    incident_id: str | None = None
    pending: int = 1
    extra: dict[str, Any] = field(default_factory=dict)


SEVERITY_RANK = {"critical": 3, "warning": 2, "info": 1, "none": 0}


class Store:
    def __init__(self, path: str) -> None:
        self._lock = threading.RLock()
        self._db = sqlite3.connect(path, check_same_thread=False, isolation_level=None)
        self._db.row_factory = sqlite3.Row
        self._db.execute("PRAGMA journal_mode=WAL")
        self._db.executescript(SCHEMA)
        for table, col, definition in MIGRATIONS:
            cols = {r[1] for r in self._db.execute(f"PRAGMA table_info({table})")}
            if col not in cols:
                self._db.execute(f"ALTER TABLE {table} ADD COLUMN {col} {definition}")

    def ping(self) -> bool:
        with self._lock:
            return self._db.execute("SELECT 1").fetchone()[0] == 1

    # ---- counters / budget
    def next_incident_id(self, now: datetime) -> str:
        day = now.strftime("%Y%m%d")
        with self._lock:
            self._db.execute(
                "INSERT INTO counters(name, value) VALUES (?, 1) ON CONFLICT(name) DO UPDATE SET value = value + 1",
                (f"inc-{day}",),
            )
            n = self._db.execute("SELECT value FROM counters WHERE name = ?", (f"inc-{day}",)).fetchone()[0]
        return f"INC-{day}-{n:03d}"

    def add_tokens(self, now: datetime, n: int) -> int:
        key = f"tokens-{now.strftime('%Y%m%d')}"
        with self._lock:
            self._db.execute(
                "INSERT INTO counters(name, value) VALUES (?, ?) ON CONFLICT(name) DO UPDATE SET value = value + ?",
                (key, n, n),
            )
            return self._db.execute("SELECT value FROM counters WHERE name = ?", (key,)).fetchone()[0]

    def tokens_today(self, now: datetime) -> int:
        with self._lock:
            row = self._db.execute(
                "SELECT value FROM counters WHERE name = ?", (f"tokens-{now.strftime('%Y%m%d')}",)
            ).fetchone()
        return row[0] if row else 0

    # ---- incidents
    def create_incident(self, inc: Incident) -> None:
        with self._lock:
            self._db.execute(
                "INSERT INTO incidents(id, state, status, severity, title, opened_at, collect_until, parent_id)"
                " VALUES (?,?,?,?,?,?,?,?)",
                (inc.id, inc.state, inc.status, inc.severity, inc.title, inc.opened_at, inc.collect_until,
                 inc.parent_id),
            )

    def update_incident(self, inc_id: str, **fields: Any) -> None:
        if not fields:
            return
        cols = ", ".join(f"{k} = ?" for k in fields)
        with self._lock:
            self._db.execute(f"UPDATE incidents SET {cols} WHERE id = ?", (*fields.values(), inc_id))

    def get_incident(self, inc_id: str) -> Incident | None:
        with self._lock:
            row = self._db.execute("SELECT * FROM incidents WHERE id = ?", (inc_id,)).fetchone()
        return Incident(**dict(row)) if row else None

    def active_incidents(self) -> list[Incident]:
        q = f"SELECT * FROM incidents WHERE state IN ({','.join('?' * len(ACTIVE_STATES))}) ORDER BY opened_at"
        with self._lock:
            return [Incident(**dict(r)) for r in self._db.execute(q, ACTIVE_STATES).fetchall()]

    # ---- alerts
    def get_alert(self, fingerprint: str, starts_at: str) -> Alert | None:
        with self._lock:
            row = self._db.execute(
                "SELECT * FROM alerts WHERE fingerprint = ? AND starts_at = ?", (fingerprint, starts_at)
            ).fetchone()
        return self._alert(row) if row else None

    def insert_alert(self, a: Alert) -> None:
        with self._lock:
            self._db.execute(
                "INSERT INTO alerts(fingerprint, starts_at, incident_id, alertname, status, severity, namespace,"
                " labels, annotations, received_at, ends_at, pending) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
                (a.fingerprint, a.starts_at, a.incident_id, a.alertname, a.status, a.severity, a.namespace,
                 json.dumps(a.labels, sort_keys=True), json.dumps(a.annotations, sort_keys=True), a.received_at,
                 a.ends_at, a.pending),
            )

    def update_alert(self, fingerprint: str, starts_at: str, **fields: Any) -> None:
        cols = ", ".join(f"{k} = ?" for k in fields)
        with self._lock:
            self._db.execute(
                f"UPDATE alerts SET {cols} WHERE fingerprint = ? AND starts_at = ?",
                (*fields.values(), fingerprint, starts_at),
            )

    def alerts_for(self, inc_id: str, *, pending: bool | None = None) -> list[Alert]:
        q = "SELECT * FROM alerts WHERE incident_id = ?"
        args: list[Any] = [inc_id]
        if pending is not None:
            q += " AND pending = ?"
            args.append(1 if pending else 0)
        q += " ORDER BY starts_at, alertname"
        with self._lock:
            return [self._alert(r) for r in self._db.execute(q, args).fetchall()]

    def mark_alerts_covered(self, inc_id: str) -> None:
        with self._lock:
            self._db.execute("UPDATE alerts SET pending = 0 WHERE incident_id = ?", (inc_id,))

    def move_alerts(self, keys: list[tuple[str, str]], new_inc: str) -> None:
        with self._lock:
            for fp, sa in keys:
                self._db.execute(
                    "UPDATE alerts SET incident_id = ?, pending = 1 WHERE fingerprint = ? AND starts_at = ?",
                    (new_inc, fp, sa),
                )

    @staticmethod
    def _alert(row: sqlite3.Row) -> Alert:
        d = dict(row)
        d["labels"] = json.loads(d["labels"])
        d["annotations"] = json.loads(d["annotations"])
        return Alert(**d)

    # ---- timeline / evidence / sent
    def add_timeline(self, inc_id: str, ts: str, event: str) -> None:
        with self._lock:
            self._db.execute("INSERT INTO timeline VALUES (?,?,?)", (inc_id, ts, event))

    def timeline(self, inc_id: str) -> list[tuple[str, str]]:
        with self._lock:
            rows = self._db.execute(
                "SELECT ts, event FROM timeline WHERE incident_id = ? ORDER BY ts, rowid", (inc_id,)
            ).fetchall()
        return [(r[0], r[1]) for r in rows]

    def timeline_since(self, inc_id: str, rowid: int) -> list[tuple[int, str, str]]:
        """(rowid, ts, event) after rowid: what the Slack thread has not seen yet."""
        with self._lock:
            rows = self._db.execute(
                "SELECT rowid, ts, event FROM timeline WHERE incident_id = ? AND rowid > ? ORDER BY rowid",
                (inc_id, rowid)).fetchall()
        return [(r[0], r[1], r[2]) for r in rows]

    def add_evidence(self, inc_id: str, ts: str, tool: str, args: dict[str, Any], duration_ms: int, size: int,
                     error: str | None) -> None:
        with self._lock:
            self._db.execute(
                "INSERT INTO evidence VALUES (?,?,?,?,?,?,?)",
                (inc_id, ts, tool, json.dumps(args, sort_keys=True), duration_ms, size, error),
            )

    def evidence(self, inc_id: str) -> list[dict[str, Any]]:
        with self._lock:
            rows = self._db.execute("SELECT * FROM evidence WHERE incident_id = ? ORDER BY ts, rowid",
                                    (inc_id,)).fetchall()
        return [dict(r) for r in rows]

    def mark_sent(self, inc_id: str, kind: str, ts: str) -> bool:
        """True the first time (inc_id, kind) is marked: makes Slack posts idempotent across restarts."""
        with self._lock:
            cur = self._db.execute("INSERT OR IGNORE INTO sent VALUES (?,?,?)", (inc_id, kind, ts))
            return cur.rowcount == 1

    def was_sent(self, inc_id: str, kind: str) -> bool:
        with self._lock:
            return self._db.execute("SELECT 1 FROM sent WHERE incident_id = ? AND kind = ?",
                                    (inc_id, kind)).fetchone() is not None
