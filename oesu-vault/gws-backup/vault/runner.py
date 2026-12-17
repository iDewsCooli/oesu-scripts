"""The nightly pipeline.

For every Drive target (a user's My Drive or a Shared Drive):

  1. LIST    rclone lsjson with Drive md5 hashes. Nothing is downloaded yet.
  2. COMPARE against the last CLEAN listing (change tracking).
  3. GATE    if the change set looks like ransomware or mass deletion, the
             target is quarantined and NOT synced. Staging keeps the last
             clean copy, so no encrypted file reaches the backup.
  4. SYNC    rclone sync into staging; files it overwrites or deletes are
             parked in a pending folder for this run.
  5. VERIFY  magic-byte check of the files that changed. Too many failures:
             roll the target back from the pending folder and quarantine it.
  6. COMMIT  save the listing as the new clean baseline, drop the pending copy.

Then Gmail (GYB, add-only) for the accounts in scope, then one kopia
snapshot of staging to Backblaze B2 with Object Lock. Each snapshot is a
point in time nobody can delete during the lock period, tagged clean or not.
"""

from __future__ import annotations

import json
import logging
import os
import shutil
import socket
import time
from contextlib import contextmanager
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass, field
from datetime import datetime, timezone

from . import detect, google_dir, tools
from .state import State

log = logging.getLogger("vault")


@dataclass
class Target:
    kind: str           # "drive" (My Drive), "shared" (Shared Drive) or "gmail"
    key: str            # email, or shared drive id
    label: str          # what people read in reports
    student: bool = False

    @property
    def folder(self) -> str:
        return f"{self.kind}/{self.key}"


@dataclass
class Result:
    target: Target
    verdict: str        # clean | baseline | suspect | rolled_back | skipped | error
    counts: dict = field(default_factory=dict)
    reasons: list = field(default_factory=list)


def discover(cfg) -> list[Target]:
    scope = cfg["scope"]
    targets: list[Target] = []
    for u in google_dir.list_users(cfg):
        student = google_dir.is_student(cfg, u)
        if student and not scope.get("students", True):
            continue
        targets.append(Target("drive", u["email"], u["email"], student))
        gmail_rule = scope.get("gmail", {"staff": True, "students": False})
        if gmail_rule.get("students" if student else "staff", False):
            targets.append(Target("gmail", u["email"], u["email"], student))
    if scope.get("shared_drives", True):
        for d in google_dir.list_shared_drives(cfg):
            targets.append(Target("shared", d["id"], f"Shared Drive: {d['name']}"))
    # Staff and Shared Drives first, students last, so a short night protects the most important data.
    targets.sort(key=lambda t: (t.student, t.kind == "gmail", t.label))
    return targets


