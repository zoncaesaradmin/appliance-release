import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest
from unittest.mock import patch


workflow = runpy.run_path(str(Path(__file__).with_name("update-zonapp.py")))
git = workflow["git"]


class UpdateZonappTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.workspace = Path(temporary.name)
        self.repo = self.init_repo("zonapp-water-can")
        self.file = self.repo / "openapi.json"
        self.file.write_text('{"info": {"version": "0.1.12"}}\n')
        git(self.repo, "add", "openapi.json")
        git(self.repo, "commit", "-m", "Initial app")
        origin = self.workspace / "origin.git"
        git(self.workspace, "init", "--bare", "-b", "main", str(origin))
        git(self.repo, "remote", "add", "origin", str(origin))

    def init_repo(self, name):
        repo = self.workspace / name
        repo.mkdir()
        git(repo, "init", "-b", "main")
        git(repo, "config", "user.name", "Release test")
        git(repo, "config", "user.email", "release@example.test")
        return repo

    def tag(self, version):
        git(self.repo, "tag", "-am", "Published", f"v{version}")
        git(self.repo, "push", "origin", f"refs/tags/v{version}")

    def revision(self, rebuild=False):
        return workflow["app_revision"](self.repo, "water-can", "1.0.13", rebuild)

    def test_commits_edits_and_bumps_a_published_version_once(self):
        self.tag("0.1.12")
        page = self.repo / "page.html"
        page.write_text("New menu")
        version, revision = self.revision()
        self.assertEqual(version, "0.1.13")
        self.assertEqual(git(self.repo, "show", f"{revision}:page.html"), "New menu")
        self.assertEqual(self.revision(), (version, revision))
        self.tag(version)
        self.assertEqual(self.revision(), (version, revision))

    def test_keeps_an_unused_version(self):
        (self.repo / "page.html").write_text("New menu")
        version, revision = self.revision()
        self.assertEqual(version, "0.1.12")
        self.assertEqual(self.revision(), (version, revision))

    def test_uses_new_app_version_for_sdk_only_rebuild(self):
        self.tag("0.1.12")
        version, revision = self.revision(rebuild=True)
        self.assertEqual(version, "0.1.13")
        self.tag(version)
        self.assertEqual(self.revision(rebuild=True), (version, revision))

    def test_sdk_rebuild_remembers_the_kit_when_the_app_version_is_unused(self):
        version, revision = self.revision(rebuild=True)
        self.assertEqual(version, "0.1.12")
        self.tag(version)
        self.assertEqual(self.revision(rebuild=True), (version, revision))

    def test_sdk_refresh_commits_kit_and_leaves_website_changes_in_worktree(self):
        code = self.init_repo("appliance-code")
        source = code / "mini-apps/kit"
        source.mkdir(parents=True)
        (source / "VERSION").write_text("1.0.12\n")
        git(code, "add", "-A")
        git(code, "commit", "-m", "Old SDK")
        kit = self.workspace / "zonapp-kit"
        kit.mkdir()
        (kit / "go").mkdir()
        for name in ("kit.mjs", "build-app.sh", "go/go.mod"):
            (kit / name).touch()
        (kit / "VERSION").write_text("1.0.12\n")
        (kit / "SOURCE_COMMIT").write_text(git(code, "rev-parse", "HEAD") + "\n")
        website = self.init_repo("zonity-website")
        page = website / "developers/index.html"
        page.parent.mkdir()
        page.write_text("Download Zonapp Kit 1.0.12\n")
        git(website, "add", "-A")
        git(website, "commit", "-m", "Old download")
        website_head = git(website, "rev-parse", "HEAD")
        page.write_text(page.read_text() + "Staged website edit\n")
        git(website, "add", "developers/index.html")
        website_index = git(website, "write-tree")
        page.write_text(page.read_text() + "Unstaged website edit\n")
        (website / "unrelated.txt").write_text("Unrelated change")
        (source / "new-sdk.js").write_text("export const enabled = true;\n")

        def stage(command, **options):
            self.assertEqual(Path(command[1]).name, "release-zonapp-kit.sh")
            self.assertEqual(options["env"]["ZON_WS"], str(self.workspace))
            self.assertEqual(git(code, "show", "HEAD:mini-apps/kit/VERSION"), "1.0.13")
            (kit / "VERSION").write_text("1.0.13\n")
            (kit / "SOURCE_COMMIT").write_text(git(code, "rev-parse", "HEAD") + "\n")
            path = website / "downloads/zonapp-kit/1.0.13/zonapp-kit-v1.tar.gz"
            path.parent.mkdir(parents=True)
            path.write_text("Test archive")
            page.write_text(page.read_text().replace("Download Zonapp Kit 1.0.12", "Download Zonapp Kit 1.0.13"))

        real_run = subprocess.run

        def execute(command, **options):
            if command[0] == "bash":
                return stage(command, **options)
            return real_run(command, **options)

        with patch.object(subprocess, "run", side_effect=execute):
            self.assertEqual(workflow["refresh_kit"](self.workspace, False), ("1.0.13", True))
        self.assertEqual(git(website, "rev-parse", "HEAD"), website_head)
        self.assertEqual(git(website, "write-tree"), website_index)
        self.assertEqual(page.read_text(), "Download Zonapp Kit 1.0.13\nStaged website edit\nUnstaged website edit\n")
        self.assertEqual(git(website, "ls-files", "--others", "--exclude-standard"),
                         "downloads/zonapp-kit/1.0.13/zonapp-kit-v1.tar.gz\nunrelated.txt")
        self.assertEqual(workflow["refresh_kit"](self.workspace, False), ("1.0.13", False))

    def test_publisher_receives_only_the_selected_app_and_exact_commit(self):
        release = self.init_repo("appliance-release")
        lock = release / "configs/zonapps.lock.json"
        lock.parent.mkdir()
        lock.write_text("{}\n")
        git(release, "add", "-A")
        git(release, "commit", "-m", "Old lock")
        config = self.workspace / "build.yaml"
        real_run = subprocess.run

        def execute(command, **options):
            if command[0] != "bash":
                return real_run(command, **options)
            self.assertEqual(Path(command[1]).name, "prepare-zonapps.sh")
            self.assertEqual(json.loads(command[3].read_text()), {"kit_dir": "zonapp-kit", "apps": {
                "bills": {"path": "zonapp-bills", "ref": "test-sha"},
            }})
            self.assertEqual(command[5], config)
            lock.write_text('{"changed": true}\n')

        with patch.dict(workflow["publish"].__globals__, {"ROOT": release}), patch.object(subprocess, "run", side_effect=execute):
            workflow["publish"](self.workspace, "bills", "test-sha", config)
        self.assertEqual(git(release, "show", "HEAD:configs/zonapps.lock.json"), '{"changed": true}')

    def test_installs_runner_and_refreshes_through_one_ssh_connection(self):
        release = self.workspace / "appliance-release"
        runner = release / "scripts/hermes/appliance-run"
        runner.parent.mkdir(parents=True)
        runner.write_text('#!/bin/sh\nprintf "%s\\n" "$APPLIANCE_TARGET_ARCH" "$@" > "$HOME/refresh"\n')
        hermes = self.workspace / "hermes"
        hermes.mkdir()
        real_run = subprocess.run

        def ssh(command, **options):
            self.assertEqual(command[:5], ["ssh", "-T", "-o", "BatchMode=yes", "hermes"])
            return real_run(["bash", "-c", command[5]], env=dict(os.environ, HOME=str(hermes)), **options)

        with patch.dict(workflow["refresh_appliance"].__globals__, {"ROOT": release}), patch.object(subprocess, "run", side_effect=ssh) as remote:
            workflow["refresh_appliance"]("bills", "0.1.12", "arm64", "hermes", "ubuntu@appliance")
            remote.assert_called_once()
        self.assertEqual((hermes / "refresh").read_text().splitlines(), [
            "arm64", "zonapp-refresh", "--app", "bills", "--version", "0.1.12", "--target", "ubuntu@appliance",
        ])
        self.assertEqual((hermes / ".local/bin/appliance-run").stat().st_mode & 0o777, 0o750)


if __name__ == "__main__":
    unittest.main()
