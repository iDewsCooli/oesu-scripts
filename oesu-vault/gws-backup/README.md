# OESU Vault: Google Workspace backup worker

Status: **scaffold, version 0.1.0.** Offline tests pass. Not yet run against oesu.org, rclone, GYB or kopia. Items marked VERIFY need checking during the pilot.

## The short version

Every night this container copies every staff and student My Drive, every Shared Drive and staff Gmail out of Google. It then takes a snapshot into Backblaze B2 that is locked for 30 days, so nobody can delete it in that time, including us or an attacker who holds our passwords. Every night also keeps a record of what changed in each account. When an account's changes look like ransomware, the run refuses to bring those files into the backup, quarantines the account and emails the help desk. The last clean copy stays untouched. Restores always come from a snapshot taken before the attack, into a new folder, so nothing live is overwritten.

## How a night works

```
Google Workspace                     Linux Docker host                                 Backblaze B2
(Drive, Shared Drives, Gmail)        /srv/oesu-vault/data                              (Object Lock, Compliance)
        |                                     |                                              |
   1 LIST (no download) ----------> 2 COMPARE with last clean listing                       |
                                     3 GATE: ransomware pattern? -> QUARANTINE, skip sync    |
   4 SYNC changed files ----------->   staging/ (old versions parked in pending/)            |
                                     5 VERIFY file headers; too many bad -> ROLL BACK        |
                                     6 COMMIT new clean baseline                             |
   Gmail (GYB, add-only) ---------->   staging/gmail/                                        |
                                     7 SNAPSHOT staging (kopia, deduplicated) -------------> locked 30 days
                                     8 REPORT to OESU Backup Status sheet + email alert
```

| Rubrik feature | Here |
|---|---|
| Immutable, air-gapped copy | kopia repository in a B2 bucket with Object Lock in Compliance mode; separate Backblaze account |
| Anomaly detection | `vault/detect.py`: mass modify or delete ratios, extension changes, ransom note names, file header (magic byte) check |
| Never back up the infection | Suspect accounts are not synced (step 3) or are rolled back (step 5); every snapshot holds clean data only |
| Clean point-in-time recovery | `vault restore-plan --before <time>` picks the newest clean snapshot before the incident |
| Quorum for risky changes | Quarantine release needs a named person and a note; Object Lock cannot be shortened by anyone |
| Least privilege | Nightly account is read-only; restores use a separate write account whose key stays off the server |
| Early warning in Google | `../drive-ransomware-watch.gs` watches the Drive audit log every 15 minutes |

## Files

| Path | Purpose |
|---|---|
| `vault/detect.py` | change tracking and ransomware rules |
| `vault/runner.py` | the nightly pipeline above |
| `vault/tools.py` | rclone, GYB and kopia calls |
| `vault/google_dir.py` | users, Shared Drives, status sheet, alert email |
| `vault/state.py` | SQLite run history, clean baselines, quarantine list |
| `vault/restore.py`, `vault/cli.py` | restore and the `vault` command |
| `Dockerfile`, `docker-compose.yml` | the container; no published ports, read-only root, unprivileged user |
| `systemd/` | host timer that runs the container nightly at 7:30 PM |
| `tests/` | offline tests with simulated ransomware |

## Setup on the Linux host (pilot)

1. **Host.** Docker Engine with the compose plugin. Staging needs room for a full copy of the data in scope (about 13 TB for everyone, VERIFY in Admin console > Reporting > Storage), plus about 10% for pending. Use the local disks or an NFS mount from the QNAP. `pending` must be on the same filesystem as `staging`.
   ```bash
   sudo mkdir -p /srv/oesu-vault/{secrets,data,kopia,kopia-cache,gyb}
   sudo chown -R 10001:10001 /srv/oesu-vault && sudo chmod 700 /srv/oesu-vault/secrets
   sudo git clone https://github.com/iDewsCooli/oesu-scripts /opt/oesu-vault
   ```
2. **Google service accounts** (Google Cloud project "oesu-vault"):
   - `vault-backup`: domain-wide delegation with these scopes:
     `admin.directory.user.readonly`, `drive.readonly`, `gmail.send` (alerts only), plus the Gmail scopes GYB lists when you run `gyb --action check-service-account` (VERIFY).
   - `vault-restore`: delegation with `drive` only. Download its key only when restoring.
   - Create `vault-admin@oesu.org` (admin_subject) with user read and Shared Drive admin privileges, and `vault-alerts@oesu.org` as the alert sender.
   - Share the OESU Backup Status sheet (tabs `Runs` and `Flagged`) with the vault-backup client email.
