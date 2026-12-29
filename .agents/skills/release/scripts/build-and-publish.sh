#!/usr/bin/env bash
# build-and-publish.sh — thin build-host worker (always local).
#
# Resolves build-publish YAML to env, then runs the fixed product sequence:
#   scripts/bootstrap-build-host.sh
#   scripts/build-full-bundle.sh
#   scripts/publish-release.sh
#
# Mac e2e uses run-build-and-publish-on-build-host.sh (repo sync + SSH + env
# inject) which invokes this script with --local on the build host.
set -euo pipefail
set +H

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/release-reporting.sh"

usage() {
  cat <<'EOF'
usage: build-and-publish.sh --local --build-publish-config PATH [options]

Run on the build host only (--local required). Product implementation is the
three product scripts under scripts/.

Options:
  --build-publish-config PATH   Build-publish role file (required).
  --config PATH                 Alias for --build-publish-config.
  --local                       Required (this worker never SSHs).
  --release-version VERSION     Optional PRODUCT_VERSION override.
  --run-dir DIR                 Logs/metadata/artifacts directory.
EOF
}

CONFIG_PATH=""
LOCAL_MODE="false"
RELEASE_VERSION=""
RUN_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config|--build-publish-config)
      CONFIG_PATH="${2:-}"
      shift 2
      ;;
    --local)
      LOCAL_MODE="true"
      shift
      ;;
    --release-version)
      RELEASE_VERSION="${2:-}"
      shift 2
      ;;
    --run-dir)
      RUN_DIR="${2:-}"
      shift 2
      ;;
    --bootstrap-cmd|--build-cmd|--publish-cmd|--remote-cwd|--remote-export-dir)
      fail "$1 was removed; this worker only runs the fixed product script sequence on --local"
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      fail "unknown argument: $1"
      ;;
  esac
done

[[ -n "${CONFIG_PATH}" ]] || fail "requires --build-publish-config PATH"
bool_true "${LOCAL_MODE}" || fail "requires --local (use run-build-and-publish-on-build-host.sh from the Mac)"

CONFIG_PATH="$(require_config_path "${CONFIG_PATH}")"

readonly BOOTSTRAP_CMD="bash scripts/bootstrap-build-host.sh"
readonly BUILD_CMD="bash scripts/build-full-bundle.sh"
readonly PUBLISH_CMD="bash scripts/publish-release.sh"

if [[ -z "${RUN_DIR}" ]]; then
  prune_appliance_release_run_root "$(default_release_run_root)" "" "fresh build/publish"
  RUN_DIR="$(default_release_run_dir)"
else
  _run_root="$(appliance_release_run_root_from_run_dir "${RUN_DIR}" || true)"
  if [[ -n "${_run_root}" ]]; then
    prune_appliance_release_run_root "${_run_root}" "${RUN_DIR}" "fresh build/publish"
  fi
fi
ensure_release_run_dirs "${RUN_DIR}" "artifacts"
release_reporting_init build-host
rm -f "${RUN_DIR}/metadata/build-publish.json"

REMOTE_BUILD_ROOT="$(resolve_build_publish_remote_build_root "${CONFIG_PATH}")"
REMOTE_CWD="$(derive_remote_repo_path_from_build_root "${REMOTE_BUILD_ROOT}")"
REMOTE_EXPORT_DIR="$(derive_remote_export_dir_from_build_root "${REMOTE_BUILD_ROOT}")"
REMOTE_REPO_REF="$(config_get "${CONFIG_PATH}" "release_workspace.remote_repo_ref")"
REMOTE_REPO_SOURCE="$(config_get_optional "${CONFIG_PATH}" "release_workspace.remote_repo_source" || true)"

