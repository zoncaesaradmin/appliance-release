#!/usr/bin/env bash
# run-build-and-publish-on-build-host.sh — Mac/devhost side.
#
# scp build-publish YAML → build host, sync release checkout, inject *this*
# machine's DEV_* / APPLIANCE_BUILD_SUDO_PASSWORD into the remote process, run
# build-and-publish.sh --local. Build host does not need a permanent secrets profile.
set -euo pipefail
set +H

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/common.sh"
source "${SCRIPT_DIR}/sync-release-source.sh"

usage() {
  cat <<'EOF'
usage: run-build-and-publish-on-build-host.sh \
  --build-publish-config PATH \
  (--config PATH | --build-host ALIAS) \
  [options]

From the Mac/devhost: live-repo preflight, scp build-publish YAML, sync remote
appliance-release and the pinned product sources, then SSH-run build-and-publish.sh --local with secrets from
*this* shell (build_flow.mode + online/offline image pull + bundle_store *_env +
sudo). Pack selection comes from build_flow.appliance_packs in the YAML.

Required: ZON_WS, build-publish config path and build_host (via --config or --build-host).
Optional: --run-dir, --remote-run-dir, --remote-config-path, --skip-repo-sync.
For a subsequent install with install.bundle_transport=devhost_scp, the
release driver adds --collect-bundle-export to collect the published export.
EOF
}

BUILD_PUBLISH_CONFIG=""
DEVHOST_CONFIG=""
BUILD_HOST=""
REMOTE_CONFIG_PATH=""
RUN_DIR=""
REMOTE_RUN_DIR=""
SKIP_REPO_SYNC="false"
COLLECT_BUNDLE_EXPORT="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --build-publish-config)
      BUILD_PUBLISH_CONFIG="${2:-}"
      shift 2
      ;;
    --config)
      DEVHOST_CONFIG="${2:-}"
      shift 2
      ;;
    --build-host)
      BUILD_HOST="${2:-}"
      shift 2
      ;;
    --remote-config-path)
      REMOTE_CONFIG_PATH="${2:-}"
      shift 2
      ;;
    --run-dir)
      RUN_DIR="${2:-}"
      shift 2
      ;;
    --remote-run-dir)
      REMOTE_RUN_DIR="${2:-}"
      shift 2
      ;;
    --skip-repo-sync)
      SKIP_REPO_SYNC="true"
      shift
      ;;
    --collect-bundle-export)
      COLLECT_BUNDLE_EXPORT="true"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      fail "unknown argument: $1 (see --help)"
      ;;
  esac
done

[[ -n "${BUILD_PUBLISH_CONFIG}" ]] || fail "requires --build-publish-config PATH"
BUILD_PUBLISH_CONFIG="$(require_config_path "${BUILD_PUBLISH_CONFIG}")"

if [[ -z "${BUILD_HOST}" ]]; then
  [[ -n "${DEVHOST_CONFIG}" ]] || fail "requires --config PATH (devhost) or --build-host ALIAS"
  DEVHOST_CONFIG="$(require_config_path "${DEVHOST_CONFIG}")"
  BUILD_HOST="$(config_get "${DEVHOST_CONFIG}" "build_host.alias")"
fi
[[ -n "${BUILD_HOST}" ]] || fail "build_host.alias is empty"
require_devhost_release_checkout "${SCRIPT_DIR}"
code_repo="$(zon_workspace_repo appliance-code)"
ctl_repo="$(zon_workspace_repo appliance-ctl)"

require_cmd ssh
require_cmd scp
require_cmd python3

if [[ -z "${RUN_DIR}" ]]; then
  prune_appliance_release_run_root "$(default_release_run_root)" "" "fresh build/publish"
  RUN_DIR="$(default_release_run_dir)"
