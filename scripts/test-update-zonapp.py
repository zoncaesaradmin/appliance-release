import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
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

    def test_rejects_invalid_app_ids_before_accessing_the_workspace(self):
        for app in ("../bills", "Bad-App", "a", "a" * 41, "bad--app"):
            with self.subTest(app=app):
                result = subprocess.run([sys.executable, str(Path(__file__).with_name("update-zonapp.py")),
                                         "--app", app, "--publish-only"], capture_output=True, text=True)
                self.assertEqual(result.returncode, 2)
                self.assertIn("--app must be a valid Zonapp ID", result.stderr)

    def test_update_pushes_release_commit_before_refresh_and_on_retry(self):
        app = "inventory-tools"
        checkout = self.workspace / f"zonapp-{app}"
        self.repo.rename(checkout)
        self.repo = checkout
        git(self.repo, "push", "--set-upstream", "origin", "main")
        old_revision = git(self.repo, "rev-parse", "HEAD")
        self.tag("0.1.12")
        (self.repo / "page.html").write_text("New menu")
        config = self.workspace / "build.yaml"
        config.touch()
        args = ["update-zonapp.py", "--app", app, "--hermes", "hermes",
                "--target", "ubuntu@appliance", "--build-publish-config", str(config)]
        published = []
        refreshed = []

        def publish(workspace, app_id, revision, build_config, arch):
            self.assertEqual(app_id, app)
            self.assertEqual(git(self.repo, "rev-parse", "HEAD"), revision)
            if not published:
                self.assertEqual(git(self.repo, "rev-parse", "origin/main"), old_revision)
                self.tag("0.1.13")
            published.append(revision)
            return "example-org/inventory"

        def refresh(app_id, version, arch, hermes, target, repository):
            self.assertEqual(app_id, app)
            self.assertEqual(repository, "example-org/inventory")
            revision = published[-1]
            self.assertEqual(git(self.repo, "ls-remote", "--refs", "origin", "refs/heads/main"),
                             f"{revision}\trefs/heads/main")
            refreshed.append(revision)

        overrides = {"refresh_kit": lambda *_: ("1.0.13", False),
                     "publish": publish, "refresh_appliance": refresh}
        load_config = lambda _: {"build_flow": {"target_arch": "amd64"}}
        with patch.dict(workflow["main"].__globals__, overrides), \
                patch.object(runpy, "run_path", return_value={"load_config": load_config}), \
                patch.object(sys, "argv", args), \
                patch.dict(os.environ, {"ZON_WS": str(self.workspace), "GH_TOKEN": "test"}):
            workflow["main"]()
            revision = published[0]
            # Simulate an already published commit left ahead of origin by the old workflow.
            git(self.workspace / "origin.git", "update-ref", "refs/heads/main", old_revision)
            workflow["main"]()
        self.assertEqual(published, [revision, revision])
        self.assertEqual(refreshed, published)
        self.assertEqual(git(self.repo, "status", "--porcelain", "--branch"), "## main...origin/main")

    def test_push_rejects_divergent_remote_branch(self):
        git(self.repo, "push", "origin", "main")
        git(self.repo, "checkout", "-b", "other")
        (self.repo / "other").write_text("Remote change")
        git(self.repo, "add", "other")
        git(self.repo, "commit", "-m", "Remote change")
        remote_revision = git(self.repo, "rev-parse", "HEAD")
        git(self.repo, "push", "origin", "other:main")
        git(self.repo, "checkout", "main")
        (self.repo / "page.html").write_text("New menu")
        _, revision = self.revision()
        with self.assertRaises(subprocess.CalledProcessError):
            workflow["push_app_revision"](self.repo, revision, workflow["app_branch"](self.repo))
        self.assertEqual(git(self.repo, "ls-remote", "--refs", "origin", "refs/heads/main"),
                         f"{remote_revision}\trefs/heads/main")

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
                "inventory-tools": {"path": "zonapp-inventory-tools", "ref": "test-sha"},
            }})
            self.assertEqual(command[5], config)
            lock.write_text(json.dumps({"architectures": {"amd64": [
                {"id": "inventory-tools", "commit": "test-sha", "repository": "example-org/inventory"},
            ]}}))

        with patch.dict(workflow["publish"].__globals__, {"ROOT": release}), patch.object(subprocess, "run", side_effect=execute):
            self.assertEqual(workflow["publish"](self.workspace, "inventory-tools", "test-sha", config, "amd64"),
                             "example-org/inventory")
        self.assertEqual(git(release, "show", "HEAD:configs/zonapps.lock.json"), lock.read_text())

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
            workflow["refresh_appliance"]("inventory-tools", "0.1.12", "arm64", "hermes", "ubuntu@appliance",
                                          "example-org/inventory")
            remote.assert_called_once()
        self.assertEqual((hermes / "refresh").read_text().splitlines(), [
            "arm64", "zonapp-refresh", "--app", "inventory-tools", "--version", "0.1.12",
            "--repository", "example-org/inventory", "--target", "ubuntu@appliance",
        ])
        self.assertEqual((hermes / ".local/bin/appliance-run").stat().st_mode & 0o777, 0o750)


if __name__ == "__main__":
    unittest.main()
