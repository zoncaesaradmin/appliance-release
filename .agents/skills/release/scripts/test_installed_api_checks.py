#!/usr/bin/env python3
"""Local product-client orchestration fixtures; no claim of real ingress coverage."""
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest

SCRIPTS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("installed", SCRIPTS / "installed-api-checks.py")
installed = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installed)


def product_fixture(root, run_dir):
    repo = root / "appliance-code"
    (repo / "e2etests").mkdir(parents=True)
    contract = repo / "docs/openapi/public/api-contract-v1.json"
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
for audience in ("provider", "operator"):
    expected = os.environ.get("PRODUCT_EXPECT_" + audience.upper() + "_ORIGIN", "")
    flag = "--" + audience + "-origin"
    assert (flag in args) == bool(expected), (flag, args)
    if expected:
        assert args[args.index(flag) + 1] == expected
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
checks = [] if mode == "empty" else [{"name": "public-contract", "status": 0 if mode == "zero-status" else 200, "ok": mode != "failed-check"}]
expected_apps = os.environ.get("PRODUCT_EXPECT_MINI_APPS", "")
assert (expected_apps != "") == ("--mini-apps" in args)
has_sessions = bool(os.environ.get("APPLIANCE_MINI_APP_SESSIONS_FILE"))
if mode == "optional-public-failure" and has_sessions:
    print(json.dumps({"status": "failed", "failureCode": "unexpected_status",
        "checks": [{"name": "public-contract", "status": 503, "ok": False}]}))
    sys.exit(1)
if mode == "no-apps":
    assert not has_sessions
if expected_apps:
    assert args[args.index("--mini-apps") + 1] == expected_apps
    authenticated = mode in ("authenticated", "only-water", "only-bills", "optional-auth-success") and has_sessions
    if mode == "optional-expired" and has_sessions:
        print(json.dumps({"status": "failed", "failureCode": "unexpected_status",
            "checks": checks + [{"name": "mini-app-water-can-customer-anonymous-denied", "status": 401, "ok": True},
                                {"name": "mini-app-water-can-customer-authorized", "status": 401, "ok": False}]}))
        sys.exit(1)
    if mode == "optional-anonymous-failure":
        print(json.dumps({"status": "failed", "failureCode": "unexpected_status",
            "checks": checks + [{"name": "mini-app-water-can-customer-anonymous-denied", "status": 200, "ok": False}]}))
        sys.exit(1)
    if authenticated:
        sessions_path = pathlib.Path(os.environ["APPLIANCE_MINI_APP_SESSIONS_FILE"])
        assert sessions_path.stat().st_mode & 0o077 == 0
        assert json.loads(sessions_path.read_text())["customer"]["session"] == "fixture-session-secret"
    for app in expected_apps.split(","):
        for audience in ("customer", "provider"):
            name = f"mini-app-{app}-{audience}"
            if mode != "skip-app-denial":
                checks.append({"name": name + "-anonymous-denied", "status": 401, "ok": True})
            if authenticated:
                checks.append({"name": name + "-authorized", "status": 200, "ok": True})
            else:
                unrun.append(name + "-authorized")
        if app == "bills":
            if authenticated:
                checks.append({"name": "mini-app-bills-provider-scope-denied", "status": 403, "ok": True})
            else:
                unrun.append("mini-app-bills-provider-scope-denied")
print(json.dumps({"status": "warning" if unrun else "passed", "profile": profile, "unrunChecks": unrun,
    "failureCode": "unexpected_status" if mode == "passed-failure" else "",
    "runtimeCommit": "1111111" if mode == "runtime" else args[args.index("--expected-revision") + 1][:7] if mode == "short" else args[args.index("--expected-revision") + 1],
    "contractSHA256": "mismatch" if mode == "digest" else digest,
    "checks": checks}))
