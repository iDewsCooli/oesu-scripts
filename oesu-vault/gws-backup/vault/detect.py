"""Change tracking and ransomware detection.

Two layers, both modeled on Rubrik's anomaly detection:

1. Pre-flight (before anything is downloaded): compare the new Drive listing
   with the last clean listing. Mass modification, mass deletion, mass
   extension changes or ransom note file names mark the target SUSPECT and
   the sync is skipped, so the last clean copy in staging is never
   overwritten with encrypted files.

2. Post-sync: check the magic bytes of files that changed. A file named
   .pdf that does not start with %PDF, or a .docx that is not a zip, is the
   classic sign of encryption. Too many failures roll the target back.
"""

from __future__ import annotations

import os
import re
from dataclasses import dataclass, field

RANSOM_NAME = re.compile(
    r"(readme.*(decrypt|restore|recover)|how[_ -]?to[_ -]?(decrypt|restore|recover)|"
    r"restore[_ -]?my[_ -]?files|decrypt[_ -]?(instructions|files)|_readme\.txt$|"
    r"\.(locked|encrypted|enc|crypt|crypted|cry|lockbit|phobos|dharma|akira|blackcat|"
    r"basta|royal|rhysida|medusa|play|8base|hive|ryuk|conti|wncry|wnry|cerber|locky)$)",
    re.IGNORECASE,
)

# Leading bytes a healthy file of each type starts with.
MAGIC = {
    ".pdf": [b"%PDF"],
    ".docx": [b"PK\x03\x04"], ".xlsx": [b"PK\x03\x04"], ".pptx": [b"PK\x03\x04"],
    ".odt": [b"PK\x03\x04"], ".ods": [b"PK\x03\x04"], ".odp": [b"PK\x03\x04"],
    ".zip": [b"PK\x03\x04", b"PK\x05\x06"],
    ".doc": [b"\xd0\xcf\x11\xe0"], ".xls": [b"\xd0\xcf\x11\xe0"], ".ppt": [b"\xd0\xcf\x11\xe0"],
    ".jpg": [b"\xff\xd8\xff"], ".jpeg": [b"\xff\xd8\xff"],
    ".png": [b"\x89PNG"], ".gif": [b"GIF8"],
    ".mp4": [], ".mov": [],  # checked at offset 4 below
}


@dataclass
class Entry:
    path: str
    id: str = ""
    size: int = 0
    modtime: str = ""
    md5: str = ""

    @staticmethod
    def from_lsjson(item: dict) -> "Entry":
        return Entry(
            path=item.get("Path", ""),
            id=item.get("ID", ""),
            size=int(item.get("Size", 0) or 0),
            modtime=item.get("ModTime", ""),
            md5=(item.get("Hashes") or {}).get("md5", ""),
        )


@dataclass
class Diff:
    total_before: int = 0
    total_after: int = 0
    added: list[str] = field(default_factory=list)
    deleted: list[str] = field(default_factory=list)
    modified: list[str] = field(default_factory=list)
    renamed: list[tuple[str, str]] = field(default_factory=list)  # (old, new)
    ext_changed: list[tuple[str, str]] = field(default_factory=list)
    ransom_names: list[str] = field(default_factory=list)

    def counts(self) -> dict:
        return {
            "before": self.total_before, "after": self.total_after,
            "added": len(self.added), "deleted": len(self.deleted),
            "modified": len(self.modified), "renamed": len(self.renamed),
            "ext_changed": len(self.ext_changed), "ransom_names": len(self.ransom_names),
        }


def _changed(a: Entry, b: Entry) -> bool:
    if a.md5 and b.md5:
        return a.md5 != b.md5
    return a.size != b.size or a.modtime != b.modtime


def diff(before: dict[str, Entry], after: dict[str, Entry]) -> Diff:
    """Compare two listings keyed by path. Renames are matched by Drive file ID."""
    d = Diff(total_before=len(before), total_after=len(after))
    before_by_id = {e.id: e for e in before.values() if e.id}

    for path, new in after.items():
        old = before.get(path)
        if old is not None:
            if _changed(old, new):
                d.modified.append(path)
            continue
        moved_from = before_by_id.get(new.id) if new.id else None
        if moved_from is not None and moved_from.path != path:
            d.renamed.append((moved_from.path, path))
            if os.path.splitext(moved_from.path)[1].lower() != os.path.splitext(path)[1].lower():
                d.ext_changed.append((moved_from.path, path))
        else:
            d.added.append(path)

    renamed_from = {old for old, _ in d.renamed}
    d.deleted = [p for p in before if p not in after and p not in renamed_from]
    for p in d.added + [new for _, new in d.renamed]:
        if RANSOM_NAME.search(os.path.basename(p)):
            d.ransom_names.append(p)
    return d


@dataclass
class Verdict:
    suspect: bool
    reasons: list[str]


def assess(d: Diff, rules: dict) -> Verdict:
    """Decide whether a target's change set looks like ransomware or mass loss."""
    reasons: list[str] = []
    base = max(d.total_before, 1)
    enough = d.total_before >= int(rules.get("min_files_for_ratio", 50))

    if d.ransom_names and len(d.ransom_names) >= int(rules.get("ransom_note_hits", 1)):
        reasons.append(f"{len(d.ransom_names)} ransom-style file names, e.g. {d.ransom_names[0]}")
    if len(d.ext_changed) > int(rules.get("max_renamed_ext", 25)):
        reasons.append(f"{len(d.ext_changed)} files changed extension")
    if enough:
        mod_ratio = len(d.modified) / base
        del_ratio = len(d.deleted) / base
        if mod_ratio > float(rules.get("max_modified_ratio", 0.30)):
            reasons.append(f"{mod_ratio:.0%} of files modified since last clean backup")
        if del_ratio > float(rules.get("max_deleted_ratio", 0.30)):
            reasons.append(f"{del_ratio:.0%} of files deleted since last clean backup")
    return Verdict(suspect=bool(reasons), reasons=reasons)


def magic_ok(path: str) -> bool | None:
    """True if the file's header matches its extension, False if not,
    None if the type is not one we know how to check."""
    ext = os.path.splitext(path)[1].lower()
    if ext not in MAGIC:
        return None
    try:
        with open(path, "rb") as fh:
            head = fh.read(12)
    except OSError:
        return None
    if len(head) == 0:
        return True  # empty files are not evidence of encryption
    if ext in (".mp4", ".mov"):
        return head[4:8] in (b"ftyp", b"moov", b"wide", b"mdat", b"free")
    return any(head.startswith(sig) for sig in MAGIC[ext])


def magic_failures(root: str, rel_paths: list[str], sample: int) -> list[str]:
    """Check up to `sample` changed files under `root`; return the failures."""
    bad: list[str] = []
    checked = 0
    for rel in rel_paths:
        if checked >= sample:
            break
        result = magic_ok(os.path.join(root, rel))
        if result is None:
            continue
        checked += 1
        if result is False:
            bad.append(rel)
    return bad
