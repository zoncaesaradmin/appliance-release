#!/usr/bin/env bash
# Shared portable cutover state, used by the stage and finalization runners.
CLEAN_REINSTALL_MARKER=/var/lib/zon/recovery/clean-reinstall-pending.json

clean_reinstall_paths() {
  CLEAN_REINSTALL_RECOVERY_METADATA="${RUN_DIR}/metadata/clean-reinstall-recovery.json"
  local run_id
  run_id="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:24])' "${RUN_DIR}")"
  RECOVERY_SET_REMOTE="/var/lib/zon/recovery/clean-reinstall-${run_id}"
  RECOVERY_KEY_REMOTE="${RECOVERY_SET_REMOTE}.key"
  RECOVERY_SET_LOCAL="${RUN_DIR}/recovery-set"
  RECOVERY_KEY_LOCAL="${RUN_DIR}/recovery-key/recovery.key"
  RECOVERY_RESET_ZONCTL_LOCAL="${RUN_DIR}/reset-tools/zonctl-real"
  RECOVERY_RESET_ZONCTL_REMOTE="${RECOVERY_SET_REMOTE}.zonctl"
}

clean_reinstall_phase() {
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["phase"])' "${CLEAN_REINSTALL_RECOVERY_METADATA}"
}

clean_reinstall_record() {
  python3 - "${CLEAN_REINSTALL_RECOVERY_METADATA}" "$1" "${RUN_DIR}" "${RELEASE_VERSION}" "${CANDIDATE_RELEASE_ID}" "${DEPLOYMENT_CONFIG_JSON}" "${APPLIANCE_NAME}" "${APPLIANCE_PROFILE}" "${DNS_ZONE}" "${RUN_DIR}/metadata/embedded-etcd-inventory.json" <<'PY'
import json, os, sys
from pathlib import Path
file, phase, run, version, release_id, deployment, name, profile, dns, inventory = sys.argv[1:]
path = Path(file)
data = dict(phase=phase, runDir=run, releaseVersion=version, releaseId=release_id,
            installedDeployment=json.loads(deployment) if deployment else None,
            applianceName=name, applianceProfile=profile, dnsZone=dns,
            inventory=json.loads(Path(inventory).read_text()))
if path.exists():
    previous = json.loads(path.read_text())
    if any(previous[k] != data[k] for k in data if k != 'phase'):
        sys.exit('clean reinstall journal inputs changed')
tmp = path.with_suffix('.tmp')
with tmp.open('w') as out:
    json.dump(data, out)
    out.flush()
    os.fsync(out.fileno())
os.replace(tmp, path)
fd = os.open(path.parent, os.O_RDONLY)
try: os.fsync(fd)
finally: os.close(fd)
PY
}