else
  _run_root="$(appliance_release_run_root_from_run_dir "${RUN_DIR}" || true)"
  if [[ -n "${_run_root}" ]]; then
    # Parent may already have created this run dir; drop only older siblings.
    prune_appliance_release_run_root "${_run_root}" "${RUN_DIR}" "fresh build/publish"
  fi
fi
ensure_release_run_dirs "${RUN_DIR}"
# A fresh attempt cannot retain a prior successful build/reuse receipt.
rm -f "${RUN_DIR}/metadata/build-publish.json" "${RUN_DIR}/metadata/stages-build-host.jsonl"

REMOTE_BUILD_ROOT="$(resolve_build_publish_remote_build_root "${BUILD_PUBLISH_CONFIG}")"
REMOTE_REPO_PATH="$(derive_remote_repo_path_from_build_root "${REMOTE_BUILD_ROOT}")"
REMOTE_EXPORT_DIR="$(derive_remote_export_dir_from_build_root "${REMOTE_BUILD_ROOT}")"
REMOTE_REPO_SOURCE="$(config_get_optional "${BUILD_PUBLISH_CONFIG}" "release_workspace.remote_repo_source" || true)"
REMOTE_REPO_REF="$(config_get "${BUILD_PUBLISH_CONFIG}" "release_workspace.remote_repo_ref")"
if [[ -z "${REMOTE_REPO_SOURCE}" ]]; then
  REMOTE_REPO_SOURCE="$(resolve_local_git_origin "$(skill_release_repo_root "${SCRIPT_DIR}")")"
fi
[[ -n "${REMOTE_REPO_SOURCE}" ]] || fail "release_workspace.remote_repo_source is required in build-publish config"
reject_removed_build_publish_packaging_keys "${BUILD_PUBLISH_CONFIG}"

# Platform and UI builds use immutable source pins; the local working trees are not inputs.
readonly ctl_git_ref="main"
log "running local live-build repo preflight against release=${REMOTE_REPO_REF}, appliance-ctl=${ctl_git_ref}"
preflight_live_release_inputs "$(skill_release_repo_root "${SCRIPT_DIR}")" "${REMOTE_REPO_REF}" "${ctl_git_ref}"
release_repo="$(skill_release_repo_root "${SCRIPT_DIR}")"
release_revision="$(git -C "${release_repo}" rev-parse HEAD)"
[[ "${release_revision}" == "$(git -C "${release_repo}" rev-parse --verify --end-of-options "${REMOTE_REPO_REF}^{commit}")" ]] ||
  fail "appliance-release checkout must match the configured local ref ${REMOTE_REPO_REF}"
ctl_revision="$(git -C "${ctl_repo}" rev-parse "refs/heads/${ctl_git_ref}")"
source_pins="$(git -C "${release_repo}" show "${release_revision}:configs/signed-sources.env")"
PLATFORM_GIT_REVISION="$(printf '%s\n' "${source_pins}" | sed -n 's/^PLATFORM_GIT_REVISION=//p')"
UI_GIT_REVISION="$(printf '%s\n' "${source_pins}" | sed -n 's/^UI_GIT_REVISION=//p')"
[[ "${PLATFORM_GIT_REVISION}" =~ ^[0-9a-f]{40}$ && "${UI_GIT_REVISION}" =~ ^[0-9a-f]{40}$ ]] ||
  fail 'signed-sources.env must pin appliance-code and appliance-ui to full Git revisions'
platform_override="$(config_get_optional "${BUILD_PUBLISH_CONFIG}" build_flow.platform_source_dir || true)"
ui_override="$(config_get_optional "${BUILD_PUBLISH_CONFIG}" build_flow.ui_source_dir || true)"
ui_candidate="$(config_get_optional "${BUILD_PUBLISH_CONFIG}" build_flow.ui_candidate_archive || true)"
if [[ -z "${platform_override}" ]]; then
  git -C "${code_repo}" cat-file -e "${PLATFORM_GIT_REVISION}^{commit}" ||
    fail "appliance-code is missing the platform pin ${PLATFORM_GIT_REVISION}"
