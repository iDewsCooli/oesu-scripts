"""Write run results to the OESU Backup Status sheet and email alerts."""

from __future__ import annotations

import logging

from . import google_dir

log = logging.getLogger("vault")


def publish(cfg, summary: dict) -> None:
    v = summary["verdicts"]
    try:
        google_dir.append_rows(cfg, "Runs", [[
            summary["run_id"], summary["targets"], v.get("baseline", 0) + v.get("clean", 0),
            v.get("suspect", 0) + v.get("rolled_back", 0), v.get("skipped", 0), v.get("error", 0),
            summary.get("snapshot_id") or "NO SNAPSHOT",
        ]])
        google_dir.append_rows(cfg, "Flagged", [
            [summary["run_id"], f["target"], f["verdict"], " | ".join(f["reasons"]), "", ""]
            for f in summary["flagged"]])
    except Exception:
        log.exception("could not write to the status sheet")

    problems = summary["flagged"] or summary["errors"] or not summary.get("snapshot_id")
    if not problems:
        return
    lines = [f"OESU Vault run {summary['run_id']}", ""]
    if summary["flagged"]:
        lines.append("QUARANTINED (not backed up tonight; last clean copy kept):")
        for f in summary["flagged"]:
            lines.append(f"  - {f['target']}: {f['verdict']}: {'; '.join(f['reasons'])}")
        lines += ["", "Check these accounts now. A flagged account can mean ransomware on a",
                  "computer syncing with Drive, a compromised account, or a legitimate bulk job.",
                  "After review: vault release <target> --by <name> --note <why>", ""]
    if summary["errors"]:
        lines.append(f"ERRORS ({len(summary['errors'])}):")
        lines += [f"  - {e['target']}: {e['reason']}" for e in summary["errors"][:50]]
        lines.append("")
    if not summary.get("snapshot_id"):
        lines.append("NO OFFSITE SNAPSHOT WAS TAKEN. Check kopia and the Backblaze bucket.")
    subject = (f"OESU Vault: {len(summary['flagged'])} account(s) quarantined" if summary["flagged"]
               else f"OESU Vault: run {summary['run_id']} needs attention")
    try:
        google_dir.send_alert(cfg, subject, "\n".join(lines))
    except Exception:
        log.exception("could not send the alert email")