clean_reinstall_remote() {
  local host="$1" name="$2" command="$3"
  (run_ssh_captured "${host}" "${RUN_DIR}/logs/clean-reinstall-${name}.log" "set -euo pipefail
${command}") || fail "clean reinstall ${name} failed on ${host}; inspect ${RUN_DIR}/logs/clean-reinstall-${name}.log"
}

clean_reinstall_sudo() {
  printf "printf '%%s\\\\n' %s | sudo -S -p '' %s" "${quoted_sudo_password}" "$1"
}

clean_reinstall_stage_dir() {
  local host="$1" name="$2"
  clean_reinstall_remote "${host}" "${name}" 'umask 077; mktemp -d /tmp/zon-cutover.XXXXXXXX' || fail "cannot prepare recovery transfer"
  local path
  path="$(cat "${RUN_DIR}/logs/clean-reinstall-${name}.log")"
  [[ "${path}" =~ ^/tmp/zon-cutover\.[A-Za-z0-9]+$ ]] || fail "invalid protected recovery transfer path"
  printf '%s\n' "${path}"
}

clean_reinstall_verify_copy() {
  python3 - "${RECOVERY_SET_LOCAL}" "${RECOVERY_KEY_LOCAL}" "${RELEASE_VERSION}" <<'PY'
import hashlib, json, os, sys
from pathlib import Path
root, key, version = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
manifest = json.loads((root / 'manifest.json').read_text())
if manifest['format'] != 'zon.recovery-set/v2' or manifest['platformVersion'] != version or not manifest['id'] or len(key.read_bytes()) != 32:
    sys.exit('invalid portable recovery manifest or key')
h = hashlib.sha256()
with (root / 'recovery.tar.zon').open('rb') as payload:
    for chunk in iter(lambda: payload.read(1024 * 1024), b''):
        h.update(chunk)
    os.fsync(payload.fileno())
if h.hexdigest() != manifest['payloadSha256']:
    sys.exit('copied portable recovery checksum mismatch')
for path in (root / 'manifest.json', key, root, key.parent, root.parent):
    fd = os.open(path, os.O_RDONLY)
    try: os.fsync(fd)
    finally: os.close(fd)
print(manifest['id'])
PY
}

clean_reinstall_reset_command() {
  clean_reinstall_sudo "$(shell_quote "${RECOVERY_RESET_ZONCTL_REMOTE}") factory-reset --output json --confirm portable-recovery-reset --acknowledge-data-loss --recovery-set $(shell_quote "${RECOVERY_SET_REMOTE}") --configuration-archive-key-file $(shell_quote "${RECOVERY_KEY_REMOTE}") $1"
}

# The enrolled peers may only have Kubernetes staged and no installed zonctl
# launcher. Use the reset executable from the same already verified signed
# foundation pack on every member, including the bootstrap.
clean_reinstall_prepare_reset_tool() {
  python3 - "${RUN_DIR}/metadata/build-publish.json" "${RUN_DIR}/artifacts/export" "${RECOVERY_RESET_ZONCTL_LOCAL}" <<'PYTOOL'
import hashlib, json, os, tarfile, sys
from pathlib import Path
receipt, export, target = map(Path, sys.argv[1:])
build = json.loads(receipt.read_text())
matches = [entry for entry in build["artifactChecksums"] if "-foundation-" in entry["path"] and entry["path"].endswith(".tar.gz")]
if len(matches) != 1:
    sys.exit("expected one verified foundation archive")
name = matches[0]["path"]
if Path(name).name != name:
    sys.exit("invalid foundation archive path")
archive = export / name
archive_hash = hashlib.sha256()
with archive.open("rb") as source:
    for chunk in iter(lambda: source.read(1024 * 1024), b""):
        archive_hash.update(chunk)
if archive_hash.hexdigest() != matches[0]["digest"].removeprefix("sha256:"):
    sys.exit("foundation archive differs from verified build receipt")
with tarfile.open(archive, "r:gz") as pack:
    manifests = [member for member in pack.getmembers() if member.name.endswith("/release-manifest.json") and member.isfile()]
    if len(manifests) != 1:
        sys.exit("expected one foundation manifest")
    manifest = json.load(pack.extractfile(manifests[0]))
    if manifest["releaseId"] != build["releaseId"] or manifest["bundleVersion"] != build["releaseVersion"]:
        sys.exit("reset tool belongs to a different release")
    entry = next(row for row in manifest["entries"] if row["path"] == "bin/zonctl-real")
    member = pack.getmember(str(Path(manifests[0].name).parent / entry["path"]))
    if not member.isfile() or not entry["executable"]:
        sys.exit("invalid reset executable")
    data = pack.extractfile(member).read()
    digest = hashlib.sha256(data).hexdigest()
    if len(data) != entry["sizeBytes"] or entry["digest"] != "sha256:" + digest:
        sys.exit("reset executable differs from the signed manifest")
target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
temporary = target.with_suffix(".tmp")
fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o700)
with os.fdopen(fd, "wb") as output:
    output.write(data)
    output.flush()
    os.fsync(output.fileno())
os.replace(temporary, target)
print(digest)
PYTOOL
}

