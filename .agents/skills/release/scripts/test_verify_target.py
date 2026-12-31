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

    def test_cloudflare_connector_placement_with_optional_vip(self):
        # Exercise the normal target-verification entrypoint with single,
        # full and sparse ingress placement, with no VIP or real SSH access.
        for servers, replicas, connected in [(1, 1, 1), (3, 3, 3), (3, 2, 2), (3, 3, 2)]:
            with self.subTest(servers=servers, replicas=replicas, connected=connected), tempfile.TemporaryDirectory(prefix="ingress-fixture-") as tmp:
                root = Path(tmp)
                fake_ssh = root / "ssh"
                fake_ssh.write_text('''#!/usr/bin/env python3
import json, os, sys
command = sys.argv[-1]
if "zon-release-ssh" in command:
    command = sys.stdin.read()
address = next((a.split("@", 1)[-1] for a in sys.argv if a.startswith("fixture@")), "192.0.2.10")
if "fixture-status" in command:
    print(json.dumps({"schemaVersion": 1, "command": "status", "status": "succeeded", "exitCode": 0,
        "data": {"k3sHealthy": True, "componentHealth": [{"name": "ingress", "healthy": True}]}}))
elif "fixture-verify" in command:
    print(json.dumps({"schemaVersion": 1, "command": "verify", "status": "succeeded", "exitCode": 0,
        "data": {"manifestValid": True, "entriesFailed": [], "entriesVerified": 1}}))
elif "kubectl get nodes --no-headers" in command:
    for i in range(int(os.environ["FIXTURE_SERVERS"])):
        print(f"192-0-2-{10+i} Ready control-plane,etcd 1m v1.36.8+k3s1")
elif "ip -4 route" in command:
    print(address)
elif "zon-cloudflared.service" in command:
    print("connector ready" if int(address.split(".")[-1]) < 10 + int(os.environ["FIXTURE_CONNECTED"]) else "connector standby")
elif "curl " in command:
    print("200")
sys.exit(0)
''')
                fake_ssh.chmod(0o755)
                (root / "sleep").write_text("#!/bin/sh\nexit 0\n")
                (root / "sleep").chmod(0o755)
                devhost = root / "devhost.json"
                devhost.write_text(json.dumps({"target_host": {"alias": ",".join(f"fixture@192.0.2.{10+i}" for i in range(servers))}}))
                install = root / "install.json"
                install.write_text(json.dumps({"install": {"appliance_profile": "core", "appliance_name": "fixture", "dns_zone": "test.invalid",
                    "tls_termination": "cloudflare", "deployment": {"ingress": {"replicas": replicas}}}, "verification": {
                    "status_command": "fixture-status", "verify_command": "fixture-verify",
                    "service_health_command": "fixture-health", "app_version_command": "fixture-version",
                    "smoke_test_command": "fixture-smoke", "failure_log_command": "fixture-logs",
                    "smoke_test_retries": 1, "smoke_test_retry_delay_seconds": 1,
                    "allow_ingress_warning": False, "allow_verify_schema_bug": False,
                    "artifact": {"enabled": False}, "dns": {"enabled": False}}}))
                run_dir = root / "run"
                result = subprocess.run(["bash", str(SCRIPTS / "verify-target.sh"), "--config", str(devhost),
                    "--install-config", str(install), "--run-dir", str(run_dir)],
                    env={**os.environ, "PATH": f"{root}:{os.environ['PATH']}", "PRODUCT_VERSION": "0.1.0",
                         "APPLIANCE_TARGET_SUDO_PASSWORD": "fixture-only", "FIXTURE_SERVERS": str(servers), "FIXTURE_CONNECTED": str(connected)},
                    capture_output=True, text=True, timeout=90)
                metadata = run_dir / "metadata/verify.json"
                self.assertTrue(metadata.exists(), result.stderr + result.stdout)
                cluster = json.loads(metadata.read_text())["checks"]["cluster"]
                self.assertEqual(cluster["serverCount"], servers)
                self.assertEqual(cluster["ingressReplicas"], replicas)
                self.assertIsNone(cluster["lanVIP"]["address"])
                self.assertIsNone(cluster["lanVIP"]["exitCode"])
                self.assertEqual(cluster["cloudflare"]["exitCode"], 0 if replicas == connected else 1, result.stdout + result.stderr)
                self.assertEqual(result.returncode == 0, replicas == connected, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
