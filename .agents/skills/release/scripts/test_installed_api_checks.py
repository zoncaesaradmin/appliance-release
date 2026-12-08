#!/usr/bin/env python3
"""Local product-client orchestration fixtures; no claim of real ingress coverage."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("installed", SCRIPTS / "installed-api-checks.py")
installed = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installed)


def product_fixture(root, run_dir):
    repo = root / "product-code"
    (repo / "e2etests").mkdir(parents=True)
    contract = repo / "services/controlplane-ui/public/api-contract-v1.json"
    contract.parent.mkdir(parents=True)
    contract.write_text('{"openapi":"3.1.0"}\n')
    def git(*args):
        return subprocess.check_output(["git", "-C", str(repo), *args], stderr=subprocess.DEVNULL, text=True).strip()
    git("init", "--initial-branch=main")
    git("config", "user.name", "Fixture")
    git("config", "user.email", "fixture@example.invalid")
    git("add", ".")
    git("commit", "-m", "fixture")
    git("update-ref", "refs/remotes/origin/main", "HEAD")
    metadata = run_dir / "metadata"
    metadata.mkdir(parents=True, exist_ok=True)
    binary_dir = root / "tools/bin"
    binary_dir.mkdir(parents=True)
    go = binary_dir / "go"
    go.write_text('''#!/usr/bin/env python3
import hashlib, json, os, pathlib, sys
args = sys.argv[1:]
if args == ["env", "GOROOT"]:
    print(pathlib.Path(__file__).resolve().parents[1]); sys.exit(0)
assert args[:4] == ["run", "-mod=readonly", "./cmd/api-smoke", "--product-smoke"]
assert os.environ["GOPROXY"] == "off" and os.environ["GOTOOLCHAIN"] == "local"
if os.environ.get("PRODUCT_EXPECT_BASE_URL"):
    assert args[args.index("--base-url") + 1] == os.environ["PRODUCT_EXPECT_BASE_URL"]
    assert args[args.index("--connect-ip") + 1] == "127.0.0.1"
if os.environ.get("PRODUCT_EXPECT_OPERATOR_TOKEN"):
    assert os.environ.get("APPLIANCE_OPERATOR_TOKEN") == "fake-operator-token"
mode = os.environ.get("PRODUCT_FIXTURE_FAILURE", "")
if mode == "exit":
    print("fixture-secret compiler detail", file=sys.stderr); sys.exit(1)
profile = args[args.index("--expected-profile") + 1]
contract = pathlib.Path(args[args.index("--contract-file") + 1])
digest = hashlib.sha256(contract.read_bytes()).hexdigest()
if mode in ("contract404", "unknown-failure"):
    print("fixture-secret raw upstream response", file=sys.stderr)
    print(json.dumps({"status": "failed", "profile": profile,
        "failureCode": "unexpected_status" if mode == "contract404" else "fixture-secret",
        "checks": [{"name": "public-contract", "status": 404, "ok": False}]}))
    sys.exit(1)
unrun = ["console-session"] if not os.environ.get("APPLIANCE_ACCESS_TOKEN") else []
if mode == "skip-supplied": unrun = ["console-session"]
if mode == "skip-public": unrun = ["public-contract"]
if mode == "duplicate-skip": unrun = ["console-session", "console-session"]
print(json.dumps({"status": "warning" if unrun else "passed", "profile": profile, "unrunChecks": unrun,
    "failureCode": "unexpected_status" if mode == "passed-failure" else "",
    "runtimeCommit": "1111111" if mode == "runtime" else args[args.index("--expected-revision") + 1][:7] if mode == "short" else args[args.index("--expected-revision") + 1],
    "contractSHA256": "mismatch" if mode == "digest" else digest,
    "checks": [] if mode == "empty" else [{"name": "public-contract", "status": 0 if mode == "zero-status" else 200, "ok": mode != "failed-check"}]}))
''')
    go.chmod(0o755)
    return {"APPLIANCE_CODE_DIR": str(repo), "PATH": f"{binary_dir}:{os.environ['PATH']}"}


class InstalledClientTest(unittest.TestCase):
    def test_malformed_check_evidence_is_not_retained(self):
        for check in [
            {"name": ["public-contract"], "status": 404, "ok": False},
            {"name": "fixture-secret", "status": 404, "ok": False},
            {"name": "public-contract", "status": True, "ok": False},
            {"name": "public-contract", "status": 999, "ok": False},
            {"name": "public-contract", "status": 404, "ok": "false"},
        ]:
            with self.subTest(check=check):
                self.assertEqual(installed.safe_checks({"checks": [check]}), [])

    def test_success_and_failures(self):
        for mode in ["", "short", "no-credentials", "exit", "digest", "empty", "failed-check", "revision", "dirty", "runtime", "contract404", "unknown-failure", "passed-failure", "zero-status", "skip-supplied", "skip-public", "duplicate-skip"]:
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                run_dir = root / "run"
                settings = product_fixture(root, run_dir)
                if mode == "revision":
                    subprocess.run(["git", "-C", settings["APPLIANCE_CODE_DIR"], "update-ref", "-d", "refs/remotes/origin/main"], check=True)
                if mode == "dirty":
                    (Path(settings["APPLIANCE_CODE_DIR"]) / "untracked.go").write_text("package fixture\n")
                env = {**os.environ, **settings, "APPLIANCE_ACCESS_TOKEN": "fixture-secret", "PRODUCT_FIXTURE_FAILURE": mode}
                if mode == "no-credentials":
                    env.pop("APPLIANCE_ACCESS_TOKEN", None)
                result = subprocess.run(["python3", str(SCRIPTS / "installed-api-checks.py"),
                    "--code-dir", settings["APPLIANCE_CODE_DIR"], "--run-dir", str(run_dir),
                    "--base-url", "http://127.0.0.1:1", "--expected-profile", "core", "--connect-ip", "127.0.0.1"],
                    env=env, text=True, capture_output=True, timeout=10)
                success = mode in ("", "short", "no-credentials")
                self.assertEqual(result.returncode == 0, success, result.stderr)
                evidence = (run_dir / "metadata/installed-api.json").read_text()
                self.assertNotIn("fixture-secret", evidence)
                self.assertNotIn("fixture-secret", result.stderr)
                self.assertEqual(json.loads(evidence)["status"], "warning" if mode == "no-credentials" else "passed" if success else "failed")
                if mode == "contract404":
                    details = json.loads(evidence)
                    self.assertEqual(details["failureCode"], "unexpected_status")
                    self.assertEqual(details["failedCheck"], {"name": "public-contract", "status": 404, "ok": False})
                    self.assertIn("public-contract", details["reason"])
                    self.assertIn("HTTP 404", result.stderr)
                if mode == "no-credentials":
                    self.assertEqual(json.loads(evidence)["unrunChecks"], ["console-session"])


if __name__ == "__main__":
    unittest.main()
