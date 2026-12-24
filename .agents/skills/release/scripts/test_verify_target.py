#!/usr/bin/env python3
"""Run the real verification shell with a local SSH fixture, never a target."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent


class TargetShellTest(unittest.TestCase):
    def test_warning_preserves_original_status_and_other_failures(self):
        for smoke_failure in [False, True]:
            with tempfile.TemporaryDirectory(prefix="target-verify-fixture-") as tmp:
                root = Path(tmp)
                fake_ssh = root / "ssh"
                fake_ssh.write_text('''#!/usr/bin/env python3
import json, os, sys
command = sys.argv[-1]
if "zon-release-ssh" in command:
    command = sys.stdin.read()
if "fixture-status" in command:
    print(json.dumps({"schemaVersion": 1, "command": "status", "status": "succeeded", "exitCode": 1,
        "data": {"k3sHealthy": True, "componentHealth": [{"name": "ingress", "healthy": False,
            "detail": "no ingress route found in namespace ace-control"}]}}))
    sys.exit(1)
if "fixture-verify" in command:
    print(json.dumps({"schemaVersion": 1, "command": "verify", "status": "succeeded", "exitCode": 0,
        "data": {"manifestValid": True, "entriesFailed": [], "entriesVerified": 1}}))
elif "fixture-smoke" in command and os.environ.get("FIXTURE_SMOKE_FAIL") == "true":
    sys.exit(7)
elif "ip -4 route" in command:
    print("192.0.2.10")
elif "curl " in command:
    print("200")
sys.exit(0)
''')
                fake_ssh.chmod(0o755)
                devhost = root / "devhost.json"
                devhost.write_text(json.dumps({"target_host": {"alias": "fixture@192.0.2.10"}}))
                install = root / "install.json"
                install.write_text(json.dumps({"install": {"appliance_profile": "core"}, "verification": {
                    "status_command": "fixture-status", "verify_command": "fixture-verify",
                    "service_health_command": "fixture-health", "app_version_command": "fixture-version",
                    "smoke_test_command": "fixture-smoke", "failure_log_command": "fixture-logs",
                    "smoke_test_retries": 1, "smoke_test_retry_delay_seconds": 1,
                    "allow_ingress_warning": True, "allow_verify_schema_bug": True,
                    "artifact": {"enabled": False}, "dns": {"enabled": False}}}))
                run_dir = root / "run"
                result = subprocess.run(["bash", str(SCRIPTS / "verify-target.sh"), "--config", str(devhost),
                    "--install-config", str(install), "--run-dir", str(run_dir)],
                    env={**os.environ, "PATH": f"{root}:{os.environ['PATH']}", "PRODUCT_VERSION": "0.1.0",
                         "APPLIANCE_TARGET_SUDO_PASSWORD": "fixture-only", "FIXTURE_SMOKE_FAIL": str(smoke_failure).lower()},
                    capture_output=True, text=True, timeout=30)
                metadata = run_dir / "metadata/verify.json"
                self.assertTrue(metadata.exists(), result.stderr + result.stdout)
                evidence = json.loads(metadata.read_text())
                self.assertEqual(result.returncode != 0, smoke_failure, result.stderr + result.stdout)
                self.assertEqual(evidence["failed"], smoke_failure)
                self.assertEqual(evidence["checks"]["status"]["exitCode"], 1)
                self.assertEqual(evidence["checks"]["smokeTest"]["exitCode"], 7 if smoke_failure else 0)
                self.assertEqual(evidence["knownIssues"], ["status-ingress-warning"])


if __name__ == "__main__":
    unittest.main()
