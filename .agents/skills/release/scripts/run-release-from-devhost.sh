#!/usr/bin/env bash
# run-release-from-devhost.sh — minimal Mac/devhost driver.
#
# CLI path presence decides work (no skip flags):
#   --build-publish-config  → build/publish on build host (env from this shell)
#   --install-config        → public helper install, optional bootstrap, then
#                             target (+ client) verification; "OK run" only after
#                             those succeed when report.final_ok is true
#
# Every stage receives only the role config files it needs — no merge step.
set -euo pipefail
set +H

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/release-reporting.sh"

usage() {
  cat <<'EOF'
usage: run-release-from-devhost.sh \
  --config PATH \
  [--build-publish-config PATH] \
  [--install-config PATH] \
  [--verify-local] \
  [--force-application-refresh] \
  [--clean-reinstall-preserve-data | --clean-reinstall-discard-data]

Export ZON_WS as the absolute directory containing the workstation checkouts.
Export on this Mac as needed:
  DEV_*                          build/publish + bundle download URLs
  DOCKERHUB_USER/TOKEN           online Docker Hub base-image pulls
  APPLIANCE_BUILD_SUDO_PASSWORD  build host
  APPLIANCE_TARGET_SUDO_PASSWORD install + bootstrap + target verify
  APPLIANCE_FIRST_ADMIN_PASSWORD optional installed administrator checks; required for admin bootstrap
  APPLIANCE_FIRST_OPERATOR_PASSWORD optional operator checks; required for operator bootstrap

  --build-publish-config  → prepare platform/UI source pins, commit/push, then build/publish
  --install-config        → public install, optional bootstrap, then
                            targetVerify, clientVerify, report, then clean
                            build-host .run / workspace intermediates.
                            Prints OK run when report.final_ok is true.
                            Requires --build-publish-config.
  --force-application-refresh
                          → force an installed embedded-etcd target through
                            the signed zonctl upgrade path, even when the
                            bundle version and release ID match. With no
                            explicit release version, reuse the installed
                            version; an explicit mismatch fails before build. All
                            application-owned Deployments are restarted;
                            K3s, infrastructure, and persistent data are
                            preserved.
  --verify-local          → opt in to the full local tests/coverage suite before
                            deployment. Off by default; standalone: make verify-api.
  --clean-reinstall-preserve-data
                          → align the signed release, capture a fenced encrypted
                            portable recovery set and verify the restore inputs,
                            reset the enrolled hosts, and restore the complete
                            declared appliance data through signed finalization.
                            Recovery inputs are created internally; retries use
                            the same checkpoint and signed export.
  --clean-reinstall-discard-data
                          → explicitly discard appliance data, reset the
                            existing embedded-etcd hosts, and reinstall the
                            complete signed bundle. The runner supplies the
                            required factory-reset confirmations internally.

Examples:
  full e2e:   … --config … --build-publish-config … --install-config …
  build only: … --config … --build-publish-config …
EOF
}

# Bash re-reads this file after each top-level command. A long build plus an
# in-place edit of this script can then parse from a stale offset and fail
# with "syntax error near unexpected token `('". Keep the flow in one
# function so it is parsed once before any remote work.
run_release_from_devhost() {
local original_args=("$@")
DEVHOST_CONFIG=""
BUILD_PUBLISH_CONFIG=""
INSTALL_CONFIG=""
# Internal orchestration override. The release loop keeps its run artifacts
# outside the repositories for retry and build reuse.
RELEASE_RUN_DIR="${RELEASE_RUN_DIR:-}"
REUSE_BUILD_RUN_DIR="${RELEASE_REUSE_BUILD_RUN_DIR:-}"
FORCE_APPLICATION_REFRESH="false"
CLEAN_REINSTALL_PRESERVE_DATA="false"
CLEAN_REINSTALL_DISCARD_DATA="false"
VERIFY_LOCAL="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)
      DEVHOST_CONFIG="${2:-}"
      shift 2
      ;;
    --build-publish-config)
      BUILD_PUBLISH_CONFIG="${2:-}"
      shift 2
      ;;
    --install-config)
      INSTALL_CONFIG="${2:-}"
      shift 2
      ;;
    --force-application-refresh)
      FORCE_APPLICATION_REFRESH="true"
      shift 1
      ;;
    --verify-local)
      VERIFY_LOCAL="true"
      shift
      ;;
    --clean-reinstall-preserve-data)
      CLEAN_REINSTALL_PRESERVE_DATA="true"
      shift 1
      ;;
    --clean-reinstall-discard-data)
      CLEAN_REINSTALL_DISCARD_DATA="true"
      shift 1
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

