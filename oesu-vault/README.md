# OESU Vault

OESU's ransomware-resilient backup system, modeled on Rubrik and built mostly from free or low-cost parts. The main thing it protects is Google Workspace data (Gmail, My Drive, Shared Drives, Calendar, Contacts) for every staff and student account. Servers come second.

The design and decision record is the Google Doc "OESU Vault: Google Workspace Backup Design (v2, Nov 2026)" in Jeff's Drive.

## Parts

| Layer | Tool | Rubrik equivalent |
|---|---|---|
| Primary backup of all Google accounts | `gws-backup/`: rclone, GYB and kopia in Docker on a Linux host, with change tracking and a ransomware gate (Synology Active Backup was the alternative) | Rubrik for Google Workspace |
| Local copy | `gws-backup` staging mirror on the Linux host, holding clean data only (not locked; the Backblaze copy is the locked one) | Atlas append-only filesystem plus Retention Lock |
| Locked offsite copy | kopia snapshots in Backblaze B2 with Object Lock, Compliance mode | Rubrik Cloud Vault |
| Early warning | `drive-ransomware-watch.gs` (this folder): Apps Script that reads the Drive audit log every 15 minutes | Anomaly Detection |
| Status and evidence | "OESU Backup Status" Google Sheet: watch log, alerts, restore drill log | RSC dashboards, VSBIT evidence |
| Servers (phase 2) | Veeam or Unitrends, decided after discovery | Rubrik CDM |

## Files

- `gws-backup/`: the nightly backup worker. Start with its README.
- `drive-ransomware-watch.gs`: read-only ransomware and mass-download detector for Google Drive. Setup steps are in the file header.
- `../OESU-BackupDiscover.ps1`: read-only server sizing script for phase 2, run through Datto RMM.
