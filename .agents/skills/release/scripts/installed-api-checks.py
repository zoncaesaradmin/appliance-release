#!/usr/bin/env python3
"""Run the version-matched product-owned read-only client on the devhost."""

import argparse
from contextlib import nullcontext
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
from urllib.parse import urlsplit

from verification_results import command_result
from mini_app_sessions import local_otp_sessions

SMOKE_APPS = ("water-can", "bills")
MINI_APP_DENIAL_CHECKS = {f"mini-app-{app}-{audience}-anonymous-denied" for app in SMOKE_APPS
                          for audience in ("customer", "provider")}
MINI_APP_AUTH_CHECKS = {f"mini-app-{app}-{audience}-authorized" for app in SMOKE_APPS
                       for audience in ("customer", "provider")} | {"mini-app-bills-provider-scope-denied"}
MINI_APP_CHECKS = MINI_APP_DENIAL_CHECKS | MINI_APP_AUTH_CHECKS

CHECK_NAMES = {
    "product-inputs", "public-contract", "runtime-revision", "installed-capabilities",
    "installed-base-capability", "console-session",
    "provider-route-isolated", "commerce-auth-required", "operator-providers",
    "console-cannot-act-as-operator", "operator-offerings", "operator-overview",
    "installed-workspace-hosts", "provider-login", "operator-login", "provider-auth-required",
} | MINI_APP_CHECKS | {"mini-app-inputs"}
AUTH_CHECKS = {"console-session", "operator-providers", "operator-offerings", "operator-overview", "console-cannot-act-as-operator"}
FAILURE_MESSAGES = {
    "invalid_inputs": "missing or invalid product verification inputs",
    "request_failed": "HTTP request failed (connection, TLS or timeout)",
    "unexpected_status": "unexpected HTTP status",
    "unexpected_media_type": "expected application/json",
    "contract_mismatch": "served contract differs from the source contract",
    "revision_mismatch": "runtime revision differs from the expected revision or is invalid",
    "invalid_response": "response does not match the expected profile or shape",
    "missing_capability": "required base capability is missing",
}


def safe_origin(value):
    if not isinstance(value, str):
        return None
    try:
        parsed = urlsplit(value)
        if (parsed.scheme in {"http", "https"} and parsed.hostname and "@" not in parsed.netloc
                and parsed.path in {"", "/"} and "?" not in value and "#" not in value
                and not parsed.netloc.endswith(":") and (parsed.port is None or 1 <= parsed.port <= 65535)):
            return value
    except ValueError:
        pass
    return None


def safe_checks(report):
    """Retain only the product client's bounded protocol fields, never stderr."""
    if not isinstance(report, dict) or not isinstance(report.get("checks"), list):
        return []
    return [{"name": c["name"], "status": c["status"], "ok": c["ok"]}
            for c in report["checks"] if isinstance(c, dict)
            and isinstance(c.get("name"), str) and c["name"] in CHECK_NAMES and type(c.get("status")) is int
            and (c["status"] == 0 or 100 <= c["status"] <= 599)
            and type(c.get("ok")) is bool]


def source_revision(repo, pinned_revision=None):
    """Bind the installed client to clean product source, independently of tests."""
    def git(*args):
        return subprocess.check_output(["git", "-C", str(repo), *args], text=True).strip()
    head = git("rev-parse", "HEAD")
    if pinned_revision is not None and head != pinned_revision:
        raise ValueError("appliance-code HEAD must match the signed build's platform revision")
    if pinned_revision is None and head != git("rev-parse", "--verify", "origin/main^{commit}"):
        raise ValueError("appliance-code HEAD must exactly match origin/main")
    if git("status", "--porcelain", "--untracked-files=all"):
        raise ValueError("appliance-code must be clean for revision-bound API evidence")
    return head


