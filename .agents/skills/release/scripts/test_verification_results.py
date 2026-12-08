#!/usr/bin/env python3
"""Fixtures for healthy, warning-only and invalid target results."""
import json
import unittest
import os
from pathlib import Path
import re
import subprocess
import tempfile

from verification_results import classify


def envelope(command, data, code=0):
    return json.dumps({"schemaVersion": 1, "command": command, "status": "succeeded",
                       "exitCode": code, "data": data}, indent=2)


class ResultsTest(unittest.TestCase):
    def evaluate(self, unhealthy=None, status_code=0, verify_code=0, verify=None):
        components = [{"name": "k3s", "healthy": True}]
        components.extend(unhealthy or [])
        return classify(envelope("status", {"k3sHealthy": True, "componentHealth": components}, status_code),
                        envelope("verify", verify if verify is not None else {
                            "manifestValid": True, "entriesFailed": [], "entriesVerified": 1}, verify_code),
                        status_code, verify_code, True)

    def test_healthy_has_no_warning(self):
        self.assertEqual(self.evaluate()["warnings"], [])
        self.assertEqual(self.evaluate()["errors"], [])

    def test_explicit_missing_ingress_only(self):
        result = self.evaluate([{"name": "ingress", "healthy": False,
                                 "detail": "no ingress route found in namespace ace-control"}], 1)
        self.assertTrue(result["warnings"])
        self.assertFalse(result["errors"])

    def test_ingress_errors_are_not_blanket_exempted(self):
        for detail in ["", "permission denied", "timeout"]:
            self.assertTrue(self.evaluate([{"name": "ingress", "healthy": False,
                                            "detail": detail}], 1)["errors"])

    def test_verify_failure_with_valid_receipt_is_failure(self):
        self.assertTrue(self.evaluate(verify_code=1)["errors"])

    def test_warning_cannot_hide_verify_failure(self):
        self.assertTrue(self.evaluate([{"name": "ingress", "healthy": False,
                                        "detail": "no ingress route found in namespace ace-control"}], 1, 1)["errors"])

    def test_other_component_failure_is_not_warning(self):
        self.assertTrue(self.evaluate([{"name": "chart", "healthy": False}], 1)["errors"])

    def test_invalid_receipt_fails_even_with_zero_exit(self):
        for data in [{}, {"manifestValid": True, "entriesFailed": None},
                     {"manifestValid": False, "entriesFailed": []},
                     {"manifestValid": True, "entriesFailed": ["bad"]}]:
            self.assertTrue(self.evaluate(verify=data)["errors"])

    def test_malformed_or_unauthorized_results_fail(self):
        for text in ["", "not json", '{"error":"unauthorized"}', '[]']:
            self.assertTrue(classify(text, text, 0, 0, True)["errors"])

    def test_no_allowance_for_disabled_exception(self):
        status = envelope("status", {"k3sHealthy": True, "componentHealth": [
            {"name": "ingress", "healthy": False, "detail": "no ingress route found in namespace ace-control"}]}, 1)
        verify = envelope("verify", {"manifestValid": True, "entriesFailed": [], "entriesVerified": 1})
        self.assertTrue(classify(status, verify, 1, 0, False)["errors"])

    def test_report_warning_never_erases_other_stage_failure(self):
        scripts = Path(__file__).resolve().parent
        shell = (scripts / "verify-target.sh").read_text()
        program = re.search(r'final_failed="\$\(PYTHONPATH=.*?<<\'PY\'\n(.*?)\nPY', shell, re.S).group(1)
        for other_failed in [False, True]:
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / "logs").mkdir()
                (root / "logs/status.log").write_text(envelope("status", {
                    "k3sHealthy": True, "componentHealth": [
                        {"name": "ingress", "healthy": False, "detail": "no ingress route found in namespace ace-control"}]}, 1))
                (root / "logs/verify.log").write_text(envelope("verify", {
                    "manifestValid": True, "entriesFailed": [], "entriesVerified": 1}))
                args = [str(root / "verify.json"), "install", "devhost", "target",
                        "status", "verify", "health", "version", "smoke", "ui", "false", "", "",
                        "1", "0", "0", "0", "0", "0", "", "",
                        "true" if other_failed else "false", str(root), "true", "true"]
                result = subprocess.run(["python3", "-", *args], input=program, text=True,
                                        capture_output=True, env={**os.environ, "PYTHONPATH": str(scripts)})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads((root / "verify.json").read_text())["failed"], other_failed)


if __name__ == "__main__":
    unittest.main()
