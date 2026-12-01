#!/usr/bin/env python3
"""Read-only audit of OESU Smore newsletter archives.

Fetches public Smore profile pages (app.smore.com/u/<handle>) and reports which
newsletters are publicly listed on each. With --issue, identifies the author and
title of a single newsletter (app.smore.com/n/<id>). Never logs in.

Usage:
  python3 smore_audit.py                 # audit all known OESU publishers
  python3 smore_audit.py --handle tracy.puffer
  python3 smore_audit.py --issue w8fd9 --issue 90evm
"""
import argparse
import re
import sys
import urllib.error
import urllib.request

BASE = "https://app.smore.com"
UA = "Mozilla/5.0 (OESU smore audit)"

# school -> publisher handle (None = unknown)
PUBLISHERS = {
    "OESU (Superintendent)": "heather.lawler7",
    "River Bend CTC": "tracy.puffer",
    "Thetford Elementary": "bridget.veracka",
    "Bradford Elementary": "edith.fogarty",
    "Newbury Elementary": "loretta.cruz",
    "Waits River Valley": None,
}


def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, ""


def issue_info(issue_id):
    status, html = fetch(f"{BASE}/n/{issue_id}")
    if status != 200:
        return {"id": issue_id, "status": status}
    title = re.search(r"<title>([^<]*)", html)
    author = re.search(r'author:\{name:"([^"]*)"', html)
    return {
        "id": issue_id,
        "status": status,
        "title": (title.group(1).split("|")[0].strip() if title else ""),
        "author": " ".join(author.group(1).split()) if author else "",
    }


def profile_issues(handle):
    status, html = fetch(f"{BASE}/u/{handle}")
    if status != 200:
        return status, []
    ids = sorted(set(re.findall(r"/n/([a-z0-9]{5})\b", html)))
    return status, ids


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--handle", action="append", help="audit only these profile handles")
    ap.add_argument("--issue", action="append", help="identify these newsletter ids")
    args = ap.parse_args()

    if args.issue:
        for i in args.issue:
            info = issue_info(i)
            print(f"{i}\t{info.get('status')}\t{info.get('author', '')}\t{info.get('title', '')}")
        return 0

    targets = {h: h for h in args.handle} if args.handle else PUBLISHERS
    for school, handle in targets.items():
        if not handle:
            print(f"{school}: publisher handle unknown")
            continue
        status, ids = profile_issues(handle)
        url = f"{BASE}/u/{handle}"
        if status != 200:
            print(f"{school}: {url} -> HTTP {status}")
            continue
        print(f"{school}: {url} -> {len(ids)} public newsletter(s)")
        for i in ids:
            info = issue_info(i)
            print(f"    {i}  {info.get('title', '')}  ({info.get('author', '')})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