def installed_mini_apps(run_dir, authentication_requested=False):
    # zonctl emits these workload checks from the install receipt, whose
    # selection comes from the verified signed catalog after profile filtering.
    # Their presence is independent of whether the public app routes work.
    verify_path = run_dir / "metadata/verify.json"
    if not verify_path.is_file():
        if authentication_requested or os.environ.get("APPLIANCE_MINI_APP_SESSIONS_FILE"):
            raise ValueError("mini-app sessions require the successful target verification run directory")
        return []
    try:
        verify = json.loads(verify_path.read_text())
        status_code = verify["checks"]["status"]["exitCode"]
        if verify["failed"] is not False or type(status_code) is not int:
            raise ValueError
        status = command_result((run_dir / "logs/status.log").read_text(), "status", status_code)
        health = status["componentHealth"]
        if not isinstance(health, list) or not health:
            raise ValueError
        selected = []
        for app in SMOKE_APPS:
            matches = [c for c in health if c["name"] == f"mini-app-{app}-workload"]
            if matches:
                if len(matches) != 1 or matches[0]["healthy"] is not True:
                    raise ValueError
                selected.append(app)
        return selected
    except (KeyError, OSError, TypeError, ValueError):
        raise ValueError("invalid signed-catalog selection in target verification evidence") from None


def recover_build_receipt(run_dir, archive_dir):
    """Reuse the original build's revision when replaying an archived release."""
    receipt = run_dir / "metadata/build-publish.json"
    if not archive_dir:
        return receipt
    archive = Path(archive_dir).resolve()
    candidates = (archive / "build-publish.json", archive.parent.parent / "metadata/build-publish.json")
    original = next((candidate for candidate in candidates if candidate.is_file()), None)
    if original is None:
        return receipt
    build = json.loads(original.read_text())
    installed = json.loads((run_dir / "metadata/install.json").read_text())
    if not isinstance(build, dict) or not isinstance(installed, dict):
        raise ValueError("invalid archived build or installed release receipt")
    version = installed.get("releaseVersion")
    if not isinstance(version, str) or not re.fullmatch(r"[A-Za-z0-9._\-]+", version) or build.get("releaseVersion") != version:
        raise ValueError("archived build receipt does not match the recovery release version")
    packs = list(archive.glob(f"appliance-{version}-foundation-*.tar.gz"))
    if len(packs) != 1:
        raise ValueError("archived build receipt requires its original foundation pack")
    try:
        with tarfile.open(packs[0], "r:gz") as pack:
            manifest = json.load(pack.extractfile(f"appliance-{version}-foundation/release-manifest.json"))
    except (KeyError, tarfile.TarError, TypeError) as exc:
        raise ValueError("archived foundation pack has no release manifest") from exc
    if not isinstance(manifest, dict) or not build.get("releaseId") or build["releaseId"] != manifest.get("releaseId"):
        raise ValueError("archived build receipt does not match the original signed release ID")
    if receipt.is_file():
        current = json.loads(receipt.read_text())
        if isinstance(current, dict) and current.get("releaseId") == build["releaseId"] and current.get("platformRevision") == build.get("platformRevision"):
            return receipt
    receipt.write_text(json.dumps(build) + "\n")
    return receipt


