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
    (metadata / "api-preflight.json").write_text(json.dumps({"status": "passed", "sourceRevision": git("rev-parse", "HEAD")}))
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
assert os.environ.get("APPLIANCE_ACCESS_TOKEN")
if os.environ.get("PRODUCT_EXPECT_OPERATOR_TOKEN"):
    assert os.environ.get("APPLIANCE_OPERATOR_TOKEN") == "fake-operator-token"
mode = os.environ.get("PRODUCT_FIXTURE_FAILURE", "")
if mode == "exit": sys.exit(1)
profile = args[args.index("--expected-profile") + 1]
contract = pathlib.Path(args[args.index("--contract-file") + 1])
digest = hashlib.sha256(contract.read_bytes()).hexdigest()
print(json.dumps({"status": "passed", "profile": profile,
    "runtimeCommit": "1111111" if mode == "runtime" else args[args.index("--expected-revision") + 1][:7] if mode == "short" else args[args.index("--expected-revision") + 1],
    "contractSHA256": "mismatch" if mode == "digest" else digest,
    "checks": [] if mode == "empty" else [{"name": "fixture-check", "status": 200, "ok": mode != "failed-check"}]}))
''')
    go.chmod(0o755)
    return {"APPLIANCE_CODE_DIR": str(repo), "PATH": f"{binary_dir}:{os.environ['PATH']}"}


class InstalledClientTest(unittest.TestCase):
    def test_success_and_failures(self):
        for mode in ["", "short", "exit", "digest", "empty", "failed-check", "revision", "runtime"]:
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                run_dir = root / "run"
                settings = product_fixture(root, run_dir)
                if mode == "revision":
                    (run_dir / "metadata/api-preflight.json").write_text('{"status":"passed","sourceRevision":"wrong"}')
                env = {**os.environ, **settings, "APPLIANCE_ACCESS_TOKEN": "fixture-secret", "PRODUCT_FIXTURE_FAILURE": mode}
                result = subprocess.run(["python3", str(SCRIPTS / "installed-api-checks.py"),
                    "--code-dir", settings["APPLIANCE_CODE_DIR"], "--run-dir", str(run_dir),
                    "--base-url", "http://127.0.0.1:1", "--expected-profile", "core", "--connect-ip", "127.0.0.1"],
                    env=env, text=True, capture_output=True, timeout=10)
                success = mode in ("", "short")
                self.assertEqual(result.returncode == 0, success, result.stderr)
                evidence = (run_dir / "metadata/installed-api.json").read_text()
                self.assertNotIn("fixture-secret", evidence)
                self.assertEqual(json.loads(evidence)["status"], "passed" if success else "failed")


if __name__ == "__main__":
    unittest.main()