''')
    go.chmod(0o755)
    return {"ZON_WS": str(root), "PATH": f"{binary_dir}:{os.environ['PATH']}", "APPLIANCE_MINI_APP_SESSIONS_FILE": ""}


class InstalledClientTest(unittest.TestCase):
    def test_archived_recovery_uses_original_build_receipt(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "archive"
            archive.mkdir()
            run = root / "run"
            (run / "metadata").mkdir(parents=True)
            (run / "metadata/install.json").write_text(json.dumps({"releaseVersion": "1.2.3"}))
            build = {"releaseVersion": "1.2.3", "releaseId": "original-release", "platformRevision": "a" * 40}
            (archive / "build-publish.json").write_text(json.dumps(build))
            manifest = json.dumps({"releaseId": "original-release"}).encode()
            with tarfile.open(archive / "appliance-1.2.3-foundation-amd64.tar.gz", "w:gz") as pack:
                entry = tarfile.TarInfo("appliance-1.2.3-foundation/release-manifest.json")
                entry.size = len(manifest)
                pack.addfile(entry, io.BytesIO(manifest))
            receipt = installed.recover_build_receipt(run, archive)
            self.assertEqual(json.loads(receipt.read_text()), build)
            receipt.write_text(json.dumps({"releaseId": "stale", "platformRevision": "b" * 40}))
            self.assertEqual(json.loads(installed.recover_build_receipt(run, archive).read_text()), build)
            receipt.unlink()
            build["releaseId"] = "other-release"
            (archive / "build-publish.json").write_text(json.dumps(build))
            with self.assertRaisesRegex(ValueError, "original signed release ID"):
                installed.recover_build_receipt(run, archive)

    def test_pinned_build_uses_its_client_and_contract_instead_of_local_main(self):
        for legacy in (False, True):
            with self.subTest(legacy=legacy), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                run_dir = root / "run"
                settings = product_fixture(root, run_dir)
                repo = root / "appliance-code"
                marker = repo / "e2etests/.gitkeep"
                marker.touch()
                git = ["git", "-C", str(repo)]
                subprocess.run(git + ["add", "e2etests/.gitkeep"], check=True, capture_output=True)
                subprocess.run(git + ["commit", "-m", "Retain client directory"], check=True, capture_output=True)
                pin = subprocess.check_output(git + ["rev-parse", "HEAD"], text=True).strip()
                contract = repo / "docs/openapi/public/api-contract-v1.json"
                if legacy:
                    historical = repo / "services/controlplane-ui/public/api-contract-v1.json"
                    historical.parent.mkdir(parents=True)
                    subprocess.run(git + ["mv", str(contract), str(historical)], check=True, capture_output=True)
                    subprocess.run(git + ["commit", "-m", "Historical fixture"], check=True, capture_output=True)
                    pin = subprocess.check_output(git + ["rev-parse", "HEAD"], text=True).strip()
                    contract = historical
                pinned_digest = hashlib.sha256(contract.read_bytes()).hexdigest()
                contract.write_text('{"openapi":"different"}\n')
                (run_dir / "metadata/build-publish.json").write_text(json.dumps({"platformRevision": pin}))
                result = subprocess.run([
                    "python3", str(SCRIPTS / "installed-api-checks.py"),
                    "--code-dir", str(repo), "--run-dir", str(run_dir),
                    "--base-url", "https://fixture.test", "--expected-profile", "core",
                ], env={**os.environ, **settings}, capture_output=True, text=True, timeout=20)
                self.assertEqual(result.returncode, 0, result.stderr)
                evidence = json.loads((run_dir / "metadata/installed-api.json").read_text())
                self.assertEqual(evidence["sourceRevision"], pin)
                self.assertEqual(evidence["contractSHA256"], pinned_digest)
                self.assertEqual(contract.read_text(), '{"openapi":"different"}\n')

    def test_signed_catalog_selection_drives_mini_app_evidence(self):
        for mode in ("selected", "skip-app-denial", "invalid-status", "empty-selection"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                run_dir = root / "run"
                settings = product_fixture(root, run_dir)
                (run_dir / "metadata/verify.json").write_text(json.dumps({
                    "failed": False, "checks": {"status": {"exitCode": 0}},
                }))
                (run_dir / "logs").mkdir()
                components = [{"name": "k3s", "healthy": True}]
                if mode != "empty-selection":
                    components.extend({"name": f"mini-app-{app}-workload", "healthy": True}
                                      for app in ("bills", "unrelated", "water-can"))
                status = {"schemaVersion": 1, "command": "status", "status": "succeeded",
                          "exitCode": 0, "data": {"componentHealth": components}}
                (run_dir / "logs/status.log").write_text("broken" if mode == "invalid-status" else
                                                        "SSH preamble\n" + json.dumps(status, indent=2))
                env = {**os.environ, **settings, "APPLIANCE_ACCESS_TOKEN": "fixture-token", "PRODUCT_FIXTURE_FAILURE": mode,
                       "PRODUCT_EXPECT_MINI_APPS": "" if mode == "empty-selection" else "water-can,bills"}
                result = subprocess.run(["python3", str(SCRIPTS / "installed-api-checks.py"),
                    "--code-dir", str(root / "appliance-code"), "--run-dir", str(run_dir),
                    "--base-url", "https://fixture.test", "--expected-profile", "application-core"],
                    env=env, capture_output=True, text=True, timeout=10)
                evidence = json.loads((run_dir / "metadata/installed-api.json").read_text())
                self.assertEqual(result.returncode == 0, mode in ("selected", "empty-selection"), result.stderr)
                if mode == "selected":
                    self.assertEqual(evidence["status"], "warning")
                    self.assertCountEqual(evidence["unrunChecks"], installed.MINI_APP_AUTH_CHECKS)
                    self.assertEqual(evidence["miniApps"], ["water-can", "bills"])
                if mode == "empty-selection":
                    self.assertEqual(evidence["status"], "passed")
                    self.assertEqual(evidence["miniApps"], [])
                if mode == "skip-app-denial":
                    self.assertIn("incomplete signed-catalog mini-app evidence", result.stderr)
                if mode == "invalid-status":
                    self.assertIn("invalid signed-catalog selection", result.stderr)

    def test_workspace_evidence_is_bounded_and_origins_exclude_credentials(self):
        for name in ("installed-workspace-hosts", "provider-login", "operator-login", "provider-auth-required"):
            self.assertEqual(len(installed.safe_checks({"checks": [{"name": name, "status": 200, "ok": True}]})), 1)
        for origin in ("https://user:secret@example.test", "https://example.test/path", "https://example.test?secret", "https://example.test:65536"):
            self.assertIsNone(installed.safe_origin(origin))
        self.assertEqual(installed.safe_origin("http://staff.example.test:9443"), "http://staff.example.test:9443")

    def test_required_mini_app_authentication_gate(self):
        for mode in ("missing", "authenticated", "only-water", "only-bills", "no-apps"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root, run_dir = Path(tmp), Path(tmp) / "run"
                settings = product_fixture(root, run_dir)
                (run_dir / "metadata/verify.json").write_text(json.dumps({"failed": False, "checks": {"status": {"exitCode": 0}}}))
                (run_dir / "logs").mkdir()
                apps = {"no-apps": [], "only-water": ["water-can"], "only-bills": ["bills"]}.get(mode, ["water-can", "bills"])
                health = [{"name": "k3s", "healthy": True}] + [{"name": f"mini-app-{app}-workload", "healthy": True} for app in apps]
                health.append({"name": "mini-app-unrelated-workload", "healthy": True})
                (run_dir / "logs/status.log").write_text(json.dumps({"schemaVersion": 1, "command": "status", "status": "succeeded", "exitCode": 0, "data": {"componentHealth": health}}))
                env = {**os.environ, **settings, "APPLIANCE_ACCESS_TOKEN": "fixture-token", "PRODUCT_FIXTURE_FAILURE": mode,
                       "PRODUCT_EXPECT_MINI_APPS": ",".join(apps)}
                if mode != "missing":
                    sessions = root / "sessions.json"
                    sessions.write_text(json.dumps({"customer": {"session": "fixture-session-secret"}}))
                    sessions.chmod(0o600)
                    env["APPLIANCE_MINI_APP_SESSIONS_FILE"] = str(sessions)
                result = subprocess.run(["python3", str(SCRIPTS / "installed-api-checks.py"),
                    "--code-dir", str(root / "appliance-code"), "--run-dir", str(run_dir),
                    "--base-url", "https://fixture.test", "--expected-profile", "core" if mode == "no-apps" else "application-core", "--require-mini-app-auth"],
                    env=env, capture_output=True, text=True, timeout=10)
                evidence = json.loads((run_dir / "metadata/installed-api.json").read_text())
                self.assertEqual(result.returncode == 0, mode != "missing", result.stderr)
                self.assertEqual(evidence["miniAppAuthentication"]["required"], bool(apps))
                self.assertNotIn("fixture-session-secret", json.dumps(evidence) + result.stderr)
                if mode == "missing":
                    self.assertEqual(evidence["status"], "failed")
                    self.assertCountEqual(evidence["unrunChecks"], installed.MINI_APP_AUTH_CHECKS)
                    self.assertEqual(evidence["miniAppAuthentication"]["status"], "failed")
                    self.assertEqual(evidence["miniAppAuthentication"]["passedChecks"], 0)
                else:
                    self.assertEqual(evidence["status"], "passed")
                    self.assertEqual(evidence["unrunChecks"], [])
                    expected = {"authenticated": 5, "only-water": 2, "only-bills": 3, "no-apps": 0}[mode]
                    self.assertEqual(evidence["miniAppAuthentication"]["status"], "passed" if apps else "skipped")
                    self.assertEqual(evidence["miniAppAuthentication"]["passedChecks"], expected)

    def test_optional_mini_app_authentication_preserves_mandatory_checks(self):
        for mode in ("optional-expired", "optional-auth-success", "optional-public-failure", "optional-anonymous-failure"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root, run_dir = Path(tmp), Path(tmp) / "run"
                settings = product_fixture(root, run_dir)
                (run_dir / "metadata/verify.json").write_text(json.dumps({"failed": False, "checks": {"status": {"exitCode": 0}}}))
                (run_dir / "logs").mkdir()
                health = [{"name": "k3s", "healthy": True}] + [{"name": f"mini-app-{app}-workload", "healthy": True} for app in ("water-can", "bills")]
                (run_dir / "logs/status.log").write_text(json.dumps({"schemaVersion": 1, "command": "status", "status": "succeeded", "exitCode": 0, "data": {"componentHealth": health}}))
                sessions = root / "sessions.json"
                sessions.write_text(json.dumps({"customer": {"session": "fixture-session-secret"}}))
                sessions.chmod(0o600)
                env = {**os.environ, **settings, "APPLIANCE_ACCESS_TOKEN": "fixture-token", "PRODUCT_FIXTURE_FAILURE": mode,
                       "PRODUCT_EXPECT_MINI_APPS": "water-can,bills", "APPLIANCE_MINI_APP_SESSIONS_FILE": str(sessions)}
                result = subprocess.run(["python3", str(SCRIPTS / "installed-api-checks.py"),
                    "--code-dir", str(root / "appliance-code"), "--run-dir", str(run_dir),
                    "--base-url", "https://fixture.test", "--expected-profile", "application-core"],
                    env=env, capture_output=True, text=True, timeout=10)
                evidence = json.loads((run_dir / "metadata/installed-api.json").read_text())
                self.assertNotIn("fixture-session-secret", json.dumps(evidence) + result.stderr)
                if mode == "optional-expired":
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(evidence["status"], "warning")
                    self.assertEqual(evidence["miniAppAuthentication"]["failedCheck"]["status"], 401)
                    self.assertCountEqual([c["name"] for c in evidence["checks"] if c["ok"] and c["name"] in installed.MINI_APP_DENIAL_CHECKS], installed.MINI_APP_DENIAL_CHECKS)
                elif mode == "optional-auth-success":
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(evidence["miniAppAuthentication"]["status"], "passed")
                    self.assertEqual(evidence["miniAppAuthentication"]["passedChecks"], 5)
                else:
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertEqual(evidence["status"], "failed")

    def test_explicit_audience_origins_are_forwarded_without_derivation(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            run_dir = root / "run"
            settings = product_fixture(root, run_dir)
            provider, operator = "https://partners.fixture.test:8443", "https://staff.fixture.test:9443"
            env = {**os.environ, **settings, "APPLIANCE_ACCESS_TOKEN": "fixture-token",
                   "PRODUCT_EXPECT_PROVIDER_ORIGIN": provider, "PRODUCT_EXPECT_OPERATOR_ORIGIN": operator}
            result = subprocess.run(["python3", str(SCRIPTS / "installed-api-checks.py"),
                "--code-dir", str(Path(settings["ZON_WS"]) / "appliance-code"), "--run-dir", str(run_dir),
                "--base-url", "https://customer.fixture.test:7443", "--expected-profile", "core",
                "--provider-origin", provider, "--operator-origin", operator],
                env=env, capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            evidence = json.loads((run_dir / "metadata/installed-api.json").read_text())
            self.assertEqual(evidence["providerOrigin"], provider)
            self.assertEqual(evidence["operatorOrigin"], operator)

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
                    subprocess.run(["git", "-C", str(Path(settings["ZON_WS"]) / "appliance-code"), "update-ref", "-d", "refs/remotes/origin/main"], check=True)
                if mode == "dirty":
                    ((Path(settings["ZON_WS"]) / "appliance-code") / "untracked.go").write_text("package fixture\n")
                env = {**os.environ, **settings, "APPLIANCE_ACCESS_TOKEN": "fixture-secret", "PRODUCT_FIXTURE_FAILURE": mode}
                if mode == "no-credentials":
                    env.pop("APPLIANCE_ACCESS_TOKEN", None)
                result = subprocess.run(["python3", str(SCRIPTS / "installed-api-checks.py"),
                    "--code-dir", str(Path(settings["ZON_WS"]) / "appliance-code"), "--run-dir", str(run_dir),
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