def run(code_dir, run_dir, base_url, profile, connect_ip="", insecure=False,
        provider_origin="", operator_origin="", require_mini_app_auth=False,
        local_otp_actors_file="", local_otp_target="", local_otp_mode="", recovery_archive_dir=""):
    path = run_dir / "metadata/installed-api.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    evidence = {"status": "failed", "baseUrl": base_url, "profile": profile,
                "providerOrigin": safe_origin(provider_origin), "operatorOrigin": safe_origin(operator_origin),
                "startedAt": datetime.now(timezone.utc).isoformat(), "checks": []}
    path.write_text(json.dumps(evidence) + "\n")
    try:
        receipt = recover_build_receipt(run_dir, recovery_archive_dir)
        pinned_revision = None
        if receipt.is_file():
            build = json.loads(receipt.read_text())
            if not isinstance(build, dict):
                raise ValueError("invalid build/publish receipt")
            pinned_revision = build.get("platformRevision")
        if pinned_revision is not None:
            if not isinstance(pinned_revision, str) or not re.fullmatch(r"[0-9a-f]{40}", pinned_revision):
                raise ValueError("invalid platform revision in the build/publish receipt")
            stage_script = Path(__file__).resolve().parents[4] / "scripts/lib/pinned-source.sh"
            installed_source = run_dir / "sources/appliance-code"
            staged = subprocess.run(
                ["bash", "-c", 'source "$1"; stage_pinned_source "$2" "$3" "$4"', "installed-api-checks",
                 str(stage_script), str(code_dir), pinned_revision, str(installed_source)],
                capture_output=True, timeout=60, check=False,
            )
            if staged.returncode:
                raise ValueError(f"could not stage appliance-code at the build's platform revision {pinned_revision}")
            code_dir = installed_source
        revision = source_revision(code_dir, pinned_revision)
        evidence["sourceRevision"] = revision
        supplied_sessions = os.environ.get("APPLIANCE_MINI_APP_SESSIONS_FILE", "")
        apps = installed_mini_apps(run_dir, require_mini_app_auth or bool(local_otp_actors_file))
        evidence["miniApps"] = apps
        selected_auth = {name for name in MINI_APP_AUTH_CHECKS if any(name.startswith(f"mini-app-{app}-") for app in apps)}
        # Certification applies only to the supported apps actually selected by
        # the verified install receipt, irrespective of the appliance profile name.
        require_mini_app_auth = bool(selected_auth) and (require_mini_app_auth or bool(local_otp_actors_file))
        if not apps:
            supplied_sessions = local_otp_actors_file = ""
        elif supplied_sessions and local_otp_actors_file:
            raise ValueError("choose either protected mini-app sessions or local OTP actors")
        elif local_otp_actors_file and (local_otp_mode != "local" or not local_otp_target):
            raise ValueError("mini-app local OTP certification requires local delivery mode and a disposable SSH target")
        evidence["miniAppAuthentication"] = {"required": require_mini_app_auth,
            "source": "local-otp" if local_otp_actors_file else "sessions-file" if supplied_sessions else "none",
            "status": "failed" if selected_auth else "skipped", "expectedChecks": len(selected_auth), "passedChecks": 0}
        contract = code_dir / "docs/openapi/public/api-contract-v1.json"
        if pinned_revision is not None and not contract.exists():
            # An older installed receipt can name a platform revision before the UI cutover.
            contract = code_dir / "services/controlplane-ui/public/api-contract-v1.json"
        expected_digest = hashlib.sha256(contract.read_bytes()).hexdigest()
        # Resolve the module-selected toolchain from local Go cache only. The
        # devhost's default Go may be older than the product's go directive.
        offline_env = {**os.environ, "GOTOOLCHAIN": "auto", "GOPROXY": "off", "GOSUMDB": "off", "GOWORK": "off"}
        toolchain = subprocess.run(["go", "env", "GOROOT"], cwd=code_dir / "e2etests", env=offline_env,
                                  capture_output=True, text=True, timeout=30, check=False)
        go_binary = Path(toolchain.stdout.strip()) / "bin/go"
        if toolchain.returncode or not go_binary.is_file():
            raise ValueError("module-selected Go toolchain must already be installed locally")
        command = [str(go_binary), "run", "-mod=readonly", "./cmd/api-smoke", "--product-smoke",
                   "--base-url", base_url, "--contract-file", str(contract), "--expected-profile", profile,
                   "--expected-revision", revision]
        if connect_ip:
            command.extend(["--connect-ip", connect_ip])
        if insecure:
            command.append("--insecure")
        if apps:
            command.extend(["--mini-apps", ",".join(apps)])
        # Forward only configured audience origins. The product client owns
        # runtime discovery/defaults; this adapter never derives host labels.
        for flag, origin in (("--provider-origin", provider_origin), ("--operator-origin", operator_origin)):
            if origin:
                command.extend([flag, origin])
        env = {**os.environ, "GOTOOLCHAIN": "local", "GOPROXY": "off", "GOSUMDB": "off", "GOWORK": "off", "API_CONTRACT_TRACE_FILE": ""}
        # Product errors/responses never become arbitrary release log contents.
        def probe(sessions_file, probe_evidence):
            env["APPLIANCE_MINI_APP_SESSIONS_FILE"] = sessions_file
            result = subprocess.run(command, cwd=code_dir / "e2etests", env=env,
                                    capture_output=True, text=True, timeout=300, check=False)
            probe_evidence["exitCode"] = result.returncode
            try:
                report = json.loads(result.stdout)
            except ValueError:
                report = {}
            # Retain bounded partial check evidence on product failure as well.
            probe_evidence["checks"] = safe_checks(report)
            probe_evidence["miniAppAuthentication"]["passedChecks"] = len({c["name"] for c in probe_evidence["checks"]
                                                                       if c["name"] in selected_auth and c["ok"]})
            if result.returncode:
                code = report.get("failureCode") if isinstance(report, dict) else None
                failed = next((c for c in reversed(probe_evidence["checks"]) if not c["ok"]), None)
                if isinstance(code, str) and code in FAILURE_MESSAGES and failed:
                    probe_evidence["failureCode"] = code
                    probe_evidence["failedCheck"] = failed
                    status = f"; HTTP {failed['status']}" if failed["status"] else ""
                    raise ValueError(f"product API check {failed['name']} failed: {FAILURE_MESSAGES[code]}{status}")
                raise ValueError("product API client failed without valid failure evidence; check local tooling, build and inputs")
            if not isinstance(report, dict):
                raise ValueError("product client returned an invalid verification report")
            checks = report.get("checks")
            unrun = report.get("unrunChecks", [])
            if (not isinstance(unrun, list) or any(not isinstance(name, str) or name not in AUTH_CHECKS | MINI_APP_AUTH_CHECKS for name in unrun)
                    or len(set(unrun)) != len(unrun)
                    or any(c["name"] in unrun for c in probe_evidence["checks"])
                    or (os.environ.get("APPLIANCE_ACCESS_TOKEN") and any(name in unrun for name in ("console-session", "console-cannot-act-as-operator")))
                    or (os.environ.get("APPLIANCE_OPERATOR_TOKEN") and any(name in unrun for name in ("operator-providers", "operator-offerings", "operator-overview")))):
                raise ValueError("product client returned invalid unrun-check evidence")
            selected_checks = {name for name in MINI_APP_CHECKS if any(name.startswith(f"mini-app-{app}-") for app in apps)}
            reported_checks = [c["name"] for c in probe_evidence["checks"] if c["name"] in MINI_APP_CHECKS]
            if (len(reported_checks) != len(set(reported_checks))
                    or set(reported_checks) | (set(unrun) & MINI_APP_CHECKS) != selected_checks):
                raise ValueError("product client returned incomplete signed-catalog mini-app evidence")
            if (report.get("status") != ("warning" if unrun else "passed") or report.get("contractSHA256") != expected_digest
                    or report.get("profile") != profile or not isinstance(checks, list) or not checks
                    or report.get("failureCode") not in (None, "")
                    or len(safe_checks(report)) != len(checks)
                    or any(c.get("ok") is not True or c["status"] == 0 for c in checks)):
                raise ValueError("product client returned incomplete or mismatched verification evidence")
            runtime_commit = report.get("runtimeCommit")
            if not isinstance(runtime_commit, str) or not 7 <= len(runtime_commit) <= 40 or any(c not in "0123456789abcdef" for c in runtime_commit):
                raise ValueError("product client did not verify a valid runtime commit")
            # Existing product builds stamp short commits. Resolve them uniquely in
            # the trusted source repository, rather than accepting arbitrary prefixes.
            resolved = subprocess.check_output(["git", "-C", str(code_dir), "rev-parse", "--verify", f"{runtime_commit}^{{commit}}"], text=True).strip()
            if resolved != revision:
                raise ValueError("installed runtime commit differs from expected source revision")
            if source_revision(code_dir, pinned_revision) != revision:
                raise ValueError("product client source changed during installed checks")
            probe_evidence.update(unrunChecks=unrun, contractSHA256=expected_digest, runtimeCommit=runtime_commit,
                            resolvedProviderOrigin=safe_origin(report.get("providerOrigin")),
                            resolvedOperatorOrigin=safe_origin(report.get("operatorOrigin")),
                            checks=[{k: c[k] for k in ("name", "status", "ok") if k in c} for c in checks])
            missing = sorted(set(unrun) & MINI_APP_AUTH_CHECKS)
            if require_mini_app_auth and missing:
                raise ValueError("required authenticated mini-app checks were unrun: " + ", ".join(missing))
            if selected_auth:
                probe_evidence["miniAppAuthentication"]["status"] = "warning" if missing else "passed"
            probe_evidence["status"] = report["status"]
        optional_sessions = bool(supplied_sessions) and not require_mini_app_auth
        sessions = (local_otp_sessions(local_otp_actors_file, apps, local_otp_target, connect_ip, insecure)
                    if local_otp_actors_file else nullcontext("" if optional_sessions else supplied_sessions))
        with sessions as sessions_file:
            probe(sessions_file, evidence)
        if optional_sessions:
            # Verify the complete mandatory public/anonymous baseline first.
            # The existing product client aborts on the first failing check, so
            # an expired optional cookie cannot be allowed to hide later denial checks.
            optional_evidence = {"miniAppAuthentication": dict(evidence["miniAppAuthentication"])}
            try:
                probe(supplied_sessions, optional_evidence)
            except ValueError as exc:
                failed = optional_evidence.get("failedCheck", {})
                if failed.get("name") not in selected_auth | {"mini-app-inputs"}:
                    evidence.update(optional_evidence)
                    raise
                if source_revision(code_dir, pinned_revision) != revision:
                    raise ValueError("product client source changed during installed checks")
                # Keep the verified baseline and retain only bounded optional
                # auth outcomes from the second, partially completed probe.
                auth_checks = [c for c in optional_evidence["checks"] if c["name"] in selected_auth]
                attempted = {c["name"] for c in auth_checks}
                evidence["checks"].extend(auth_checks)
                evidence["unrunChecks"] = [name for name in evidence["unrunChecks"] if name not in attempted]
                evidence["miniAppAuthentication"].update(status="warning",
                    passedChecks=optional_evidence["miniAppAuthentication"]["passedChecks"],
                    failedCheck=failed, failureCode=optional_evidence["failureCode"], reason=str(exc))
                evidence["status"] = "warning"
            else:
                evidence.update(optional_evidence)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        # A failed optional follow-up on a mandatory check must still fail the stage.
        evidence["status"] = "failed"
        # Do not include subprocess stderr or credential-bearing arguments.
        evidence["reason"] = str(exc) if isinstance(exc, ValueError) else "installed API prerequisite or execution failed"
    evidence["completedAt"] = datetime.now(timezone.utc).isoformat()
    path.write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n")
    if evidence["status"] == "failed":
        print(f"installed-api-checks: {evidence['reason']}", file=sys.stderr)
        return 1
    if evidence["status"] == "warning":
        optional_reason = evidence.get("miniAppAuthentication", {}).get("reason")
        if optional_reason:
            print("installed-api-checks: optional mini-app authentication warning: " + optional_reason, file=sys.stderr)
        if evidence.get("unrunChecks"):
            print("installed-api-checks: public checks passed; authenticated checks unrun: " + ", ".join(evidence["unrunChecks"]), file=sys.stderr)
    return 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--code-dir", required=True, type=Path)
    parser.add_argument("--run-dir", required=True, type=Path)
    parser.add_argument("--base-url", required=True)
    parser.add_argument("--expected-profile", required=True)
    parser.add_argument("--connect-ip", default="")
    parser.add_argument("--insecure", action="store_true")
    parser.add_argument("--provider-origin", default="")
    parser.add_argument("--operator-origin", default="")
    parser.add_argument("--require-mini-app-auth", action="store_true")
    parser.add_argument("--local-otp-actors-file", default="")
    parser.add_argument("--local-otp-target", default="")
    parser.add_argument("--local-otp-mode", default="")
    parser.add_argument("--recovery-archive-dir", default="")
    args = parser.parse_args()
    raise SystemExit(run(args.code_dir.resolve(), args.run_dir.resolve(), args.base_url,
                         args.expected_profile, args.connect_ip, args.insecure,
                         args.provider_origin, args.operator_origin, args.require_mini_app_auth,
                         args.local_otp_actors_file, args.local_otp_target, args.local_otp_mode,
                         args.recovery_archive_dir))
