#!/usr/bin/env python3
"""Execute the portable cutover state machine with isolated SSH/SCP fixtures."""
import hashlib
import io
import json
import os
import shutil
from pathlib import Path
import subprocess
import tempfile
import tarfile
import unittest

SCRIPTS = Path(__file__).resolve().parent

HARNESS = r'''
set -euo pipefail
source "$SCRIPTS/common.sh"
source "$SCRIPTS/clean-reinstall.sh"
RUN_DIR="$FIXTURE/run"
RELEASE_VERSION=2.0
CANDIDATE_RELEASE_ID=release-new
TARGET_INSTALLED_VERSION=2.0
TARGET_INSTALLED_RELEASE_ID=release-new
DEPLOYMENT_CONFIG_JSON='{"profile":"cnpg-postgres-v1"}'
APPLIANCE_NAME=test-appliance
APPLIANCE_PROFILE=application-core
DNS_ZONE=test.internal
TARGET_BOOTSTRAP_HOST=bootstrap
TARGET_PEER_SERVER_ALIASES="$PEERS"
BOOTSTRAP_NODE_NAME=bootstrap
CLUSTER_INVENTORY_LOCAL="$RUN_DIR/metadata/embedded-etcd-inventory.json"
CLUSTER_INVENTORY_REMOTE=/tmp/fixture-inventory.json
target_sudo_password=fixture
quoted_sudo_password=fixture
# These stand-ins record lifecycle events, never execute a remote command or
# change the real host. The production journal, hash checks, reset loops and
# retry decisions execute unmodified.
run_ssh_captured() {
  local host="$1" path="$2" command="$3" name
  name="$(basename "$path" .log)"
  name="${name#clean-reinstall-}"
  printf '%s %s\n' "$host" "$name" >> "$FIXTURE/events"
  if [[ "$name" == "$FAIL_STEP" ]]; then return 1; fi
  case "$name" in
    *-stage|peer-stage-*) printf '/tmp/zon-cutover.ABC123\n' > "$path" ;;
    backup)
      [[ "$command" == *'--portable-recovery --keep-writers-fenced'* && "$command" == *'--configuration-archive-key-file'* ]] || return 1
      printf 'checkpoint\n' > "$FIXTURE/fenced"
      : > "$path" ;;
    copy-check) shasum -a 256 "$RECOVERY_KEY_LOCAL" "$FIXTURE/manifest.json" "$FIXTURE/recovery.tar.zon" > "$path" ;;
    preflight-*)
      [[ "$command" == *'--dry-run'* && "$command" == *'--confirm portable-recovery-reset'* && "$command" == *'--configuration-archive-key-file'* && "$command" != *'--force-data-loss'* ]] || return 1
      : > "$path" ;;
    reset-*)
      [[ "$command" == *'--confirm portable-recovery-reset'* && "$command" != *'--dry-run'* ]] || return 1
      touch "$FIXTURE/reset-$host"
      : > "$path" ;;
    *) : > "$path" ;;
  esac
}
scp() {
  local last="${@: -1}"
  if [[ "$last" == "$RECOVERY_SET_LOCAL/" ]]; then
    cp "$FIXTURE/manifest.json" "$FIXTURE/recovery.tar.zon" "$last"
    if [[ "$CORRUPT_COPY" == true ]]; then printf corrupt >> "$last/recovery.tar.zon"; fi
  fi
  return 0
}
clean_reinstall_signed_preflight() {
  clean_reinstall_remote "$TARGET_BOOTSTRAP_HOST" signed-restore-preflight fixture
}
clean_reinstall_prepare_reset_tool() { printf 'fixture-digest\n'; }
clean_reinstall_stage_reset_tool() {
  [[ "$3" == fixture-digest ]]
  printf '%s verified-reset-tool\n' "$1" >> "$FIXTURE/events"
}
target_node_name_for_alias() { printf '%s\n' "$1"; }
probe_target_release_state() {
  local host="$1" path="$2"
  if [[ -f "$FIXTURE/reset-$host" ]]; then
    printf '%s\n' '{"installedVersion":"","bootstrapPhase":"","zonctlPresent":true,"k3sPresent":false}' > "$path"
  else
    printf '%s\n' '{"installedVersion":"2.0","bootstrapPhase":"finalized","zonctlPresent":true,"k3sPresent":true}' > "$path"
  fi
}
target_upgrade_probe_log="$RUN_DIR/logs/source.json"
if [[ -f "$FIXTURE/fenced" ]]; then
  printf '%s\n' '{"portableCutoverSetId":"checkpoint"}' > "$target_upgrade_probe_log"
else
  printf '%s\n' '{}' > "$target_upgrade_probe_log"
fi
run_clean_reinstall_recovery
'''