clean_reinstall_stage_reset_tool() {
  local alias="$1" node="$2" digest="$3" stage actual
  stage="$(clean_reinstall_stage_dir "${alias}" "reset-tool-stage-${node}")" || fail "could not stage reset tool"
  scp -q "${RECOVERY_RESET_ZONCTL_LOCAL}" "${alias}:${stage}/zonctl-real" || fail "could not transfer verified reset tool"
  clean_reinstall_remote "${alias}" "reset-tool-${node}" "$(clean_reinstall_sudo "install -d -m 0700 /var/lib/zon/recovery")
$(clean_reinstall_sudo "install -m 0700 $(shell_quote "${stage}/zonctl-real") $(shell_quote "${RECOVERY_RESET_ZONCTL_REMOTE}")")
$(clean_reinstall_sudo "sha256sum $(shell_quote "${RECOVERY_RESET_ZONCTL_REMOTE}")")
rm -rf -- $(shell_quote "${stage}")"
  actual="$(awk '{print $1}' "${RUN_DIR}/logs/clean-reinstall-reset-tool-${node}.log")"
  [[ "${actual}" == "${digest}" ]] || fail "reset executable checksum differs on ${alias}"
}

# Check every retained export byte against the build/publish receipt before
# taking the source offline. The signed installer independently verifies packs.
verify_clean_reinstall_export() {
  python3 - "${RUN_DIR}/metadata/build-publish.json" "${RUN_DIR}/artifacts/export" <<'PYEXPORT'
import hashlib, json, sys
from pathlib import Path
build = json.loads(Path(sys.argv[1]).read_text())
root = Path(sys.argv[2])
entries = build['artifactChecksums']
names = {entry['path'] for entry in entries}
if not {'release-index.yaml', 'release-signing.pub'} <= names or not any('-foundation-' in name for name in names):
    sys.exit('incomplete verified signed export')
checksums = dict(tuple(reversed(line.split(maxsplit=1))) for line in (root / 'sha256sum.txt').read_text().splitlines() if line.strip())
if checksums != {entry['path']: entry['digest'].removeprefix('sha256:') for entry in entries}:
    sys.exit('signed export checksum list differs from verified build receipt')
for entry in entries:
    name = entry['path']
    path = root / name
    if Path(name).name != name or not path.is_file() or path.is_symlink():
        sys.exit('missing or invalid signed export artifact: ' + name)
    digest = hashlib.sha256()
    with path.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(chunk)
    if digest.hexdigest() != entry['digest'].removeprefix('sha256:'):
        sys.exit('signed export checksum mismatch: ' + name)
PYEXPORT
}

# Use exactly the same signed helper and restore-input resolver as finalization.
# This catches missing enabled secrets/volumes, metadata or incompatible images
# while the original appliance is still intact and the writer fence is held.
clean_reinstall_signed_preflight() {
  stage_bundle_for_target
  scp -q "${LOCAL_HELPER}" "${TARGET_BOOTSTRAP_HOST}:${SCRIPT_PATH}" || fail "could not transfer signed recovery preflight helper"
  scp -q "${CLUSTER_INVENTORY_LOCAL}" "${TARGET_BOOTSTRAP_HOST}:${CLUSTER_INVENTORY_REMOTE}" || fail "could not transfer recovery preflight inventory"
  local env_args isolated_preflight
  env_args="$(append_env_assignments "" BASE_URL "${BASE_URL}" PRODUCT_VERSION "${RELEASE_VERSION}" PATH_PREFIX "${PATH_PREFIX}" OUT_DIR "${OUT_DIR}" DNS_ZONE "${DNS_ZONE}" NODE_NAME "${BOOTSTRAP_NODE_NAME}" EMBEDDED_ETCD_OPERATION finalize CLUSTER_INVENTORY_FILE "${CLUSTER_INVENTORY_REMOTE}" DEPLOYMENT_CONFIG_JSON "${DEPLOYMENT_CONFIG_JSON}" BOOTSTRAP_MODE restore-recovery-set RECOVERY_SET_PATH "${RECOVERY_SET_REMOTE}" CONFIGURATION_ARCHIVE_KEY_FILE "${RECOVERY_KEY_REMOTE}" CONFIRM restore-recovery-set DRY_RUN 1)"
  # Validate the future fresh appliance, not the live source whose writer
  # fence must remain held. The signed dry-run uses the same restore inputs,
  # isolated from the live lifecycle state and Kubernetes network.
  isolated_preflight="$(cat <<'BASHPREFLIGHT'
set -euo pipefail
address="$(python3 - "$CLUSTER_INVENTORY_FILE" "$NODE_NAME" <<'PYIP'
import ipaddress, json, subprocess, sys
with open(sys.argv[1]) as source:
    inventory = json.load(source)
expected = next(node["address"] for node in inventory["nodes"] if node["name"] == sys.argv[2])
address = str(ipaddress.IPv4Address(expected))
interfaces = json.loads(subprocess.check_output(["ip", "-j", "-4", "address", "show"]))
if not any(info.get("local") == address for interface in interfaces for info in interface["addr_info"]):
    sys.exit("restore preflight inventory address is not assigned to this host")
print(address)
PYIP
)"
umask 077
STATE_DIR="$(mktemp -d /tmp/zon-restore-preflight.XXXXXXXX)"
export STATE_DIR
trap 'rmdir -- "$STATE_DIR" 2>/dev/null || true' EXIT
# The helper also validates the enrolled local address. Mirror the address
# verified above on the isolated loopback only, with no route to the cluster.
unshare --net -- bash -c '
set -euo pipefail
ip address add "$1/32" dev lo
ip link set lo up
shift
exec bash "$@"
' zon-restore-network "$address" "$@"
BASHPREFLIGHT
)"
  clean_reinstall_remote "${TARGET_BOOTSTRAP_HOST}" signed-restore-preflight "$(clean_reinstall_sudo "env ${env_args} bash -c $(shell_quote "${isolated_preflight}") zon-restore-preflight $(shell_quote "${SCRIPT_PATH}") --appliance-name $(shell_quote "${APPLIANCE_NAME}") --appliance-profile $(shell_quote "${APPLIANCE_PROFILE}")")"
}