[[ -n "${DEVHOST_CONFIG}" ]] || fail "requires --config PATH"
if [[ -z "${BUILD_PUBLISH_CONFIG}" && -z "${INSTALL_CONFIG}" ]]; then
  fail "pass at least one of --build-publish-config or --install-config"
fi
if [[ -n "${INSTALL_CONFIG}" && -z "${BUILD_PUBLISH_CONFIG}" ]]; then
  fail "install requires --build-publish-config (product version + bundle_store URL)"
fi
if bool_true "${FORCE_APPLICATION_REFRESH}" && [[ -z "${INSTALL_CONFIG}" ]]; then
  fail "--force-application-refresh requires --install-config"
fi
if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" && [[ -z "${INSTALL_CONFIG}" ]]; then
  fail "--clean-reinstall-preserve-data requires --install-config"
fi
if bool_true "${CLEAN_REINSTALL_DISCARD_DATA}" && [[ -z "${INSTALL_CONFIG}" ]]; then
  fail "--clean-reinstall-discard-data requires --install-config"
fi
if bool_true "${FORCE_APPLICATION_REFRESH}" && (bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" || bool_true "${CLEAN_REINSTALL_DISCARD_DATA}"); then
  fail "--force-application-refresh cannot be combined with a clean-reinstall flag"
fi
if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" && bool_true "${CLEAN_REINSTALL_DISCARD_DATA}"; then
  fail "--clean-reinstall-preserve-data and --clean-reinstall-discard-data are mutually exclusive"
fi

DEVHOST_CONFIG="$(require_config_path "${DEVHOST_CONFIG}")"
if [[ -n "${BUILD_PUBLISH_CONFIG}" ]]; then
  BUILD_PUBLISH_CONFIG="$(require_config_path "${BUILD_PUBLISH_CONFIG}")"
fi
target_mode="$(config_get_optional "${DEVHOST_CONFIG}" target_host.mode || true)"
case "${target_mode}" in ""|ssh|aws_private|aws_worker) ;; *) fail "unknown target_host.mode: ${target_mode}" ;; esac
if [[ "${target_mode}" == aws_private && -n "${INSTALL_CONFIG}" ]]; then
  exec python3 "$(skill_release_repo_root "${SCRIPT_DIR}")/scripts/aws-private-release.py" deploy "${original_args[@]}"
