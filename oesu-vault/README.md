# OESU Vault

OESU's ransomware-resilient backup system, modeled on Rubrik and built mostly from free or low-cost parts. The main thing it protects is Google Workspace data (Gmail, My Drive, Shared Drives, Calendar, Contacts) for every staff and student account. Servers come second.

The design and decision record is the Google Doc "OESU Vault: Google Workspace Backup Design (v2, Nov 2026)" in Jeff's Drive.

## Parts

| Layer | Tool | Rubrik equivalent |
|---|---|---|
| Primary backup of all Google accounts | Synology Active Backup for Google Workspace on a NAS at the central office (no per-user license) | Rubrik for Google Workspace |
| Locked local copy | Synology immutable snapshots (the backup itself cannot be deleted or changed for 30 days) | Atlas append-only filesystem plus Retention Lock |
| Locked offsite copy | Hyper Backup to Backblaze B2 or Synology C2 with Object Lock (to be proven in the pilot) | Rubrik Cloud Vault |
| Early warning | `drive-ransomware-watch.gs` (this folder): Apps Script that reads the Drive audit log every 15 minutes | Anomaly Detection |
| Status and evidence | "OESU Backup Status" Google Sheet: watch log, alerts, restore drill log | RSC dashboards, VSBIT evidence |
| Servers (phase 2) | Synology Active Backup for Business on the same NAS, or Veeam | Rubrik CDM |

## Files

- `drive-ransomware-watch.gs`: read-only ransomware and mass-download detector for Google Drive. Setup steps are in the file header.
- `../OESU-BackupDiscover.ps1`: read-only server sizing script for phase 2, run through Datto RMM.