class PortableCleanReinstall(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.run = self.root / "run"
        (self.run / "metadata").mkdir(parents=True)
        (self.run / "logs").mkdir()
        export = self.run / "artifacts/export"
        export.mkdir(parents=True)
        entries = []
        for name in ("release-index.yaml", "release-signing.pub", "appliance-2.0-foundation-amd64.tar.gz"):
            data = name.encode()
            (export / name).write_bytes(data)
            entries.append({"path": name, "digest": hashlib.sha256(data).hexdigest()})
        (export / "sha256sum.txt").write_text("".join(f"{e['digest']}  {e['path']}\n" for e in entries))
        (self.run / "metadata/build-publish.json").write_text(json.dumps({
            "releaseVersion": "2.0", "releaseId": "release-new", "artifactChecksums": entries,
        }))
        (self.run / "metadata/embedded-etcd-inventory.json").write_text('{"nodes":["bootstrap"]}')
        payload = b"encrypted fixture payload"
        (self.root / "recovery.tar.zon").write_bytes(payload)
        (self.root / "manifest.json").write_text(json.dumps({
            "format": "zon.recovery-set/v2", "platformVersion": "2.0", "id": "checkpoint",
            "payloadSha256": hashlib.sha256(payload).hexdigest(),
        }))
        (self.root / "events").touch()

    def execute(self, peers="", fail_step="", corrupt=False, expect_success=True):
        result = subprocess.run(["bash", "-c", HARNESS], capture_output=True, text=True, env={
            **os.environ, "SCRIPTS": str(SCRIPTS), "FIXTURE": str(self.root), "PEERS": peers,
            "FAIL_STEP": fail_step, "CORRUPT_COPY": str(corrupt).lower(),
        })
        self.assertEqual(result.returncode == 0, expect_success, result.stdout + result.stderr)
        return (self.root / "events").read_text().splitlines()

    def phase(self):
        return json.loads((self.run / "metadata/clean-reinstall-recovery.json").read_text())["phase"]

    def test_single_server_and_resume(self):
        events = self.execute()
        self.assertLess(events.index("bootstrap backup"), events.index("bootstrap preflight-bootstrap"))
        self.assertLess(events.index("bootstrap preflight-bootstrap"), events.index("bootstrap reset-bootstrap"))
        self.assertEqual(self.phase(), "restoring")
        self.assertEqual(events, self.execute())
        self.assertEqual((self.run / "recovery-key/recovery.key").stat().st_mode & 0o777, 0o600)

    def test_three_servers_preflight_before_any_reset(self):
        events = self.execute(peers="peer1\npeer2")
        first_reset = events.index("peer1 reset-peer1")
        for node in ("peer1", "peer2", "bootstrap"):
            self.assertLess(events.index(f"{node} verified-reset-tool"), events.index(f"{node} preflight-{node}"))
            self.assertLess(events.index(f"{node} preflight-{node}"), first_reset)
        self.assertEqual(events[-3:], ["peer1 reset-peer1", "peer2 reset-peer2", "bootstrap reset-bootstrap"])

    def test_preflight_failure_and_retry_same_checkpoint(self):
        events = self.execute(peers="peer1\npeer2", fail_step="preflight-peer2", expect_success=False)
        self.assertFalse(any(" reset-" in event for event in events))
        self.assertEqual(self.phase(), "backed-up")
        events = self.execute(peers="peer1\npeer2")
        self.assertEqual(events.count("bootstrap backup"), 1)
        self.assertEqual(self.phase(), "restoring")

    def test_partial_reset_resumes_remaining_members(self):
        self.execute(peers="peer1\npeer2", fail_step="reset-peer2", expect_success=False)
        self.assertEqual(self.phase(), "resetting")
        events = self.execute(peers="peer1\npeer2")
        # Even if the final launcher removal was interrupted, storage and the
        # source receipts were retired; re-stage it rather than reset twice.
        self.assertEqual(events.count("peer1 reset-peer1"), 1)
        self.assertEqual(events.count("bootstrap backup"), 1)
        self.assertEqual(events[-2:], ["peer2 reset-peer2", "bootstrap reset-bootstrap"])

    def test_signed_restore_preflight_failure_prevents_reset(self):
        events = self.execute(fail_step="signed-restore-preflight", expect_success=False)
        self.assertFalse(any(" reset-" in event for event in events))
        self.assertEqual(self.phase(), "backed-up")

    def test_signed_restore_preflight_uses_isolated_fresh_state(self):
        helper = self.root / "helper.sh"
        helper.write_text(r'''#!/usr/bin/env bash
set -eu
[[ "$DRY_RUN" == 1 && "$BOOTSTRAP_MODE" == restore-recovery-set ]]
[[ "$EMBEDDED_ETCD_OPERATION" == finalize && "$ISOLATED_NETWORK" == 1 ]]
[[ "$RECOVERY_SET_PATH" == /saved/set && "$CONFIGURATION_ARCHIVE_KEY_FILE" == /saved/key ]]
[[ "$DEPLOYMENT_CONFIG_JSON" == '{"profile":"cnpg-postgres-v1"}' ]]
[[ "$STATE_DIR" != "$LIVE_STATE" && -d "$STATE_DIR" && -z "$(ls -A "$STATE_DIR")" ]]
[[ "$*" == "--appliance-name test-appliance --appliance-profile application-core" ]]
printf '%s\n' "$STATE_DIR" > "$FIXTURE/preflight-state"
''')
        fake_bin = self.root / "bin"
        fake_bin.mkdir()
        for name, contents in {
            "sudo": '#!/usr/bin/env bash\nset -eu\nread -r password\nshift 3\nexec "$@"\n',
            "unshare": '#!/usr/bin/env bash\nset -eu\n[[ "$1 $2" == "--net --" ]]\nshift 2\nexport ISOLATED_NETWORK=1\nexec "$@"\n',
            "ip": r'''#!/usr/bin/env bash
set -eu
case "$*" in
  "-j -4 address show") printf '%s\n' '[{"addr_info":[{"local":"192.0.2.10"}]}]' ;;
  "address add 192.0.2.10/32 dev lo"|"link set lo up") [[ "$ISOLATED_NETWORK" == 1 ]] ;;
  *) exit 1 ;;
esac
''',
        }.items():
            path = fake_bin / name
            path.write_text(contents)
            path.chmod(0o755)
        live_state = self.root / "live-state"
        live_state.mkdir()
        (live_state / "installed-state.json").write_text("unchanged")
        inventory = self.root / "inventory.json"
        inventory.write_text('{"nodes":[{"name":"bootstrap","address":"192.0.2.10"}]}')
        script = r'''
set -euo pipefail
source "$SCRIPTS/common.sh"
source "$SCRIPTS/clean-reinstall.sh"
stage_bundle_for_target() { :; }
scp() { :; }
clean_reinstall_remote() { bash -c "$3"; }
TARGET_BOOTSTRAP_HOST=bootstrap
LOCAL_HELPER="$FIXTURE/helper.sh"
SCRIPT_PATH="$LOCAL_HELPER"
CLUSTER_INVENTORY_LOCAL="$FIXTURE/inventory.json"
CLUSTER_INVENTORY_REMOTE="$CLUSTER_INVENTORY_LOCAL"
BASE_URL=file:///saved/bundle
RELEASE_VERSION=2.0
PATH_PREFIX=appliance
OUT_DIR="$FIXTURE/export"
DNS_ZONE=test.internal
BOOTSTRAP_NODE_NAME=bootstrap
DEPLOYMENT_CONFIG_JSON='{"profile":"cnpg-postgres-v1"}'
RECOVERY_SET_REMOTE=/saved/set
RECOVERY_KEY_REMOTE=/saved/key
APPLIANCE_NAME=test-appliance
APPLIANCE_PROFILE=application-core
quoted_sudo_password=fixture
export STATE_DIR="$LIVE_STATE"
clean_reinstall_signed_preflight
'''
        result = subprocess.run(["bash", "-c", script], capture_output=True, text=True, env={
            **os.environ, "SCRIPTS": str(SCRIPTS), "FIXTURE": str(self.root),
            "PATH": f"{fake_bin}:{os.environ['PATH']}", "LIVE_STATE": str(live_state),
        })
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(Path((self.root / "preflight-state").read_text().strip()).exists())
        self.assertEqual((live_state / "installed-state.json").read_text(), "unchanged")

    def test_reset_tool_is_extracted_from_verified_foundation_entry(self):
        export = self.run / "artifacts/export"
        archive = export / "appliance-2.0-foundation-amd64.tar.gz"
        executable = b"fixture signed reset binary"
        digest = hashlib.sha256(executable).hexdigest()
        manifest = {"releaseId": "release-new", "bundleVersion": "2.0", "entries": [
            {"path": "bin/zonctl-real", "executable": True, "sizeBytes": len(executable),
             "digest": "sha256:" + digest},
        ]}

        def write_archive(binary):
            with tarfile.open(archive, "w:gz") as pack:
                for name, value in (("release-manifest.json", json.dumps(manifest).encode()),
                                    ("bin/zonctl-real", binary)):
                    member = tarfile.TarInfo("foundation/" + name)
                    member.size = len(value)
                    pack.addfile(member, io.BytesIO(value))
            receipt = self.run / "metadata/build-publish.json"
            build = json.loads(receipt.read_text())
            for entry in build["artifactChecksums"]:
                if entry["path"] == archive.name:
                    entry["digest"] = hashlib.sha256(archive.read_bytes()).hexdigest()
            receipt.write_text(json.dumps(build))

        write_archive(executable)
        script = r'''
set -euo pipefail
source "$SCRIPTS/clean-reinstall.sh"
RUN_DIR="$FIXTURE/run"
clean_reinstall_paths
clean_reinstall_prepare_reset_tool
'''
        env = {**os.environ, "SCRIPTS": str(SCRIPTS), "FIXTURE": str(self.root)}
        result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), digest)
        tool = self.run / "reset-tools/zonctl-real"
        self.assertEqual(tool.read_bytes(), executable)
        self.assertEqual(tool.stat().st_mode & 0o777, 0o700)
        write_archive(b"invalid")
        result = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(tool.read_bytes(), executable)

    def test_corrupt_copy_prevents_reset(self):
        events = self.execute(corrupt=True, expect_success=False)
        self.assertFalse(any(" reset-" in event for event in events))
        self.assertEqual(self.phase(), "backup")

    def test_changed_export_or_inventory_is_rejected(self):
        events = self.execute(fail_step="preflight-bootstrap", expect_success=False)
        (self.run / "metadata/embedded-etcd-inventory.json").write_text('{"nodes":["other"]}')
        self.assertEqual(events, self.execute(expect_success=False))
        (self.run / "artifacts/export/release-index.yaml").write_text("corrupt")
        self.assertEqual(events, self.execute(expect_success=False))


