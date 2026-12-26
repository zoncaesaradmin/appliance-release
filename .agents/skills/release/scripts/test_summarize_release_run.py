#!/usr/bin/env python3
"""Local tests for summarize-release-run.py."""

import json
import subprocess
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[4]
SUMMARIZER = ROOT / ".agents" / "skills" / "release" / "scripts" / "summarize-release-run.py"


def write_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def test_complete_report() -> None:
    with tempfile.TemporaryDirectory(prefix="release-run-summary-") as tmp_dir:
        run_dir = Path(tmp_dir)
        metadata_dir = run_dir / "metadata"
        write_json(
            metadata_dir / "run-release-flow.json",
            {
                "configPath": "/tmp/config.yaml",
                "runDir": str(run_dir),
                "releaseVersion": "0.1.0",
                "applianceProfile": "core",
                "status": "passed",
                "exitCode": 0,
                "steps": {
                    "buildPublishSkipped": False,
                    "installSkipped": False,
                    "bootstrapAdminSkipped": False,
                    "targetVerifySkipped": False,
                    "clientVerifySkipped": False,
                },
                "metadataFiles": {
                    "buildPublish": str(metadata_dir / "build-publish.json"),
                    "install": str(metadata_dir / "install.json"),
                    "targetVerify": str(metadata_dir / "verify.json"),
                    "clientVerify": str(metadata_dir / "client-verify.json"),
                },
            },
        )
        write_json(
            metadata_dir / "build-publish.json",
            {
                "releaseVersion": "0.1.0",
                "remoteReleaseCommit": "abc123",
                "artifactChecksums": [{"path": "bundle.tar.gz", "digest": "sha256:x"}],
                "releaseInputArtifacts": {},
                "bundleEntries": [],
                "logs": {"releaseArtifactValidation": str(run_dir / "logs" / "release-artifact-validation.json")},
            },
        )
        write_json(metadata_dir / "installed-api.json", {
            "status": "passed", "sourceRevision": "abc123", "checks": [{"name": "fixture", "ok": True}]})
        write_json(
            metadata_dir / "install.json",
            {
                "targetHost": "target",
                "releaseVersion": "0.1.0",
                "applianceProfile": "core",
                "bundleDir": "/tmp/appliance",
                "installMode": "upgrade",
                "log": str(run_dir / "logs" / "install.log"),
            },
        )
        write_json(
            metadata_dir / "verify.json",
            {
                "failed": False,
                "warnings": ["allowed ingress warning"],
                "checks": {
                    "serviceHealth": {"exitCode": 0, "log": str(run_dir / "logs" / "service.log")},
                    "artifact": {"enabled": True, "readiness": {"exitCode": 0}},
                },
            },
        )
        write_json(
            metadata_dir / "client-verify.json",
            {
                "baseUrl": "https://target",
                "username": "admin",
                "checks": {
                    "login": {"statusCode": 200},
                    "artifact": {
                        "enabled": True,
                        "catalogStatusCode": 200,
                        "catalogFiltered": True,
                        "anonymousCatalogStatusCode": 401,
                        "v2ChallengeStatusCode": 401,
                        "tokenIssuanceStatusCode": 200,
                        "deniedScopeStatusCode": 200,
                        "deniedScopeEnforced": False,
                        "deniedScopeGranted": False,
                        "malformedTokenStatusCode": 401,
                        "tokenRevokeStatusCode": 204,
                        "revokedCredentialStatusCode": 401,
                        "revokedTokenChecked": True,
                    },
                },
            },
        )

        result = subprocess.run(
            ["python3", str(SUMMARIZER), "--run-dir", str(run_dir)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        if result.returncode != 0:
            raise AssertionError(result.stderr)
        report = json.loads((metadata_dir / "release-report.json").read_text(encoding="utf-8"))
        if report["overallStatus"] != "warning":
            raise AssertionError(report)
        if not str(report.get("generatedAt", "")).endswith("Z"):
            raise AssertionError(report)
        if report["steps"]["targetVerify"]["warningCount"] != 1:
            raise AssertionError(report)
        if report["steps"]["targetVerify"]["artifact"]["readinessExitCode"] != 0:
            raise AssertionError(report)
        if report["steps"]["clientVerify"]["artifact"]["tokenIssuanceStatusCode"] != 200:
            raise AssertionError(report)
        if report["steps"]["clientVerify"]["artifact"]["deniedScopeEnforced"] is not False:
            raise AssertionError(report)
        if not (run_dir / "release-report.md").is_file():
            raise AssertionError("missing markdown report")
        markdown = (run_dir / "release-report.md").read_text(encoding="utf-8")
        if "Generated at:" not in markdown:
            raise AssertionError(markdown)


def test_missing_unskipped_metadata_fails_summary_status() -> None:
    with tempfile.TemporaryDirectory(prefix="release-run-summary-") as tmp_dir:
        run_dir = Path(tmp_dir)
        metadata_dir = run_dir / "metadata"
        write_json(
            metadata_dir / "run-release-flow.json",
            {
                "runDir": str(run_dir),
                "releaseVersion": "0.1.0",
                "status": "passed",
                "exitCode": 0,
                "steps": {
                    "buildPublishSkipped": False,
                    "installSkipped": True,
                    "bootstrapAdminSkipped": True,
                    "targetVerifySkipped": False,
                    "clientVerifySkipped": True,
                },
                "metadataFiles": {
                    "buildPublish": str(metadata_dir / "build-publish.json"),
                },
            },
        )
        result = subprocess.run(
            ["python3", str(SUMMARIZER), "--run-dir", str(run_dir)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        if result.returncode != 0:
            raise AssertionError(result.stderr)
        report = json.loads((metadata_dir / "release-report.json").read_text(encoding="utf-8"))
        if report["overallStatus"] != "failed":
            raise AssertionError(report)
        if report["steps"]["buildPublish"]["status"] != "missing":
            raise AssertionError(report)


def test_wrapper_failure_marks_report_failed() -> None:
    with tempfile.TemporaryDirectory(prefix="release-run-summary-") as tmp_dir:
        run_dir = Path(tmp_dir)
        metadata_dir = run_dir / "metadata"
        write_json(
            metadata_dir / "run-release-flow.json",
            {
                "runDir": str(run_dir),
                "releaseVersion": "0.1.0",
                "status": "failed",
                "exitCode": 42,
                "steps": {
                    "buildPublishSkipped": True,
                    "installSkipped": True,
                    "bootstrapAdminSkipped": True,
                    "targetVerifySkipped": False,
                    "clientVerifySkipped": True,
                },
                "metadataFiles": {},
            },
        )
        result = subprocess.run(
            ["python3", str(SUMMARIZER), "--run-dir", str(run_dir)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        if result.returncode != 0:
            raise AssertionError(result.stderr)
        report = json.loads((metadata_dir / "release-report.json").read_text(encoding="utf-8"))
        if report["overallStatus"] != "failed":
            raise AssertionError(report)
        if report["wrapperExitCode"] != 42:
            raise AssertionError(report)


def test_failed_install_metadata_marks_install_failed() -> None:
    with tempfile.TemporaryDirectory(prefix="release-run-summary-") as tmp_dir:
        run_dir = Path(tmp_dir)
        metadata_dir = run_dir / "metadata"
        write_json(
            metadata_dir / "run-release-flow.json",
            {
                "runDir": str(run_dir),
                "releaseVersion": "0.1.0",
                "status": "failed",
                "exitCode": 1,
                "steps": {
                    "buildPublishSkipped": True,
                    "installSkipped": False,
                    "bootstrapAdminSkipped": True,
                    "targetVerifySkipped": True,
                    "clientVerifySkipped": True,
                },
                "metadataFiles": {
                    "install": str(metadata_dir / "install.json"),
                },
            },
        )
        write_json(
            metadata_dir / "install.json",
            {
                "targetHost": "target",
                "releaseVersion": "0.1.0",
                "applianceProfile": "storage",
                "bundleDir": "/tmp/appliance",
                "installMode": "install",
                "log": str(run_dir / "logs" / "install.log"),
                "status": "failed",
                "exitCode": 17,
            },
        )
        result = subprocess.run(
            ["python3", str(SUMMARIZER), "--run-dir", str(run_dir)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        if result.returncode != 0:
            raise AssertionError(result.stderr)
        report = json.loads((metadata_dir / "release-report.json").read_text(encoding="utf-8"))
        if report["steps"]["install"]["status"] != "failed":
            raise AssertionError(report)
        if report["steps"]["install"]["exitCode"] != 17:
            raise AssertionError(report)


def main() -> None:
    test_complete_report()
    test_missing_unskipped_metadata_fails_summary_status()
    test_wrapper_failure_marks_report_failed()
    test_failed_install_metadata_marks_install_failed()
    test_local_test_receipts_are_not_deployment_requirements()
    test_optional_account_checks_are_visible_and_do_not_mask_failures()
    print("summarize-release-run tests passed")


def test_local_test_receipts_are_not_deployment_requirements() -> None:
    with tempfile.TemporaryDirectory(prefix="separate-local-verification-") as tmp_dir:
        run_dir = Path(tmp_dir)
        write_json(run_dir / "metadata/api-preflight.json", {"status": "failed", "sourceRevision": "fixture"})
        result = subprocess.run(["python3", str(SUMMARIZER), "--run-dir", str(run_dir)], capture_output=True, text=True)
        assert result.returncode == 0, result.stderr
        report = json.loads((run_dir / "metadata/release-report.json").read_text())
        assert report["overallStatus"] == "passed", report
        assert "apiPreflight" not in report["steps"], report


def test_optional_account_checks_are_visible_and_do_not_mask_failures() -> None:
    with tempfile.TemporaryDirectory(prefix="optional-account-summary-") as tmp_dir:
        run_dir = Path(tmp_dir)
        client = {"status": "warning", "unrunAuthenticatedChecks": ["login", "session", "operators", "artifact"],
                  "checks": {"productAPI": {"status": "warning"}}}
        write_json(run_dir / "metadata/client-verify.json", client)
        auth = {"status": "passed", "required": True, "source": "local-otp", "passedChecks": 5, "expectedChecks": 5}
        write_json(run_dir / "metadata/installed-api.json", {"status": "warning", "unrunChecks": ["console-session"], "miniAppAuthentication": auth})
        def summarize():
            result = subprocess.run(["python3", str(SUMMARIZER), "--run-dir", str(run_dir)], capture_output=True, text=True)
            assert result.returncode == 0, result.stderr
            return json.loads((run_dir / "metadata/release-report.json").read_text())
        report = summarize()
        assert report["overallStatus"] == "warning", report
        assert report["steps"]["installedAPI"]["unrunChecks"] == ["console-session"]
        assert report["steps"]["installedAPI"]["miniAppAuthentication"] == auth
        assert "Mini-app authentication: `passed` (5/5 checks, required, local-otp)" in (run_dir / "release-report.md").read_text()
        assert "Authenticated checks not run" in (run_dir / "release-report.md").read_text()
        client["checks"]["login"] = {"statusCode": 401}
        write_json(run_dir / "metadata/client-verify.json", client)
        assert summarize()["overallStatus"] == "failed"
        del client["checks"]["login"]
        client["checks"]["productAPI"]["status"] = "failed"
        write_json(run_dir / "metadata/client-verify.json", client)
        assert summarize()["overallStatus"] == "failed"


if __name__ == "__main__":
    main()