SKILL_RELEASE_REPO_ROOT="$(skill_release_repo_root "${SCRIPT_DIR}")"
# shellcheck source=/dev/null
source "${SKILL_RELEASE_REPO_ROOT}/scripts/lib/fs-link.sh"
if [[ -z "${RELEASE_VERSION}" && -n "${PRODUCT_VERSION:-}" ]]; then
  RELEASE_VERSION="${PRODUCT_VERSION}"
fi
if [[ -z "${RELEASE_VERSION}" ]]; then
  RELEASE_VERSION="$(config_get_optional "${CONFIG_PATH}" "release.version" || true)"
fi
if [[ -z "${RELEASE_VERSION}" ]]; then
  RELEASE_VERSION="$(read_default_product_version "${SKILL_RELEASE_REPO_ROOT}")"
fi
if [[ -z "${REMOTE_REPO_SOURCE}" ]]; then
  REMOTE_REPO_SOURCE="${ZON_RELEASE_REPO_SOURCE:-$(resolve_local_git_origin "${SKILL_RELEASE_REPO_ROOT}")}"
fi
[[ -n "${REMOTE_REPO_SOURCE}" ]] || fail "release_workspace.remote_repo_source is required (or run from a checkout with origin)"
EFFECTIVE_REMOTE_REPO_SOURCE="$(normalize_readonly_git_source "${REMOTE_REPO_SOURCE}")"

# Fail closed on removed / packaging-owned knobs (product scripts own defaults).
reject_removed_build_publish_packaging_keys "${CONFIG_PATH}"
resolve_bundle_store_mode "${CONFIG_PATH}" >/dev/null

