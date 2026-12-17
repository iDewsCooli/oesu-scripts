"""Google Workspace directory lookups and reporting outputs.

Uses one service account with domain-wide delegation. Backups only ever ask
for READ-ONLY scopes; the Drive write scope is requested only by `restore`.
"""

from __future__ import annotations

import base64
from email.message import EmailMessage

from google.oauth2 import service_account
from googleapiclient.discovery import build

SCOPE_DIR = "https://www.googleapis.com/auth/admin.directory.user.readonly"
SCOPE_DRIVE_RO = "https://www.googleapis.com/auth/drive.readonly"
SCOPE_SHEETS = "https://www.googleapis.com/auth/spreadsheets"
SCOPE_GMAIL_SEND = "https://www.googleapis.com/auth/gmail.send"


def _creds(cfg, scopes, subject=None):
    c = service_account.Credentials.from_service_account_file(cfg["service_account_file"], scopes=scopes)
    return c.with_subject(subject) if subject else c


def list_users(cfg) -> list[dict]:
    """Active (not suspended) users in the OUs named in scope.include_ous.

    Suspended users are included only if scope.include_suspended is true:
    departed staff are exactly the accounts most likely to be deleted later.
    """
    scope = cfg["scope"]
    include_ous = scope.get("include_ous") or ["/"]
    exclude = {u.lower() for u in scope.get("exclude_users", [])}
    want_suspended = bool(scope.get("include_suspended", True))
    svc = build("admin", "directory_v1", credentials=_creds(cfg, [SCOPE_DIR], cfg["admin_subject"]),
                cache_discovery=False)
    users, token = [], None
    while True:
        resp = svc.users().list(customer="my_customer", maxResults=500, pageToken=token,
                                projection="basic", orderBy="email").execute()
        for u in resp.get("users", []):
            email = u["primaryEmail"].lower()
            ou = u.get("orgUnitPath", "/")
            if email in exclude:
                continue
            if u.get("suspended") and not want_suspended:
                continue
            if not any(ou == p or ou.startswith(p.rstrip("/") + "/") or p == "/" for p in include_ous):
                continue
            users.append({"email": email, "ou": ou, "suspended": bool(u.get("suspended"))})
        token = resp.get("nextPageToken")
        if not token:
            return users


def is_student(cfg, user: dict) -> bool:
    prefixes = cfg["scope"].get("student_ous", ["/Students"])
    return any(user["ou"].startswith(p) for p in prefixes)


def list_shared_drives(cfg) -> list[dict]:
    """Every Shared Drive in the domain (admin view)."""
    svc = build("drive", "v3", credentials=_creds(cfg, [SCOPE_DRIVE_RO], cfg["admin_subject"]),
                cache_discovery=False)
    drives, token = [], None
    while True:
        resp = svc.drives().list(useDomainAdminAccess=True, pageSize=100, pageToken=token,
                                 fields="nextPageToken, drives(id, name)").execute()
        drives += [{"id": d["id"], "name": d["name"]} for d in resp.get("drives", [])]
        token = resp.get("nextPageToken")
        if not token:
            return drives


def append_rows(cfg, tab: str, rows: list[list]) -> None:
    """Append rows to the OESU Backup Status sheet. The sheet must be shared
    (Editor) with the service account's client email; no delegation needed."""
    sheet_id = cfg["report"].get("sheet_id")
    if not sheet_id or not rows:
        return
    svc = build("sheets", "v4", credentials=_creds(cfg, [SCOPE_SHEETS]), cache_discovery=False)
    svc.spreadsheets().values().append(
        spreadsheetId=sheet_id, range=f"{tab}!A1", valueInputOption="USER_ENTERED",
        insertDataOption="INSERT_ROWS", body={"values": rows}).execute()


def send_alert(cfg, subject: str, body: str) -> None:
    rep = cfg["report"]
    to, sender = rep.get("alert_to"), rep.get("alert_from")
    if not to or not sender:
        return
    msg = EmailMessage()
    msg["To"] = ", ".join(to) if isinstance(to, list) else to
    msg["From"] = sender
    msg["Subject"] = subject
    msg.set_content(body)
    svc = build("gmail", "v1", credentials=_creds(cfg, [SCOPE_GMAIL_SEND], sender), cache_discovery=False)
    raw = base64.urlsafe_b64encode(msg.as_bytes()).decode()
    svc.users().messages().send(userId="me", body={"raw": raw}).execute()