def _move_back(pending_root: str, dest_root: str) -> int:
    """Return every file rclone parked in pending to where it was."""
    moved = 0
    for dirpath, _, files in os.walk(pending_root):
        for name in files:
            src = os.path.join(dirpath, name)
            rel = os.path.relpath(src, pending_root)
            dst = os.path.join(dest_root, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            os.replace(src, dst)
            moved += 1
    return moved


def process_drive(cfg, state: State, run_id: str, t: Target, force: bool = False) -> Result:
    staging = os.path.join(cfg.path("staging"), t.folder)
    pending = os.path.join(cfg.path("pending"), run_id, t.folder)
    quarantine = os.path.join(cfg.path("quarantine"), run_id, t.folder)
    flags = tools.drive_flags(cfg, user=t.key if t.kind == "drive" else None,
                              shared_drive_id=t.key if t.kind == "shared" else None)

    if state.is_quarantined(t.key) and not force:
        return Result(t, "skipped", reasons=["quarantined; release it after review"])

    # 1-2. list and compare with the last clean baseline
    listing = tools.drive_list(cfg, flags)
    new = {i["Path"]: detect.Entry.from_lsjson(i) for i in listing}
    prev_items = state.load_manifest(t.key, t.kind)
    prev = {i["Path"]: detect.Entry.from_lsjson(i) for i in (prev_items or [])}
    d = detect.diff(prev, new)
    v = detect.assess(d, cfg["detection"])

    # 3. gate before anything is downloaded
    if v.suspect and not force:
        os.makedirs(quarantine, exist_ok=True)
        with open(os.path.join(quarantine, "suspect-listing.json"), "w", encoding="utf-8") as fh:
            json.dump({"diff": d.counts(), "reasons": v.reasons, "ransom_names": d.ransom_names[:200],
                       "ext_changed": d.ext_changed[:200], "modified_sample": d.modified[:200],
                       "deleted_sample": d.deleted[:200]}, fh, indent=1)
        state.quarantine(t.key, run_id, v.reasons)
        return Result(t, "suspect", d.counts(), v.reasons)

    # 4. sync with a pending copy of everything replaced or deleted
    os.makedirs(staging, exist_ok=True)
    tools.drive_sync(cfg, flags, staging, pending)

    # 5. verify the changed files really are what their names say
    changed = d.added + d.modified + [new_p for _, new_p in d.renamed]
    rules = cfg["detection"]
    bad = detect.magic_failures(staging, changed, int(rules.get("magic_sample", 200)))
    if len(bad) > int(rules.get("magic_fail_max", 10)) and not force:
        os.makedirs(quarantine, exist_ok=True)
        for rel in changed:  # keep the suspicious new versions for forensics, out of the backup
            src = os.path.join(staging, rel)
            if os.path.exists(src):
                dst = os.path.join(quarantine, "files", rel)
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                shutil.move(src, dst)
        restored = _move_back(pending, staging)
        reasons = [f"{len(bad)} changed files fail the file-type check, e.g. {bad[0]}",
                   f"rolled back {restored} files to the last clean copy"]
        state.quarantine(t.key, run_id, reasons)
        return Result(t, "rolled_back", d.counts(), reasons)

    # 6. commit the new clean baseline
    state.save_manifest(t.key, t.kind, listing)
    shutil.rmtree(pending, ignore_errors=True)
    return Result(t, "baseline" if prev_items is None else "clean", d.counts(), v.reasons)


def process_gmail(cfg, state: State, run_id: str, t: Target) -> Result:
    folder = os.path.join(cfg.path("staging"), t.folder)
    os.makedirs(folder, exist_ok=True)
    tools.gmail_backup(cfg, t.key, folder)
    return Result(t, "clean")


@contextmanager
def run_lock(cfg, stale_hours: float = 36):
    """One runner at a time across servers sharing the staging folder (QNAP NFS).

    The lock file lives in the shared staging folder, so the standby server
    refuses to start while the primary is mid-run. A lock older than
    stale_hours is treated as left behind by a crashed server.
    """
    path = os.path.join(cfg.path("staging"), ".vault-run.lock")
    me = f"{socket.gethostname()} pid {os.getpid()} since {datetime.now(timezone.utc).isoformat()}"
    try:
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
    except FileExistsError:
        age_h = (time.time() - os.path.getmtime(path)) / 3600
        holder = open(path, encoding="utf-8").read().strip()
        if age_h < stale_hours:
            raise SystemExit(f"another run holds the lock ({holder}, {age_h:.1f} h old); not starting")
        log.warning("removing stale lock (%s, %.1f h old)", holder, age_h)
        os.remove(path)
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(me + "\n")
    try:
        yield
    finally:
        try:
            os.remove(path)
        except FileNotFoundError:
            pass


def run_all(cfg, only: list[str] | None = None, force: bool = False, snapshot: bool = True) -> dict:
    state = State(cfg.path("state"))
    run_id = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    state.start_run(run_id)
    targets = discover(cfg)
    if only:
        wanted = {o.lower() for o in only}
        targets = [t for t in targets if t.key.lower() in wanted or t.label.lower() in wanted]
    log.info("run %s: %d targets", run_id, len(targets))

    results: list[Result] = []

    def work(t: Target) -> Result:
        try:
            if t.kind == "gmail":
                return process_gmail(cfg, state, run_id, t)
            return process_drive(cfg, state, run_id, t, force=force)
        except Exception as exc:  # one bad account must not stop the night
            log.exception("target %s failed", t.label)
            return Result(t, "error", reasons=[str(exc)[:500]])

    with ThreadPoolExecutor(max_workers=int(cfg["concurrency"])) as pool:
        futures = [pool.submit(work, t) for t in targets]
        for f in as_completed(futures):
            r = f.result()
            results.append(r)
            state.record_target(run_id, r.target.key, r.target.kind, r.verdict, r.counts, r.reasons)
            log.info("%-60s %s %s", r.target.label, r.verdict, "; ".join(r.reasons))

    flagged = [r for r in results if r.verdict in ("suspect", "rolled_back")]
    errors = [r for r in results if r.verdict == "error"]

    # Staging holds only clean data (flagged targets were never synced or were rolled back),
    # so the snapshot is a clean restore point even on a night something was flagged.
    snap_id = None
    if snapshot:
        tags = {"run": run_id, "status": "clean", "flagged": str(len(flagged)), "errors": str(len(errors))}
        desc = f"OESU Vault run {run_id}: {len(results)} targets, {len(flagged)} quarantined, {len(errors)} errors"
        snap_id = tools.kopia_snapshot(cfg, cfg.path("staging"), tags, desc)

    summary = {
        "run_id": run_id, "targets": len(results), "snapshot_id": snap_id,
        "verdicts": {k: sum(1 for r in results if r.verdict == k)
                     for k in ("baseline", "clean", "suspect", "rolled_back", "skipped", "error")},
        "flagged": [{"target": r.target.label, "verdict": r.verdict, "reasons": r.reasons, "counts": r.counts}
                    for r in flagged],
        "errors": [{"target": r.target.label, "reason": r.reasons[0] if r.reasons else ""} for r in errors],
    }
    status = "ok" if not errors else "partial"
    state.finish_run(run_id, status, snap_id, clean=snap_id is not None, summary=summary)

    # The small state folder (run history, clean baselines, quarantine list) goes
    # offsite too, so a standby server or a rebuilt one can recover it from B2.
    if snapshot:
        try:
            summary["state_snapshot_id"] = tools.kopia_snapshot(
                cfg, cfg.path("state"), {"run": run_id, "kind": "state"}, f"OESU Vault state after {run_id}")
        except Exception:
            log.exception("state snapshot failed")
    with open(os.path.join(cfg.path("logs"), f"run-{run_id}.json"), "w", encoding="utf-8") as fh:
        json.dump(summary, fh, indent=1)
    return summary
