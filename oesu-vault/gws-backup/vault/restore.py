"""Restore from a point in time that predates the attack.

Never restores over a person's live files: content comes back into a new
folder named "OESU Vault restore <date>" in their My Drive (or the Shared
Drive), so nothing current is overwritten and the user can compare.
Default is a dry run that prints the plan.
"""

from __future__ import annotations

import os
from datetime import datetime

from . import tools
from .state import State


def pick_snapshot(cfg, before: str) -> dict | None:
    """Latest clean snapshot taken before `before` (ISO date or datetime, UTC)."""
    when = datetime.fromisoformat(before.replace("Z", "")).strftime("%Y-%m-%dT%H:%M:%SZ")
    snaps = State(cfg.path("state")).clean_snapshots_before(when)
    return snaps[0] if snaps else None


def plan(cfg, kind: str, key: str, before: str, subpath: str = "") -> dict:
    snap = pick_snapshot(cfg, before)
    if not snap:
        raise SystemExit(f"no clean snapshot before {before}")
    stamp = snap["started"][:10]
    local = os.path.join(cfg.path("restore"), f"{kind}-{key}-{snap['run_id']}".replace("@", "_at_"))
    inner = f"{kind}/{key}" + (f"/{subpath.strip('/')}" if subpath else "")
    dest_folder = f"OESU Vault restore {stamp}"
    flags = tools.drive_flags(cfg, user=key if kind == "drive" else None,
                              shared_drive_id=key if kind == "shared" else None, write=True)
    return {
        "snapshot": snap, "inner_path": inner, "local": local,
        "upload_to": f":drive:{dest_folder}", "flags": flags,
    }


def execute(cfg, p: dict) -> None:
    tools.kopia_restore(cfg, p["snapshot"]["snapshot_id"], p["inner_path"], p["local"])
    tools.run(["rclone", "copy", p["local"], p["upload_to"], "--transfers", "4"] + p["flags"],
              timeout=48 * 3600)