class CleanReinstallEntrypoint(unittest.TestCase):
    def test_normal_runner_aligns_selected_release_then_restores_without_bootstrap(self):
        for upgrade_fails in (False, True):
            with self.subTest(upgrade_fails=upgrade_fails), tempfile.TemporaryDirectory() as tmp:
                self.run_entrypoint(Path(tmp), upgrade_fails)

    def run_entrypoint(self, root, upgrade_fails):
        workspace = root / "ws"
        release = workspace / "appliance-release"
        scripts = release / ".agents/skills/release/scripts"
        shutil.copytree(SCRIPTS, scripts, ignore=shutil.ignore_patterns("__pycache__"))
        for repo in ("appliance-code", "appliance-ctl", "appliance-ui"):
            (workspace / repo).mkdir()
        library = release / "scripts/lib"
        library.mkdir(parents=True)
        shutil.copy2(SCRIPTS.parents[3] / "scripts/lib/zon-workspace.sh", library)
        run = root / "run"
        events = root / "events"
        events.touch()
        fake_bin = root / "bin"
        fake_bin.mkdir()
        probe = root / "source.json"
        probe.write_text(json.dumps({
            "installedVersion": "2.0", "installedReleaseId": "old-release", "zonctlPresent": True,
            "bootstrapPhase": "finalized", "installedApplianceName": "test-appliance",
            "installedApplianceProfile": "application-core", "installedDNSZone": "test.internal",
        }))

        def executable(path, body):
            path.write_text("#!/usr/bin/env bash\nset -eu\n" + body)
            path.chmod(0o755)

        executable(fake_bin / "ssh", 'cat >/dev/null; cat "$SOURCE_PROBE"\n')
        executable(fake_bin / "scp", 'echo unexpected-scp >> "$EVENTS"; exit 99\n')
        executable(scripts / "commit-release-repositories.sh", 'echo prepare >> "$EVENTS"\n')
        executable(scripts / "run-build-and-publish-on-build-host.sh", r'''echo "build:$PRODUCT_VERSION:$*" >> "$EVENTS"
python3 - "$RELEASE_RUN_DIR" "$PRODUCT_VERSION" <<'PYBUILD'
import hashlib,json,sys
from pathlib import Path
run=Path(sys.argv[1]); export=run/'artifacts/export'; export.mkdir(parents=True)
entries=[]
for name in ('release-index.yaml','release-signing.pub','appliance-2.0-foundation-amd64.tar.gz'):
    data=name.encode(); (export/name).write_bytes(data); entries.append(dict(path=name,digest=hashlib.sha256(data).hexdigest()))
(export/'sha256sum.txt').write_text(''.join(e['digest']+'  '+e['path']+'\n' for e in entries))
(run/'metadata/build-publish.json').write_text(json.dumps(dict(releaseId='release-new',releaseVersion=sys.argv[2],artifactChecksums=entries)))
PYBUILD
''')
        executable(scripts / "run-install-via-public-helper-on-target.sh", r'''if [[ "$*" == *--clean-reinstall-preserve-data* ]]; then
  echo restore-stage >> "$EVENTS"
  printf '{"operation":"stage"}\n' > "$RELEASE_RUN_DIR/metadata/install.json"
else
  [[ "$RELEASE_CLEAN_REINSTALL_RELAY" == true ]]
  echo retained-upgrade >> "$EVENTS"
  [[ "$UPGRADE_FAILS" == false ]]
fi
''')
        executable(scripts / "join-cluster-nodes-from-devhost.sh", '[[ "$*" == *--clean-reinstall-preserve-data* ]]; echo restore-finalize >> "$EVENTS"\n')
        for name in ("bootstrap-admin-on-target.sh", "bootstrap-operator-on-target.sh", "bootstrap-default-license-on-target.sh"):
            executable(scripts / name, 'echo unexpected-bootstrap >> "$EVENTS"; exit 99\n')
        executable(scripts / "verify-target.sh", 'echo verify-target >> "$EVENTS"; exit 42\n')
        configs = {
            "devhost": {"build_host": {"alias": "fixture-build"}, "target_host": {"alias": "fixture-target"}},
            "build": {"release_workspace": {"remote_build_root": str(root / "remote")}, "build_flow": {"mode": "online", "target_arch": "amd64"}, "bundle_store": {"mode": "static_http"}},
            "install": {"install": {"appliance_name": "test-appliance", "appliance_profile": "application-core", "dns_zone": "test.internal", "bootstrap_admin": True, "bootstrap_operator": True, "enable_default_license": True}},
        }
        for name, data in configs.items():
            (root / f"{name}.json").write_text(json.dumps(data))
        env = {k: v for k, v in os.environ.items() if k not in ("PRODUCT_VERSION", "RELEASE_REUSE_BUILD_RUN_DIR", "ZON_CUTOVER_LOCK_HELD", "RELEASE_VERIFIED_LOCAL_RUN_DIR")}
        env.update(HOME=str(root / "home"), PATH=f"{fake_bin}:{env['PATH']}", ZON_WS=str(workspace), RELEASE_RUN_DIR=str(run), SOURCE_PROBE=str(probe), EVENTS=str(events), APPLIANCE_TARGET_SUDO_PASSWORD="fixture", UPGRADE_FAILS=str(upgrade_fails).lower())
        result = subprocess.run(["bash", str(scripts / "run-release-from-devhost.sh"), "--config", str(root / "devhost.json"), "--build-publish-config", str(root / "build.json"), "--install-config", str(root / "install.json"), "--clean-reinstall-preserve-data"], env=env, capture_output=True, text=True)
        actual = events.read_text().splitlines()
        self.assertEqual(actual[0], "prepare", result.stdout + result.stderr)
        self.assertTrue(actual[1].startswith("build:2.0:"), actual)
        self.assertIn("--collect-bundle-export", actual[1])
        self.assertEqual(actual[2:], ["retained-upgrade"] if upgrade_fails else ["retained-upgrade", "restore-stage", "restore-finalize", "verify-target"], result.stdout + result.stderr)
        self.assertNotEqual(result.returncode, 0)  # deliberate fixture stop at upgrade or installed verification


if __name__ == "__main__":
    unittest.main()
