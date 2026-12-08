#!/usr/bin/env python3
"""Local product tests are explicit, independent of the deployment workflow."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[4]


class VerificationBoundaryTest(unittest.TestCase):
    def test_local_suite_does_not_become_default_make_target(self):
        result = subprocess.run(["make", "-qp"], cwd=ROOT, capture_output=True, text=True)
        self.assertIn(".DEFAULT_GOAL := build-and-publish", result.stdout)

    def test_explicit_target_forwards_product_suite_and_failure(self):
        for fails in (False, True):
            with self.subTest(fails=fails), tempfile.TemporaryDirectory() as tmp:
                code = Path(tmp)
                (code / "Makefile").write_text("verify-api:\n\t@echo product-suite\n" + ("\t@false\n" if fails else ""))
                result = subprocess.run(["make", "--no-print-directory", "verify-api"], cwd=ROOT,
                                        env={**os.environ, "APPLIANCE_CODE_DIR": str(code)}, capture_output=True, text=True)
                self.assertEqual(result.returncode == 0, not fails, result.stderr)
                self.assertEqual(result.stdout.count("product-suite"), 1)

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
