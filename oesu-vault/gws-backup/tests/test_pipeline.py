"""Offline tests: detection rules and the gate/sync/rollback pipeline with fake
Drive listings. No Google, rclone or kopia needed.  Run: python -m unittest -v"""

import os
import shutil
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from vault import detect, runner, tools  # noqa: E402
from vault.config import Config  # noqa: E402
from vault.state import State  # noqa: E402

PDF = b"%PDF-1.7 hello"
ZIP = b"PK\x03\x04 docx body"
JUNK = os.urandom(64)  # what an encrypted file looks like


def item(path, md5, fid=None, size=10):
    return {"Path": path, "ID": fid or "id-" + path, "Size": size, "ModTime": "t", "Hashes": {"md5": md5}}


class FakeDrive:
    """Stands in for rclone: a dict of path -> (md5, bytes)."""

    def __init__(self, files):
        self.files = dict(files)
        self.ids = {p: "id-" + p for p in files}

    def listing(self):
        return [item(p, m, self.ids.get(p)) for p, (m, _) in self.files.items()]

    def sync(self, dest, backup_dir):
        # Same semantics as rclone sync --backup-dir: replaced or deleted files are parked.
        existing = set()
        for dp, _, fs in os.walk(dest):
            for f in fs:
                existing.add(os.path.relpath(os.path.join(dp, f), dest))
        for rel in existing:
            cur = open(os.path.join(dest, rel), "rb").read()
            if rel not in self.files or self.files[rel][1] != cur:
                park = os.path.join(backup_dir, rel)
                os.makedirs(os.path.dirname(park), exist_ok=True)
                os.replace(os.path.join(dest, rel), park)
        for rel, (_, data) in self.files.items():
            p = os.path.join(dest, rel)
            if not os.path.exists(p):
                os.makedirs(os.path.dirname(p), exist_ok=True)
                open(p, "wb").write(data)


def make_cfg(root, **det):
    rules = {"min_files_for_ratio": 10, "max_modified_ratio": 0.3, "max_deleted_ratio": 0.3,
             "max_renamed_ext": 5, "ransom_note_hits": 1, "magic_sample": 200, "magic_fail_max": 3}
    rules.update(det)
    return Config({"domain": "x", "service_account_file": "sa", "admin_subject": "a", "kopia": {},
                   "rclone": {}, "detection": rules, "scope": {}, "report": {},
                   "paths": {n: os.path.join(root, n) for n in
                             ("staging", "pending", "quarantine", "state", "logs", "restore")}})


class DetectTests(unittest.TestCase):
    def test_ransom_names_and_ext_changes(self):
        before = {f"f{i}.pdf": detect.Entry(f"f{i}.pdf", f"id{i}", 1, "t", "a") for i in range(20)}
        after = {f"f{i}.pdf.akira": detect.Entry(f"f{i}.pdf.akira", f"id{i}", 1, "t", "b") for i in range(20)}
        after["HOW_TO_DECRYPT.txt"] = detect.Entry("HOW_TO_DECRYPT.txt", "n", 1, "t", "c")
        d = detect.diff(before, after)
        self.assertEqual(len(d.renamed), 20)
        self.assertEqual(len(d.ext_changed), 20)
        v = detect.assess(d, {"max_renamed_ext": 5})
        self.assertTrue(v.suspect)

    def test_normal_day_is_clean(self):
        before = {f"f{i}.docx": detect.Entry(f"f{i}.docx", f"id{i}", 1, "t", "a") for i in range(100)}
        after = dict(before)
        after["f1.docx"] = detect.Entry("f1.docx", "id1", 2, "t2", "b")
        after["new.docx"] = detect.Entry("new.docx", "idn", 1, "t", "c")
        v = detect.assess(detect.diff(before, after), {})
        self.assertFalse(v.suspect)

    def test_magic(self):
        d = tempfile.mkdtemp()
        open(os.path.join(d, "ok.pdf"), "wb").write(PDF)
        open(os.path.join(d, "bad.pdf"), "wb").write(JUNK)
        open(os.path.join(d, "x.unknown"), "wb").write(JUNK)
        self.assertEqual(detect.magic_failures(d, ["ok.pdf", "bad.pdf", "x.unknown"], 10), ["bad.pdf"])
        shutil.rmtree(d)


class PipelineTests(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.cfg = make_cfg(self.root)
        self.state = State(self.cfg.path("state"))
        self.t = runner.Target("drive", "teacher@oesu.org", "teacher@oesu.org")
        self.drive = FakeDrive({f"docs/f{i}.pdf": (f"m{i}", PDF) for i in range(20)})
        tools.drive_list = lambda cfg, flags: self.drive.listing()
        tools.drive_sync = lambda cfg, flags, dest, backup: self.drive.sync(dest, backup)

    def tearDown(self):
        shutil.rmtree(self.root)

    def staged(self, rel):
        return open(os.path.join(self.cfg.path("staging"), "drive/teacher@oesu.org", rel), "rb").read()

    def test_baseline_then_clean(self):
        r = runner.process_drive(self.cfg, self.state, "run1", self.t)
        self.assertEqual(r.verdict, "baseline")
        self.drive.files["docs/f0.pdf"] = ("m0b", PDF + b"edit")
        r = runner.process_drive(self.cfg, self.state, "run2", self.t)
        self.assertEqual(r.verdict, "clean")
        self.assertEqual(self.staged("docs/f0.pdf"), PDF + b"edit")

    def test_mass_encryption_is_gated_before_download(self):
        runner.process_drive(self.cfg, self.state, "run1", self.t)
        for i in range(15):  # 75% of files encrypted in place, same names
            self.drive.files[f"docs/f{i}.pdf"] = (f"enc{i}", JUNK)
        r = runner.process_drive(self.cfg, self.state, "run2", self.t)
        self.assertEqual(r.verdict, "suspect")
        self.assertEqual(self.staged("docs/f0.pdf"), PDF)          # clean copy untouched
        self.assertTrue(self.state.is_quarantined(self.t.key))
        r = runner.process_drive(self.cfg, self.state, "run3", self.t)
        self.assertEqual(r.verdict, "skipped")                     # stays out until released

    def test_low_ratio_encryption_is_rolled_back_by_magic_check(self):
        runner.process_drive(self.cfg, self.state, "run1", self.t)
        for i in range(5):  # 25%: under the ratio rule, caught by the file header check
            self.drive.files[f"docs/f{i}.pdf"] = (f"enc{i}", JUNK)
        r = runner.process_drive(self.cfg, self.state, "run2", self.t)
        self.assertEqual(r.verdict, "rolled_back")
        for i in range(5):
            self.assertEqual(self.staged(f"docs/f{i}.pdf"), PDF)   # original restored in staging
        q = os.path.join(self.cfg.path("quarantine"), "run2", "drive/teacher@oesu.org", "files", "docs/f0.pdf")
        self.assertEqual(open(q, "rb").read(), JUNK)               # bad version kept for forensics
        self.assertEqual(os.listdir(os.path.join(self.cfg.path("pending"), "run2", "drive/teacher@oesu.org", "docs")), [])


class LockTests(unittest.TestCase):
    def test_second_runner_refused(self):
        root = tempfile.mkdtemp()
        cfg = make_cfg(root)
        with runner.run_lock(cfg):
            with self.assertRaises(SystemExit):
                with runner.run_lock(cfg):
                    pass
        with runner.run_lock(cfg):  # released after the first run ends
            pass
        shutil.rmtree(root)


if __name__ == "__main__":
    unittest.main()