3. **Backblaze.** Use a separate account owned by a tech team address with a hardware security key. Create bucket `oesu-vault` with **Object Lock enabled**, then an application key limited to that bucket.
4. **kopia repository**, run once (the key is entered at the prompt, never saved in this repo):
   ```bash
   cd /opt/oesu-vault/oesu-vault/gws-backup && cp config.example.yaml config.yaml   # then edit
   openssl rand -base64 32 | sudo tee /srv/oesu-vault/secrets/kopia-password >/dev/null
   docker compose build
   docker compose run --rm --entrypoint kopia vault repository create s3 \
     --bucket oesu-vault --endpoint s3.us-east-005.backblazeb2.com \
     --access-key <B2 keyID> --secret-access-key <B2 applicationKey> \
     --retention-mode COMPLIANCE --retention-period 30d \
     --password-file /secrets/kopia-password
   docker compose run --rm --entrypoint kopia vault maintenance set --extend-object-locks true
   docker compose run --rm --entrypoint kopia vault policy set --global \
     --keep-latest 14 --keep-daily 30 --keep-weekly 8 --keep-monthly 13 --keep-annual 3
   ```
   Store the kopia password in IT Glue too. Without it the backup cannot be read. VERIFY the endpoint region on the bucket's page.
5. **Pilot run** on the tech team, the business office and one Shared Drive:
   ```bash
   docker compose run --rm vault discover
   docker compose run --rm vault run --only jeff.jamele@oesu.org <shared-drive-id>
   docker compose run --rm vault status
   ```
6. **Schedule:**
   ```bash
   sudo cp systemd/oesu-vault.* /etc/systemd/system/ && sudo systemctl daemon-reload
   sudo systemctl enable --now oesu-vault.timer
   ```
   The first full run takes days to weeks, because Google limits each account. Start it before a school break.

## Two-server layout (primary and standby)

Not a cluster: two Linux Docker hosts cannot vote reliably (split-brain), and a real cluster needs three nodes and more upkeep than the team can carry. Instead:

| | Server A (primary) | Server B (standby) |
|---|---|---|
| Code and config | this repo, `config.yaml` | same repo, same `config.yaml` |
| Secrets | `/srv/oesu-vault/secrets` (copies in IT Glue) | same files |
| Staging (about 13 TB) | QNAP NFS export mounted at `/srv/oesu-vault/data` | the same NFS export |
| State | in staging host's `/data/state`, snapshotted to B2 every night | `vault recover-state` rebuilds it from B2 if A's copy is gone |
| Timer | `oesu-vault.timer` enabled | installed, **disabled** |
| Safety | `run_lock` file in shared staging refuses a second runner | same |

Failover when A is down:

```bash
# on B
docker compose build                       # or pull the image
docker compose run --rm vault status       # works if the QNAP share is intact
docker compose run --rm vault recover-state   # only if state is missing
sudo systemctl enable --now oesu-vault.timer
```

The locked Backblaze snapshots do not depend on either server or the QNAP; losing all three costs time, not data.

## When an account is flagged

1. The email names the account and the reason. Evidence is in `/srv/oesu-vault/data/quarantine/<run>/`.
2. Contain the account if needed: reset the password, sign the user out, pause Drive for desktop on their PC.
3. Restore if files were damaged:
   ```bash
   docker compose run --rm vault restore-plan --target user@oesu.org --before 2026-12-10T13:00
   docker compose run --rm vault restore --target user@oesu.org --before 2026-12-10T13:00 --execute
   ```
   Files come back in a new "OESU Vault restore <date>" folder.
4. Release the account so it is backed up again. Its current state becomes the new clean baseline, so restore first:
   ```bash
   docker compose run --rm vault release user@oesu.org --by jeff --note "Akira on room 12 PC, restored"
   ```

A legitimate bulk job (a teacher reorganizing everything, a migration) can trip the rules. Review it, then release.

## Known limits

- Google caps writes at 750 GB per account per day, which bounds any restore.
- Google Docs, Sheets and Slides are stored as Office files and convert back on restore. Comments and revision history are not carried. Sharing is recorded in each listing, but restore does not reapply it.
- No Google Classroom posts or grades (the files they attach are in Drive).
- GYB only adds mail, so mail deleted in Gmail stays in the backup. Gmail restore uses `gyb --action restore` by hand for now.
- Student Gmail is off by default (`scope.gmail.students`).

## Running the tests

```bash
python -m venv .venv && .venv/bin/pip install -r requirements.txt
.venv/bin/python -m unittest discover -s tests -v
```