# Only a captured, verified, fenced portable checkpoint can reach reset.
run_clean_reinstall_recovery() {
  clean_reinstall_paths
  verify_clean_reinstall_export || fail "cannot safely reinstall without the complete verified signed export"
  [[ -n "${CANDIDATE_RELEASE_ID}" ]] || fail "clean reinstall requires verified build metadata with a signed release ID"
  local phase stage node alias set_id source_set_id probe
  local peers=() targets=() remaining=()
  snapshot_newline_list "${TARGET_PEER_SERVER_ALIASES:-}" peers
  for alias in "${peers[@]:-}" "${TARGET_BOOTSTRAP_HOST}"; do
    [[ -n "${alias}" ]] && targets+=("${alias}")
  done

  if [[ ! -f "${CLEAN_REINSTALL_RECOVERY_METADATA}" ]]; then
    [[ "${TARGET_INSTALLED_VERSION}" == "${RELEASE_VERSION}" && "${TARGET_INSTALLED_RELEASE_ID}" == "${CANDIDATE_RELEASE_ID}" ]] || fail "clean reinstall requires the installed appliance to be upgraded to the selected signed release first"
    clean_reinstall_record backup || fail "could not journal portable clean reinstall"
  fi
  phase="$(clean_reinstall_phase)"
  # Check the journal's immutable inputs before using any recovery paths.
  clean_reinstall_record "${phase}" || fail "clean reinstall journal inputs changed"
  if [[ "${phase}" == backup ]]; then
    [[ "${TARGET_INSTALLED_VERSION}" == "${RELEASE_VERSION}" && "${TARGET_INSTALLED_RELEASE_ID}" == "${CANDIDATE_RELEASE_ID}" ]] || fail "source release changed during clean reinstall"
    # The marker survives factory-reset. An atomic, exclusive creation prevents
    # a second release run from selecting a different recovery set.
    local marker_program='import json,os,sys,tempfile,pathlib
p=pathlib.Path(sys.argv[1]); data=json.loads(sys.argv[2]); p.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
if p.exists():
    if json.loads(p.read_text()) != data: sys.exit("another clean reinstall is pending")
else:
    fd,tmp=tempfile.mkstemp(dir=p.parent)
    try:
        with os.fdopen(fd,"w") as f: json.dump(data,f); f.flush(); os.fsync(f.fileno())
        os.link(tmp,p)
        directory=os.open(p.parent,os.O_RDONLY)
        try: os.fsync(directory)
        finally: os.close(directory)
    finally: os.unlink(tmp)'
    clean_reinstall_remote "${TARGET_BOOTSTRAP_HOST}" marker "$(clean_reinstall_sudo "python3 -c $(shell_quote "${marker_program}") $(shell_quote "${CLEAN_REINSTALL_MARKER}") $(shell_quote "$(cat "${CLEAN_REINSTALL_RECOVERY_METADATA}")")")"
    source_set_id="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("portableCutoverSetId") or "")' < "${target_upgrade_probe_log}")"
    if [[ ! -f "${RECOVERY_KEY_LOCAL}" ]]; then
      [[ -z "${source_set_id}" ]] || fail "the original portable recovery key is required to resume"
      (umask 077; mkdir -p "$(dirname "${RECOVERY_KEY_LOCAL}")"; python3 -c 'import os,secrets,sys; f=open(sys.argv[1],"xb"); f.write(secrets.token_bytes(32)); f.flush(); os.fsync(f.fileno()); f.close()' "${RECOVERY_KEY_LOCAL}")
    fi
    if [[ -z "${source_set_id}" ]]; then
      stage="$(clean_reinstall_stage_dir "${TARGET_BOOTSTRAP_HOST}" backup-stage)" || fail "could not stage protected backup inputs"
      scp -q "${RECOVERY_KEY_LOCAL}" "${TARGET_BOOTSTRAP_HOST}:${stage}/recovery.key" || fail "could not transfer protected recovery inputs"
      scp -q "${CLUSTER_INVENTORY_LOCAL}" "${TARGET_BOOTSTRAP_HOST}:${CLUSTER_INVENTORY_REMOTE}" || fail "could not transfer protected recovery inputs"
      # An incomplete backup has no cutover fence. The next backup will resume
      # its interrupted writer journal before capturing a new recovery point.
      clean_reinstall_remote "${TARGET_BOOTSTRAP_HOST}" backup "$(clean_reinstall_sudo "install -m 0600 $(shell_quote "${stage}/recovery.key") $(shell_quote "${RECOVERY_KEY_REMOTE}")")
rm -rf -- $(shell_quote "${stage}")
$(clean_reinstall_sudo "rm -rf -- $(shell_quote "${RECOVERY_SET_REMOTE}")")
$(clean_reinstall_sudo "/usr/local/bin/zonctl backup --output json --node-name $(shell_quote "${BOOTSTRAP_NODE_NAME}") --cluster-inventory $(shell_quote "${CLUSTER_INVENTORY_REMOTE}") --recovery-set $(shell_quote "${RECOVERY_SET_REMOTE}") --portable-recovery --keep-writers-fenced --configuration-archive-key-file $(shell_quote "${RECOVERY_KEY_REMOTE}")")"
    fi
    stage="$(clean_reinstall_stage_dir "${TARGET_BOOTSTRAP_HOST}" copy-stage)" || fail "could not stage portable recovery copy"
    clean_reinstall_remote "${TARGET_BOOTSTRAP_HOST}" copy-prepare "$(clean_reinstall_sudo "cp -a $(shell_quote "${RECOVERY_SET_REMOTE}") $(shell_quote "${stage}/set")")
$(clean_reinstall_sudo 'chown -R "$(id -u):$(id -g)" '"$(shell_quote "${stage}/set")")"
    (umask 077; mkdir -p "${RECOVERY_SET_LOCAL}")
    scp -q -r "${TARGET_BOOTSTRAP_HOST}:${stage}/set/." "${RECOVERY_SET_LOCAL}/" || fail "could not transfer protected recovery inputs"
    clean_reinstall_remote "${TARGET_BOOTSTRAP_HOST}" copy-cleanup "rm -rf -- $(shell_quote "${stage}")"
    set_id="$(clean_reinstall_verify_copy)" || fail "portable recovery copy failed verification"
    [[ -z "${source_set_id}" || "${source_set_id}" == "${set_id}" ]] || fail "portable recovery copy differs from the source writer fence"
    clean_reinstall_remote "${TARGET_BOOTSTRAP_HOST}" copy-check "$(clean_reinstall_sudo "sha256sum $(shell_quote "${RECOVERY_KEY_REMOTE}") $(shell_quote "${RECOVERY_SET_REMOTE}/manifest.json") $(shell_quote "${RECOVERY_SET_REMOTE}/recovery.tar.zon")")"
    python3 - "${RECOVERY_KEY_LOCAL}" "${RECOVERY_SET_LOCAL}" "${RUN_DIR}/logs/clean-reinstall-copy-check.log" <<'PYCOPY' || fail "independent recovery copy failed verification"
import hashlib, json, sys
from pathlib import Path
key, root, log = map(Path, sys.argv[1:])
manifest = (root / 'manifest.json').read_bytes()
expected = [hashlib.sha256(key.read_bytes()).hexdigest(), hashlib.sha256(manifest).hexdigest(), json.loads(manifest)['payloadSha256']]
actual = [line.split()[0] for line in log.read_text().splitlines() if line.strip()]
if actual != expected:
    sys.exit("off-appliance recovery copy differs from source")
PYCOPY
    clean_reinstall_record backed-up || fail "could not journal verified backup"
    phase=backed-up
  fi
  set_id="$(clean_reinstall_verify_copy)" || fail "portable recovery copy failed verification"
  if [[ "${phase}" == restoring || "${phase}" == completed ]]; then
    log "resuming signed portable recovery ${set_id}"
    return 0
  fi
  [[ "${phase}" == backed-up || "${phase}" == resetting ]] || fail "invalid clean reinstall phase ${phase}"
  if [[ "${phase}" == backed-up ]]; then
    clean_reinstall_signed_preflight
  fi
  local reset_tool_digest
  reset_tool_digest="$(clean_reinstall_prepare_reset_tool)" || fail "could not extract the verified reset executable"
  for alias in "${targets[@]}"; do
    node="$(target_node_name_for_alias "${alias}")"
    probe="${RUN_DIR}/logs/clean-reinstall-probe-${node}.json"
    probe_target_release_state "${alias}" "${probe}" "${target_sudo_password}" || fail "cannot inspect reset target ${alias}"
    if [[ "${phase}" == resetting ]] && python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if not any(d.get(k) for k in ("installedVersion","bootstrapPhase","k3sPresent")) else 1)' < "${probe}"; then
      continue # Storage retirement precedes receipt removal; the new stage also reinstalls zonctl.
    fi
    remaining+=("${alias}")
    clean_reinstall_stage_reset_tool "${alias}" "${node}" "${reset_tool_digest}"
    if [[ "${alias}" != "${TARGET_BOOTSTRAP_HOST}" ]]; then
      stage="$(clean_reinstall_stage_dir "${alias}" "peer-stage-${node}")" || fail "could not stage member recovery copy"
      scp -q -r "${RECOVERY_SET_LOCAL}" "${alias}:${stage}/set" || fail "could not transfer protected recovery inputs"
      scp -q "${RECOVERY_KEY_LOCAL}" "${alias}:${stage}/key" || fail "could not transfer protected recovery inputs"
      clean_reinstall_remote "${alias}" "peer-copy-${node}" "$(clean_reinstall_sudo "install -d -m 0700 /var/lib/zon/recovery $(shell_quote "${RECOVERY_SET_REMOTE}")")
