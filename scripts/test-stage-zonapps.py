#!/usr/bin/env python3
"""Exercise locked app staging without a network or a registry."""
import hashlib
import importlib.util
import json
import sys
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
        verified = self.root / "verified"
        zonapps.mirror([self.app], "amd64", verified)
        self.assertEqual(len(self.uploads), 3)
        self.assertEqual({p.name: p.read_bytes() for p in verified.iterdir()},
                         {f"notes.{name}": data for name, data in self.files.items()})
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
            zonapps.mirror([self.app], "amd64", self.dest)
        self.assertEqual(self.uploads, [])
        self.assertEqual(self.lan[asset], b"changed")
        self.assertFalse(self.dest.exists())

    def test_release_lock_declares_both_architectures(self):
        lock = {"schemaVersion": 1, "architectures": {"amd64": [self.app]}}
        with self.assertRaisesRegex(ValueError, "architecture selection"):
            zonapps.validate_selection(lock, "amd64")
        current = json.loads(zonapps.LOCK.read_bytes())
        for architecture in zonapps.ARCHITECTURES:
            zonapps.validate_selection(current, architecture)


class PrepareZonappsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        repo_root = Path(__file__).resolve().parents[1]
        source = (repo_root / "scripts/prepare-zonapps.sh").read_text().split(" <<'PYTHON'\n")[1]
        source = source.removesuffix("PYTHON\n")
        app_dir = self.root / "notes"
        app_dir.mkdir()
        kit_dir = self.root / "kit"
        kit_dir.mkdir()
        (kit_dir / "kit.mjs").touch()
        config_dir = self.root / "configs"
        config_dir.mkdir()
        app_config = config_dir / "mini-apps.yaml"
        app_config.write_text("kit_dir: kit\napps:\n  notes: notes\n")
        build_config = self.root / "build.yaml"
        build_config.write_text("build_flow:\n  target_arch: amd64\n  mode: online\n")
        self.prepare = {"__name__": "prepare_zonapps"}
        with patch.object(sys, "argv", ["prepare", str(repo_root), str(self.root), str(app_config), str(build_config)]):
            exec(compile(source, "prepare-zonapps.sh", "exec"), self.prepare)
        self.lock = self.root / "zonapps.lock.json"
        self.prepare.update(ROOT=self.root, LOCK=self.lock, token="test-token")
        self.old = {"id": "notes", "repository": "example/notes", "version": "1.0.0",
                    "commit": "1" * 40, "sha256": dict.fromkeys(zonapps.RELEASE_FILES, "a" * 64)}
        self.updated = self.old | {"version": "1.1.0", "commit": "2" * 40,
                                   "sha256": dict.fromkeys(zonapps.RELEASE_FILES, "b" * 64)}
        self.other = self.old | {"id": "other", "repository": "example/other"}
        self.initial = {"schemaVersion": 1, "architectures": {"amd64": [self.old, self.other], "arm64": [self.old]}}
        self.lock.write_text(json.dumps(self.initial))
        self.plan = (self.updated, app_dir, None, {})

    def test_updates_selected_architecture_only_after_publication_and_verification(self):
        events = []

        def publish(plan, arch):
            self.assertEqual((plan, arch), (self.plan, "amd64"))
            events.append("publish")

        def verify(selection, arch, destination, lan):
            self.assertEqual(json.loads(self.lock.read_text()), self.initial)
            self.assertEqual((selection, arch, lan), ([self.updated], "amd64", False))
            events.append("verify")

        def save(selection, arch, verified):
            self.assertEqual(json.loads(self.lock.read_text()), self.initial)
            self.assertEqual((selection, arch, verified.name), ([self.updated], "amd64", "verified"))
            events.append("save")

        with patch.dict(self.prepare, {"plan_app": lambda *args: self.plan, "publish": publish,
                                       "save_local_assets": save}), \
             patch.dict(self.prepare["staging"], {"stage": verify}):
            self.prepare["prepare"]()
        self.assertEqual(events, ["publish", "verify", "save"])
        self.assertEqual(json.loads(self.lock.read_text())["architectures"],
                         {"amd64": [self.updated, self.other], "arm64": [self.old]})

    def test_verification_failure_preserves_the_original_lock(self):
        def fail(*args, **kwargs):
            raise ValueError("test checksum mismatch")

        original = self.lock.read_bytes()
        with patch.dict(self.prepare, {"plan_app": lambda *args: self.plan, "publish": lambda *args: None}), \
             patch.dict(self.prepare["staging"], {"stage": fail}):
            with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                self.prepare["prepare"]()
        self.assertEqual(self.lock.read_bytes(), original)

    def published_release(self, pin, *, arch="amd64", draft=False, prerelease=False):
        return {"tag_name": f"v{pin['version']}", "draft": draft, "prerelease": prerelease, "assets": [
            {"name": f"notes-{arch}.{ext}", "digest": f"sha256:{digest}"}
            for ext, digest in pin["sha256"].items()
        ]}

    def test_explicit_ref_reuses_assets_at_a_matching_source_tag(self):
        app = {key: value for key, value in self.updated.items() if key != "sha256"}
        release = self.published_release(self.updated)

        with patch.dict(self.prepare, {"app_source": lambda *args: app, "tag_commit": lambda *args: app["commit"],
                                       "find_release": lambda *args: release}):
            result = self.prepare["plan_app"]("notes", self.root, "amd64", self.root, self.root, self.old,
                                              [self.old], "v1.1.0")
        self.assertEqual(result[0], self.updated)
        self.assertEqual(result[3], {})

    def test_auto_selects_highest_complete_stable_release_over_old_head(self):
        latest = self.updated | {"version": "1.10.0"}
        newer = self.updated | {"version": "2.0.0"}
        releases = [self.published_release(latest), self.published_release(newer, arch="arm64"),
                    self.published_release(newer, draft=True), self.published_release(newer, prerelease=True),
                    self.published_release(self.updated | {"version": "1.9.0"})]
        head = {key: value for key, value in self.old.items() if key != "sha256"}

        def tag_commit(repo, ref):
            self.assertEqual(ref, "refs/tags/v1.10.0")
            return latest["commit"]

        with patch.dict(self.prepare, {"app_source": lambda *args: head, "tag_commit": tag_commit,
                                       "github_releases": lambda *args: releases}):
            entry, _, _, files = self.prepare["plan_app"]("notes", self.root, "amd64", self.root, self.root,
                                                         self.old, [self.old])
        self.assertEqual(entry, latest)
        self.assertEqual(files, {})

    def test_auto_selects_new_version_from_head_for_packaging(self):
        head = {key: value for key, value in self.updated.items() if key != "sha256"}
        releases = [self.published_release(self.old)]
        files = {ext: self.root / f"notes.{ext}" for ext in zonapps.RELEASE_FILES}
        for ext, path in files.items():
            path.write_text(ext)

        def build(app_id, repo, commit, arch, kit, work):
            self.assertEqual((app_id, commit, arch), ("notes", head["commit"], "amd64"))
            return files

        with patch.dict(self.prepare, {"app_source": lambda *args: head, "tag_commit": lambda *args: None,
                                       "github_releases": lambda *args: releases,
                                       "git": lambda *args: "", "build_package": build}):
            entry, _, release, packaged = self.prepare["plan_app"]("notes", self.root, "amd64", self.root,
                                                                 self.root, self.old, [self.old])
        self.assertIsNone(release)
        self.assertEqual(packaged, files)
        self.assertEqual(entry, head | {"sha256": {ext: zonapps.file_sha256(path) for ext, path in files.items()}})

    def test_automatic_retry_uploads_only_missing_draft_assets(self):
        app = {key: value for key, value in self.updated.items() if key != "sha256"}
        files = {ext: self.root / ext for ext in zonapps.RELEASE_FILES}
        for ext, path in files.items():
            path.write_text(ext)
        checksums = {ext: zonapps.file_sha256(path) for ext, path in files.items()}
        draft = self.published_release(app | {"sha256": {"oci.tar": checksums["oci.tar"]}}, draft=True)
        draft["id"] = 42
        listed = []
        uploaded = []
        finalized = []

        def list_releases(endpoint):
            listed.append(endpoint)
            return [draft]

        def api(path, *, method, filename=None, data=None):
            if method == "PATCH":
                self.assertEqual((path, data), ("repos/example/notes/releases/42", {"draft": False, "make_latest": "false"}))
                finalized.append(path)
                return draft | {"draft": False}
            self.assertEqual((path, method), ("repos/example/notes/releases/42/assets", "POST"))
            uploaded.append(filename.name)
            return {"digest": f"sha256:{checksums[filename.name]}"}

        with patch.dict(self.prepare, {"app_source": lambda *args: app, "tag_commit": lambda *args: app["commit"],
                                       "github_releases": list_releases, "api": api,
                                       "git": lambda *args: "", "build_package": lambda *args: files}):
            plan = self.prepare["plan_app"]("notes", self.root, "amd64", self.root, self.root, self.old, [self.old])
            self.prepare["publish"](plan, "amd64")
        self.assertEqual(listed, ["repos/example/notes"])
        self.assertEqual(uploaded, ["openapi.json", "release.json"])
        self.assertEqual(finalized, ["repos/example/notes/releases/42"])

    def test_auto_selection_preserves_newer_lock(self):
        head = {key: value for key, value in self.old.items() if key != "sha256"}
        with patch.dict(self.prepare, {"app_source": lambda *args: head,
                                       "github_releases": lambda *args: [self.published_release(self.old)]}):
            with self.assertRaisesRegex(ValueError, "would downgrade the amd64 lock"):
                self.prepare["plan_app"]("notes", self.root, "amd64", self.root, self.root,
                                         self.updated, [self.updated])

    def test_explicit_ref_selects_committed_source_from_a_dirty_checkout(self):
        _, repo, _, _ = self.plan
        repo = repo.resolve()
        git = self.prepare["git"]
        git(repo, "init", "--quiet")
        git(repo, "remote", "add", "origin", "https://github.com/example/notes.git")
        manifest = repo / "app.json"
        manifest.write_text(json.dumps({"id": "notes", "version": "1.0.0"}))
        git(repo, "add", "app.json")
        git(repo, "-c", "user.name=Test", "-c", "user.email=test@example.org",
            "-c", "commit.gpgsign=false", "commit", "--quiet", "-m", "Add app")
        source = git(repo, "rev-parse", "HEAD")
        git(repo, "tag", "--no-sign", "v1.0.0")
        manifest.write_text(json.dumps({"id": "notes", "version": "2.0.0"}))
        git(repo, "add", "app.json")
        (repo / "draft.txt").write_text("local edit")
        status = git(repo, "status", "--porcelain")

        self.prepare["mini_config"].write_text(
            "kit_dir: kit\napps:\n  notes:\n    path: notes\n    ref: v1.0.0\n"
        )
        config = self.prepare["load_config"](self.prepare["mini_config"])
        checkout, ref = self.prepare["app_checkout"]("notes", config["apps"]["notes"])
        app_source = self.prepare["app_source"]
        entry = app_source("notes", checkout, [self.old], ref, None)
        self.assertEqual((entry["commit"], entry["version"]), (source, "1.0.0"))
        self.assertEqual(git(repo, "status", "--porcelain"), status)
        self.assertEqual(json.loads(manifest.read_text())["version"], "2.0.0")
        with self.assertRaisesRegex(ValueError, "commit the version or layout change in app.json"):
            app_source("notes", repo, [self.old], None, None)
        with self.assertRaisesRegex(ValueError, "does not resolve to a local Git commit"):
            app_source("notes", repo, [self.old], "missing-ref", None)

    def test_package_stamps_openapi_from_manifest_version(self):
        manifest = self.root / "app.json"
        contract = self.root / "openapi.json"
        manifest.write_text('{"version":"1.1.0"}\n')
        for info in ({"title": "Notes", "version": "1.0.0"}, {"title": "Notes"}):
            with self.subTest(info=info):
                original = {"info": info, "paths": {"/notes": {}}}
                contract.write_text(json.dumps(original))
                self.prepare["stamp_openapi_version"](manifest, contract)
                self.assertEqual(json.loads(contract.read_text()), original | {"info": info | {"version": "1.1.0"}})

    def test_saved_local_assets_can_be_reused_or_restored(self):
        verified = self.root / "verified"
        verified.mkdir()
        for ext in zonapps.RELEASE_FILES:
            (verified / f"notes.{ext}").write_text(ext)
        app = self.updated | {"sha256": {ext: zonapps.file_sha256(verified / f"notes.{ext}")
                                         for ext in zonapps.RELEASE_FILES}}
        save = self.prepare["save_local_assets"]
        save([app], "amd64", verified)
        output = self.root / "artifacts/zonapps/notes/v1.1.0/amd64"
        (output / "notes.oci.tar").write_text("interrupted copy")
        save([app], "amd64", verified)
        self.assertEqual({file.name: file.read_bytes() for file in output.iterdir()},
                         {file.name: file.read_bytes() for file in verified.iterdir()})


if __name__ == "__main__":
    unittest.main()
