#!/usr/bin/env python3
"""Local product tests are explicit, independent of the deployment workflow."""
import os
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[4]


class VerificationBoundaryTest(unittest.TestCase):
    def test_real_entrypoints_default_forwarding_and_fail_before_remote(self):
        scripts = Path(__file__).parent
        for entry in ("run-release-from-devhost.sh", "run-release-loop.sh"):
            for enabled, fails, promote, preparation_fails in (
                (False, True, True, False), (True, False, True, False),
                (True, True, True, False), (False, True, False, False),
                (False, True, True, True),
            ):
                with self.subTest(entry=entry, enabled=enabled, fails=fails, promote=promote,
                                  preparation_fails=preparation_fails), tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    release = root / "ws/appliance-release"
                    copied = release / ".agents/skills/release/scripts"
                    shutil.copytree(scripts, copied, ignore=shutil.ignore_patterns("__pycache__"))
                    library = release / "scripts/lib"
                    library.mkdir(parents=True)
                    shutil.copy2(ROOT / "scripts/lib/zon-workspace.sh", library)
                    code = root / "ws/appliance-code"
                    code.mkdir()
                    (root / "ws/appliance-ctl").mkdir()
                    (root / "ws/appliance-ui").mkdir()
                    events = root / "events"
                    # The suite deliberately fails even on the default-path case.
                    (code / "Makefile").write_text(
                        "verify-api:\n\t@echo suite >> \"$$EVENTS\"\n" + ("\t@false\n" if fails else ""))
                    home = root / "home"
                    commit = copied / "commit-release-repositories.sh"
                    commit.write_text('#!/bin/bash\necho commit >> "$EVENTS"\n' +
                                      ('echo authentication required >&2; exit 19\n' if preparation_fails else ''))
                    commit.chmod(0o755)
                    # Exercise the real child parser/helper, retaining its argv.
                    runner = copied / "run-release-from-devhost.sh"
                    runner.rename(copied / "real-runner.sh")
                    runner.write_text('''#!/bin/bash
printf '%s\\n' "$*" >> "$RUNNER_ARGS"
exec bash "$(dirname "$0")/real-runner.sh" "$@"
''')
                    (copied / "run-build-and-publish-on-build-host.sh").write_text(
                        '#!/bin/bash\necho remote-build >> "$EVENTS"\nexit 7\n')
                    (copied / "repair-release-failure.sh").write_text('#!/bin/bash\nexit 3\n')
                    fake_bin = root / "bin"
                    fake_bin.mkdir()
                    for command in ("ssh", "scp", "git"):
                        guard = fake_bin / command
                        guard.write_text('#!/bin/bash\necho unexpected-network >> "$EVENTS"\nexit 99\n')
                        guard.chmod(0o755)
                    devhost = root / "devhost.json"
                    devhost.write_text(json.dumps({"build_host": {"alias": "fake-build"},
                                                   "target_host": {"alias": "fake-target"}}))
                    build = root / "build.json"
                    build.write_text(json.dumps({"release_workspace": {"remote_build_root": str(root / "remote")},
                                                 "build_flow": {"mode": "online", "target_arch": "amd64"},
                                                 "bundle_store": {"mode": "static_http"},
                                                 **({"release": {"update_source_pins": False}} if not promote else {})}))
                    install = root / "install.json"
                    install.write_text('{"install": {}}')
                    args = ["bash", str(copied / entry), "--config", str(devhost),
                            "--build-publish-config", str(build)]
                    if entry == "run-release-loop.sh":
                        args += ["--install-config", str(install)]
                    if enabled:
                        args += ["--verify-local"]
                    run = root / "run"
                    env = {**os.environ, "HOME": str(home), "EVENTS": str(events),
                           "ZON_WS": str(root / "ws"), "RELEASE_RUN_DIR": str(run),
                           "RUNNER_ARGS": str(root / "runner-args"),
                           "PATH": f"{fake_bin}:{os.environ['PATH']}"}
                    env.pop("RELEASE_VERIFIED_LOCAL_RUN_DIR", None)
                    env.pop("RELEASE_REUSE_BUILD_RUN_DIR", None)
                    if not enabled:
                        unset_workspace = {name: value for name, value in env.items() if name != "ZON_WS"}
                        missing = subprocess.run(args, env=unset_workspace, capture_output=True, text=True, timeout=30)
                        self.assertNotEqual(missing.returncode, 0)
                        self.assertIn("Set ZON_WS", missing.stderr)
                        self.assertFalse(events.exists())
                    result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=30)
                    seen = events.read_text().splitlines() if events.exists() else []
                    self.assertEqual(seen.count("suite"), int(enabled), result.stderr)
                    self.assertNotIn("unexpected-network", seen)
                    if enabled and fails:
                        self.assertNotIn("commit", seen)
                        self.assertNotIn("remote-build", seen)
                        self.assertIn("local verification failed", result.stdout + result.stderr)
                    elif preparation_fails:
                        self.assertEqual(seen, ["commit"])
                        self.assertNotIn("remote-build", seen)
                    else:
                        self.assertEqual(seen[-1], "remote-build", result.stdout + result.stderr)
                        self.assertEqual(seen.count("commit"), int(promote))
                        if enabled:
                            self.assertEqual(seen[0], "suite")
                    self.assertNotEqual(result.returncode, 0)  # deliberate boundary failure
                    if entry == "run-release-loop.sh" and not (enabled and fails):
                        self.assertEqual("--verify-local" in (root / "runner-args").read_text(), enabled)
                    if entry == "run-release-from-devhost.sh":
                        report = json.loads((run / "metadata/release-report.json").read_text())
                        self.assertEqual(report["overallStatus"], "failed")
                        timings = {stage["name"]: stage for stage in report["stageTimings"]}
                        failed_stage = ("localVerification" if enabled and fails else
                                        "prepareSources" if preparation_fails else "buildPublish")
                        self.assertEqual(timings[failed_stage]["status"], "failed")
                        self.assertGreaterEqual(timings[failed_stage]["elapsedSeconds"], 0)
                        if not enabled:
                            self.assertEqual(timings["localVerification"]["status"], "skipped")

    def test_local_suite_does_not_become_default_make_target(self):
        result = subprocess.run(["make", "-qp"], cwd=ROOT, capture_output=True, text=True)
        self.assertIn(".DEFAULT_GOAL := build-and-publish", result.stdout)

    def test_explicit_target_forwards_product_suite_and_failure(self):
        for fails in (False, True):
            with self.subTest(fails=fails), tempfile.TemporaryDirectory() as tmp:
                code = Path(tmp) / "workspace with spaces/appliance-code"
                code.mkdir(parents=True)
                (code / "Makefile").write_text("verify-api:\n\t@echo product-suite\n" + ("\t@false\n" if fails else ""))
                result = subprocess.run(["make", "--no-print-directory", "verify-api"], cwd=ROOT,
                                        env={**os.environ, "ZON_WS": str(code.parent)}, capture_output=True, text=True)
                self.assertEqual(result.returncode == 0, not fails, result.stderr)
                self.assertEqual(result.stdout.count("product-suite"), 1)

    def test_cross_repo_target_requires_workspace_even_when_a_sibling_exists(self):
        env = {name: value for name, value in os.environ.items() if name != "ZON_WS"}
        result = subprocess.run(["make", "--no-print-directory", "verify-api"], cwd=ROOT,
                                env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Set ZON_WS", result.stderr)

    def test_deployment_does_not_require_local_suite(self):
        for name in ("run-release-loop.sh", "run-release-from-devhost.sh", "run-build-and-publish-on-build-host.sh"):
            with self.subTest(script=name):
                script = Path(__file__).with_name(name).read_text()
                self.assertNotIn("api-preflight.py", script)
                if name == "run-build-and-publish-on-build-host.sh":
                    self.assertNotRegex(script, r"\bmake\s+(?:[^\n]*\s)?(?:verify(?:-api)?|coverage|test)\b")
                else:
                    self.assertIn('VERIFY_LOCAL="false"', script)

    def test_opt_in_controls_execution_and_failure(self):
        for enabled, fails in ((False, False), (False, True), (True, False), (True, True)):
            with self.subTest(enabled=enabled, fails=fails), tempfile.TemporaryDirectory() as tmp:
                code = Path(tmp)
                marker = code / "executed"
                (code / "Makefile").write_text("verify-api:\n\t@touch executed\n" + ("\t@false\n" if fails else ""))
                result = subprocess.run(["bash", "-c", 'source "$1"; verify_local_if_requested "$2" "$3" "$4"',
                                         "fixture", str(Path(__file__).with_name("common.sh")),
                                         str(enabled).lower(), str(code), str(code / "run")], capture_output=True, text=True)
                self.assertEqual(marker.exists(), enabled)
                self.assertEqual(result.returncode == 0, not (enabled and fails), result.stderr)


if __name__ == "__main__":
    unittest.main()