fi
if [[ -z "${ui_override}${ui_candidate}" ]]; then
  ui_repo="$(zon_workspace_repo appliance-ui)"
  git -C "${ui_repo}" cat-file -e "${UI_GIT_REVISION}^{commit}" ||
    fail "appliance-ui is missing the UI pin ${UI_GIT_REVISION}"
fi

BUILD_ENV_NAMES=()
while IFS= read -r _env_name; do
  [[ -n "${_env_name}" ]] || continue
  BUILD_ENV_NAMES+=("${_env_name}")
done < <(collect_build_publish_env_names "${BUILD_PUBLISH_CONFIG}")
if [[ ${#BUILD_ENV_NAMES[@]} -eq 0 ]]; then
  fail "build-publish config did not name any *_env keys to forward from the devhost"
fi
for _env_name in "${BUILD_ENV_NAMES[@]}"; do
  [[ -n "${!_env_name:-}" ]] || fail "missing required devhost environment variable ${_env_name}; export it before starting the release flow"
done
log "forwarding env from devhost: ${BUILD_ENV_NAMES[*]}"
REMOTE_ENV_EXPORTS="$(render_export_assignments_from_current_env "${BUILD_ENV_NAMES[@]}")"

mirror_locked_zonapps_for_offline_build "${BUILD_PUBLISH_CONFIG}" "${release_repo}" "${release_revision}" \
  "${RUN_DIR}/metadata/locked-zonapps.json"

transfer_log="${RUN_DIR}/logs/build-host-config-transfer.log"
repo_sync_log="${RUN_DIR}/logs/release-repo-sync.log"
worker_log="${RUN_DIR}/logs/build-and-publish-remote.log"

remote_run_root="${REMOTE_BUILD_ROOT}/.run/appliance-release"
if [[ -n "${REMOTE_RUN_DIR}" ]]; then
  _remote_from_override="$(appliance_release_run_root_from_run_dir "${REMOTE_RUN_DIR}" || true)"
  if [[ -n "${_remote_from_override}" ]]; then
    remote_run_root="${_remote_from_override}"
  fi
else
  REMOTE_RUN_DIR="${remote_run_root}/worker"
fi
log "pruning remote release run artifacts on ${BUILD_HOST}:${remote_run_root}"
ssh -q -T "${BUILD_HOST}" "rm -rf $(shell_quote "${remote_run_root}")"

if [[ -z "${REMOTE_CONFIG_PATH}" ]]; then
  REMOTE_CONFIG_PATH="${REMOTE_BUILD_ROOT}/.config/build-publish.yaml"
fi

storage_log="${RUN_DIR}/logs/build-host-storage.log"
remote_storage_cmd="set -- $(shell_quote "${REMOTE_CONFIG_PATH}") $(shell_quote "${REMOTE_REPO_PATH}") $(shell_quote "${remote_run_root}")"
remote_storage_cmd+=$'\n'
remote_storage_cmd+="$(cat <<'EOF'
set -euo pipefail
for destination; do
  existing="${destination}"
  while [[ ! -e "${existing}" ]]; do
    existing="$(dirname -- "${existing}")"
  done
  free="$(df -k --output=avail,iavail -- "${existing}" | tail -n 1)"
  read -r blocks inodes <<<"${free}"
  if [[ "${blocks}" == 0 || "${inodes}" == 0 ]]; then
    printf 'Build-host filesystem for %s is full (%s KiB available, %s free inodes). Free space before retrying.\n' \
      "${destination}" "${blocks}" "${inodes}" >&2
    df -h -- "${existing}" >&2
    exit 1
  fi
done
EOF
)"
if ! run_ssh_logged "${BUILD_HOST}" "${storage_log}" "${remote_storage_cmd}"; then
  fail "build-host storage check failed on ${BUILD_HOST}; see ${storage_log}"
fi

log "build-host=${BUILD_HOST}"
log "local build-publish-config=${BUILD_PUBLISH_CONFIG}"
log "remote build-publish-config=${REMOTE_CONFIG_PATH}"
log "remote appliance-release=${REMOTE_REPO_PATH} (ref ${REMOTE_REPO_REF})"
log "devhost run-dir=${RUN_DIR}"

log "creating remote config directory"
ssh -q -T "${BUILD_HOST}" "mkdir -p $(shell_quote "$(dirname "${REMOTE_CONFIG_PATH}")")"

log "copying build-publish config to ${BUILD_HOST}:${REMOTE_CONFIG_PATH}"
scp -q "${BUILD_PUBLISH_CONFIG}" "${BUILD_HOST}:${REMOTE_CONFIG_PATH}"
{
  echo "copied ${BUILD_PUBLISH_CONFIG} → ${BUILD_HOST}:${REMOTE_CONFIG_PATH}"
  date -u +"%Y-%m-%dT%H:%M:%SZ"
} | tee "${transfer_log}" >/dev/null

if ! bool_true "${SKIP_REPO_SYNC}"; then
  log "synchronizing appliance-release on ${BUILD_HOST}"
  if ! sync_release_source "${BUILD_HOST}" "${release_repo}" "${release_revision}" "${REMOTE_REPO_PATH}" >"${repo_sync_log}" 2>&1; then
    fail "failed to sync appliance-release on ${BUILD_HOST}; see ${repo_sync_log}"
  fi
else
  log "skipping release repo sync (--skip-repo-sync)"
fi

{
  if [[ -z "${platform_override}" ]]; then
    sync_release_source "${BUILD_HOST}" "${code_repo}" "${PLATFORM_GIT_REVISION}" "${REMOTE_BUILD_ROOT}/sources/appliance-code" || exit 1
  fi
  if [[ -z "${ui_override}${ui_candidate}" ]]; then
    sync_release_source "${BUILD_HOST}" "${ui_repo}" "${UI_GIT_REVISION}" "${REMOTE_BUILD_ROOT}/sources/appliance-ui" || exit 1
  fi
  sync_release_source "${BUILD_HOST}" "${ctl_repo}" "${ctl_revision}" "${REMOTE_BUILD_ROOT}/sources/appliance-ctl"
} 2>&1 | tee "${RUN_DIR}/logs/product-source-sync.log"

remote_worker="${REMOTE_REPO_PATH}/.agents/skills/release/scripts/build-and-publish.sh"
remote_cmd="set -euo pipefail
${REMOTE_ENV_EXPORTS}
expected_release=$(shell_quote "${release_revision}")
actual_release=\$(git -C $(shell_quote "${REMOTE_REPO_PATH}") rev-parse HEAD)
if [[ \$actual_release != \$expected_release ]]; then
  echo \"Build-host appliance-release is \$actual_release, expected \$expected_release\" >&2
  exit 1
fi
export CTL_REPO_SOURCE=$(shell_quote "${REMOTE_BUILD_ROOT}/sources/appliance-ctl")
export USE_LOCAL_CHECKOUTS=1
export ZON_RELEASE_REPO_SOURCE=$(shell_quote "${REMOTE_REPO_SOURCE}")
export PRODUCT_VERSION=$(shell_quote "${PRODUCT_VERSION:-}")
export K3S_VERSION_OVERRIDE=$(shell_quote "${K3S_VERSION_OVERRIDE:-}")
export DEV_REGISTRY_AUTH_FILE=$(shell_quote "${REMOTE_BUILD_ROOT}/.config/registry-auth.json")
if [[ ! -f $(shell_quote "${remote_worker}") ]]; then
  echo \"build-and-publish.sh not found at ${remote_worker}; pull remote_repo_ref on the build host\" >&2
  exit 1
fi
args=(--local --build-publish-config $(shell_quote "${REMOTE_CONFIG_PATH}"))
"
if [[ -n "${REMOTE_RUN_DIR}" ]]; then
  remote_cmd+="args+=(--run-dir $(shell_quote "${REMOTE_RUN_DIR}"))
"
fi
remote_cmd+="bash $(shell_quote "${remote_worker}") \"\${args[@]}\""

log "running build-and-publish.sh --local on ${BUILD_HOST} (env from devhost)"
if ! run_ssh_logged "${BUILD_HOST}" "${worker_log}" "${remote_cmd}"; then
  if ! python3 "${SCRIPT_DIR}/release_stage.py" \
      "${RUN_DIR}/metadata/stages-build-host.jsonl" capture "${worker_log}" - \
      2>"${RUN_DIR}/logs/build-host-stage-evidence.log"; then
    log "build-host stage evidence unavailable; preserving original worker failure"
  fi
  fail "build/publish on ${BUILD_HOST} failed; see ${worker_log}"
fi

# The worker writes authoritative bundle metadata on the build host. Bring
# that small receipt back so install can distinguish a same-version rebuild
# from an idempotent stage retry.
remote_build_metadata="$(ssh -q -T "${BUILD_HOST}" "find $(shell_quote "${remote_run_root}") -maxdepth 3 -type f -path '*/metadata/build-publish.json' -printf '%T@ %p\\n' | sort -n | tail -1 | cut -d' ' -f2-" || true)"
if [[ -z "${remote_build_metadata}" ]]; then
  fail "build/publish metadata was not produced under ${remote_run_root}"
fi
mkdir -p "${RUN_DIR}/metadata"
if ! scp -q "${BUILD_HOST}:${remote_build_metadata}" "${RUN_DIR}/metadata/build-publish.json"; then
  fail "could not collect build/publish metadata from ${BUILD_HOST}:${remote_build_metadata}"
fi
log "build/publish metadata collected to ${RUN_DIR}/metadata/build-publish.json"

if bool_true "${COLLECT_BUNDLE_EXPORT}"; then
  # The worker publishes from this exact signed export on the build host. Keep
  # a devhost copy for install.bundle_transport=devhost_scp so the target need
  # not reach the LAN Artifact Server. This is a read-only collection from the
  # published location; install-release.sh still verifies the signed index and
  # every artifact checksum on the target.
  local_export_dir="${RUN_DIR}/artifacts/export"
  mkdir -p "${local_export_dir}"
  if ! ssh -q -T "${BUILD_HOST}" "test -f $(shell_quote "${REMOTE_EXPORT_DIR}/release-index.yaml") && test -f $(shell_quote "${REMOTE_EXPORT_DIR}/release-signing.pub") && test -f $(shell_quote "${REMOTE_EXPORT_DIR}/sha256sum.txt")"; then
    fail "published bundle export is missing on ${BUILD_HOST}: ${REMOTE_EXPORT_DIR}"
  fi
  log "collecting published bundle export from ${BUILD_HOST}:${REMOTE_EXPORT_DIR}"
  if ! scp -q -r "${BUILD_HOST}:${REMOTE_EXPORT_DIR}/." "${local_export_dir}/"; then
    fail "could not collect published bundle export from ${BUILD_HOST}:${REMOTE_EXPORT_DIR}"
  fi
  python3 - "${RUN_DIR}/metadata/build-publish.json" "${local_export_dir}/build-publish.json" <<'PY'
import json
from pathlib import Path
import sys

receipt = json.loads(Path(sys.argv[1]).read_text())
keys = ("releaseVersion", "releaseId", "platformRevision", "uiRevision")
Path(sys.argv[2]).write_text(json.dumps({key: receipt[key] for key in keys}) + "\n")
PY
  log "bundle export collected to ${local_export_dir}"
fi

log "build/publish on ${BUILD_HOST} finished"
log "worker log on devhost: ${worker_log}"
log "config transfer log: ${transfer_log}"
