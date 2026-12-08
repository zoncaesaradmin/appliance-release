#!/usr/bin/env python3
"""Local fixture repositories prove gate failure and revision guards."""
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("api_preflight", Path(__file__).with_name("api-preflight.py"))
preflight = importlib.util.module_from_spec(spec)
spec.loader.exec_module(preflight)


class PreflightTest(unittest.TestCase):
    def fixture(self, root, recipe="@true"):
        repo = root / "code"
        repo.mkdir()
        def git(*args):
            return subprocess.check_output(["git", "-C", str(repo), *args], stderr=subprocess.DEVNULL, text=True).strip()
        git("init", "--initial-branch=main")
        git("config", "user.name", "Fixture")
        git("config", "user.email", "fixture@example.invalid")
        (repo / "Makefile").write_text(f"verify-api:\n\t{recipe}\n")
        git("add", ".")
        git("commit", "-m", "fixture")
        git("update-ref", "refs/remotes/origin/main", "HEAD")
        return repo, git

    def test_gate_executes_once_and_retains_revision(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo, git = self.fixture(root, "@echo executed")
            self.assertEqual(preflight.run(repo, "main", root / "run"), 0)
            evidence = json.loads((root / "run/metadata/api-preflight.json").read_text())
            self.assertEqual(evidence["sourceRevision"], git("rev-parse", "HEAD"))
            self.assertEqual(evidence["status"], "passed")
            self.assertEqual((root / "run/logs/api-preflight.log").read_text().count("executed"), 1)

    def test_failed_or_missing_gate_fails(self):
        for recipe in ["@false", "@$(MAKE) missing-target"]:
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                repo, _ = self.fixture(root, recipe)
                self.assertEqual(preflight.run(repo, "main", root / "run"), 1)
                evidence = json.loads((root / "run/metadata/api-preflight.json").read_text())
                self.assertEqual(evidence["status"], "failed")
                self.assertNotEqual(evidence["exitCode"], 0)

    def test_dirty_missing_or_mismatched_ref_fails(self):
        for mode in ["dirty", "missing", "behind"]:
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                repo, git = self.fixture(root)
                if mode == "dirty":
                    (repo / "untracked.go").write_text("package fixture\n")
                elif mode == "missing":
                    git("update-ref", "-d", "refs/remotes/origin/main")
                else:
                    git("commit", "--allow-empty", "-m", "new commit")
                self.assertEqual(preflight.run(repo, "main", root / "run"), 1)

    def test_source_change_during_gate_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo, _ = self.fixture(root, "@touch source-change.go")
            self.assertEqual(preflight.run(repo, "main", root / "run"), 1)

    def test_gate_is_before_first_ssh(self):
        script = Path(__file__).with_name("run-build-and-publish-on-build-host.sh").read_text()
        self.assertLess(script.index('python3 "${SCRIPT_DIR}/api-preflight.py"'), script.index('$(ssh '))


if __name__ == "__main__":
    unittest.main()
