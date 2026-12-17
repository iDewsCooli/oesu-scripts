"""Load and validate config.yaml."""

from __future__ import annotations

import os
from dataclasses import dataclass

import yaml


@dataclass
class Config:
    raw: dict

    def __getitem__(self, key):
        return self.raw[key]

    def get(self, key, default=None):
        return self.raw.get(key, default)

    def path(self, name: str) -> str:
        p = self.raw["paths"][name]
        os.makedirs(p, exist_ok=True)
        return p


REQUIRED = ["domain", "service_account_file", "admin_subject", "paths", "kopia"]


def load(path: str) -> Config:
    with open(path, encoding="utf-8") as fh:
        raw = yaml.safe_load(fh) or {}
    missing = [k for k in REQUIRED if k not in raw]
    if missing:
        raise SystemExit(f"config {path} is missing: {', '.join(missing)}")
    for name in ("staging", "pending", "quarantine", "state", "logs", "restore"):
        raw["paths"].setdefault(name, f"/data/{name}")
    raw.setdefault("concurrency", 4)
    raw.setdefault("detection", {})
    raw.setdefault("rclone", {})
    raw.setdefault("report", {})
    raw.setdefault("scope", {})
    return Config(raw)
