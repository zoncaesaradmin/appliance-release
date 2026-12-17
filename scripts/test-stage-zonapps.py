#!/usr/bin/env python3
"""Exercise locked app staging without a network or a registry."""
import hashlib
import importlib.util
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("stage_zonapps", Path(__file__).with_name("stage-zonapps.py"))
zonapps = importlib.util.module_from_spec(spec)
spec.loader.exec_module(zonapps)

GITHUB = "https://github.com/example/notes/releases/download/v1.2.3"
LAN = "https://artifact.example/api/v1/files"
LAN_APP = f"{LAN}/zonapps/notes/v1.2.3/amd64"


class StageZonappsTests(unittest.TestCase):
    def setUp(self):
        self.files = {"oci.tar": b"test archive", "openapi.json": b"{}"}
        self.files["release.json"] = json.dumps({
            "id": "notes", "version": "1.2.3", "architecture": "amd64",
            "archiveSha256": hashlib.sha256(self.files["oci.tar"]).hexdigest(),
        }).encode()
        self.app = {
            "id": "notes", "repository": "example/notes", "version": "1.2.3", "commit": "1" * 40,
            "sha256": {name: hashlib.sha256(data).hexdigest() for name, data in self.files.items()},
        }
        self.public = {f"{GITHUB}/notes-amd64.{name}": data for name, data in self.files.items()}
        self.lan = {}
        self.uploads = []
        self.requests = []
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.dest = self.root / "staged"
        self.start_patch(patch.object(zonapps, "lan_base", return_value=LAN))
        self.start_patch(patch.object(zonapps, "transfer", side_effect=self.transfer))

    def start_patch(self, patcher):
        self.addCleanup(patcher.stop)
        patcher.start()

    def transfer(self, url, path, *, lan=False, upload=False, allow_missing=False):
        self.requests.append(url)
        self.assertEqual(lan, url.startswith(f"{LAN}/"))
        store = self.lan if lan else self.public
        if upload:
            self.assertNotIn(url, store)
            self.uploads.append(url)
            store[url] = path.read_bytes()
        elif url in store:
            path.write_bytes(store[url])
        elif allow_missing:
            return False
        else:
            raise ValueError(f"file missing: {url}")
        return True

    def test_public_download_uses_packaging_filenames(self):
        zonapps.stage([self.app], "amd64", self.dest, lan=False)
        self.assertEqual({p.name: p.read_bytes() for p in self.dest.iterdir()},
                         {f"notes.{name}": data for name, data in self.files.items()})

    def test_offline_miss_never_uses_public_download(self):
        with self.assertRaisesRegex(ValueError, "file missing"):
            zonapps.stage([self.app], "amd64", self.dest, lan=True)
        self.assertEqual(self.requests, [f"{LAN_APP}/notes-amd64.oci.tar"])
        self.assertFalse(self.dest.exists())

    def test_bad_checksum_leaves_no_published_directory(self):
        self.public[f"{GITHUB}/notes-amd64.openapi.json"] = b"corrupt"
        with self.assertRaisesRegex(ValueError, "checksum mismatch"):
            zonapps.stage([self.app], "amd64", self.dest, lan=False)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_empty_architecture_requires_no_download(self):
        zonapps.stage([], "arm64", self.dest, lan=True)
        self.assertEqual(self.requests, [])
        self.assertFalse(self.dest.exists())

    def test_mirror_then_offline_stage(self):
        zonapps.mirror([self.app], "amd64")
        self.assertEqual(len(self.uploads), 3)
        zonapps.mirror([self.app], "amd64")
        self.assertEqual(len(self.uploads), 3)
        self.requests.clear()
        zonapps.stage([self.app], "amd64", self.dest, lan=True)
        self.assertCountEqual(self.requests, self.lan)
        self.assertEqual((self.dest / "notes.oci.tar").read_bytes(), self.files["oci.tar"])

    def test_changed_mirror_asset_requires_investigation(self):
        asset = f"{LAN_APP}/notes-amd64.oci.tar"
        self.lan[asset] = b"changed"
        with self.assertRaisesRegex(ValueError, "mirror checksum mismatch"):
            zonapps.mirror([self.app], "amd64")
        self.assertEqual(self.uploads, [])
        self.assertEqual(self.lan[asset], b"changed")

    def test_release_lock_declares_both_architectures(self):
        lock = self.root / "lock.json"
        lock.write_text(json.dumps({"schemaVersion": 1, "architectures": {"amd64": [self.app]}}))
        with self.assertRaisesRegex(ValueError, "architecture selection"):
            zonapps.load_selection(lock, "amd64")
        for architecture in zonapps.ARCHITECTURES:
            zonapps.load_selection(zonapps.LOCK, architecture)


if __name__ == "__main__":
    unittest.main()
