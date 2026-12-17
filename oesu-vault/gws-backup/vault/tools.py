"""Thin wrappers around the external tools: rclone, GYB and kopia."""

from __future__ import annotations

import json
import logging
import subprocess

log = logging.getLogger("vault")


def run(cmd: list[str], timeout: int | None = None, check: bool = True) -> subprocess.CompletedProcess:
    # Never log secrets: none of the commands below carry them on the command line.
    log.debug("exec: %s", " ".join(cmd))
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    if check and p.returncode != 0:
        raise RuntimeError(f"{cmd[0]} exited {p.returncode}: {p.stderr.strip()[-2000:]}")
    return p


# ---------------------------------------------------------------- rclone (Drive)

def drive_flags(cfg, *, user: str | None = None, shared_drive_id: str | None = None,
                write: bool = False) -> list[str]:
    """Flags for rclone's on-the-fly ':drive:' remote, no rclone.conf needed."""
    rc = cfg["rclone"]
    # Restores use a SEPARATE service account with write scope, whose key stays
    # off the server until a restore is needed. The nightly account can only read.
    sa = cfg.get("restore_service_account_file") if write else None
    flags = [
        "--drive-service-account-file", sa or cfg["service_account_file"],
        "--drive-scope", "drive" if write else "drive.readonly",
        "--drive-export-formats", rc.get("export_formats", "docx,xlsx,pptx,svg"),
        "--drive-skip-shortcuts",
        "--drive-acknowledge-abuse",
        "--tpslimit", str(rc.get("tpslimit", 10)),
    ]
    if write:
        flags += ["--drive-import-formats", rc.get("import_formats", "docx,xlsx,pptx")]
    if shared_drive_id:
        flags += ["--drive-team-drive", shared_drive_id, "--drive-impersonate", cfg["admin_subject"]]
    elif user:
        flags += ["--drive-impersonate", user]
    return flags


def drive_list(cfg, flags: list[str]) -> list[dict]:
    """Full recursive listing with Drive md5 hashes, without downloading anything."""
    cmd = ["rclone", "lsjson", ":drive:", "-R", "--files-only", "--hash", "--no-mimetype"] + flags
    if cfg["rclone"].get("capture_permissions", True):
        cmd += ["--metadata", "--drive-metadata-permissions", "read"]
    out = run(cmd, timeout=6 * 3600).stdout
    return json.loads(out or "[]")


def drive_sync(cfg, flags: list[str], dest: str, backup_dir: str) -> None:
    """Mirror Drive to staging. Anything rclone would overwrite or delete is
    moved into backup_dir first, so a run can be rolled back."""
    rc = cfg["rclone"]
    cmd = ["rclone", "sync", ":drive:", dest, "--backup-dir", backup_dir,
           "--transfers", str(rc.get("transfers", 8)), "--checkers", str(rc.get("checkers", 16)),
           "--fast-list", "--use-json-log", "--stats", "0"] + flags + list(rc.get("extra_args", []))
    run(cmd, timeout=24 * 3600)


# ---------------------------------------------------------------- GYB (Gmail)

def gmail_backup(cfg, user: str, folder: str) -> None:
    """Incremental Gmail backup. GYB only adds messages, so mail deleted in
    Gmail stays in the backup."""
    cmd = [cfg.get("gyb_path", "gyb"), "--email", user, "--action", "backup",
           "--local-folder", folder, "--service-account"]
    if cfg.get("gyb_config_folder"):
        cmd += ["--config-folder", cfg["gyb_config_folder"]]
    run(cmd, timeout=12 * 3600)


# ---------------------------------------------------------------- kopia (offsite, immutable)

def kopia(cfg, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    k = cfg["kopia"]
    return run(["kopia", "--config-file", k["config_file"], "--password-file", k["password_file"], *args],
               check=check)


def kopia_snapshot(cfg, source: str, tags: dict[str, str], description: str) -> str:
    args = ["snapshot", "create", source, "--description", description, "--json"]
    for k, v in tags.items():
        args += ["--tags", f"{k}:{v}"]
    out = kopia(cfg, *args).stdout
    data = json.loads(out.strip().splitlines()[-1])
    return data.get("id") or data.get("rootEntry", {}).get("obj", "")


def kopia_restore(cfg, snapshot_id: str, subpath: str, dest: str) -> None:
    kopia(cfg, "snapshot", "restore", f"{snapshot_id}/{subpath}".rstrip("/"), dest)


def kopia_latest_with_tag(cfg, source: str, tag: str) -> str | None:
    """Newest snapshot id of `source` carrying tag `key:value` (VERIFY JSON field names on first use)."""
    out = kopia(cfg, "snapshot", "list", source, "--json").stdout
    key, _, value = tag.partition(":")
    snaps = [s for s in json.loads(out or "[]") if (s.get("tags") or {}).get(f"tag:{key}", (s.get("tags") or {}).get(key)) == value]
    snaps.sort(key=lambda s: s.get("startTime", ""))
    return snaps[-1]["id"] if snaps else None
