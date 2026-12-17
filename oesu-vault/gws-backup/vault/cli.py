"""OESU Vault command line.

  vault discover              list what would be backed up (accounts, Shared Drives)
  vault run [--only X ...]    nightly backup: list, compare, gate, sync, verify, snapshot
  vault status [--json]       recent runs, quarantined accounts, last clean snapshot
  vault release TARGET        clear a quarantine after a person has reviewed it
  vault recover-state         rebuild run history and baselines from B2 (standby or new server)
  vault restore-plan ...      show the restore for an account from before an incident
  vault restore ... --execute run that restore into a new folder (never overwrites)
"""

from __future__ import annotations

import argparse
import json
import logging
import os
import sys

from . import config, report, restore, runner
from .state import State


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="vault", description="OESU Vault: Google Workspace backup")
    ap.add_argument("--config", default=os.environ.get("VAULT_CONFIG", "/etc/oesu-vault/config.yaml"))
    ap.add_argument("-v", "--verbose", action="store_true")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("discover")
    sub.add_parser("recover-state")
    r = sub.add_parser("run")
    r.add_argument("--only", nargs="*", help="limit to these emails or Shared Drive ids (pilot)")
    r.add_argument("--force", action="store_true", help="sync even if flagged (only after review)")
    r.add_argument("--no-snapshot", action="store_true")
    s = sub.add_parser("status")
    s.add_argument("--json", action="store_true")
    rel = sub.add_parser("release")
    rel.add_argument("target")
    rel.add_argument("--by", required=True)
    rel.add_argument("--note", required=True)
    for name in ("restore-plan", "restore"):
        p = sub.add_parser(name)
        p.add_argument("--kind", choices=["drive", "shared"], default="drive")
        p.add_argument("--target", required=True, help="user email or Shared Drive id")
        p.add_argument("--before", required=True, help="UTC time just before the incident, e.g. 2026-12-10T13:00")
        p.add_argument("--path", default="", help="only this folder inside the drive")
        if name == "restore":
            p.add_argument("--execute", action="store_true", help="without this, only print the plan")

    a = ap.parse_args(argv)
    logging.basicConfig(level=logging.DEBUG if a.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s")
    cfg = config.load(a.config)

    if a.cmd == "discover":
        ts = runner.discover(cfg)
        for t in ts:
            print(f"{t.kind:7} {'student' if t.student else 'staff  '} {t.label}")
        print(f"{len(ts)} targets")
    elif a.cmd == "run":
        with runner.run_lock(cfg):
            summary = runner.run_all(cfg, only=a.only, force=a.force, snapshot=not a.no_snapshot)
        report.publish(cfg, summary)
        print(json.dumps(summary, indent=1))
        return 0 if summary.get("snapshot_id") or a.no_snapshot else 2
    elif a.cmd == "recover-state":
        from . import tools
        state_dir = cfg.path("state")
        if os.path.exists(os.path.join(state_dir, "vault.db")):
            raise SystemExit(f"{state_dir} already has state; move it aside first")
        snap = tools.kopia_latest_with_tag(cfg, state_dir, "kind:state")
        if not snap:
            raise SystemExit("no state snapshot found in the repository")
        tools.kopia_restore(cfg, snap, "", state_dir)
        print(f"state restored from snapshot {snap}")
    elif a.cmd == "status":
        st = State(cfg.path("state"))
        data = {"runs": st.recent_runs(), "quarantined": st.quarantined()}
        if a.json:
            print(json.dumps(data, indent=1))
        else:
            for r_ in data["runs"]:
                print(f"{r_['id']}  {r_['status'] or '':8} clean={r_['clean']}  snapshot={r_['snapshot_id']}")
            print("Quarantined:" if data["quarantined"] else "Quarantined: none")
            for q in data["quarantined"]:
                print(f"  {q['target']} since {q['since']}: {'; '.join(q['reasons'])}")
    elif a.cmd == "release":
        st = State(cfg.path("state"))
        ok = st.release(a.target, a.by, a.note)
        print("released" if ok else "not quarantined")
        if ok:  # retire the old baseline so the reviewed state is accepted, not flagged again
            for kind in ("drive", "shared"):
                mp = st.manifest_path(a.target, kind)
                if os.path.exists(mp):
                    os.replace(mp, mp.replace(".json", f".released-{a.by}.json"))
        print("Next run will take the CURRENT state as the new clean baseline. If the account was"
              " encrypted, restore it first, then release.")
    elif a.cmd in ("restore-plan", "restore"):
        p = restore.plan(cfg, a.kind, a.target, a.before, a.path)
        print(f"Snapshot {p['snapshot']['snapshot_id']} from run {p['snapshot']['run_id']} ({p['snapshot']['started']})")
        print(f"  1. kopia restore {p['inner_path']} -> {p['local']}")
        print(f"  2. upload into '{p['upload_to'][len(':drive:'):]}' in {a.target} (existing files untouched)")
        if a.cmd == "restore" and a.execute:
            restore.execute(cfg, p)
            print("restore complete")
        elif a.cmd == "restore":
            print("dry run: add --execute to perform it")
    return 0


if __name__ == "__main__":
    sys.exit(main())
