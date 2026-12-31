#!/usr/bin/env python3
"""Exercise collection, failure evidence and retry reporting without hosts."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest

from release_stage import read_stages

SCRIPTS = Path(__file__).parent.resolve()
ROOT = SCRIPTS.parents[3]


def shell(body, root, **values):
    env = {**os.environ, "FIXTURE": str(root), "HELPERS": str(SCRIPTS),
           "FS_LINK": str(ROOT / "scripts/lib/fs-link.sh"), **values}
    return subprocess.run(["bash", "-c", '''set -euo pipefail
source "$HELPERS/common.sh"
source "$FS_LINK"
source "$HELPERS/build-artifacts.sh"
source "$HELPERS/release-reporting.sh"
SCRIPT_DIR="$HELPERS"
RUN_DIR="$FIXTURE/run"
mkdir -p "$RUN_DIR/metadata" "$RUN_DIR/logs" "$RUN_DIR/artifacts"
''' + body], env=env, capture_output=True, text=True, timeout=30)


class ReleaseHelpersTest(unittest.TestCase):
    def test_refresh_version_selection_and_reuse(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            installed = "0.1.1-zonity-units.20261224.2"
            probe = root / "receipt.json"
            probe.write_text(json.dumps({"installedVersion": installed, "installedK3sVersion": "v1.30.4+k3s1", "bootstrapPhase": "finalized",
                                         "zonctlPresent": True, "finalizationInterrupted": False}))
            config = root / "build.json"
            reused = root / "reused.json"
            reused.write_text(json.dumps({"releaseVersion": installed}))
            for configured, override, reuse, expected in (
                (None, "", False, True),
                (installed, "", False, True),
                ("0.1.0", "", False, False),
                ("0.1.0", installed, False, True),
                (None, "", True, True),
                (None, "0.1.0", True, False),
            ):
                config.write_text(json.dumps({"release": {"version": configured}} if configured else {}))
                result = shell('select_application_refresh_version "$CONFIG" "$PROBE" "$REUSED"; echo "$PRODUCT_VERSION"',
                               root, CONFIG=str(config), PROBE=str(probe), PRODUCT_VERSION=override,
                               REUSED=str(reused) if reuse else "")
                self.assertEqual(result.returncode == 0, expected, result.stderr)
                if expected:
                    self.assertEqual(result.stdout.strip(), installed)
            reused.write_text('{"releaseVersion":"0.1.0"}')
            result = shell('select_application_refresh_version "$CONFIG" "$PROBE" "$REUSED"', root,
                           CONFIG=str(config), PROBE=str(probe), PRODUCT_VERSION="", REUSED=str(reused))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("use a normal signed upgrade", result.stderr)

    def test_offline_locked_apps_mirror_uses_configured_registry(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            (root / "scripts").mkdir()
            (root / "scripts/stage-zonapps.py").write_text(
                'import os,sys\nprint(os.environ["DEV_REGISTRY"], os.environ["DEV_REGISTRY_TLS_VERIFY"], *sys.argv[1:])\n'
                'assert os.environ["DEV_REGISTRY_TOKEN"] == "fixture-token"\n'
                'assert open(sys.argv[2]).read().strip() == "committed-lock"\n')
            config = root / "build.json"
            flow = {"mode": "offline", "target_arch": "amd64", "appliance_packs": "foundation,app-stack",
                    "offline_image_pull": {"registry_env": "FIXTURE_REGISTRY", "token_env": "FIXTURE_TOKEN",
                                           "tls_verify_env": "FIXTURE_TLS"}}
            for overrides, expected in (({}, True), ({"mode": "online"}, False),
                                        ({"appliance_packs": "foundation"}, False),
                                        ({"mini_app_input_dir": "/reviewed"}, False)):
                config.write_text(json.dumps({"build_flow": {**flow, **overrides}}))
                result = shell('git() { [[ "$4" == "fixture-revision:configs/zonapps.lock.json" ]] && echo committed-lock; }; '
                               'mirror_locked_zonapps_for_offline_build "$CONFIG" "$FIXTURE" fixture-revision "$FIXTURE/locked.json"', root,
                               CONFIG=str(config), FIXTURE_REGISTRY="lab.invalid", FIXTURE_TOKEN="fixture-token",
                               FIXTURE_TLS="false")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), f"lab.invalid false --lock {root / 'locked.json'} --arch amd64 mirror" if expected else "")

    def test_failed_worker_transports_bounded_stages_without_reuse_receipt(self):
        for failure in ("storage", "worker-start", "build", "publish"):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as raw:
                root = Path(raw)
                release = root / "appliance-release"
                scripts = release / ".agents/skills/release/scripts"
                scripts.mkdir(parents=True)
                library = release / "scripts/lib"
                library.mkdir(parents=True)
                shutil.copy2(ROOT / "scripts/lib/zon-workspace.sh", library)
                (root / "appliance-code").mkdir()
                (root / "appliance-ctl").mkdir()
                (root / "appliance-ui").mkdir()
                (scripts / "sync-release-source.sh").write_text("sync_release_source() { :; }\n")
                for name in ("run-build-and-publish-on-build-host.sh", "common.sh", "config_query.py",
                             "release-reporting.sh", "release_stage.py", "summarize-release-run.py"):
                    shutil.copy2(SCRIPTS / name, scripts / name)
                with (scripts / "common.sh").open("a") as out:
                    out.write('\npreflight_live_release_inputs() { :; }\n'
                              'collect_build_publish_env_names() { printf "FIXTURE_TOKEN\\n"; }\n')
                worker = root / "worker.sh"
                worker.write_text('''#!/bin/bash
set -euo pipefail
source "$HELPERS/release-reporting.sh"
SCRIPT_DIR="$HELPERS"
RUN_DIR="$FIXTURE/worker-run"
mkdir -p "$RUN_DIR/metadata"
release_reporting_init build-host
release_stage_begin bootstrap "secret-freeform-details"
release_stage_begin build "secret-freeform-details"
if [[ "$FAIL_STAGE" == publish ]]; then release_stage_begin publish "secret-freeform-details"; fi
printf 'failure-without-newline'
exit 17
''')
                fake_bin = root / "bin"
                fake_bin.mkdir()
                (fake_bin / "ssh").write_text('''#!/bin/bash
cmd="${!#}"
if [[ "$cmd" == *zon-release-ssh* ]]; then cmd="$(cat)"; fi
if [[ "$cmd" == *'df -k --output=avail,iavail'* && "$FAIL_STAGE" == storage ]]; then
  exec bash -c "${cmd/bash -lc/bash -c}"
fi
if [[ "$cmd" == *'args=(--local'* ]]; then
  if [[ "$FAIL_STAGE" == worker-start ]]; then
    echo 'mkdir: No space left on device' >&2
    exit 2
  fi
  exec bash "$FIXTURE/worker.sh"
fi
exit 0
''')
                (fake_bin / "df").write_text('''#!/bin/bash
if [[ "$1" == -k ]]; then printf 'Avail IAvail\n0 2000\n'; else printf 'root filesystem at 100%%\n'; fi
''')
                (fake_bin / "scp").write_text("#!/bin/bash\nexit 0\n")
                (fake_bin / "git").write_text('''#!/bin/bash
case "$3" in
  rev-parse) printf '%040d\n' 1;;
  show) printf 'PLATFORM_GIT_REVISION=%040d\nUI_GIT_REVISION=%040d\n' 2 3;;
  cat-file) exit 0;;
  *) exit 99;;
esac
''')
                for tool in fake_bin.iterdir():
                    tool.chmod(0o755)
                config = root / "build.json"
                config.write_text(json.dumps({"release_workspace": {
                    "remote_build_root": str(root / "remote"), "remote_repo_ref": "main",
                    "remote_repo_source": "https://example.invalid/release.git"},
                    "build_flow": {"mode": "online", "target_arch": "amd64"},
                    "bundle_store": {"mode": "static_http"}}))
                run = root / "run"
                (run / "metadata").mkdir(parents=True)
                # A failed fresh rerun must invalidate an older reusable receipt.
                (run / "metadata/build-publish.json").write_text('{"releaseId":"old-success"}')
                env = {**os.environ, "PATH": f"{fake_bin}:{os.environ['PATH']}",
                       "HOME": str(root / "home"), "HELPERS": str(scripts), "FIXTURE": str(root),
                       "FIXTURE_TOKEN": "fixture-token", "FAIL_STAGE": failure, "ZON_WS": str(root)}
                result = subprocess.run(["bash", str(scripts / "run-build-and-publish-on-build-host.sh"),
                    "--build-publish-config", str(config), "--build-host", "fake-build", "--skip-repo-sync",
                    "--run-dir", str(run)], env=env, capture_output=True, text=True, timeout=30)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("forwarding env from devhost", result.stderr, result.stdout + result.stderr)
                self.assertFalse((run / "metadata/build-publish.json").exists())
                if failure == "storage":
                    self.assertIn("0 KiB available", (run / "logs/build-host-storage.log").read_text())
                    self.assertFalse((run / "logs/build-host-config-transfer.log").exists())
                    self.assertFalse((run / "logs/build-and-publish-remote.log").exists())
                    continue
                if failure == "worker-start":
                    self.assertIn("No space left on device", (run / "logs/build-and-publish-remote.log").read_text())
                    self.assertIn("stage evidence unavailable", result.stdout + result.stderr)
                    self.assertNotIn("Traceback", result.stdout + result.stderr)
                    self.assertTrue((run / "logs/build-host-stage-evidence.log").is_file())
                    continue
                self.assertIn("failure-without-newline\nRELEASE_BUILD_STAGE_EVIDENCE=",
                              (run / "logs/build-and-publish-remote.log").read_text())
                journal = run / "metadata/stages-build-host.jsonl"
                stages = read_stages(journal)
                self.assertEqual(stages[-1]["name"], failure)
                self.assertEqual(stages[-1]["exitCode"], 17)
                self.assertEqual(stages[-1]["status"], "failed")
                self.assertNotIn("secret", journal.read_text())
                report = subprocess.run(["python3", str(scripts / "summarize-release-run.py"),
                    "--run-dir", str(run)], capture_output=True, text=True)
                self.assertEqual(report.returncode, 0, report.stderr)
                payload = json.loads((run / "metadata/release-report.json").read_text())
                self.assertEqual(payload["overallStatus"], "failed")
                self.assertEqual(payload["stageTimings"][-1]["recoveryState"], "build-incomplete-preserve-logs")

    def test_exit_trap_preserves_failure_when_reporter_fails(self):
        for status in (7, 17, 143):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as raw:
                root = Path(raw)
                (root / "release_stage.py").symlink_to(SCRIPTS / "release_stage.py")
                (root / "summarize-release-run.py").write_text("raise SystemExit(23)\n")
                result = shell('''release_reporting_init devhost
release_stage_begin install fixture
SCRIPT_DIR="$FIXTURE"
RELEASE_REPORT_ON_EXIT=true
exit "$FAIL_STATUS"
''', root, FAIL_STATUS=str(status))
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(read_stages(root / "run/metadata/stages-devhost.jsonl")[-1]["exitCode"], status)

    def test_real_runner_install_retry_reuses_receipt_and_reports_current_attempt(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            release = root / "appliance-release"
            scripts = release / ".agents/skills/release/scripts"
            scripts.mkdir(parents=True)
            library = release / "scripts/lib"
            library.mkdir(parents=True)
            shutil.copy2(ROOT / "scripts/lib/zon-workspace.sh", library)
            (root / "appliance-code").mkdir()
            (root / "appliance-ctl").mkdir()
            (root / "appliance-ui").mkdir()
            (scripts / "commit-release-repositories.sh").write_text('#!/bin/bash\necho prepare >> "$EVENTS"\n')
            for name in ("run-release-from-devhost.sh", "common.sh", "config_query.py",
                         "release-reporting.sh", "release_stage.py", "summarize-release-run.py"):
                shutil.copy2(SCRIPTS / name, scripts / name)
            # Only the external stage boundaries are replaced. The real parser,
            # reuse validation, lifecycle selection and report all execute.
            with (scripts / "common.sh").open("a") as out:
                out.write('\ncleanup_build_host_after_successful_release() { echo cleanup >> "$EVENTS"; }\n')
                out.write('probe_target_release_state() { printf \'%s\\n\' \'{"installedVersion":"fixture","installedK3sVersion":"v1.30.4+k3s1","bootstrapPhase":"finalized","zonctlPresent":true}\' > "$2"; }\n')
            (scripts / "run-build-and-publish-on-build-host.sh").write_text('''#!/bin/bash
set -eu
[[ "$PRODUCT_VERSION" == fixture ]]
echo build >> "$EVENTS"
echo '{"releaseVersion":"fixture"}' > "$FIXTURE_RUN/metadata/build-publish.json"
''')
            (scripts / "run-install-via-public-helper-on-target.sh").write_text('''#!/bin/bash
set -eu
[[ "$PRODUCT_VERSION" == fixture ]]
echo install >> "$EVENTS"
if [[ ! -f "$FIXTURE_RUN/install-tried" ]]; then touch "$FIXTURE_RUN/install-tried"; exit 17; fi
echo '{"operation":"upgrade","releaseVersion":"fixture"}' > "$FIXTURE_RUN/metadata/install.json"
''')
            (scripts / "verify-target.sh").write_text('''#!/bin/bash
echo targetVerify >> "$EVENTS"
echo '{"failed":false}' > "$FIXTURE_RUN/metadata/verify.json"
''')
            (scripts / "verify-client-access.sh").write_text('''#!/bin/bash
echo clientVerify >> "$EVENTS"
echo '{"status":"passed","checks":{"login":{"statusCode":200}}}' > "$FIXTURE_RUN/metadata/client-verify.json"
echo '{"status":"passed"}' > "$FIXTURE_RUN/metadata/installed-api.json"
''')
            devhost = root / "devhost.json"
            devhost.write_text(json.dumps({"build_host": {"alias": "fake-build"},
                                           "target_host": {"alias": "fake-target"}}))
            build = root / "build.json"
            build.write_text('{"build_flow":{"mode":"online","target_arch":"amd64"}}')
            install = root / "install.json"
            install.write_text('{}')
            run = root / "run"
            env = {**os.environ, "RELEASE_RUN_DIR": str(run), "FIXTURE_RUN": str(run),
                   "EVENTS": str(root / "events"), "HOME": str(root / "home"), "ZON_WS": str(root),
                   "APPLIANCE_TARGET_SUDO_PASSWORD": "fixture-password", "PRODUCT_VERSION": ""}
            env.pop("RELEASE_REUSE_BUILD_RUN_DIR", None)
            env.pop("RELEASE_VERIFIED_LOCAL_RUN_DIR", None)
            args = ["bash", str(scripts / "run-release-from-devhost.sh"), "--config", str(devhost),
                    "--build-publish-config", str(build), "--install-config", str(install), "--force-application-refresh"]
            mismatch = subprocess.run(args, env={**env, "PRODUCT_VERSION": "0.1.0"},
                                      capture_output=True, text=True, timeout=30)
            self.assertNotEqual(mismatch.returncode, 0)
            self.assertIn("use a normal signed upgrade", mismatch.stderr)
            self.assertFalse((root / "events").exists())
            result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 17, result.stderr)
            report = json.loads((run / "metadata/release-report.json").read_text())
            self.assertEqual(report["overallStatus"], "failed")
            self.assertEqual(report["stageTimings"][-1]["name"], "install")
            result = subprocess.run(args, env={**env, "RELEASE_REUSE_BUILD_RUN_DIR": str(run)},
                                    capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((root / "events").read_text().splitlines(),
                             ["prepare", "build", "install", "install", "targetVerify", "clientVerify", "cleanup"])
            report = json.loads((run / "metadata/release-report.json").read_text())
            self.assertEqual(report["overallStatus"], "passed")
            timings = {stage["name"]: stage for stage in report["stageTimings"]}
            self.assertEqual(timings["buildPublish"]["status"], "skipped")
            self.assertEqual(timings["localVerification"]["status"], "skipped")
            self.assertEqual(timings["cleanup"]["status"], "passed")

    def test_materialization_prefers_tree_then_archive_and_missing_fails(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            tree = root / "built-foundation"
            tree.mkdir()
            (tree / "payload").write_text("unpacked")
            export = root / "run/artifacts/export"
            export.mkdir(parents=True)
            archive_source = root / "archive"
            archive_source.mkdir()
            (archive_source / "payload").write_text("archive")
            with tarfile.open(export / "fixture-foundation.tar.gz", "w:gz") as archive:
                archive.add(archive_source / "payload", arcname="payload")
            result = shell('''release_reporting_init build-host
release_stage_begin artifactCollection 'fixture'
DETECTED_PACK_DIRS="$FIXTURE/built-foundation"
materialize_pack_root foundation "$RUN_DIR/artifacts/preferred"
DETECTED_PACK_DIRS=""
materialize_pack_root foundation "$RUN_DIR/artifacts/fallback"
if materialize_pack_root missing "$RUN_DIR/artifacts/missing"; then exit 99; fi
''', root)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual((root / "run/artifacts/preferred/payload").read_text(), "unpacked")
            self.assertEqual((root / "run/artifacts/fallback/payload").read_text(), "archive")
            stages = read_stages(root / "run/metadata/stages-build-host.jsonl")
            reasons = [stage["reason"] for stage in stages]
            self.assertTrue(any("unpacked build tree available" in reason for reason in reasons))
            self.assertTrue(any("extract existing export archive" in reason for reason in reasons))

    def test_validation_keeps_foundation_requirement_optional_order_and_failure(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            worker = root / "worker"
            worker.mkdir()
            validator = worker / "validate-release-artifacts.py"
            validator.write_text('''import json, os, sys
from pathlib import Path
args = sys.argv[1:]
with (Path(os.environ['FIXTURE']) / 'calls').open('a') as out:
    out.write(json.dumps(args) + '\\n')
if args[args.index('--pack') + 1] == os.environ.get('FAIL_PACK'):
    raise SystemExit(23)
''')
            for name in ("foundation", "storage-network", "deviceuser", "geo-stack", "std-llm", "acc-llm", "open-webui", "video"):
                (root / f"fixture-{name}").mkdir()
            body = '''SCRIPT_DIR="$FIXTURE/worker"
mkdir -p "$RUN_DIR/artifacts/release-input" "$RUN_DIR/artifacts/bundle"
DETECTED_PACK_DIRS="$(printf '%s ' "$FIXTURE"/fixture-*)"
TARGET_ARCH="arm64"
validate_collected_release_artifacts
echo should-complete
'''
            result = shell(body, root)
            self.assertEqual(result.returncode, 0, result.stderr)
            calls = [json.loads(line) for line in (root / "calls").read_text().splitlines()]
            self.assertEqual([args[1] for args in calls],
                             ["foundation", "storage-network", "deviceuser", "geo-stack", "std-llm", "acc-llm", "open-webui", "video"])
            self.assertIn("--require-postgres", calls[0])
            self.assertTrue(all("--require-postgres" not in args for args in calls[1:]))
            (root / "calls").unlink()
            result = shell(body, root, FAIL_PACK="deviceuser")
            self.assertEqual(result.returncode, 23, result.stderr)
            self.assertNotIn("should-complete", result.stdout)
            self.assertEqual(len((root / "calls").read_text().splitlines()), 3)

            # An app stack can be available only as an architecture-suffixed
            # archive. Keep the provider stack on the normal unpacked path.
            (root / "fixture-provider-stack").mkdir()
            export = root / "run/artifacts/export"
            export.mkdir()
            (export / "appliance-1.2.3-app-stack-amd64.tar.gz").write_text("wrong architecture")
            archive_path = export / "appliance-1.2.3-app-stack-arm64.tar.gz"
            with tarfile.open(archive_path, "w:gz") as archive:
                archive.add(root / "worker", arcname="appliance-1.2.3-app-stack")
            (root / "calls").unlink()
            result = shell(body, root)
            self.assertEqual(result.returncode, 0, result.stderr)
            calls = [json.loads(line) for line in (root / "calls").read_text().splitlines()]
            self.assertEqual([args[1] for args in calls[-2:]], ["app-stack", "provider-stack"])

            archive_path.write_text("corrupt archive")
            result = shell(body, root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("could not collect delivery pack 'app-stack' for validation", result.stderr)
            self.assertNotIn("should-complete", result.stdout)

    def test_exit_code_report_and_retry_use_current_attempt(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            result = shell('''RELEASE_REPORT_ON_EXIT=true
release_reporting_init devhost
release_stage_begin clientVerify 'installed API assertion'
bash -c 'exit 7'
''', root)
            self.assertEqual(result.returncode, 7, result.stderr)
            report_path = root / "run/metadata/release-report.json"
            report = json.loads(report_path.read_text())
            self.assertEqual(report["overallStatus"], "failed")
            self.assertEqual(report["wrapperExitCode"], 7)
            self.assertEqual(report["stageTimings"][0]["status"], "failed")
            self.assertEqual(report["stageTimings"][0]["recoveryState"],
                             "installed-preserve-state-no-automatic-reinstall")
            self.assertGreaterEqual(report["stageTimings"][0]["elapsedSeconds"], 0)
            result = shell('''RELEASE_REPORT_ON_EXIT=true
release_reporting_init devhost
release_stage_skip localVerification 'not requested'
release_stage_skip buildPublish 'same signed bundle; install retry'
release_stage_begin install 'resume matching verified bundle'
''', root)
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads(report_path.read_text())
            self.assertEqual(report["overallStatus"], "passed")
            self.assertEqual([stage["name"] for stage in report["stageTimings"]],
                             ["localVerification", "buildPublish", "install"])
            self.assertIn("same signed bundle", (root / "run/release-report.md").read_text())
            # The original failed boundary is still retained in append-only evidence.
            self.assertIn('"exitCode": 7', (root / "run/metadata/stages-devhost.jsonl").read_text())

    def test_incomplete_stage_is_not_reported_as_success(self):
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            result = shell('''release_reporting_init devhost
release_stage_begin install 'signed bundle'
trap - EXIT
''', root)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run(["python3", str(SCRIPTS / "summarize-release-run.py"),
                                     "--run-dir", str(root / "run")], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            report = json.loads((root / "run/metadata/release-report.json").read_text())
            self.assertEqual(report["overallStatus"], "failed")
            self.assertEqual(report["stageTimings"][0]["status"], "running")


if __name__ == "__main__":
    unittest.main()