fi
AWS_PRIVATE_WORKER=false
if [[ "${target_mode}" == aws_worker ]]; then
  [[ "${ZON_AWS_PRIVATE_WORKER:-}" == 1 && -n "${REUSE_BUILD_RUN_DIR}" && -n "${INSTALL_CONFIG}" ]] || fail "aws_worker is reserved for the private deployment coordinator with a staged signed export"
  ! bool_true "${VERIFY_LOCAL}" && ! bool_true "${CLEAN_REINSTALL_DISCARD_DATA}" || fail "aws_worker requires a fresh install, coordinated upgrade, application refresh or recovery-backed reinstall"
  if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}"; then
    [[ "${ZON_AWS_CUTOVER_COORDINATION:-}" == /* ]] || fail "private AWS clean reinstall requires external cutover checkpoint coordination"
  fi
  AWS_PRIVATE_WORKER=true
fi
if [[ -n "${INSTALL_CONFIG}" ]]; then
  INSTALL_CONFIG="$(require_config_path "${INSTALL_CONFIG}")"
  # Fail closed before install if operator still supplies product-fixed keys.
  reject_removed_install_control_plane_identity_keys "${INSTALL_CONFIG}"
  reject_removed_install_image_pull_literal_registry "${INSTALL_CONFIG}"
  read_install_origins "${INSTALL_CONFIG}"
  deployment_config_json "${INSTALL_CONFIG}" >/dev/null || fail "invalid install.deployment config"

  # An install request is always the signed embedded-etcd product. Do this
  # before a potentially expensive build/publish so an invalid target
  # layout cannot create a release export that it is not allowed to install.
  parse_target_host_cluster "${DEVHOST_CONFIG}"
  require_embedded_etcd_product_targets
fi

PORTABLE_RECOVERY_INSTALL=false
if [[ -n "${INSTALL_CONFIG}" ]]; then
  recovery_path="$(config_get_optional "${INSTALL_CONFIG}" "install.recovery_set_path" || true)"
  recovery_key="$(config_get_optional "${INSTALL_CONFIG}" "install.recovery_key_file" || true)"
  if [[ -n "${recovery_path}" || -n "${recovery_key}" ]]; then
    [[ "${recovery_path}" == /* && "${recovery_key}" == /* ]] || fail "portable recovery requires absolute bootstrap recovery set and key paths"
    ! bool_true "${FORCE_APPLICATION_REFRESH}" && ! bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" && ! bool_true "${CLEAN_REINSTALL_DISCARD_DATA}" || fail "portable recovery requires a fresh target"
    [[ -n "${PRODUCT_VERSION:-$(config_get_optional "${BUILD_PUBLISH_CONFIG}" "release.version" || true)}" ]] || fail "portable recovery requires release.version for the original signed release"
    PORTABLE_RECOVERY_INSTALL=true
    if [[ "$(resolve_install_bundle_transport "${INSTALL_CONFIG}")" == "devhost_scp" ]]; then
      archived_export="$(config_get_optional "${INSTALL_CONFIG}" "install.recovery_bundle_export_dir" || true)"
      [[ "${archived_export}" == /* ]] || fail "portable recovery with devhost_scp requires install.recovery_bundle_export_dir on the devhost"
      resolve_target_bundle_export_dir "" "${archived_export}" >/dev/null
    fi
  fi
fi

require_devhost_release_checkout "${SCRIPT_DIR}"
code_repo_dir=""
if ! bool_true "${AWS_PRIVATE_WORKER}"; then
  code_repo_dir="$(zon_workspace_repo appliance-code)"
  zon_workspace_repo appliance-ctl >/dev/null
fi

# A portable cutover is bound to the selected signed release and devhost copy.
# Discover an interrupted cutover before pruning or building another release.
if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}"; then
  source "${SCRIPT_DIR}/clean-reinstall.sh"
  # Serialize clean reinstalls for this target on the devhost. An inherited
  # advisory lock is automatically released on exit, including interrupted runs.
  if [[ "${ZON_CUTOVER_LOCK_HELD:-}" != "${TARGET_BOOTSTRAP_HOST}" ]]; then
    exec python3 -c 'import fcntl, hashlib, os, sys
from pathlib import Path
host, script, *args = sys.argv[1:]
root = Path.home() / ".run/appliance-clean-reinstall-locks"
root.mkdir(mode=0o700, parents=True, exist_ok=True)
fd = os.open(root / hashlib.sha256(host.encode()).hexdigest(), os.O_CREAT | os.O_RDWR, 0o600)
try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError: sys.exit("a clean reinstall is already running for this target")
os.set_inheritable(fd, True)
os.environ["ZON_CUTOVER_LOCK_HELD"] = host
os.execvp("bash", ["bash", script, *args])' "${TARGET_BOOTSTRAP_HOST}" "${SCRIPT_DIR}/run-release-from-devhost.sh" "${original_args[@]}"
  fi
  if bool_true "${VERIFY_LOCAL}" && [[ -z "${RELEASE_VERIFIED_LOCAL_RUN_DIR:-}" ]]; then
    clean_local_verification="$(mktemp -d)"
    verify_local_if_requested true "${code_repo_dir}" "${clean_local_verification}"
    export RELEASE_VERIFIED_LOCAL_RUN_DIR="${clean_local_verification}"
  fi
  clean_probe="$(mktemp)"
  clean_password="$(resolve_secret APPLIANCE_TARGET_SUDO_PASSWORD "Target host sudo password")"
  probe_target_release_state "${TARGET_BOOTSTRAP_HOST}" "${clean_probe}" "${clean_password}" || fail "cannot inspect clean reinstall source; ${clean_probe}"
  pending_run="$(python3 -c 'import json,sys; print((json.load(sys.stdin).get("cleanReinstallPending") or {}).get("runDir", ""))' < "${clean_probe}")"
  if [[ -n "${pending_run}" ]]; then
    [[ -z "${REUSE_BUILD_RUN_DIR}" || "${REUSE_BUILD_RUN_DIR}" == "${pending_run}" ]] || fail "clean reinstall must resume its original run ${pending_run}"
    REUSE_BUILD_RUN_DIR="${pending_run}"
  fi
  requested_version="${PRODUCT_VERSION:-$(config_get_optional "${BUILD_PUBLISH_CONFIG}" release.version || true)}"
  if [[ -n "${REUSE_BUILD_RUN_DIR}" ]]; then
    recovery_version="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["releaseVersion"])' "${REUSE_BUILD_RUN_DIR}/metadata/build-publish.json")" || fail "original build metadata is required to resume clean reinstall"
    [[ -z "${requested_version}" || "${requested_version}" == "${recovery_version}" ]] || fail "clean reinstall must resume version ${recovery_version}"
    export PRODUCT_VERSION="${recovery_version}"
    if [[ -n "${pending_run}" ]]; then
      python3 - "${clean_probe}" "${REUSE_BUILD_RUN_DIR}/metadata/build-publish.json" <<'PYREUSE'
import json, sys
pending = json.load(open(sys.argv[1]))['cleanReinstallPending']
build = json.load(open(sys.argv[2]))
if any(pending[k] != build[k] for k in ('releaseId', 'releaseVersion')):
    sys.exit('original signed release metadata does not match the pending cutover')
PYREUSE
    fi
  else
    installed_version="$(python3 -c 'import json,sys; d=json.load(sys.stdin); assert d.get("installedReleaseId") and d.get("zonctlPresent") and d.get("bootstrapPhase") == "finalized" and not d.get("recoveryPending") and not d.get("haMigrationPending"), "clean reinstall requires a finalized source without pending recovery"; print(d["installedVersion"])' < "${clean_probe}")" || fail "clean reinstall requires a finalized installed appliance"
    export PRODUCT_VERSION="${requested_version:-${installed_version}}"
  fi
  rm -f "${clean_probe}"
  log "portable clean reinstall selected release ${PRODUCT_VERSION}"
fi

if [[ -n "${REUSE_BUILD_RUN_DIR}" ]]; then
  [[ "${REUSE_BUILD_RUN_DIR}" == /* ]] || fail "RELEASE_REUSE_BUILD_RUN_DIR must be an absolute path"
  [[ -d "${REUSE_BUILD_RUN_DIR}" ]] || fail "reusable build run directory not found: ${REUSE_BUILD_RUN_DIR}"
  [[ -f "${REUSE_BUILD_RUN_DIR}/metadata/build-publish.json" ]] || fail "reusable build run is missing build metadata: ${REUSE_BUILD_RUN_DIR}"
  if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" || [[ "$(resolve_install_bundle_transport "${INSTALL_CONFIG}")" == "devhost_scp" ]]; then
    [[ -d "${REUSE_BUILD_RUN_DIR}/artifacts/export" ]] || fail "reusable build run is missing collected bundle export: ${REUSE_BUILD_RUN_DIR}/artifacts/export"
  fi
  RUN_DIR="${REUSE_BUILD_RUN_DIR}"
elif [[ -n "${RELEASE_RUN_DIR}" ]]; then
  [[ "${RELEASE_RUN_DIR}" == /* ]] || fail "RELEASE_RUN_DIR must be an absolute path"
  RUN_DIR="${RELEASE_RUN_DIR}"
else
  RUN_DIR="$(config_get_optional "${DEVHOST_CONFIG}" "report.run_dir" || true)"
fi

# Recovery artifacts must outlive make clean, source preparation, and future
# releases. The direct entrypoint uses an independent directory just like the loop.
if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" && [[ -z "${REUSE_BUILD_RUN_DIR}" ]]; then
  cutover_workspace="$(zon_workspace_root)"
  if [[ -z "${RUN_DIR}" || -f "${RUN_DIR}/metadata/clean-reinstall-recovery.json" ]] || python3 - "${RUN_DIR}" "${cutover_workspace}" <<'PYPATH'
from pathlib import Path
import sys
run, workspace = map(lambda p: Path(p).resolve(), sys.argv[1:])
sys.exit(0 if any(run == workspace / name or workspace / name in run.parents for name in ('appliance-release', 'appliance-ctl', 'appliance-code', 'appliance-ui')) else 1)
PYPATH
  then
    RUN_DIR="${HOME}/.run/appliance-clean-reinstall/$(date -u +%Y%m%dT%H%M%SZ)-$$-${RANDOM}"
  fi
fi

COLLECT_BUNDLE_EXPORT="false"
if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" || [[ -n "${INSTALL_CONFIG}" && "$(resolve_install_bundle_transport "${INSTALL_CONFIG}")" == "devhost_scp" ]]; then
  COLLECT_BUNDLE_EXPORT="true"
fi
if [[ "${target_mode}" == aws_private ]]; then
  # The operator can build/publish an immutable candidate before reviewing
  # its identity and approving the separate private target deployment.
  COLLECT_BUNDLE_EXPORT="true"
fi

# Full build/publish leaves multi-GB OCI copies under .run/appliance-release.
# Wipe prior runs before creating this run's directory so disk does not grow
# across retries (build host HOME/.run is cleaned separately over SSH).
if [[ -n "${BUILD_PUBLISH_CONFIG}" && -z "${REUSE_BUILD_RUN_DIR}" ]] && ! bool_true "${PORTABLE_RECOVERY_INSTALL}"; then
  if [[ -n "${RUN_DIR}" ]]; then
    _run_root="$(appliance_release_run_root_from_run_dir "${RUN_DIR}" || true)"
    if [[ -n "${_run_root}" ]]; then
      prune_appliance_release_run_root "${_run_root}" "" "fresh build/publish"
    fi
  else
    prune_appliance_release_run_root "$(default_release_run_root)" "" "fresh build/publish"
  fi
fi
if [[ -z "${RUN_DIR}" ]]; then
  RUN_DIR="$(default_release_run_dir)"
fi
ensure_release_run_dirs "${RUN_DIR}"
RELEASE_REPORT_ON_EXIT=true
release_reporting_init devhost
log "run-dir=${RUN_DIR}"
if [[ -n "${REUSE_BUILD_RUN_DIR}" ]]; then
  log "reusing previously verified build/publish artifacts from ${RUN_DIR}"
fi

FINAL_OK="false"
if [[ -n "$(config_get_optional "${DEVHOST_CONFIG}" "report.final_ok" || true)" ]]; then
  FINAL_OK="$(config_require_bool "${DEVHOST_CONFIG}" "report.final_ok")"
fi

if bool_true "${VERIFY_LOCAL}"; then
  release_stage_begin localVerification 'explicit --verify-local; existing make verify-api'
else
  release_stage_skip localVerification 'not requested; --verify-local is optional'
fi
verify_local_if_requested "${VERIFY_LOCAL}" "${code_repo_dir}" "${RUN_DIR}"
if [[ -n "${clean_local_verification:-}" ]]; then rm -rf -- "${clean_local_verification}"; fi

if bool_true "${FORCE_APPLICATION_REFRESH}"; then
  release_stage_begin applicationRefreshPreflight 'read installed receipt and select same-version signed build'
  refresh_probe="${RUN_DIR}/logs/application-refresh-preflight.json"
  target_sudo_password="$(resolve_secret APPLIANCE_TARGET_SUDO_PASSWORD "Target host sudo password")"
  probe_target_release_state "${TARGET_BOOTSTRAP_HOST}" "${refresh_probe}" "${target_sudo_password}" ||
    fail "cannot read installed release version; inspect ${refresh_probe}"
  reuse_metadata=""
  if [[ -n "${REUSE_BUILD_RUN_DIR}" ]]; then
    reuse_metadata="${RUN_DIR}/metadata/build-publish.json"
  fi
  select_application_refresh_version "${BUILD_PUBLISH_CONFIG}" "${refresh_probe}" "${reuse_metadata}"
  release_stage_finish 0
fi

if [[ -n "${BUILD_PUBLISH_CONFIG}" && -z "${REUSE_BUILD_RUN_DIR}" ]] && ! bool_true "${PORTABLE_RECOVERY_INSTALL}"; then
  release_branch="$(config_get_optional "${BUILD_PUBLISH_CONFIG}" release_workspace.remote_repo_ref || true)"
  release_branch="${release_branch:-main}"
  update_source_pins=true
  if [[ -n "$(config_get_optional "${BUILD_PUBLISH_CONFIG}" release.update_source_pins || true)" ]]; then
    update_source_pins="$(config_require_bool "${BUILD_PUBLISH_CONFIG}" release.update_source_pins)"
  elif [[ -n "$(config_get_optional "${BUILD_PUBLISH_CONFIG}" release.update_ui_pin || true)" ]]; then
    update_source_pins="$(config_require_bool "${BUILD_PUBLISH_CONFIG}" release.update_ui_pin)"
  fi
  if bool_true "${update_source_pins}"; then
    release_stage_begin prepareSources 'commit reviewed source changes and synchronize platform/UI pins'
    log "── prepareSources"
    RELEASE_SOURCE_RUN_DIR="${RUN_DIR}" TARGET_ARCH="$(resolve_target_arch_from_config "${BUILD_PUBLISH_CONFIG}")" \
      bash "${SCRIPT_DIR}/commit-release-repositories.sh" "$(zon_workspace_root)" \
        "${release_branch}" "chore: automated appliance release" true \
        2>&1 | tee "${RUN_DIR}/logs/prepare-sources.log"
    release_stage_finish 0
  else
    release_stage_skip prepareSources 'explicit pinned release replay; existing committed source pins'
  fi
  release_stage_begin buildPublish 'fresh build/publish; existing source policy and caches unchanged'
  log "── buildPublish"
  build_publish_args=( \
    --config "${DEVHOST_CONFIG}" \
    --build-publish-config "${BUILD_PUBLISH_CONFIG}" \
    --run-dir "${RUN_DIR}" \
  )
  if bool_true "${COLLECT_BUNDLE_EXPORT}"; then
    build_publish_args+=(--collect-bundle-export)
  fi
  bash "${SCRIPT_DIR}/run-build-and-publish-on-build-host.sh" "${build_publish_args[@]}"
elif bool_true "${PORTABLE_RECOVERY_INSTALL}"; then
  release_stage_skip prepareSources 'portable recovery uses the original signed release'
  release_stage_skip buildPublish 'portable recovery uses the archived or previously published signed export'
  log "── buildPublish: skipped (portable recovery)"
elif [[ -n "${REUSE_BUILD_RUN_DIR}" ]]; then
  release_stage_skip prepareSources 'install retry reuses previously verified signed bundle and source pins'
  release_stage_skip buildPublish 'install retry reuses previously verified signed bundle; no rebuild'
  log "── buildPublish: skipped (reusing existing build/publish artifacts)"
fi

if [[ -n "${INSTALL_CONFIG}" ]]; then
  release_stage_begin install 'signed bundle; existing receipt selects fresh, resume or coordinated upgrade'
  log "── install (public helper on target)"
  install_args=(
    --config "${DEVHOST_CONFIG}"
    --build-publish-config "${BUILD_PUBLISH_CONFIG}"
    --install-config "${INSTALL_CONFIG}"
    --run-dir "${RUN_DIR}"
  )
  if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}"; then
    verify_clean_reinstall_export || fail "cannot safely reinstall without a verified signed export"
  fi
  if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" && [[ ! -f "${RUN_DIR}/metadata/clean-reinstall-recovery.json" ]]; then
    # The portable format restores an exact signed release. Bring the source
    # onto that release using the existing retained-data upgrade before taking
    # the final fenced checkpoint. If the upgrade fails, no reset is attempted.
    source_probe="${RUN_DIR}/logs/clean-reinstall-source.json"
    probe_target_release_state "${TARGET_BOOTSTRAP_HOST}" "${source_probe}" "${clean_password}" || fail "cannot inspect clean reinstall source"
    python3 - "${source_probe}" "$(config_get "${INSTALL_CONFIG}" install.appliance_name)" "$(config_get_optional "${INSTALL_CONFIG}" install.appliance_profile || printf core)" "$(config_get "${INSTALL_CONFIG}" install.dns_zone)" <<'PYIDENTITY'
import json,sys
source=json.load(open(sys.argv[1]))
if source.get('cleanReinstallPending') or not source.get('installedVersion') or any(source.get(k)!=v for k,v in zip(('installedApplianceName','installedApplianceProfile','installedDNSZone'),sys.argv[2:])):
    sys.exit('clean reinstall requires the installed appliance identity and no other pending cutover')
PYIDENTITY
    if ! python3 - "${source_probe}" "${RUN_DIR}/metadata/build-publish.json" "$(deployment_config_json "${INSTALL_CONFIG}")" <<'PYMATCH'
import json,sys
source,build=map(lambda p: json.load(open(p)),sys.argv[1:3])
requested=json.loads(sys.argv[3]) if sys.argv[3] else None
sys.exit(0 if source['installedReleaseId']==build['releaseId'] and source['installedVersion']==build['releaseVersion'] and (requested is None or requested==source['installedDeployment']) else 1)
PYMATCH
    then
      log "aligning the source with the selected signed release before portable backup"
      RELEASE_CLEAN_REINSTALL_RELAY=true bash "${SCRIPT_DIR}/run-install-via-public-helper-on-target.sh" "${install_args[@]}"
    fi
  fi
  if bool_true "${FORCE_APPLICATION_REFRESH}"; then
    install_args+=(--force-application-refresh)
  fi
  if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}"; then
    install_args+=(--clean-reinstall-preserve-data)
  fi
  if bool_true "${CLEAN_REINSTALL_DISCARD_DATA}"; then
    install_args+=(--clean-reinstall-discard-data)
  fi
  bash "${SCRIPT_DIR}/run-install-via-public-helper-on-target.sh" "${install_args[@]}"

  INSTALL_OPERATION="stage"
  if [[ -f "${RUN_DIR}/metadata/install.json" ]]; then
    INSTALL_OPERATION="$(python3 - "${RUN_DIR}/metadata/install.json" <<'PY'
import json
import sys
from pathlib import Path
data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
print(str(data.get("operation") or "stage"))
PY
)"
  fi

  BOOTSTRAP_ADMIN="false"
  BOOTSTRAP_OPERATOR="false"
  ENABLE_DEFAULT_LICENSE="false"
  APPLIANCE_PROFILE="$(config_get_optional "${INSTALL_CONFIG}" "install.appliance_profile" || true)"
  if [[ -z "${APPLIANCE_PROFILE}" ]]; then
    APPLIANCE_PROFILE="core"
  fi

  if [[ "${INSTALL_OPERATION}" == "upgrade" ]]; then
    log "── clusterStageFinalize: skipped (coordinated upgrade already completed on bootstrap)"
  else

  if [[ -n "$(config_get_optional "${INSTALL_CONFIG}" "install.bootstrap_admin" || true)" ]]; then
    BOOTSTRAP_ADMIN="$(config_require_bool "${INSTALL_CONFIG}" "install.bootstrap_admin")"
  fi
  if [[ -n "$(config_get_optional "${INSTALL_CONFIG}" "install.bootstrap_operator" || true)" ]]; then
    BOOTSTRAP_OPERATOR="$(config_require_bool "${INSTALL_CONFIG}" "install.bootstrap_operator")"
  fi
  if [[ -n "$(config_get_optional "${INSTALL_CONFIG}" "install.enable_default_license" || true)" ]]; then
    ENABLE_DEFAULT_LICENSE="$(config_require_bool "${INSTALL_CONFIG}" "install.enable_default_license")"
  fi
  if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" || [[ -n "$(config_get_optional "${INSTALL_CONFIG}" "install.recovery_set_path" || true)" ]]; then
    BOOTSTRAP_ADMIN="false"
    BOOTSTRAP_OPERATOR="false"
    ENABLE_DEFAULT_LICENSE="false"
  fi
  if bool_true "${BOOTSTRAP_OPERATOR}" && ! bool_true "${BOOTSTRAP_ADMIN}"; then
    fail "install.bootstrap_operator requires install.bootstrap_admin=true"
  fi
  # An embedded-etcd install is only an appliance after the peer stages and
  # bootstrap finalization have passed. Bootstrap product accounts/licenses
  # after that gate, never against the incomplete first server.
  release_stage_begin clusterStageFinalize 'signed inventory; stage peers and finalize bootstrap'
  log "── clusterStageFinalize (embedded etcd: one or three active servers)"
  cluster_finalize_args=( \
    --config "${DEVHOST_CONFIG}" \
    --build-publish-config "${BUILD_PUBLISH_CONFIG}" \
    --install-config "${INSTALL_CONFIG}" \
    --run-dir "${RUN_DIR}"
  )
  if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}"; then
    cluster_finalize_args+=(--clean-reinstall-preserve-data)
  fi
  bash "${SCRIPT_DIR}/join-cluster-nodes-from-devhost.sh" "${cluster_finalize_args[@]}"

  fi

  if [[ "${INSTALL_OPERATION}" != "upgrade" ]] && bool_true "${BOOTSTRAP_ADMIN}"; then
    release_stage_begin bootstrapAdmin 'explicit bootstrap requested'
    log "── bootstrapAdmin (install.bootstrap_admin=true)"
    bash "${SCRIPT_DIR}/bootstrap-admin-on-target.sh" \
      --config "${DEVHOST_CONFIG}" \
      --install-config "${INSTALL_CONFIG}" \
      --run-dir "${RUN_DIR}"
  else
    log "── bootstrapAdmin: skipped (install.bootstrap_admin not true)"
  fi

  if [[ "${INSTALL_OPERATION}" != "upgrade" ]] && bool_true "${BOOTSTRAP_OPERATOR}"; then
    release_stage_begin bootstrapOperator 'explicit bootstrap requested'
    log "── bootstrapOperator (install.bootstrap_operator=true)"
    bash "${SCRIPT_DIR}/bootstrap-operator-on-target.sh" \
      --config "${DEVHOST_CONFIG}" \
      --install-config "${INSTALL_CONFIG}" \
      --run-dir "${RUN_DIR}"
  else
    log "── bootstrapOperator: skipped (install.bootstrap_operator not true)"
  fi

  if [[ "${INSTALL_OPERATION}" != "upgrade" ]] && bool_true "${ENABLE_DEFAULT_LICENSE}"; then
    release_stage_begin bootstrapDefaultLicense 'explicit license bootstrap requested'
    log "── bootstrapDefaultLicense (install.enable_default_license=true)"
    bash "${SCRIPT_DIR}/bootstrap-default-license-on-target.sh" \
      --config "${DEVHOST_CONFIG}" \
      --install-config "${INSTALL_CONFIG}" \
      --run-dir "${RUN_DIR}"
  else
    log "── bootstrapDefaultLicense: skipped (install.enable_default_license not true)"
  fi

  log "── targetVerify"
  release_stage_begin targetVerify 'installed health and smoke; no local suite'
  bash "${SCRIPT_DIR}/verify-target.sh" \
    --config "${DEVHOST_CONFIG}" \
    --install-config "${INSTALL_CONFIG}" \
    --build-publish-config "${BUILD_PUBLISH_CONFIG}" \
    --run-dir "${RUN_DIR}" \
    --appliance-profile "${APPLIANCE_PROFILE}"

  # Public API checks protect every install. The configured mini-app gate can
  # require authenticated results; optional checks remain explicitly unrun.
  if bool_true "${AWS_PRIVATE_WORKER}"; then
    # A private worker has no public route. The invoking coordinator runs the
    # required public API gate through Cloudflare and the ALB before success.
    release_stage_skip clientVerify 'external public observer required by AWS coordinator'
  else
    log "── clientVerify (required installed API gate)"
    release_stage_begin clientVerify 'required installed API checks; no local suite'
    bash "${SCRIPT_DIR}/verify-client-access.sh" \
      --install-config "${INSTALL_CONFIG}" \
      --devhost-config "${DEVHOST_CONFIG}" \
      --run-dir "${RUN_DIR}" \
      --appliance-profile "${APPLIANCE_PROFILE}"
    release_stage_finish 0
  fi
  if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}"; then
    target_sudo_password="${clean_password}"
    quoted_sudo_password="$(shell_quote "${target_sudo_password}")"
    clean_reinstall_cleanup
  fi
  log "── report"
  python3 "${SCRIPT_DIR}/summarize-release-run.py" \
    --run-dir "${RUN_DIR}" \
    --exit-code 0 \
    >"${RUN_DIR}/logs/release-report.log" 2>&1 \
    || fail "report failed; see ${RUN_DIR}/logs/release-report.log"
  log "report → ${RUN_DIR}/release-report.md"

  # Build host keeps $HOME/.run and packaging intermediates on failure.
  # After a successful install+verify, drop those trees so disk does not
  # accumulate across e2e runs. Devhost .run (this report) is left in place.
  if bool_true "${AWS_PRIVATE_WORKER}"; then
    release_stage_skip cleanup 'immutable export reused; private worker has no build-host connection'
  else
    release_stage_begin cleanup 'successful installed verification; remove build-host intermediates'
    log "── cleanup build host"
    BUILD_HOST="$(config_get "${DEVHOST_CONFIG}" "build_host.alias")"
    [[ -n "${BUILD_HOST}" ]] || fail "build_host.alias is empty"
    cleanup_build_host_after_successful_release "${BUILD_HOST}" "${BUILD_PUBLISH_CONFIG}"
  fi
fi

log "done"
if bool_true "${FINAL_OK}"; then
  printf 'OK run\n'
fi
}

run_release_from_devhost "$@"