$(clean_reinstall_sudo "install -m 0600 $(shell_quote "${stage}/set/manifest.json") $(shell_quote "${RECOVERY_SET_REMOTE}/manifest.json")")
$(clean_reinstall_sudo "install -m 0600 $(shell_quote "${stage}/set/recovery.tar.zon") $(shell_quote "${RECOVERY_SET_REMOTE}/recovery.tar.zon")")
$(clean_reinstall_sudo "install -m 0600 $(shell_quote "${stage}/key") $(shell_quote "${RECOVERY_KEY_REMOTE}")")
rm -rf -- $(shell_quote "${stage}")"
    fi
    clean_reinstall_remote "${alias}" "preflight-${node}" "$(clean_reinstall_reset_command --dry-run)"
  done
  # Every remaining member has verified the encrypted backup and enrollment.
  # An ephemeral AWS worker must retain the original fenced checkpoint and
  # separate key off the worker before touching any member storage. The
  # normal workstation cutover keeps its existing independent local copy.
  if [[ "${ZON_AWS_PRIVATE_WORKER:-}" == 1 ]]; then
    [[ "${ZON_AWS_CUTOVER_COORDINATION:-}" == /* ]] || fail "private AWS cutover coordination directory is required"
    python3 "$(skill_release_repo_root "${SCRIPT_DIR}")/scripts/aws-cutover-checkpoint.py" \
      --recovery-set "${RECOVERY_SET_LOCAL}" --key-file "${RECOVERY_KEY_LOCAL}" \
      --journal "${CLEAN_REINSTALL_RECOVERY_METADATA}" --coordination "${ZON_AWS_CUTOVER_COORDINATION}" \
      || fail "private AWS cutover checkpoint is not durably retained off the runner"
  fi
  # No destructive operation can precede the complete preflight loop above.
  clean_reinstall_record resetting || fail "could not journal reset phase"
  for alias in "${remaining[@]:-}"; do
    [[ -n "${alias}" ]] || continue
    node="$(target_node_name_for_alias "${alias}")"
    clean_reinstall_remote "${alias}" "reset-${node}" "$(clean_reinstall_reset_command '')"
  done
  clean_reinstall_record restoring || fail "could not journal restore phase"
  log "verified portable recovery ${set_id} retained at ${RECOVERY_SET_LOCAL}; staging fresh appliance"
}

clean_reinstall_finish() {
  local set_id completion_probe="${RUN_DIR}/logs/clean-reinstall-completion.json"
  set_id="$(clean_reinstall_verify_copy)" || fail "portable recovery copy failed verification"
  probe_target_release_state "${TARGET_BOOTSTRAP_HOST}" "${completion_probe}" "${target_sudo_password}" || fail "cannot verify portable recovery completion"
  python3 -c 'import json,sys; data=json.load(sys.stdin); sys.exit(0 if data.get("bootstrapPhase")=="finalized" and data.get("installedReleaseId")==sys.argv[1] and (data.get("portableRecoveryCompleted") or {}).get("setId")==sys.argv[2] else 1)' "${CANDIDATE_RELEASE_ID}" "${set_id}" < "${completion_probe}" || fail "restored appliance did not confirm the verified portable recovery set"
  clean_reinstall_record completed || fail "could not journal portable recovery completion"
  log "portable recovery finalized; retaining recovery inputs until installed verification passes"
}

clean_reinstall_cleanup() {
  clean_reinstall_paths
  [[ "$(clean_reinstall_phase)" == completed ]] || fail "cannot clean up an incomplete portable recovery"
  # Keep the marker and remote set until the installed checks have passed.
  # A verification failure can then resume the completed cutover without reset.
  local clear_marker='import json,pathlib,sys
p=pathlib.Path(sys.argv[1])
if p.exists():
    if json.loads(p.read_text()).get("runDir") != sys.argv[2]: sys.exit("another clean reinstall is pending")
    p.unlink()'
  clean_reinstall_remote "${TARGET_BOOTSTRAP_HOST}" complete "$(clean_reinstall_sudo "python3 -c $(shell_quote "${clear_marker}") $(shell_quote "${CLEAN_REINSTALL_MARKER}") $(shell_quote "${RUN_DIR}")")"
  local peers=() alias node
  snapshot_newline_list "${TARGET_PEER_SERVER_ALIASES:-}" peers
  for alias in "${peers[@]:-}" "${TARGET_BOOTSTRAP_HOST}"; do
    [[ -n "${alias}" ]] || continue
    node="$(target_node_name_for_alias "${alias}")"
    if ! (clean_reinstall_remote "${alias}" "cleanup-${node}" "$(clean_reinstall_sudo "rm -rf -- $(shell_quote "${RECOVERY_SET_REMOTE}") $(shell_quote "${RECOVERY_KEY_REMOTE}") $(shell_quote "${RECOVERY_RESET_ZONCTL_REMOTE}")")"); then
      log "temporary target recovery copy retained on ${alias}; local verified recovery remains available"
    fi
  done
  log "portable recovery completed; encrypted backup, separate key and signed export retained in ${RUN_DIR}"
}
