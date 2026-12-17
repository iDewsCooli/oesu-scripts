"""Run history, per-target results, quarantine list and snapshot index (SQLite)."""

from __future__ import annotations

import json
import os
import sqlite3
from datetime import datetime, timezone

SCHEMA = """
CREATE TABLE IF NOT EXISTS runs (
  id TEXT PRIMARY KEY, started TEXT, finished TEXT, status TEXT,
  snapshot_id TEXT, clean INTEGER, summary TEXT);
CREATE TABLE IF NOT EXISTS target_runs (
  run_id TEXT, target TEXT, kind TEXT, verdict TEXT, counts TEXT, reasons TEXT,
  PRIMARY KEY (run_id, target, kind));
CREATE TABLE IF NOT EXISTS quarantine (
  target TEXT PRIMARY KEY, since TEXT, run_id TEXT, reasons TEXT);
CREATE TABLE IF NOT EXISTS quarantine_history (
  target TEXT, since TEXT, run_id TEXT, reasons TEXT, released TEXT, released_by TEXT, note TEXT);
"""


def now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class State:
    def __init__(self, state_dir: str):
        os.makedirs(state_dir, exist_ok=True)
        self.dir = state_dir
        self.db = sqlite3.connect(os.path.join(state_dir, "vault.db"), check_same_thread=False)
        self.db.executescript(SCHEMA)

    # ---- manifests: last CLEAN listing per target, the baseline for change tracking
    def manifest_path(self, target: str, kind: str) -> str:
        safe = target.replace("@", "_at_").replace("/", "_")
        d = os.path.join(self.dir, "manifests", kind)
        os.makedirs(d, exist_ok=True)
        return os.path.join(d, f"{safe}.json")

    def load_manifest(self, target: str, kind: str) -> list[dict] | None:
        p = self.manifest_path(target, kind)
        if not os.path.exists(p):
            return None
        with open(p, encoding="utf-8") as fh:
            return json.load(fh)

    def save_manifest(self, target: str, kind: str, items: list[dict]) -> None:
        p = self.manifest_path(target, kind)
        tmp = p + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(items, fh)
        os.replace(tmp, p)

    # ---- runs
    def start_run(self, run_id: str) -> None:
        self.db.execute("INSERT INTO runs (id, started, status) VALUES (?, ?, 'running')", (run_id, now()))
        self.db.commit()

    def finish_run(self, run_id: str, status: str, snapshot_id: str | None, clean: bool, summary: dict) -> None:
        self.db.execute(
            "UPDATE runs SET finished=?, status=?, snapshot_id=?, clean=?, summary=? WHERE id=?",
            (now(), status, snapshot_id, int(clean), json.dumps(summary), run_id))
        self.db.commit()

    def record_target(self, run_id, target, kind, verdict, counts, reasons) -> None:
        self.db.execute(
            "INSERT OR REPLACE INTO target_runs VALUES (?, ?, ?, ?, ?, ?)",
            (run_id, target, kind, verdict, json.dumps(counts), json.dumps(reasons)))
        self.db.commit()

    def recent_runs(self, limit=10) -> list[dict]:
        cur = self.db.execute(
            "SELECT id, started, finished, status, snapshot_id, clean FROM runs ORDER BY started DESC LIMIT ?", (limit,))
        cols = [c[0] for c in cur.description]
        return [dict(zip(cols, r)) for r in cur.fetchall()]

    def clean_snapshots_before(self, before_iso: str) -> list[dict]:
        cur = self.db.execute(
            "SELECT id, started, snapshot_id FROM runs WHERE clean=1 AND snapshot_id IS NOT NULL "
            "AND started < ? ORDER BY started DESC", (before_iso,))
        return [{"run_id": r[0], "started": r[1], "snapshot_id": r[2]} for r in cur.fetchall()]

    # ---- quarantine: a flagged target is not synced again until a person releases it
    def quarantine(self, target: str, run_id: str, reasons: list[str]) -> None:
        self.db.execute("INSERT OR IGNORE INTO quarantine VALUES (?, ?, ?, ?)",
                        (target, now(), run_id, json.dumps(reasons)))
        self.db.commit()

    def is_quarantined(self, target: str) -> bool:
        return self.db.execute("SELECT 1 FROM quarantine WHERE target=?", (target,)).fetchone() is not None

    def quarantined(self) -> list[dict]:
        cur = self.db.execute("SELECT target, since, run_id, reasons FROM quarantine ORDER BY since")
        return [{"target": t, "since": s, "run_id": r, "reasons": json.loads(x)} for t, s, r, x in cur.fetchall()]

    def release(self, target: str, who: str, note: str) -> bool:
        row = self.db.execute("SELECT since, run_id, reasons FROM quarantine WHERE target=?", (target,)).fetchone()
        if not row:
            return False
        self.db.execute("INSERT INTO quarantine_history VALUES (?, ?, ?, ?, ?, ?, ?)",
                        (target, row[0], row[1], row[2], now(), who, note))
        self.db.execute("DELETE FROM quarantine WHERE target=?", (target,))
        self.db.commit()
        return True