BUILD_FLOW_MODE="$(resolve_build_flow_mode "${CONFIG_PATH}")"
SUPPORTED_UPGRADE_SOURCES="$(config_get_optional "${CONFIG_PATH}" "release.supported_upgrade_sources" || true)"
RELEASE_SIGNING_KEY_DIR="$(config_get_optional "${CONFIG_PATH}" "release.signing_key_dir" || true)"
if [[ -n "${RELEASE_SIGNING_KEY_DIR}" ]]; then
  [[ "${RELEASE_SIGNING_KEY_DIR}" == /* ]] || fail 'release.signing_key_dir must be an absolute build-host path'
  [[ -n "${SUPPORTED_UPGRADE_SOURCES}" ]] || fail 'release.signing_key_dir requires release.supported_upgrade_sources'
fi
MINI_APP_INPUT_DIR="$(config_get_optional "${CONFIG_PATH}" "build_flow.mini_app_input_dir" || true)"
if [[ -n "${MINI_APP_INPUT_DIR}" && ( "${MINI_APP_INPUT_DIR}" != /* || "${MINI_APP_INPUT_DIR}" == *:* ) ]]; then
  fail "build_flow.mini_app_input_dir must be an absolute build-host path without a colon"
fi
UI_CANDIDATE_ARCHIVE="$(config_get_optional "${CONFIG_PATH}" "build_flow.ui_candidate_archive" || true)"
UI_CANDIDATE_SHA256="$(config_get_optional "${CONFIG_PATH}" "build_flow.ui_candidate_sha256" || true)"
PLATFORM_SOURCE_DIR="$(config_get_optional "${CONFIG_PATH}" "build_flow.platform_source_dir" || true)"
UI_SOURCE_DIR="$(config_get_optional "${CONFIG_PATH}" "build_flow.ui_source_dir" || true)"
for source_dir in "${PLATFORM_SOURCE_DIR}" "${UI_SOURCE_DIR}"; do
  [[ -z "${source_dir}" || ( "${source_dir}" == /* && -d "${source_dir}" ) ]] ||
    fail "build_flow platform_source_dir and ui_source_dir must name existing absolute build-host directories"
done
if [[ -n "${UI_CANDIDATE_ARCHIVE}${UI_CANDIDATE_SHA256}" ]]; then
  [[ "${UI_CANDIDATE_ARCHIVE}" == /* && "${UI_CANDIDATE_SHA256}" =~ ^[0-9a-f]{64}$ ]] ||
    fail "UI candidate requires build_flow.ui_candidate_archive (absolute path) and ui_candidate_sha256"
fi
OFFLINE_BUILD="0"
if [[ "${BUILD_FLOW_MODE}" == "offline" ]]; then
  OFFLINE_BUILD="1"
fi

# -----------------------------------------------------------------------------
# 1) Resolve inputs from config (mode-specific pull + bundle_store).
# 2) Unify tooling pull into DEV_* once.
#    online  → ONLINE_* values copied into DEV_*
#    offline → already DEV_* (same LAN identity as bundle_store)
# 3) After that, bootstrap/build only see DEV_* + OFFLINE_BUILD.
# 4) Publish uses bundle_store: appliance_files → DEV_*; static_http → a
#    build-host document root for first-appliance bootstrap.
# -----------------------------------------------------------------------------

# --- bundle_store → publish identity ---
BUNDLE_STORE_MODE="$(resolve_bundle_store_mode "${CONFIG_PATH}")"
if [[ "${BUNDLE_STORE_MODE}" == "static_http" && "${BUILD_FLOW_MODE}" != "online" ]]; then
  fail "bundle_store.mode=static_http is only supported for the first online appliance bootstrap"
fi
PUBLISH_REGISTRY=""
PUBLISH_USER=""
PUBLISH_TOKEN=""
PUBLISH_TLS_VERIFY="true"
PUBLISH_PUBLIC_BASE_URL=""
PUBLISH_STATIC_ROOT=""
if [[ "${BUNDLE_STORE_MODE}" == "appliance_files" ]]; then
  BUNDLE_REGISTRY_ENV="$(config_get_optional "${CONFIG_PATH}" "bundle_store.registry_env" || true)"
  BUNDLE_USERNAME_ENV="$(config_get_optional "${CONFIG_PATH}" "bundle_store.username_env" || true)"
  BUNDLE_TOKEN_ENV="$(config_get_optional "${CONFIG_PATH}" "bundle_store.token_env" || true)"
  BUNDLE_TLS_VERIFY_ENV="$(config_get_optional "${CONFIG_PATH}" "bundle_store.tls_verify_env" || true)"
  [[ -n "${BUNDLE_REGISTRY_ENV}" ]] || fail "bundle_store.registry_env is required for appliance_files"
  [[ -n "${BUNDLE_USERNAME_ENV}" ]] || fail "bundle_store.username_env is required for appliance_files"
  [[ -n "${BUNDLE_TOKEN_ENV}" ]] || fail "bundle_store.token_env is required for appliance_files"
  [[ -n "${BUNDLE_TLS_VERIFY_ENV}" ]] || fail "bundle_store.tls_verify_env is required for appliance_files"
  PUBLISH_REGISTRY="$(resolve_env_value "${BUNDLE_REGISTRY_ENV}" "bundle_store registry")"
  PUBLISH_USER="$(resolve_secret "${BUNDLE_USERNAME_ENV}" "bundle_store username")"
  PUBLISH_TOKEN="$(resolve_secret "${BUNDLE_TOKEN_ENV}" "bundle_store token")"
  PUBLISH_TLS_VERIFY="$(normalize_bool_value "$(resolve_env_value "${BUNDLE_TLS_VERIFY_ENV}" "bundle_store TLS verify")")"
  [[ -n "${PUBLISH_USER}" ]] || fail "empty ${BUNDLE_USERNAME_ENV}"
  [[ -n "${PUBLISH_TOKEN}" ]] || fail "empty ${BUNDLE_TOKEN_ENV}"
else
  PUBLISH_PUBLIC_BASE_URL="$(resolve_static_http_base_url "${CONFIG_PATH}")"
  PUBLISH_STATIC_ROOT="$(resolve_static_http_publish_directory "${CONFIG_PATH}")"
fi

# --- active image_pull block → temporary pull_* → unify into DEV_* ---
PULL_PREFIX=""
if [[ "${BUILD_FLOW_MODE}" == "online" ]]; then
  PULL_PREFIX="build_flow.online_image_pull"
else
  PULL_PREFIX="build_flow.offline_image_pull"
fi

PULL_REGISTRY_ENV="$(config_get_optional "${CONFIG_PATH}" "${PULL_PREFIX}.registry_env" || true)"
PULL_IMAGE_REPO_ENV="$(config_get_optional "${CONFIG_PATH}" "${PULL_PREFIX}.image_repo_env" || true)"
PULL_IMAGE_NAME_ENV="$(config_get_optional "${CONFIG_PATH}" "${PULL_PREFIX}.image_name_env" || true)"
PULL_IMAGE_TAG_ENV="$(config_get_optional "${CONFIG_PATH}" "${PULL_PREFIX}.image_tag_env" || true)"
PULL_USER_ENV="$(config_get_optional "${CONFIG_PATH}" "${PULL_PREFIX}.username_env" || true)"
PULL_TOKEN_ENV="$(config_get_optional "${CONFIG_PATH}" "${PULL_PREFIX}.token_env" || true)"
PULL_TLS_VERIFY_ENV="$(config_get_optional "${CONFIG_PATH}" "${PULL_PREFIX}.tls_verify_env" || true)"
[[ -n "${PULL_REGISTRY_ENV}" ]] || fail "${PULL_PREFIX}.registry_env is required when mode=${BUILD_FLOW_MODE}"
[[ -n "${PULL_IMAGE_REPO_ENV}" ]] || fail "${PULL_PREFIX}.image_repo_env is required when mode=${BUILD_FLOW_MODE}"
[[ -n "${PULL_IMAGE_NAME_ENV}" ]] || fail "${PULL_PREFIX}.image_name_env is required when mode=${BUILD_FLOW_MODE}"
[[ -n "${PULL_IMAGE_TAG_ENV}" ]] || fail "${PULL_PREFIX}.image_tag_env is required when mode=${BUILD_FLOW_MODE}"
[[ -n "${PULL_USER_ENV}" ]] || fail "${PULL_PREFIX}.username_env is required when mode=${BUILD_FLOW_MODE}"
[[ -n "${PULL_TOKEN_ENV}" ]] || fail "${PULL_PREFIX}.token_env is required when mode=${BUILD_FLOW_MODE}"
[[ -n "${PULL_TLS_VERIFY_ENV}" ]] || fail "${PULL_PREFIX}.tls_verify_env is required when mode=${BUILD_FLOW_MODE}"

# Unify: one DEV_* set for all packaging after this point.
DEV_REGISTRY="$(resolve_env_value "${PULL_REGISTRY_ENV}" "tooling registry")"
DEV_IMAGE_REPO="$(resolve_env_value "${PULL_IMAGE_REPO_ENV}" "tooling image repo")"
DEV_IMAGE_NAME="$(resolve_env_value "${PULL_IMAGE_NAME_ENV}" "tooling image name")"
DEV_IMAGE_TAG="$(resolve_env_value "${PULL_IMAGE_TAG_ENV}" "tooling image tag")"
DEV_REGISTRY_USER="$(resolve_secret "${PULL_USER_ENV}" "tooling registry username")"
DEV_REGISTRY_TOKEN="$(resolve_secret "${PULL_TOKEN_ENV}" "tooling registry token")"
DEV_REGISTRY_TLS_VERIFY="$(normalize_bool_value "$(resolve_env_value "${PULL_TLS_VERIFY_ENV}" "tooling TLS verify")")"
[[ -n "${DEV_REGISTRY_USER}" ]] || fail "empty ${PULL_USER_ENV}"
[[ -n "${DEV_REGISTRY_TOKEN}" ]] || fail "empty ${PULL_TOKEN_ENV}"
if bool_true "${DEV_REGISTRY_TLS_VERIFY}"; then
  DEV_REGISTRY_TLS_VERIFY="true"
else
  DEV_REGISTRY_TLS_VERIFY="false"
fi
DEV_IMAGE="${DEV_REGISTRY}/${DEV_IMAGE_REPO}/${DEV_IMAGE_NAME}:${DEV_IMAGE_TAG}"
DEV_REGISTRY_HOST="${DEV_REGISTRY}"

DOCKERHUB_AUTH_USER=""
DOCKERHUB_AUTH_TOKEN=""
if [[ "${BUILD_FLOW_MODE}" == "online" ]]; then
  dockerhub_user_env="$(config_get_optional "${CONFIG_PATH}" "build_flow.online_dockerhub_auth.username_env" || true)"
  dockerhub_token_env="$(config_get_optional "${CONFIG_PATH}" "build_flow.online_dockerhub_auth.token_env" || true)"
  [[ -n "${dockerhub_user_env}" ]] || fail "build_flow.online_dockerhub_auth.username_env is required when mode=online"
  [[ -n "${dockerhub_token_env}" ]] || fail "build_flow.online_dockerhub_auth.token_env is required when mode=online"
  # Do not assign into DOCKERHUB_{USER,TOKEN}: those may be the configured
  # source environment-variable names. Clearing either first would erase the
  # value forwarded by the devhost before resolve_secret can read it.
  DOCKERHUB_AUTH_USER="$(resolve_secret "${dockerhub_user_env}" "Docker Hub username")"
  DOCKERHUB_AUTH_TOKEN="$(resolve_secret "${dockerhub_token_env}" "Docker Hub token")"
  [[ -n "${DOCKERHUB_AUTH_USER}" ]] || fail "empty ${dockerhub_user_env}"
  [[ -n "${DOCKERHUB_AUTH_TOKEN}" ]] || fail "empty ${dockerhub_token_env}"
fi

log "build mode=${BUILD_FLOW_MODE} OFFLINE_BUILD=${OFFLINE_BUILD} tooling(raw)=${DEV_IMAGE}"

APPLIANCE_PACKS="$(resolve_appliance_packs_from_config "${CONFIG_PATH}")"
log "APPLIANCE_PACKS=${APPLIANCE_PACKS}"
TARGET_ARCH="$(resolve_target_arch_from_config "${CONFIG_PATH}")"
log "TARGET_ARCH=${TARGET_ARCH}"
resolve_third_party_freeze_from_config "${CONFIG_PATH}"
log "third_party_freeze mode=${THIRD_PARTY_FREEZE_MODE} root=${THIRD_PARTY_FREEZE_ROOT:-}"

# Fail-closed: tooling tags are arch-suffixed (latest-amd64 / latest-arm64).
case "${DEV_IMAGE_TAG}" in
  *-amd64|*-arm64) ;;
  *)
    DEV_IMAGE_TAG="${DEV_IMAGE_TAG}-${TARGET_ARCH}"
    ;;
esac
DEV_IMAGE="${DEV_REGISTRY}/${DEV_IMAGE_REPO}/${DEV_IMAGE_NAME}:${DEV_IMAGE_TAG}"
log "tooling=${DEV_IMAGE}"

PUBLISH_LATEST_ALIAS="$(config_get_optional "${CONFIG_PATH}" "release.publish_latest_alias" || true)"
if [[ -z "${PUBLISH_LATEST_ALIAS}" ]]; then
  PUBLISH_LATEST_ALIAS="false"
fi
if [[ -n "${UI_CANDIDATE_ARCHIVE}" ]] && bool_true "${PUBLISH_LATEST_ALIAS}"; then
  fail "UI candidate releases require release.publish_latest_alias: false"
fi

# Bootstrap + build: unified DEV_* only (no ONLINE_* past this point).
BUILD_PRODUCT_ENV_PREFIX=""
BUILD_PRODUCT_ENV_PREFIX="$(append_env_assignments "${BUILD_PRODUCT_ENV_PREFIX}" \
  "PRODUCT_VERSION" "${RELEASE_VERSION}" \
  "K3S_VERSION_OVERRIDE" "${K3S_VERSION_OVERRIDE:-}" \
  "RELEASE_WORK_ROOT" "${REMOTE_BUILD_ROOT}" \
  "OFFLINE_BUILD" "${OFFLINE_BUILD}" \
  "APPLIANCE_PACKS" "${APPLIANCE_PACKS}" \
  "TARGET_ARCH" "${TARGET_ARCH}" \
  "THIRD_PARTY_FREEZE_MODE" "${THIRD_PARTY_FREEZE_MODE}" \
  "THIRD_PARTY_FREEZE_ROOT" "${THIRD_PARTY_FREEZE_ROOT}" \
  "DEV_IMAGE" "${DEV_IMAGE}" \
  "DEV_REGISTRY" "${DEV_REGISTRY}" \
  "DEV_REGISTRY_HOST" "${DEV_REGISTRY_HOST}" \
  "DEV_REGISTRY_TLS_VERIFY" "${DEV_REGISTRY_TLS_VERIFY}" \
  "DEV_REGISTRY_USER" "${DEV_REGISTRY_USER}" \
  "DEV_REGISTRY_TOKEN" "${DEV_REGISTRY_TOKEN}" \
  "DOCKERHUB_USER" "${DOCKERHUB_AUTH_USER}" \
  "DOCKERHUB_TOKEN" "${DOCKERHUB_AUTH_TOKEN}" \
  "DEV_IMAGE_REPO" "${DEV_IMAGE_REPO}" \
  "DEV_IMAGE_NAME" "${DEV_IMAGE_NAME}" \
  "DEV_IMAGE_TAG" "${DEV_IMAGE_TAG}")"

# Publish: normal appliance file API or first-appliance static HTTP staging.
PUBLISH_PRODUCT_ENV_PREFIX=""
PUBLISH_PRODUCT_ENV_PREFIX="$(append_env_assignments "${PUBLISH_PRODUCT_ENV_PREFIX}" \
  "PRODUCT_VERSION" "${RELEASE_VERSION}" \
  "RELEASE_WORK_ROOT" "${REMOTE_BUILD_ROOT}" \
  "PUBLISH_MODE" "${BUNDLE_STORE_MODE}" \
  "PUBLISH_PUBLIC_BASE_URL" "${PUBLISH_PUBLIC_BASE_URL}" \
  "PUBLISH_STATIC_ROOT" "${PUBLISH_STATIC_ROOT}" \
  "DEV_REGISTRY" "${PUBLISH_REGISTRY}" \
  "DEV_REGISTRY_USER" "${PUBLISH_USER}" \
  "DEV_REGISTRY_TOKEN" "${PUBLISH_TOKEN}" \
  "DEV_REGISTRY_TLS_VERIFY" "${PUBLISH_TLS_VERIFY}")"

EFFECTIVE_PUBLISH_CMD="${PUBLISH_CMD}"
if bool_true "${PUBLISH_LATEST_ALIAS}"; then
  EFFECTIVE_PUBLISH_CMD="${PUBLISH_CMD} --latest-alias"
fi

build_sudo_password="$(resolve_secret "APPLIANCE_BUILD_SUDO_PASSWORD" "Build host sudo password")"
wrap_with_sudo() {
  local remote_cmd="$1"
  local quoted_password
  quoted_password="$(shell_quote "${build_sudo_password}")"
  printf '%s' "printf '%s\n' ${quoted_password} | sudo -S -p '' -v >/dev/null && ${remote_cmd}"
}

bootstrap_log="${RUN_DIR}/logs/bootstrap.log"
build_log="${RUN_DIR}/logs/build.log"
publish_log="${RUN_DIR}/logs/publish.log"

run_step() {
  local label="$1"
  local log_file="$2"
  local command="$3"
  release_stage_begin "${label}" "fixed product sequence; ${BUILD_FLOW_MODE} source policy; existing caches unchanged"
  log "running ${label} on this host"
  run_local_logged "${log_file}" "${command}"
}

if [[ -n "${PLATFORM_SOURCE_DIR}" ]]; then
  BUILD_PRODUCT_ENV_PREFIX="$(append_env_assignments "${BUILD_PRODUCT_ENV_PREFIX}" "CODE_REPO_SOURCE" "${PLATFORM_SOURCE_DIR}")"
fi
if [[ -n "${UI_SOURCE_DIR}" ]]; then
  BUILD_PRODUCT_ENV_PREFIX="$(append_env_assignments "${BUILD_PRODUCT_ENV_PREFIX}" "UI_REPO_SOURCE" "${UI_SOURCE_DIR}")"
fi
bootstrap_cmd="cd $(shell_quote "${REMOTE_CWD}") && set -euo pipefail && ${BUILD_PRODUCT_ENV_PREFIX}${BOOTSTRAP_CMD}"
build_env_prefix="$(append_env_assignments "${BUILD_PRODUCT_ENV_PREFIX}" \
  "ZON_MINI_APP_INPUT_DIR" "${MINI_APP_INPUT_DIR}" \
  "ZON_UI_CANDIDATE_ARCHIVE" "${UI_CANDIDATE_ARCHIVE}" \
  "ZON_UI_CANDIDATE_SHA256" "${UI_CANDIDATE_SHA256}" \
  "RELEASE_SIGNING_KEY_DIR" "${RELEASE_SIGNING_KEY_DIR}" \
  "SUPPORTED_UPGRADE_SOURCES" "${SUPPORTED_UPGRADE_SOURCES}")"
build_cmd="cd $(shell_quote "${REMOTE_CWD}") && set -euo pipefail && ${build_env_prefix}${BUILD_CMD}"
publish_cmd="cd $(shell_quote "${REMOTE_CWD}") && set -euo pipefail && ${PUBLISH_PRODUCT_ENV_PREFIX}${EFFECTIVE_PUBLISH_CMD}"

run_step "bootstrap" "${bootstrap_log}" "$(wrap_with_sudo "${bootstrap_cmd}")"
run_step "build" "${build_log}" "$(wrap_with_sudo "${build_cmd}")"
run_step "publish" "${publish_log}" "${publish_cmd}"

eval "$(
  python3 "${SCRIPT_DIR}/detect_build_log_artifacts.py" "${build_log}"
)"

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/build-artifacts.sh"
release_stage_begin artifactCollection 'reuse unpacked pack/release-input trees when available; otherwise extract existing archives'
collect_release_artifacts
release_stage_begin artifactValidation 'existing release-input and signed bundle artifact checks; no verification bypass'
validate_collected_release_artifacts
release_stage_finish 0

remote_release_commit="$(git -C "${REMOTE_CWD}" rev-parse HEAD 2>/dev/null || true)"
platform_revision="$(git -C "${REMOTE_BUILD_ROOT}/repos/appliance-code" rev-parse HEAD)"
ui_revision=""
if [[ -z "${UI_CANDIDATE_ARCHIVE}" ]]; then
  ui_revision="$(git -C "${REMOTE_BUILD_ROOT}/repos/appliance-code/.run/standalone-ui" rev-parse HEAD)"
fi
BUILD_HOST="local@$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo build-host)"

PYTHONPATH="${SCRIPT_DIR}${PYTHONPATH:+:${PYTHONPATH}}" python3 - "${RUN_DIR}" "${CONFIG_PATH}" "${BUILD_HOST}" "${REMOTE_CWD}" "${RELEASE_VERSION}" \
  "${BOOTSTRAP_CMD}" "${BUILD_CMD}" "${EFFECTIVE_PUBLISH_CMD}" "${remote_release_commit}" \
  "${REMOTE_REPO_SOURCE}" "${EFFECTIVE_REMOTE_REPO_SOURCE}" "${REMOTE_REPO_REF}" "${platform_revision}" "${ui_revision}" <<'PY'
import json
from pathlib import Path
import sys
from release_stage import read_stages

run_dir = Path(sys.argv[1])
(
    config_path,
    build_host,
    remote_cwd,
    release_version,
    bootstrap_cmd,
    build_cmd,
    publish_cmd,
    remote_release_commit,
    remote_repo_source,
    effective_remote_repo_source,
    remote_repo_ref,
    platform_revision,
    ui_revision,
) = sys.argv[2:15]

def read_text(path: Path):
    return path.read_text(encoding="utf-8") if path.is_file() else None

def read_json_named(root: Path, name: str):
    if not root.is_dir():
        return None
    matches = sorted(root.rglob(name))
    if not matches:
        return None
    return json.loads(matches[0].read_text(encoding="utf-8"))

export_dir = run_dir / "artifacts" / "export"
release_input = read_json_named(run_dir / "artifacts" / "release-input", "release-input.json")
release_manifest = read_json_named(run_dir / "artifacts" / "bundle", "release-manifest.json")
checksums_text = read_text(export_dir / "sha256sum.txt")
artifact_checksums = []
if checksums_text:
    for raw_line in checksums_text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        parts = line.split()
        if len(parts) >= 2:
            artifact_checksums.append({"digest": parts[0], "path": parts[-1]})

image_digests = {}
if release_input and isinstance(release_input.get("artifacts"), dict):
    for key, value in release_input["artifacts"].items():
        if isinstance(value, dict):
            digest = value.get("digest") or value.get("manifestDigest")
            if digest:
                image_digests[key] = {"path": value.get("path"), "digest": digest}

bundle_entries = []
if release_manifest and isinstance(release_manifest.get("entries"), list):
    for entry in release_manifest["entries"]:
        if isinstance(entry, dict):
            bundle_entries.append(
                {
                    "path": entry.get("targetPath") or entry.get("path"),
                    "digest": entry.get("digest"),
                    "sizeBytes": entry.get("sizeBytes"),
                }
            )

payload = {
    "configPath": config_path,
    "buildHost": build_host,
    "remoteWorkingDirectory": remote_cwd,
    "releaseVersion": release_version or None,
    # Rebuilds may retain the platform version while minting a new signed
    # bundle. Keep that identity for the install coordinator's comparison.
    "releaseId": (release_manifest or {}).get("releaseId") if release_manifest else None,
    "remoteReleaseCommit": remote_release_commit or None,
    "platformRevision": platform_revision,
    "uiRevision": ui_revision or None,
    "remoteRepoSource": remote_repo_source or None,
    "effectiveRemoteRepoSource": effective_remote_repo_source or None,
    "remoteRepoRef": remote_repo_ref or None,
    "stageTimings": read_stages(run_dir / "metadata" / "stages-build-host.jsonl"),
    "bootstrapCommand": bootstrap_cmd,
    "buildCommand": build_cmd,
    "publishCommand": publish_cmd,
    "artifactChecksums": artifact_checksums,
    "releaseInputArtifacts": image_digests,
    "bundleEntries": bundle_entries,
    "logs": {
        "bootstrap": str(run_dir / "logs" / "bootstrap.log"),
        "build": str(run_dir / "logs" / "build.log"),
        "publish": str(run_dir / "logs" / "publish.log"),
        "releaseArtifactValidation": str(run_dir / "logs" / "release-artifact-validation.json"),
    },
}
(run_dir / "metadata" / "build-publish.json").write_text(
    json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8"
)
PY

log "build/publish metadata written to ${RUN_DIR}/metadata/build-publish.json"
