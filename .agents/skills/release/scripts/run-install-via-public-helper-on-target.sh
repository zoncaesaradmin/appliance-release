#!/usr/bin/env bash
# run-install-via-public-helper-on-target.sh — Mac/devhost side (install only).
#
# Resolves the selected bundle transport and auth flags on *this* machine
# (using config + devhost DEV_* env), SSHs to the target, resumes a recorded
# embedded-etcd
# stage, scp's the local scripts/install-release.sh, patches
# stamped settings + optional lab install knobs (dns_zone, TLS SANs, image-pull
# registry, out dir), and runs:
#   install-release.sh --appliance-name … --appliance-profile …
#
# By default bundle/charts/images download from the distributor. With
# install.bundle_transport=devhost_scp, the runner copies the collected signed
# export to the target and the helper reads that copy through file:// instead.
# The helper script itself always comes from the local release checkout so lab
# wiring cannot silently lag a stale published copy.
#
# The target receipt selects fresh stage/resume or the coordinated upgrade
# path. The sole reset exception is the explicit
# --clean-reinstall-preserve-data workflow, which creates and verifies a
# recovery set before resetting the embedded-etcd hosts. If finalization
# fails after that reset, a later run reuses the newest complete pending set
# instead of requiring an installed receipt that the reset intentionally removed.
# --clean-reinstall-discard-data uses the same coordinated reset sequence but
# intentionally supplies the data-loss confirmations and does not create a
# recovery set.
# --force-application-refresh selects the application-only coordinated upgrade
# for an already-installed embedded-etcd appliance, even when the incoming
# version and release ID match. It refreshes every application-owned
# Deployment in ace-control, ace-core, ace-apps, and enabled ace-app-geo;
# it never uninstalls namespaces or resets data.
# Target needs no permanent env. Sudo for zonctl is non-interactive: Mac
# APPLIANCE_TARGET_SUDO_PASSWORD is injected for this SSH job only.
set -euo pipefail
set +H

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/common.sh"

usage() {
  cat <<'EOF'
usage: run-install-via-public-helper-on-target.sh \
  --config PATH \
  --build-publish-config PATH \
  --install-config PATH \
  [--force-application-refresh] \
  [--clean-reinstall-preserve-data | --clean-reinstall-discard-data]

The devhost prepares bundle access, identity/profile, and optional
install.image_pull_registry / dns_zone / additional_tls_sans_csv /
bundle_download_dir / bundle_transport. Set bundle_transport to devhost_scp for
an EC2 target that cannot reach the LAN Artifact Server. Channel integration
and local Cloudflare protected files
are supplied through install.channel_integration_runtime_file and
install.cloudflare_tunnel_token_file. The external callback edge is supplied
through install.public_origin, install.provider_origin, install.operator_origin,
install.channel_integration_origin, and
install.tls_termination; these settings
are copied or passed during finalization by the cluster coordinator. The target
uses the coordinator-patched helper only to stage the bootstrap server; it
never performs a standalone public install.
Geo-Zone snapshot export is supplied through install.geo_snapshot; its
credentials_file is transferred temporarily and is never put in the bundle.

Optional install.auth_service_otp_delivery_mode selects Auth Service OTP
delivery: event is the production default; local is for development/test and
keeps codes in the Auth Service pod inbox.

With devhost_scp, the run-scoped target work directory replaces
install.bundle_download_dir so the copied, downloaded, and extracted files
are removed together after finalization.

Export APPLIANCE_TARGET_SUDO_PASSWORD on the Mac (same as other install paths).
When install.image_pull_registry is set for a fresh stage, also export the
named DEV_REGISTRY* credential env vars. Coordinated upgrades preserve the
target's existing registry and do not use this setting.
--clean-reinstall-discard-data is an explicit destructive operation; the
runner supplies factory-reset confirmations internally and clears application,
Geo-Zone, and appliance runtime data before a fresh install.
EOF
}

DEVHOST_CONFIG=""
BUILD_PUBLISH_CONFIG=""
INSTALL_CONFIG=""
RUN_DIR=""
FORCE_APPLICATION_REFRESH="false"
CLEAN_REINSTALL_PRESERVE_DATA="false"
CLEAN_REINSTALL_DISCARD_DATA="false"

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
    --run-dir)
      RUN_DIR="${2:-}"
      shift 2
      ;;
    --force-application-refresh)
      FORCE_APPLICATION_REFRESH="true"
      shift 1
      ;;
    --clean-reinstall-preserve-data)
      CLEAN_REINSTALL_PRESERVE_DATA="true"
      shift 1
      ;;
    --clean-reinstall-discard-data)
      CLEAN_REINSTALL_DISCARD_DATA="true"
      shift 1
      ;;
    --force-adopt)
      fail "--force-adopt is not supported for the embedded-etcd product; use the explicit migration workflow"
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
[[ -n "${BUILD_PUBLISH_CONFIG}" ]] || fail "requires --build-publish-config PATH"
[[ -n "${INSTALL_CONFIG}" ]] || fail "requires --install-config PATH"
if bool_true "${FORCE_APPLICATION_REFRESH}" && (bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" || bool_true "${CLEAN_REINSTALL_DISCARD_DATA}"); then
  fail "--force-application-refresh cannot be combined with a clean-reinstall flag"
fi
if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" && bool_true "${CLEAN_REINSTALL_DISCARD_DATA}"; then
  fail "--clean-reinstall-preserve-data and --clean-reinstall-discard-data are mutually exclusive"
fi

DEVHOST_CONFIG="$(require_config_path "${DEVHOST_CONFIG}")"
BUILD_PUBLISH_CONFIG="$(require_config_path "${BUILD_PUBLISH_CONFIG}")"
INSTALL_CONFIG="$(require_config_path "${INSTALL_CONFIG}")"

require_cmd ssh
require_cmd scp
require_cmd python3

parse_target_host_cluster "${DEVHOST_CONFIG}"
require_embedded_etcd_product_targets
RELEASE_ARCH="$(resolve_target_arch_from_config "${BUILD_PUBLISH_CONFIG}")"
require_target_host_architectures "${RELEASE_ARCH}"
# The SSH alias may be a public/NAT address. Always discover the target-local
# address so the inventory and zonctl's local lifecycle check agree.
TARGET_REMOTE_ADDRESS_DISCOVERY="true"
# TARGET_HOST is the bootstrap server after parse_target_host_cluster.
# The SSH alias may be a public/NAT address (for example an EC2 public IP).
# Use the address assigned to the target interface for the K3s node identity.
BOOTSTRAP_NODE_NAME="$(target_node_name_for_alias "${TARGET_BOOTSTRAP_HOST}")"
RELEASE_VERSION=""
if [[ -n "${PRODUCT_VERSION:-}" ]]; then
  RELEASE_VERSION="${PRODUCT_VERSION}"
fi
if [[ -z "${RELEASE_VERSION}" ]]; then
  RELEASE_VERSION="$(config_get_optional "${BUILD_PUBLISH_CONFIG}" "release.version" || true)"
fi
if [[ -z "${RELEASE_VERSION}" ]]; then
  RELEASE_VERSION="$(read_default_product_version "$(skill_release_repo_root "${SCRIPT_DIR}")")"
fi
# Matches scripts/publish-release.sh PUBLISH_PATH_PREFIX.
readonly PATH_PREFIX="appliance"
BUNDLE_MODE="$(resolve_bundle_store_mode "${BUILD_PUBLISH_CONFIG}")"
BUNDLE_TRANSPORT="$(resolve_install_bundle_transport "${INSTALL_CONFIG}")"
APPLIANCE_NAME="$(config_get "${INSTALL_CONFIG}" "install.appliance_name")"
APPLIANCE_PROFILE="$(config_get_optional "${INSTALL_CONFIG}" "install.appliance_profile" || true)"
if [[ -z "${APPLIANCE_PROFILE}" ]]; then
  APPLIANCE_PROFILE="core"
fi

DNS_ZONE="$(config_get_optional "${INSTALL_CONFIG}" "install.dns_zone" || true)"
DNS_ZONE="$(printf '%s' "${DNS_ZONE}" | tr -d '[:space:]')"
[[ -n "${DNS_ZONE}" ]] || fail "install.dns_zone is required in install config"
read_install_origins "${INSTALL_CONFIG}"
TLS_TERMINATION="$(config_get_optional "${INSTALL_CONFIG}" "install.tls_termination" || true)"
TLS_TERMINATION="$(printf '%s' "${TLS_TERMINATION}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
DEPLOYMENT_CONFIG_JSON="$(deployment_config_json "${INSTALL_CONFIG}")" || fail "invalid install.deployment config"
PORTABLE_RECOVERY_PATH="$(config_get_optional "${INSTALL_CONFIG}" "install.recovery_set_path" || true)"
PORTABLE_RECOVERY_KEY_FILE="$(config_get_optional "${INSTALL_CONFIG}" "install.recovery_key_file" || true)"
if [[ -n "${PORTABLE_RECOVERY_PATH}" || -n "${PORTABLE_RECOVERY_KEY_FILE}" ]]; then
  [[ "${PORTABLE_RECOVERY_PATH}" == /* && "${PORTABLE_RECOVERY_KEY_FILE}" == /* ]] || fail "install.recovery_set_path and install.recovery_key_file must be absolute paths on the bootstrap target"
  if bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}" || bool_true "${CLEAN_REINSTALL_DISCARD_DATA}" || bool_true "${FORCE_APPLICATION_REFRESH}"; then
    fail "portable recovery requires a fresh target and cannot be combined with refresh or clean-reinstall flags"
  fi
fi
AUTH_SERVICE_OTP_DELIVERY_MODE="$(config_get_optional "${INSTALL_CONFIG}" "install.auth_service_otp_delivery_mode" || true)"
AUTH_SERVICE_OTP_DELIVERY_MODE="$(printf '%s' "${AUTH_SERVICE_OTP_DELIVERY_MODE}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
if [[ -n "${AUTH_SERVICE_OTP_DELIVERY_MODE}" && "${AUTH_SERVICE_OTP_DELIVERY_MODE}" != "local" && "${AUTH_SERVICE_OTP_DELIVERY_MODE}" != "event" ]]; then
  fail "install.auth_service_otp_delivery_mode must be local or event"
fi
TLS_CERT_FILE="$(config_get_optional "${INSTALL_CONFIG}" "install.tls_cert_file" || true)"
TLS_KEY_FILE="$(config_get_optional "${INSTALL_CONFIG}" "install.tls_key_file" || true)"
TLS_SECRET_NAME="$(config_get_optional "${INSTALL_CONFIG}" "install.tls_secret_name" || true)"
CHANNEL_INTEGRATION_RUNTIME_FILE="$(config_get_optional "${INSTALL_CONFIG}" "install.channel_integration_runtime_file" || true)"
CLOUDFLARE_TUNNEL_TOKEN_FILE="$(config_get_optional "${INSTALL_CONFIG}" "install.cloudflare_tunnel_token_file" || true)"
GEO_SNAPSHOT_ENABLED="$(config_get_optional "${INSTALL_CONFIG}" "install.geo_snapshot.enabled" || true)"
GEO_SNAPSHOT_ENABLED="$(printf '%s' "${GEO_SNAPSHOT_ENABLED}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
GEO_SNAPSHOT_ENDPOINT="$(config_get_optional "${INSTALL_CONFIG}" "install.geo_snapshot.endpoint" || true)"
GEO_SNAPSHOT_BUCKET="$(config_get_optional "${INSTALL_CONFIG}" "install.geo_snapshot.bucket" || true)"
GEO_SNAPSHOT_REGION="$(config_get_optional "${INSTALL_CONFIG}" "install.geo_snapshot.region" || true)"
GEO_SNAPSHOT_PREFIX="$(config_get_optional "${INSTALL_CONFIG}" "install.geo_snapshot.prefix" || true)"
GEO_SNAPSHOT_CREDENTIALS_FILE="$(config_get_optional "${INSTALL_CONFIG}" "install.geo_snapshot.credentials_file" || true)"
if [[ -n "${GEO_SNAPSHOT_ENABLED}" && "${GEO_SNAPSHOT_ENABLED}" != "true" && "${GEO_SNAPSHOT_ENABLED}" != "false" && "${GEO_SNAPSHOT_ENABLED}" != "1" && "${GEO_SNAPSHOT_ENABLED}" != "0" ]]; then
  fail "install.geo_snapshot.enabled must be true or false"
fi
if [[ -n "${GEO_SNAPSHOT_ENDPOINT}" || -n "${GEO_SNAPSHOT_BUCKET}" || -n "${GEO_SNAPSHOT_REGION}" || -n "${GEO_SNAPSHOT_PREFIX}" || -n "${GEO_SNAPSHOT_CREDENTIALS_FILE}" || "${GEO_SNAPSHOT_ENABLED}" == "true" || "${GEO_SNAPSHOT_ENABLED}" == "1" ]]; then
  [[ "${GEO_SNAPSHOT_ENABLED}" == "true" || "${GEO_SNAPSHOT_ENABLED}" == "1" ]] || fail "install.geo_snapshot.enabled must be true when Geo snapshot settings are supplied"
  [[ "${GEO_SNAPSHOT_ENDPOINT}" =~ ^https?://[^[:space:]]+$ ]] || fail "install.geo_snapshot.endpoint must be an absolute http(s) URL"
  [[ -n "${GEO_SNAPSHOT_BUCKET}" ]] || fail "install.geo_snapshot.bucket is required when snapshots are enabled"
  [[ -n "${GEO_SNAPSHOT_REGION}" ]] || fail "install.geo_snapshot.region is required when snapshots are enabled"
  [[ -n "${GEO_SNAPSHOT_CREDENTIALS_FILE}" ]] || fail "install.geo_snapshot.credentials_file is required when snapshots are enabled"
  [[ "${GEO_SNAPSHOT_CREDENTIALS_FILE}" == /* ]] || fail "install.geo_snapshot.credentials_file must be an absolute path on this devhost"
  [[ -f "${GEO_SNAPSHOT_CREDENTIALS_FILE}" ]] || fail "Geo snapshot credentials file not found: ${GEO_SNAPSHOT_CREDENTIALS_FILE}"
fi
if [[ -n "${TLS_TERMINATION}" && "${TLS_TERMINATION}" != "traefik" && "${TLS_TERMINATION}" != "cloudflare" ]]; then
  fail "install.tls_termination must be traefik or cloudflare"
fi
if [[ -n "${TLS_CERT_FILE}" || -n "${TLS_KEY_FILE}" ]]; then
  [[ -n "${TLS_CERT_FILE}" && -n "${TLS_KEY_FILE}" ]] || fail "install.tls_cert_file and install.tls_key_file must be supplied together"
  [[ "${TLS_CERT_FILE}" == /* ]] || fail "install.tls_cert_file must be an absolute path on this devhost"
  [[ "${TLS_KEY_FILE}" == /* ]] || fail "install.tls_key_file must be an absolute path on this devhost"
  [[ "${TLS_TERMINATION}" != "cloudflare" ]] || fail "install.tls_cert_file/install.tls_key_file are for direct Traefik TLS; omit them with cloudflare termination"
  [[ -f "${TLS_CERT_FILE}" ]] || fail "install.tls_cert_file not found: ${TLS_CERT_FILE}"
  [[ -f "${TLS_KEY_FILE}" ]] || fail "install.tls_key_file not found: ${TLS_KEY_FILE}"
  python3 - "${TLS_KEY_FILE}" <<'PY'
import os
import stat
import sys

path = sys.argv[1]
mode = stat.S_IMODE(os.stat(path).st_mode)
if mode & 0o077:
    raise SystemExit(f"install.tls_key_file must not be group/world accessible (mode {mode:04o})")
PY
fi
for protected_file in "${CHANNEL_INTEGRATION_RUNTIME_FILE}" "${CLOUDFLARE_TUNNEL_TOKEN_FILE}" "${GEO_SNAPSHOT_CREDENTIALS_FILE}"; do
  [[ -z "${protected_file}" ]] && continue
  [[ "${protected_file}" == /* ]] || fail "protected install files must use absolute devhost paths"
  [[ -f "${protected_file}" ]] || fail "protected install file not found: ${protected_file}"
  python3 - "${protected_file}" <<'PY'
import os
import stat
import sys

path = sys.argv[1]
mode = stat.S_IMODE(os.stat(path).st_mode)
if mode & 0o077:
    raise SystemExit(f"protected install file must not be group/world accessible (mode {mode:04o})")
PY
done
resolve_install_extra_tls_sans "${INSTALL_CONFIG}"
append_cluster_alias_tls_sans

# Image-pull registry settings are resolved after the target receipt selects
# the lifecycle operation. An upgrade must not require fresh registry
# credentials because it preserves the target's existing K3s configuration.
IMAGE_PULL_REGISTRY=""
IMAGE_PULL_USERNAME_ENV=""
IMAGE_PULL_TOKEN_ENV=""
IMAGE_PULL_TLS_VERIFY_ENV=""
IMAGE_PULL_USERNAME=""
IMAGE_PULL_TOKEN=""
IMAGE_PULL_TLS_VERIFY=""
IMAGE_PULL_PRESERVE_ENV=""

OUT_DIR="$(config_get_optional "${INSTALL_CONFIG}" "install.bundle_download_dir" || true)"
OUT_DIR="$(printf '%s' "${OUT_DIR}" | tr -d '[:space:]')"
if [[ -z "${OUT_DIR}" ]]; then
  OUT_DIR="/tmp/appliance-${RELEASE_VERSION}"
fi

if [[ -z "${RUN_DIR}" ]]; then
  RUN_DIR="$(default_release_run_dir)"
fi
ensure_release_run_dirs "${RUN_DIR}"
install_log="${RUN_DIR}/logs/target-public-install.log"
CANDIDATE_RELEASE_ID=""
if [[ -f "${RUN_DIR}/metadata/build-publish.json" ]]; then
  CANDIDATE_RELEASE_ID="$(python3 - "${RUN_DIR}/metadata/build-publish.json" <<'PY'
import json
import sys
from pathlib import Path
try:
    value = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8")).get("releaseId", "")
except (OSError, ValueError):
    value = ""
print(str(value or "").strip())
PY
)"
fi
BUNDLE_EXPORT_DIR=""
REMOTE_BUNDLE_ROOT=""
if [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
  if [[ -n "${PORTABLE_RECOVERY_PATH}" ]]; then
    recovery_export="$(config_get_optional "${INSTALL_CONFIG}" "install.recovery_bundle_export_dir" || true)"
    [[ "${recovery_export}" == /* ]] || fail "portable recovery with devhost_scp requires install.recovery_bundle_export_dir"
    BUNDLE_EXPORT_DIR="$(resolve_target_bundle_export_dir "${RUN_DIR}" "${recovery_export}")"
  else
    BUNDLE_EXPORT_DIR="$(resolve_target_bundle_export_dir "${RUN_DIR}")"
  fi
  REMOTE_BUNDLE_ROOT="$(target_bundle_remote_root "${RELEASE_VERSION}" "${RUN_DIR}")"
  # Keep downloads and extraction beside the copied export so one cleanup
  # removes the complete temporary bundle footprint from the target.
  OUT_DIR="${REMOTE_BUNDLE_ROOT}/work"
fi

FORCE_ADOPT="$(config_get_optional "${INSTALL_CONFIG}" "install.force_adopt" || true)"
case "$(printf '%s' "${FORCE_ADOPT}" | tr '[:upper:]' '[:lower:]')" in
  ""|0|false|no|off) FORCE_ADOPT="0" ;;
  1|true|yes|on) FORCE_ADOPT="1" ;;
  *) fail "install.force_adopt must be a boolean" ;;
esac
[[ "${FORCE_ADOPT}" != "1" ]] || fail "install.force_adopt is not supported for the embedded-etcd product; use the explicit migration workflow"

BASE_URL=""
BEARER_TOKEN=""
TLS_INSECURE="0"

if [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
  BASE_URL="file://${REMOTE_BUNDLE_ROOT}"
else
  case "${BUNDLE_MODE}" in
    static_http)
      BASE_URL="$(resolve_static_http_base_url "${BUILD_PUBLISH_CONFIG}")"
      ;;
    appliance_files)
      BASE_URL="$(resolve_appliance_files_base_url "${BUILD_PUBLISH_CONFIG}")"
      token_env="$(bundle_store_get_optional "${BUILD_PUBLISH_CONFIG}" "token_env" || true)"
      if [[ -z "${token_env}" ]]; then
        token_env="DEV_REGISTRY_TOKEN"
      fi
      BEARER_TOKEN="$(resolve_secret "${token_env}" "Bundle store token (${token_env})")"
      tls_env="$(bundle_store_get_optional "${BUILD_PUBLISH_CONFIG}" "tls_verify_env" || true)"
      if [[ -z "${tls_env}" ]]; then
        tls_env="DEV_REGISTRY_TLS_VERIFY"
      fi
      tls_verify="$(resolve_env_value "${tls_env}" "Bundle store TLS verify (${tls_env})")"
      case "$(printf '%s' "${tls_verify}" | tr '[:upper:]' '[:lower:]')" in
        0|false|no|off) TLS_INSECURE="1" ;;
        *) TLS_INSECURE="0" ;;
      esac
      ;;
    *)
      fail "unsupported bundle_store.mode: ${BUNDLE_MODE}"
      ;;
  esac
fi

if [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
  HELPER_URL="devhost-scp://${REMOTE_BUNDLE_ROOT}"
else
  HELPER_URL="${BASE_URL}/${PATH_PREFIX}/${RELEASE_VERSION}/${RELEASE_ARCH}/install-release.sh"
fi
SCRIPT_PATH="/tmp/install-release-${RELEASE_VERSION}.sh"
LOCAL_HELPER="$(skill_release_repo_root "${SCRIPT_DIR}")/scripts/install-release.sh"
[[ -f "${LOCAL_HELPER}" ]] || fail "local install helper missing: ${LOCAL_HELPER}"
CHANNEL_INTEGRATION_RUNTIME_REMOTE="/tmp/zon-channel-integration-runtime-${RELEASE_VERSION}.json"
GEO_SNAPSHOT_CREDENTIALS_REMOTE="/tmp/zon-geo-snapshot-credentials-${RELEASE_VERSION}.json"
TLS_CERT_REMOTE="/tmp/zon-tls-cert-${RELEASE_VERSION}.pem"
TLS_KEY_REMOTE="/tmp/zon-tls-key-${RELEASE_VERSION}.pem"

EMBEDDED_ETCD_OPERATION=""
APPLICATION_ONLY_REFRESH="0"
CLUSTER_INVENTORY_LOCAL=""
CLUSTER_INVENTORY_REMOTE=""
EMBEDDED_ETCD_OPERATION="stage"
CLUSTER_INVENTORY_LOCAL="${RUN_DIR}/metadata/embedded-etcd-inventory.json"
CLUSTER_INVENTORY_REMOTE="/tmp/appliance-embedded-etcd-inventory-${RELEASE_VERSION}.json"
write_embedded_etcd_inventory "${CLUSTER_INVENTORY_LOCAL}"
RECOVERY_RUN_ID="$(basename "${RUN_DIR}" | tr -cd 'A-Za-z0-9._-')"
[[ -n "${RECOVERY_RUN_ID}" ]] || fail "could not derive a safe recovery run identifier"
RECOVERY_SET_LOCAL="${RUN_DIR}/recovery-set"
RECOVERY_SET_REMOTE="/var/lib/zon/recovery/clean-reinstall-${RELEASE_VERSION}-${RECOVERY_RUN_ID}"
RECOVERY_SET_TRANSFER_REMOTE="/tmp/zon-recovery-set-${RELEASE_VERSION}-${RECOVERY_RUN_ID}"
RECOVERY_SET_PARENT_REMOTE="$(dirname "${RECOVERY_SET_REMOTE}")"
CLEAN_REINSTALL_RECOVERY_METADATA="${RUN_DIR}/metadata/clean-reinstall-recovery.json"
PENDING_RECOVERY_RESUMED="false"

log "target-host=${TARGET_HOST} cluster-kind=${TARGET_CLUSTER_KIND} advertised-node=${BOOTSTRAP_NODE_NAME}"
log "bundle-transport=${BUNDLE_TRANSPORT}"
log "helper-url=${HELPER_URL} (bundle artifacts); lab uses local helper ${LOCAL_HELPER}"
log "appliance-name=${APPLIANCE_NAME} profile=${APPLIANCE_PROFILE} dns-zone=${DNS_ZONE}"
if [[ -n "${EXTRA_TLS_SANS}" ]]; then
  log "extra-tls-sans=${EXTRA_TLS_SANS}"
fi
if [[ -n "${AUTH_SERVICE_OTP_DELIVERY_MODE}" ]]; then
  log "auth-service-otp-delivery-mode=${AUTH_SERVICE_OTP_DELIVERY_MODE}"
fi
if [[ -n "${PUBLIC_ORIGIN}" ]]; then
  log "public-origin=${PUBLIC_ORIGIN}"
fi
for audience in PROVIDER OPERATOR; do
  origin_name="${audience}_ORIGIN"
  [[ -z "${!origin_name}" ]] || log "$(printf %s "${audience}" | tr '[:upper:]' '[:lower:]')-origin=${!origin_name}"
done
if [[ -n "${CHANNEL_INTEGRATION_ORIGIN}" ]]; then
  log "channel-integration-origin=${CHANNEL_INTEGRATION_ORIGIN}"
fi
if [[ -n "${TLS_TERMINATION}" ]]; then
  log "tls-termination=${TLS_TERMINATION}"
fi
if [[ "${GEO_SNAPSHOT_ENABLED}" == "true" || "${GEO_SNAPSHOT_ENABLED}" == "1" ]]; then
  log "geo-snapshot=enabled endpoint=${GEO_SNAPSHOT_ENDPOINT} bucket=${GEO_SNAPSHOT_BUCKET} region=${GEO_SNAPSHOT_REGION} prefix=${GEO_SNAPSHOT_PREFIX:-geo/zones}"
fi

target_sudo_password="$(resolve_secret "APPLIANCE_TARGET_SUDO_PASSWORD" "Target host sudo password")"
quoted_sudo_password="$(shell_quote "${target_sudo_password}")"

bundle_staged="0"
recovery_zonctl_path="/usr/local/bin/zonctl"

stage_bundle_for_target() {
  [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]] || return 0
  [[ "${bundle_staged}" == "1" ]] && return 0
  log "copying validated bundle export to ${TARGET_HOST}:${REMOTE_BUNDLE_ROOT}/"
  if ! stage_target_bundle_export "${BUNDLE_EXPORT_DIR}" "${TARGET_HOST}" "${REMOTE_BUNDLE_ROOT}" "${RELEASE_VERSION}" "${RELEASE_ARCH}" "${target_sudo_password}"; then
    cleanup_target_bundle_export "${TARGET_HOST}" "${REMOTE_BUNDLE_ROOT}" "${target_sudo_password}" >/dev/null 2>&1 || true
    fail "could not copy validated bundle export to ${TARGET_HOST}"
  fi
  bundle_staged="1"
  trap 'if [[ "${bundle_staged:-0}" == 1 ]]; then cleanup_target_bundle_export "${TARGET_HOST}" "${REMOTE_BUNDLE_ROOT}" "${target_sudo_password}" >/dev/null 2>&1 || true; fi' EXIT
}

prepare_recovery_zonctl() {
  [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]] || return 0
  stage_bundle_for_target

  local foundation_archive_local=""
  local foundation_archive_count=""
  local foundation_archive_name=""
  local foundation_dirname=""
  local remote_archive=""
  local remote_tool_dir=""
  local remote_tool=""
  local prepare_cmd=""

  foundation_archive_count="$(find "${BUNDLE_EXPORT_DIR}" -maxdepth 1 -type f -name '*-foundation-*.tar.gz' -print | wc -l | tr -d '[:space:]')"
  [[ "${foundation_archive_count}" == "1" ]] || fail "devhost_scp requires exactly one foundation pack archive for recovery compatibility"
  foundation_archive_local="$(find "${BUNDLE_EXPORT_DIR}" -maxdepth 1 -type f -name '*-foundation-*.tar.gz' -print | LC_ALL=C sort | sed -n '1p')"
  foundation_archive_name="${foundation_archive_local##*/}"
  foundation_dirname="appliance-${RELEASE_VERSION}-foundation"
  remote_archive="${REMOTE_BUNDLE_ROOT}/appliance/${RELEASE_VERSION}/${RELEASE_ARCH}/${foundation_archive_name}"
  remote_tool_dir="${REMOTE_BUNDLE_ROOT}/recovery-zonctl"
  remote_tool="${remote_tool_dir}/zonctl"
  prepare_cmd="set -euo pipefail
test -f $(shell_quote "${remote_archive}")
mkdir -p $(shell_quote "${remote_tool_dir}")
tar -C $(shell_quote "${remote_tool_dir}") -xzf $(shell_quote "${remote_archive}") --strip-components=1 $(shell_quote "${foundation_dirname}/zonctl") $(shell_quote "${foundation_dirname}/bin/zonctl-real")
chmod 0755 $(shell_quote "${remote_tool}") $(shell_quote "${remote_tool_dir}/bin/zonctl-real")
test -x $(shell_quote "${remote_tool}")
help_output=\"\$($(shell_quote "${remote_tool}") backup --help 2>&1 || true)\"
printf '%s\\n' \"\$help_output\" | grep -F -- 'recovery-data-only' >/dev/null"
  if ! run_ssh_captured "${TARGET_BOOTSTRAP_HOST}" "${RUN_DIR}/logs/target-clean-reinstall-zonctl-stage.log" "${prepare_cmd}"; then
    fail "signed bundle zonctl does not provide the clean-reinstall recovery capability"
  fi
  recovery_zonctl_path="${remote_tool}"
}

discover_pending_clean_recovery() {
  # Directory names are only a candidate index. The manifest, every declared
  # checksum, and the copied installed receipt must all agree before a retry
  # can reuse a recovery set.
  local pending_recovery_log="${RUN_DIR}/logs/target-clean-reinstall-recovery-discovery.log"
  local recovery_discovery_python=""
  local release_version_q=""
  local pending_recovery_cmd=""
  local pending_recovery_path=""
  recovery_discovery_python='import hashlib,json,pathlib,sys
v=sys.argv[1]
root=pathlib.Path("/var/lib/zon/recovery")
state_root=pathlib.Path("/var/lib/zon/state")
try:
    current=json.loads((state_root/"installed-state.json").read_text(encoding="utf-8")) if (state_root/"installed-state.json").is_file() else {}
    bootstrap=json.loads((state_root/"cluster-bootstrap-state.json").read_text(encoding="utf-8")) if (state_root/"cluster-bootstrap-state.json").is_file() else {}
except (OSError,TypeError,ValueError):
    current,bootstrap={},{}
if current.get("installedVersion")==v and bootstrap.get("phase")=="finalized":
    print("{}")
    raise SystemExit(0)
def digest(path):
    h=hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda:f.read(1024*1024),b""):
            h.update(chunk)
    return h.hexdigest()
def valid(path):
    try:
        manifest=json.loads((path/"manifest.json").read_text(encoding="utf-8"))
        if manifest.get("format")!="zon.recovery-set/v1" or manifest.get("platformVersion")!=v:
            return False
        entries=[manifest["database"]]+manifest.get("artifacts",[])
        if manifest.get("configurationArchive"):
            entries.append({"path":manifest["configurationArchive"],"sha256":manifest.get("configurationSha256","")})
        for entry in entries:
            relative=pathlib.PurePosixPath(str(entry.get("path", "")))
            if not entry.get("path") or relative.is_absolute() or ".." in relative.parts:
                return False
            artifact=path.joinpath(*relative.parts)
            if artifact.is_symlink() or not artifact.is_file() or digest(artifact)!=entry.get("sha256"):
                return False
        receipt=json.loads((path/"installed-state.json").read_text(encoding="utf-8"))
        return receipt.get("installedVersion")==v
    except (OSError,KeyError,TypeError,ValueError):
        return False
candidates=[path for path in root.glob("clean-reinstall-"+v+"-*") if path.is_dir() and valid(path)]
if candidates:
    candidate=max(candidates,key=lambda path:path.name)
    receipt=json.loads((candidate/"installed-state.json").read_text(encoding="utf-8"))
    print(json.dumps({"path":str(candidate),"installedDeployment":receipt.get("deployment")}))
else:
    print("{}")'
  release_version_q="$(shell_quote "${RELEASE_VERSION}")"
  pending_recovery_cmd="set -euo pipefail
printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' python3 -c $(shell_quote "${recovery_discovery_python}") ${release_version_q}"
  if ! run_ssh_captured "${TARGET_BOOTSTRAP_HOST}" "${pending_recovery_log}" "${pending_recovery_cmd}"; then
    fail "could not inspect pending clean-reinstall recovery sets; no lifecycle operation selected"
  fi
  pending_recovery_path="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("path",""))' < "${pending_recovery_log}")"
  if [[ "${pending_recovery_path}" == "/var/lib/zon/recovery/clean-reinstall-${RELEASE_VERSION}-"* ]]; then
    RECOVERY_SET_REMOTE="${pending_recovery_path}"
    DEPLOYMENT_CONFIG_JSON="$(deployment_config_for_receipt "${DEPLOYMENT_CONFIG_JSON}" "${pending_recovery_log}")" || fail "invalid pending recovery deployment receipt"
    PENDING_RECOVERY_RESUMED="true"
    python3 - "${CLEAN_REINSTALL_RECOVERY_METADATA}" "${RELEASE_VERSION}" "${RECOVERY_SET_REMOTE}" <<'PY'
import json
import sys
from pathlib import Path

out_path, release_version, recovery_path = sys.argv[1:]
Path(out_path).parent.mkdir(parents=True, exist_ok=True)
Path(out_path).write_text(
    json.dumps(
        {
            "mode": "resume-pending-recovery-set",
            "releaseVersion": release_version,
            "remotePath": recovery_path,
        },
        indent=2,
        sort_keys=True,
    )
    + "\n",
    encoding="utf-8",
)
PY
    log "resuming pending clean-reinstall recovery set at ${RECOVERY_SET_REMOTE}; no second backup or reset will be attempted"
    return 0
  fi
  return 1
}

run_clean_reinstall_recovery() {
  # Prefer a complete protected recovery set whenever one exists. This makes
  # retries deterministic even if the prior run removed installed-state before
  # failing during coordinated finalization.
  if bool_true "${PENDING_RECOVERY_RESUMED}"; then
    return 0
  fi
  if discover_pending_clean_recovery; then
    return 0
  fi
  # A previous retry may have recorded a recovery path that was consumed or
  # removed during reset/finalization. Discovery is authoritative; never let
  # stale metadata override the fresh recovery set created below.
  rm -f -- "${CLEAN_REINSTALL_RECOVERY_METADATA}"
  [[ -n "${TARGET_INSTALLED_VERSION}" ]] || fail "--clean-reinstall-preserve-data requires an existing installed embedded-etcd receipt or a complete pending recovery set from a prior failed clean reinstall"
  [[ "${TARGET_INSTALLED_VERSION}" == "${RELEASE_VERSION}" ]] || fail "--clean-reinstall-preserve-data requires the incoming bundle version (${RELEASE_VERSION}) to match the installed version (${TARGET_INSTALLED_VERSION}); use a normal coordinated upgrade for a version change"
  [[ ! -e "${RECOVERY_SET_LOCAL}" ]] || fail "recovery-set destination already exists: ${RECOVERY_SET_LOCAL}"
  mkdir -p "${RECOVERY_SET_LOCAL}"
  chmod 0700 "${RECOVERY_SET_LOCAL}"
  log "creating and verifying a PostgreSQL/blob recovery set before reset"
  if [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
    # The target may still have a zonctl from a release predating
    # --recovery-data-only. Use the already validated, signed foundation pack
    # that this run will install, without replacing the target's command yet.
    prepare_recovery_zonctl
  else
    recovery_capability_cmd="set -euo pipefail
help_output=\"\$(printf '%s\\\\n' ${quoted_sudo_password} | sudo -S -p '' /usr/local/bin/zonctl backup --help 2>&1 || true)\"
printf '%s\\n' \"\$help_output\" | grep -F -- 'recovery-data-only' >/dev/null"
    if ! run_ssh_captured "${TARGET_BOOTSTRAP_HOST}" "${RUN_DIR}/logs/target-clean-reinstall-zonctl-capability.log" "${recovery_capability_cmd}"; then
      fail "target zonctl is too old for --clean-reinstall-preserve-data; run a normal signed upgrade first"
    fi
  fi
  scp -q "${CLUSTER_INVENTORY_LOCAL}" "${TARGET_BOOTSTRAP_HOST}:${CLUSTER_INVENTORY_REMOTE}"
  recovery_backup_cmd="set -euo pipefail
if printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' test -e $(shell_quote "${RECOVERY_SET_TRANSFER_REMOTE}"); then echo 'clean reinstall recovery transfer destination already exists' >&2; exit 2; fi
printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' $(shell_quote "${recovery_zonctl_path}") backup --output json --node-name $(shell_quote "${BOOTSTRAP_NODE_NAME}") --cluster-inventory $(shell_quote "${CLUSTER_INVENTORY_REMOTE}") --recovery-set $(shell_quote "${RECOVERY_SET_TRANSFER_REMOTE}") --recovery-data-only
printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' chown -R \"\$(id -un):\$(id -gn)\" $(shell_quote "${RECOVERY_SET_TRANSFER_REMOTE}")
printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' chmod -R u=rwX,go= $(shell_quote "${RECOVERY_SET_TRANSFER_REMOTE}")"
  if ! run_ssh_captured "${TARGET_BOOTSTRAP_HOST}" "${RUN_DIR}/logs/target-clean-reinstall-recovery.log" "${recovery_backup_cmd}"; then
    run_ssh_captured "${TARGET_BOOTSTRAP_HOST}" "${RUN_DIR}/logs/target-clean-reinstall-recovery-transfer-cleanup.log" "printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' rm -rf -- $(shell_quote "${RECOVERY_SET_TRANSFER_REMOTE}")" >/dev/null 2>&1 || true
    fail "could not create the verified target recovery set; no reset was attempted"
  fi
  if ! scp -q -r "${TARGET_BOOTSTRAP_HOST}:${RECOVERY_SET_TRANSFER_REMOTE}/." "${RECOVERY_SET_LOCAL}/"; then
    run_ssh_captured "${TARGET_BOOTSTRAP_HOST}" "${RUN_DIR}/logs/target-clean-reinstall-recovery-transfer-cleanup.log" "printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' rm -rf -- $(shell_quote "${RECOVERY_SET_TRANSFER_REMOTE}")" >/dev/null 2>&1 || true
    fail "could not copy the verified target recovery set; no reset was attempted"
  fi
  if [[ ! -f "${RECOVERY_SET_LOCAL}/manifest.json" ]]; then
    run_ssh_captured "${TARGET_BOOTSTRAP_HOST}" "${RUN_DIR}/logs/target-clean-reinstall-recovery-transfer-cleanup.log" "printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' rm -rf -- $(shell_quote "${RECOVERY_SET_TRANSFER_REMOTE}")" >/dev/null 2>&1 || true
    fail "target recovery set copy is missing manifest.json; no reset was attempted"
  fi
  recovery_finalize_cmd="set -euo pipefail
printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' install -d -m 0700 -o root -g root $(shell_quote "${RECOVERY_SET_PARENT_REMOTE}")
if printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' test -e $(shell_quote "${RECOVERY_SET_REMOTE}"); then echo 'clean reinstall recovery destination already exists' >&2; exit 2; fi
printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' mv -- $(shell_quote "${RECOVERY_SET_TRANSFER_REMOTE}") $(shell_quote "${RECOVERY_SET_REMOTE}")
printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' chown -R root:root $(shell_quote "${RECOVERY_SET_REMOTE}")
printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' chmod -R u=rwX,go= $(shell_quote "${RECOVERY_SET_REMOTE}")"
  if ! run_ssh_captured "${TARGET_BOOTSTRAP_HOST}" "${RUN_DIR}/logs/target-clean-reinstall-recovery-finalize.log" "${recovery_finalize_cmd}"; then
    fail "could not protect the verified target recovery set; no reset was attempted"
  fi
  snapshot_newline_list "${TARGET_PEER_SERVER_ALIASES:-}" recovery_peers
  for alias in "${recovery_peers[@]:-}" "${TARGET_BOOTSTRAP_HOST}"; do
    [[ -n "${alias}" ]] || continue
    node_name="$(target_node_name_for_alias "${alias}")"
    if [[ "${alias}" != "${TARGET_BOOTSTRAP_HOST}" ]]; then
      stage_remote="/tmp/zon-recovery-set-${RELEASE_VERSION}-${RECOVERY_RUN_ID}"
      copy_prepare_cmd="set -euo pipefail; test ! -e $(shell_quote "${RECOVERY_SET_REMOTE}"); mkdir -p $(shell_quote "${stage_remote}")"
      if ! run_ssh_captured "${alias}" "${RUN_DIR}/logs/target-clean-reinstall-copy-${node_name}.log" "${copy_prepare_cmd}"; then
        fail "could not prepare recovery-set staging on ${alias}"
      fi
      scp -q -r "${RECOVERY_SET_LOCAL}/." "${alias}:${stage_remote}/"
      copy_finalize_cmd="set -euo pipefail; printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' install -d -m 0700 -o root -g root $(shell_quote "$(dirname "${RECOVERY_SET_REMOTE}")"); printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' mv -- $(shell_quote "${stage_remote}") $(shell_quote "${RECOVERY_SET_REMOTE}"); printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' chown -R \"\$(id -un):\$(id -gn)\" $(shell_quote "${RECOVERY_SET_REMOTE}"); printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' chmod -R u=rwX,go= $(shell_quote "${RECOVERY_SET_REMOTE}")"
      if ! run_ssh_captured "${alias}" "${RUN_DIR}/logs/target-clean-reinstall-copy-finalize-${node_name}.log" "${copy_finalize_cmd}"; then
        fail "could not install recovery set on ${alias}"
      fi
    fi
    log "resetting ${alias} after verified recovery set creation"
    reset_cmd="set -euo pipefail; printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' /usr/local/bin/zonctl factory-reset --output json --confirm clean-reinstall-preserve-data --acknowledge-data-loss --recovery-set $(shell_quote "${RECOVERY_SET_REMOTE}")"
    if ! run_ssh_captured "${alias}" "${RUN_DIR}/logs/target-clean-reinstall-reset-${node_name}.log" "${reset_cmd}"; then
      fail "clean reinstall reset failed on ${alias}; the verified recovery set remains available at ${RECOVERY_SET_REMOTE}"
    fi
  done
  log "verified recovery set captured at ${RECOVERY_SET_LOCAL}; continuing with clean embedded-etcd lifecycle"
}

# Read only the durable receipt to select the lifecycle path. The signed
# zonctl bundle remains authoritative for ownership and compatibility checks.
target_upgrade_probe_log="${RUN_DIR}/logs/target-upgrade-probe.log"
TARGET_INSTALLED_VERSION=""
TARGET_INSTALLED_RELEASE_ID=""
target_bootstrap_phase=""
TARGET_ZONCTL_PRESENT="false"
run_clean_reinstall_discard_data() {
  if [[ -z "${TARGET_INSTALLED_VERSION}" && "${TARGET_ZONCTL_PRESENT}" != "true" && -z "${target_bootstrap_phase}" ]]; then
    log "target is already clean; proceeding with fresh install for clean-reinstall-discard-data"
    return 0
  fi
  [[ -n "${TARGET_ZONCTL_PRESENT}" && "${TARGET_ZONCTL_PRESENT}" == "true" ]] || fail "--clean-reinstall-discard-data found an incomplete target without zonctl; inspect the target before retrying"
  stage_bundle_for_target
  snapshot_newline_list "${TARGET_PEER_SERVER_ALIASES:-}" reset_peers
  for alias in "${reset_peers[@]:-}" "${TARGET_BOOTSTRAP_HOST}"; do
    [[ -n "${alias}" ]] || continue
    node_name="$(target_node_name_for_alias "${alias}")"
    log "discarding appliance data and resetting ${alias}"
    reset_cmd="set -euo pipefail; printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' /usr/local/bin/zonctl factory-reset --output json --confirm clean-reinstall-discard-data --acknowledge-data-loss --force-data-loss"
    if ! run_ssh_captured "${alias}" "${RUN_DIR}/logs/target-clean-reinstall-discard-reset-${node_name}.log" "${reset_cmd}"; then
      fail "clean reinstall data-discard reset failed on ${alias}"
    fi
  done
  log "appliance data discarded after explicit clean-reinstall-discard-data request"
}

if probe_target_release_state "${TARGET_HOST}" "${target_upgrade_probe_log}" "${target_sudo_password}"; then
  target_installed_version="$(python3 - "${target_upgrade_probe_log}" <<'PY'
import json
import sys
from pathlib import Path
try:
    data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
except (OSError, ValueError):
    data = {}
print(str(data.get("installedVersion", "") or "").strip())
PY
)"
  target_installed_release_id="$(python3 - "${target_upgrade_probe_log}" <<'PY'
import json
import sys
from pathlib import Path
try:
    data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
except (OSError, ValueError):
    data = {}
print(str(data.get("installedReleaseId", "") or "").strip())
PY
)"
  target_bootstrap_phase="$(python3 - "${target_upgrade_probe_log}" <<'PY'
import json
import sys
from pathlib import Path
try:
    data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
except (OSError, ValueError):
    data = {}
print(str(data.get("bootstrapPhase", "") or "").strip())
PY
)"
  target_finalization_interrupted="$(python3 -c 'import json, sys; print("true" if json.load(sys.stdin).get("finalizationInterrupted") else "false")' < "${target_upgrade_probe_log}")"
  target_zonctl_present="$(python3 - "${target_upgrade_probe_log}" <<'PY'
import json
import sys
from pathlib import Path
try:
    data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
except (OSError, ValueError):
    data = {}
print("true" if data.get("zonctlPresent") else "false")
PY
)"
  target_deployment_changed="$(python3 - "${target_upgrade_probe_log}" "${DEPLOYMENT_CONFIG_JSON}" <<'PYCONFIG'
import json
import sys
from pathlib import Path
receipt = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
requested = json.loads(sys.argv[2]) if sys.argv[2] else None
print("true" if receipt.get("haMigrationPending") or
      (requested is not None and requested != (receipt.get("installedDeployment") or {})) else "false")
PYCONFIG
)"
  if ! bool_true "${CLEAN_REINSTALL_DISCARD_DATA}"; then
    DEPLOYMENT_CONFIG_JSON="$(deployment_config_for_receipt "${DEPLOYMENT_CONFIG_JSON}" "${target_upgrade_probe_log}")" || fail "invalid installed deployment receipt"
  fi
  target_recovery_pending="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("recoveryPending") else "false")' < "${target_upgrade_probe_log}")"
  target_migration_pending="$(python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("haMigrationPending") else "false")' < "${target_upgrade_probe_log}")"
  [[ "${target_recovery_pending}" != "true" ]] || fail "target has a pending recovery operation; resume it with zonctl before running a release"
  if [[ "${target_migration_pending}" == "true" ]] && { bool_true "${CLEAN_REINSTALL_DISCARD_DATA}" || bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}"; }; then
    fail "target has a pending infrastructure migration; resume the coordinated upgrade before clean reinstall"
  fi
  target_clustered_storage="$(python3 -c 'import json,sys; receipt=json.load(sys.stdin); d=receipt.get("installedDeployment") or {}; print("true" if d.get("messaging") or d.get("blob_storage") or receipt.get("preparedInfrastructurePolicy") else "false")' < "${target_upgrade_probe_log}")"
  TARGET_INSTALLED_VERSION="${target_installed_version}"
  TARGET_INSTALLED_RELEASE_ID="${target_installed_release_id}"
  TARGET_ZONCTL_PRESENT="${target_zonctl_present}"
  if bool_true "${CLEAN_REINSTALL_DISCARD_DATA}" || bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}"; then
    [[ "${target_clustered_storage}" != "true" ]] || fail "clustered infrastructure requires coordinated recovery or volume retirement before clean reinstall"
  fi
  if bool_true "${CLEAN_REINSTALL_DISCARD_DATA}"; then
    run_clean_reinstall_discard_data
    EMBEDDED_ETCD_OPERATION="stage"
    APPLICATION_ONLY_REFRESH="0"
  elif bool_true "${CLEAN_REINSTALL_PRESERVE_DATA}"; then
    if discover_pending_clean_recovery; then
      PENDING_RECOVERY_RESUMED="true"
    fi
    requested_clustered_storage="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]) if sys.argv[1] else {}; print("true" if d.get("messaging") or d.get("blob_storage") else "false")' "${DEPLOYMENT_CONFIG_JSON}")"
    [[ "${requested_clustered_storage}" != "true" ]] || fail "enable clustered infrastructure through the normal retained-data upgrade, rather than clean reinstall"
    run_clean_reinstall_recovery
    # factory-reset removes the bootstrap receipt and K3s. Recreate the
    # substrate first; the coordinator finalizes it afterwards and restores
    # the pending recovery set during that finalization.
    EMBEDDED_ETCD_OPERATION="stage"
    APPLICATION_ONLY_REFRESH="0"
  elif [[ "${target_bootstrap_phase}" == "server-ready" ]]; then
    APPLICATION_ONLY_REFRESH="0"
    if [[ -z "${target_installed_version}" ]]; then
      if discover_pending_clean_recovery; then
        fail "target has a verified pending recovery set; retry with --clean-reinstall-preserve-data"
      fi
      if [[ "${target_finalization_interrupted}" == "true" ]]; then
        # Finalization already passed the peer gate. zonctl can resume its own
        # journaled operation under the installer lock.
        EMBEDDED_ETCD_OPERATION="finalize"
        log "target has an interrupted fresh finalization; resuming the staged release"
      else
        # Re-enter stage so the coordinator can finish any pending peers.
        EMBEDDED_ETCD_OPERATION="stage"
        log "target has a server-ready fresh stage; resuming the staged release"
      fi
    else
      [[ "${target_installed_version}" == "${RELEASE_VERSION}" ]] || fail "target has a server-ready embedded-etcd stage for version ${target_installed_version}; complete or explicitly recover that staged operation before selecting a different release"
      EMBEDDED_ETCD_OPERATION="finalize"
      log "target has an installed receipt and server-ready bootstrap state; resuming coordinated finalization"
    fi
  elif [[ "${target_bootstrap_phase}" == "finalized" && -z "${target_installed_version}" ]]; then
    fail "target has a finalized embedded-etcd bootstrap receipt but no installed receipt; refusing to start a fresh install over an ambiguous appliance state"
  elif bool_true "${FORCE_APPLICATION_REFRESH}" && [[ -n "${target_installed_version}" ]]; then
    [[ "${target_installed_version}" == "${RELEASE_VERSION}" ]] ||
      fail "--force-application-refresh requires the installed version (${target_installed_version}) to match the bundle version (${RELEASE_VERSION}); use a normal signed upgrade for a version change"
    EMBEDDED_ETCD_OPERATION="upgrade"
    APPLICATION_ONLY_REFRESH="1"
    log "application refresh requested for installed release ${target_installed_version}; zonctl validates any deployment policy transition"
  elif [[ -n "${target_installed_version}" && ( "${target_deployment_changed}" == "true" || "${target_installed_version}" != "${RELEASE_VERSION}" || ( -n "${CANDIDATE_RELEASE_ID}" && "${target_installed_release_id}" != "${CANDIDATE_RELEASE_ID}" ) ) ]]; then
    EMBEDDED_ETCD_OPERATION="upgrade"
    if [[ "${target_installed_version}" != "${RELEASE_VERSION}" ]]; then
      log "target has release ${target_installed_version}; selecting coordinated upgrade to ${RELEASE_VERSION}"
    else
      log "target has release ${target_installed_version}/${target_installed_release_id}; incoming bundle is ${RELEASE_VERSION}/${CANDIDATE_RELEASE_ID}; selecting same-version refresh"
    fi
  else
    EMBEDDED_ETCD_OPERATION="stage"
    APPLICATION_ONLY_REFRESH="0"
    if [[ -n "${target_installed_version}" ]]; then
      log "target already has release ${target_installed_version}/${target_installed_release_id}; resuming idempotent stage/finalize"
    fi
  fi
else
  fail "could not read the target lifecycle receipts; no lifecycle operation selected"
fi

# A coordinated embedded-etcd upgrade must preserve the registry configuration
# already owned by K3s on the target. zonctl rejects an incoming registry
# override for this lifecycle operation, so do not export or patch one into
# the helper even when the install config is shared with a fresh install.
if [[ "${EMBEDDED_ETCD_OPERATION}" == "upgrade" ]]; then
  reject_removed_install_image_pull_literal_registry "${INSTALL_CONFIG}"
  log "embedded-etcd upgrade preserves the target image-pull registry; configured overrides are not applied"
  IMAGE_PULL_REGISTRY=""
  IMAGE_PULL_USERNAME_ENV=""
  IMAGE_PULL_TOKEN_ENV=""
  IMAGE_PULL_TLS_VERIFY_ENV=""
  IMAGE_PULL_USERNAME=""
  IMAGE_PULL_TOKEN=""
  IMAGE_PULL_TLS_VERIFY=""
  IMAGE_PULL_PRESERVE_ENV=""
else
  resolve_install_image_pull_registry "${INSTALL_CONFIG}"
  if [[ -n "${IMAGE_PULL_REGISTRY}" ]]; then
    log "image-pull-registry=${IMAGE_PULL_REGISTRY}"
  fi
fi

# Every enrolled server must have the same verified application images and
# workload log directories before the bootstrap node changes Deployments.
# Reuse the existing signed helper and transport; do not deliver runtime
# unrelated credentials or modify server membership on peers. A replicated
# ingress connector receives its explicitly configured, protected token.
if [[ "${EMBEDDED_ETCD_OPERATION}" == "upgrade" && -n "${TARGET_PEER_SERVER_ALIASES:-}" ]]; then
  peer_servers=()
  snapshot_newline_list "${TARGET_PEER_SERVER_ALIASES:-}" peer_servers
  for peer in "${peer_servers[@]}"; do
    peer_node="$(target_node_name_for_alias "${peer}")"
    peer_log="${RUN_DIR}/logs/target-application-preload-${peer_node}.log"
    if [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
      if ! stage_target_bundle_export "${BUNDLE_EXPORT_DIR}" "${peer}" "${REMOTE_BUNDLE_ROOT}" "${RELEASE_VERSION}" "${RELEASE_ARCH}" "${target_sudo_password}"; then
        cleanup_target_bundle_export "${peer}" "${REMOTE_BUNDLE_ROOT}" "${target_sudo_password}" >/dev/null 2>&1 || true
        fail "could not copy validated application bundle to ${peer}"
      fi
    fi
    if ! scp -q "${CLUSTER_INVENTORY_LOCAL}" "${peer}:${CLUSTER_INVENTORY_REMOTE}" || ! scp -q "${LOCAL_HELPER}" "${peer}:${SCRIPT_PATH}"; then
      if [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
        cleanup_target_bundle_export "${peer}" "${REMOTE_BUNDLE_ROOT}" "${target_sudo_password}" >/dev/null 2>&1 || true
      fi
      fail "could not transfer preload inputs to ${peer}"
    fi
    peer_env="$(append_env_assignments "" BASE_URL "${BASE_URL}" BEARER_TOKEN "${BEARER_TOKEN}" TLS_INSECURE "${TLS_INSECURE}" PRODUCT_VERSION "${RELEASE_VERSION}" PATH_PREFIX "${PATH_PREFIX}" DNS_ZONE "${DNS_ZONE}" OUT_DIR "${OUT_DIR}" NODE_NAME "${peer_node}" EMBEDDED_ETCD_OPERATION preload CLUSTER_INVENTORY_FILE "${CLUSTER_INVENTORY_REMOTE}" DEPLOYMENT_CONFIG_JSON "${DEPLOYMENT_CONFIG_JSON}" AUTH_SERVICE_OTP_DELIVERY_MODE "${AUTH_SERVICE_OTP_DELIVERY_MODE}" TLS_TERMINATION "${TLS_TERMINATION:-}")"
    peer_token=""
    if [[ -n "${CLOUDFLARE_TUNNEL_TOKEN_FILE:-}" ]] && (( $(deployment_ingress_replica_count "${DEPLOYMENT_CONFIG_JSON}" "${TARGET_SERVER_COUNT}") > 1 )); then
      peer_token="$(stage_cloudflare_token "${peer}" "${CLOUDFLARE_TUNNEL_TOKEN_FILE}")" || fail "could not provision protected tunnel token on ${peer}"
      peer_env="$(append_env_assignments "${peer_env}" CLOUDFLARE_TUNNEL_TOKEN_FILE "${peer_token}")"
    fi
    peer_cmd="set -euo pipefail; printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' env ${peer_env} bash $(shell_quote "${SCRIPT_PATH}") --appliance-name $(shell_quote "${APPLIANCE_NAME}") --appliance-profile $(shell_quote "${APPLIANCE_PROFILE}")"
    if [[ -n "${peer_token}" ]]; then
      peer_cmd="trap 'rm -f -- $(shell_quote "${peer_token}")' EXIT; ${peer_cmd}"
    fi
    log "preparing verified application images on ${peer}"
    if ! run_ssh_logged "${peer}" "${peer_log}" "${peer_cmd}"; then
      if [[ -n "${peer_token}" ]]; then ssh -q -T "${peer}" "rm -f -- $(shell_quote "${peer_token}")" </dev/null || true; fi
      if [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
        cleanup_target_bundle_export "${peer}" "${REMOTE_BUNDLE_ROOT}" "${target_sudo_password}" >/dev/null 2>&1 || true
      fi
      fail "application image preparation failed on ${peer}; see ${peer_log}"
    fi
    if [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
      cleanup_target_bundle_export "${peer}" "${REMOTE_BUNDLE_ROOT}" "${target_sudo_password}" || fail "could not remove temporary bundle export from ${peer}"
    fi
  done
fi

stage_bundle_for_target

# Fully concrete remote command: no permanent target env; sudo auth from this job only.
if [[ -n "${PORTABLE_RECOVERY_PATH}" && "${EMBEDDED_ETCD_OPERATION}" == "upgrade" ]]; then
  fail "portable recovery requires a fresh or interrupted recovery installation"
fi
BOOTSTRAP_MODE="fresh"
RECOVERY_SET_PATH=""
RECOVERY_KEY_PATH=""
RECOVERY_CONFIRM=""
if bool_true "${PENDING_RECOVERY_RESUMED}"; then
  BOOTSTRAP_MODE="restore-recovery-set"
  RECOVERY_SET_PATH="${RECOVERY_SET_REMOTE}"
  RECOVERY_CONFIRM="restore-recovery-set"
fi
if [[ -n "${PORTABLE_RECOVERY_PATH}" && "${EMBEDDED_ETCD_OPERATION}" == "finalize" ]]; then
  BOOTSTRAP_MODE="restore-recovery-set"
  RECOVERY_SET_PATH="${PORTABLE_RECOVERY_PATH}"
  RECOVERY_KEY_PATH="${PORTABLE_RECOVERY_KEY_FILE}"
  RECOVERY_CONFIRM="restore-recovery-set"
fi
image_pull_exports=""
sudo_preserve=""
if [[ -n "${IMAGE_PULL_REGISTRY}" ]]; then
  # Env *names* must be bare identifiers; only values are shell-quoted.
  image_pull_exports+="${IMAGE_PULL_USERNAME_ENV}=$(shell_quote "${IMAGE_PULL_USERNAME}") export ${IMAGE_PULL_USERNAME_ENV}; "
  image_pull_exports+="${IMAGE_PULL_TOKEN_ENV}=$(shell_quote "${IMAGE_PULL_TOKEN}") export ${IMAGE_PULL_TOKEN_ENV}; "
  if [[ -n "${IMAGE_PULL_TLS_VERIFY_ENV}" ]]; then
    image_pull_exports+="${IMAGE_PULL_TLS_VERIFY_ENV}=$(shell_quote "${IMAGE_PULL_TLS_VERIFY}") export ${IMAGE_PULL_TLS_VERIFY_ENV}; "
  fi
  sudo_preserve=" --preserve-env=$(shell_quote "${IMAGE_PULL_PRESERVE_ENV}")"
fi

bundle_failure_cleanup=""
if [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
  bundle_failure_cleanup="bundle_root=$(shell_quote "${REMOTE_BUNDLE_ROOT}"); bundle_sudo_password=$(shell_quote "${target_sudo_password}"); bundle_cleanup() { printf '%s\\n' \"\$bundle_sudo_password\" | sudo -S -p '' rm -rf -- \"\$bundle_root\"; };"
fi

CHANNEL_INTEGRATION_RUNTIME_PATCH=""
CLOUDFLARE_TUNNEL_TOKEN_PATCH=""
TLS_CERT_PATCH=""
TLS_KEY_PATCH=""
GEO_SNAPSHOT_CREDENTIALS_PATCH=""
if [[ -n "${CHANNEL_INTEGRATION_RUNTIME_FILE}" ]]; then
  CHANNEL_INTEGRATION_RUNTIME_PATCH="${CHANNEL_INTEGRATION_RUNTIME_REMOTE}"
fi
if [[ -n "${CLOUDFLARE_TUNNEL_TOKEN_FILE}" ]]; then
  log "uploading protected Cloudflare tunnel token to ${TARGET_HOST}"
  CLOUDFLARE_TUNNEL_TOKEN_PATCH="$(stage_cloudflare_token "${TARGET_HOST}" "${CLOUDFLARE_TUNNEL_TOKEN_FILE}")" || fail "could not provision protected tunnel token on ${TARGET_HOST}"
fi
if [[ -n "${TLS_CERT_FILE}" ]]; then
  TLS_CERT_PATCH="${TLS_CERT_REMOTE}"
  TLS_KEY_PATCH="${TLS_KEY_REMOTE}"
fi
if [[ -n "${GEO_SNAPSHOT_CREDENTIALS_FILE}" ]]; then
  GEO_SNAPSHOT_CREDENTIALS_PATCH="${GEO_SNAPSHOT_CREDENTIALS_REMOTE}"
fi
protected_cleanup_command=""
for remote_secret in "${CHANNEL_INTEGRATION_RUNTIME_PATCH}" "${CLOUDFLARE_TUNNEL_TOKEN_PATCH}" "${GEO_SNAPSHOT_CREDENTIALS_PATCH}" "${TLS_CERT_PATCH}" "${TLS_KEY_PATCH}"; do
  [[ -z "${remote_secret}" ]] && continue
  protected_cleanup_command+="rm -f -- $(shell_quote "${remote_secret}") >/dev/null 2>&1 || true; "
done
if [[ -n "${protected_cleanup_command}" ]]; then
  bundle_failure_cleanup+=" protected_cleanup() { ${protected_cleanup_command} }; trap 'status=\$?; if [[ \"\$status\" -ne 0 ]] && declare -F bundle_cleanup >/dev/null; then bundle_cleanup; fi; protected_cleanup; exit \"\$status\"' EXIT"
elif [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
  bundle_failure_cleanup+=" trap 'status=\$?; if [[ \"\$status\" -ne 0 ]]; then bundle_cleanup; fi; exit \"\$status\"' EXIT"
fi

log "uploading local install helper to ${TARGET_HOST}:${SCRIPT_PATH}"
scp -q "${LOCAL_HELPER}" "${TARGET_HOST}:${SCRIPT_PATH}"
if [[ -n "${CLUSTER_INVENTORY_LOCAL}" ]]; then
  log "uploading embedded-etcd inventory to ${TARGET_HOST}:${CLUSTER_INVENTORY_REMOTE}"
  scp -q "${CLUSTER_INVENTORY_LOCAL}" "${TARGET_HOST}:${CLUSTER_INVENTORY_REMOTE}"
fi
if [[ -n "${CHANNEL_INTEGRATION_RUNTIME_FILE}" ]]; then
  log "uploading protected channel integration runtime to ${TARGET_HOST}:${CHANNEL_INTEGRATION_RUNTIME_REMOTE}"
  scp -q "${CHANNEL_INTEGRATION_RUNTIME_FILE}" "${TARGET_HOST}:${CHANNEL_INTEGRATION_RUNTIME_REMOTE}"
  ssh -q -T "${TARGET_HOST}" "chmod 0600 $(shell_quote "${CHANNEL_INTEGRATION_RUNTIME_REMOTE}")"
fi
if [[ -n "${GEO_SNAPSHOT_CREDENTIALS_FILE}" ]]; then
  log "uploading protected Geo snapshot credentials to ${TARGET_HOST}:${GEO_SNAPSHOT_CREDENTIALS_REMOTE}"
  scp -q "${GEO_SNAPSHOT_CREDENTIALS_FILE}" "${TARGET_HOST}:${GEO_SNAPSHOT_CREDENTIALS_REMOTE}"
  ssh -q -T "${TARGET_HOST}" "chmod 0600 $(shell_quote "${GEO_SNAPSHOT_CREDENTIALS_REMOTE}")"
fi
if [[ -n "${TLS_CERT_FILE}" ]]; then
  log "uploading TLS certificate and key to ${TARGET_HOST}"
  scp -q "${TLS_CERT_FILE}" "${TARGET_HOST}:${TLS_CERT_REMOTE}"
  scp -q "${TLS_KEY_FILE}" "${TARGET_HOST}:${TLS_KEY_REMOTE}"
  ssh -q -T "${TARGET_HOST}" "chmod 0600 $(shell_quote "${TLS_CERT_REMOTE}") $(shell_quote "${TLS_KEY_REMOTE}")"
fi

# This coordinator starts only a fresh bootstrap or resumes its own recorded
# stage. It deliberately refuses an existing installation; migration and
# recovery must be separately qualified rather than hiding a reset here.
# Nested sudo under one non-interactive sudo so zonctl does not wait on a TTY.
# The local helper (scp above) keeps coordinator wiring aligned with the
# current release skill while the selected bundle transport supplies the
# signed release files.
remote_cmd="set -euo pipefail
${bundle_failure_cleanup}
script_path=$(shell_quote "${SCRIPT_PATH}")
base_url=$(shell_quote "${BASE_URL}")
bearer=$(shell_quote "${BEARER_TOKEN}")
tls_insecure=$(shell_quote "${TLS_INSECURE}")
version=$(shell_quote "${RELEASE_VERSION}")
prefix=$(shell_quote "${PATH_PREFIX}")
name=$(shell_quote "${APPLIANCE_NAME}")
profile=$(shell_quote "${APPLIANCE_PROFILE}")
dns_zone=$(shell_quote "${DNS_ZONE}")
extra_tls_sans=$(shell_quote "${EXTRA_TLS_SANS}")
node_name=$(shell_quote "${BOOTSTRAP_NODE_NAME}")
# Kept in the patch payload solely for compatibility with older helper copies;
# current embedded-etcd helpers ignore both retired topology controls.
cluster_init=$(shell_quote "0")
force_adopt=$(shell_quote "0")
out_dir=$(shell_quote "${OUT_DIR}")
image_pull_registry=$(shell_quote "${IMAGE_PULL_REGISTRY}")
image_pull_username_env=$(shell_quote "${IMAGE_PULL_USERNAME_ENV}")
image_pull_token_env=$(shell_quote "${IMAGE_PULL_TOKEN_ENV}")
image_pull_tls_verify_env=$(shell_quote "${IMAGE_PULL_TLS_VERIFY_ENV}")
auth_service_otp_delivery_mode=$(shell_quote "${AUTH_SERVICE_OTP_DELIVERY_MODE}")
deployment_config_json=$(shell_quote "${DEPLOYMENT_CONFIG_JSON}")
public_origin=$(shell_quote "${PUBLIC_ORIGIN}")
provider_origin=$(shell_quote "${PROVIDER_ORIGIN}")
operator_origin=$(shell_quote "${OPERATOR_ORIGIN}")
channel_integration_origin=$(shell_quote "${CHANNEL_INTEGRATION_ORIGIN}")
tls_termination=$(shell_quote "${TLS_TERMINATION}")
tls_secret_name=$(shell_quote "${TLS_SECRET_NAME}")
channel_integration_runtime_file=$(shell_quote "${CHANNEL_INTEGRATION_RUNTIME_PATCH}")
cloudflare_tunnel_token_file=$(shell_quote "${CLOUDFLARE_TUNNEL_TOKEN_PATCH}")
tls_cert_file=$(shell_quote "${TLS_CERT_PATCH}")
tls_key_file=$(shell_quote "${TLS_KEY_PATCH}")
geo_snapshot_enabled=$(shell_quote "${GEO_SNAPSHOT_ENABLED}")
geo_snapshot_endpoint=$(shell_quote "${GEO_SNAPSHOT_ENDPOINT}")
geo_snapshot_bucket=$(shell_quote "${GEO_SNAPSHOT_BUCKET}")
geo_snapshot_region=$(shell_quote "${GEO_SNAPSHOT_REGION}")
geo_snapshot_prefix=$(shell_quote "${GEO_SNAPSHOT_PREFIX}")
geo_snapshot_credentials_file=$(shell_quote "${GEO_SNAPSHOT_CREDENTIALS_PATCH}")
embedded_etcd_operation=$(shell_quote "${EMBEDDED_ETCD_OPERATION}")
application_only_refresh=$(shell_quote "${APPLICATION_ONLY_REFRESH}")
cluster_inventory_file=$(shell_quote "${CLUSTER_INVENTORY_REMOTE}")
bootstrap_mode=$(shell_quote "${BOOTSTRAP_MODE}")
recovery_set_path=$(shell_quote "${RECOVERY_SET_PATH}")
recovery_key_path=$(shell_quote "${RECOVERY_KEY_PATH}")
recovery_confirm=$(shell_quote "${RECOVERY_CONFIRM}")
${image_pull_exports}

# Never turn a new embedded-etcd installation into an implicit destructive
# migration. A recorded bootstrap is the sole resumable state. The state
# directory is mode 0750 and owned by root, so the SSH user cannot see that
# receipt with a plain -f test; sudo is required or an installed zonctl looks
# like an unrelated appliance. Every other existing zonctl (without the
# recorded embedded-etcd bootstrap receipt) must go through a separately
# qualified migration/recovery workflow.
if [[ \"\${embedded_etcd_operation}\" == \"stage\" || \"\${embedded_etcd_operation}\" == \"upgrade\" || \"\${embedded_etcd_operation}\" == \"finalize\" ]] && printf '%s\\n' ${quoted_sudo_password} | sudo -S -p '' test -f \"$(default_appliance_state_dir)/cluster-bootstrap-state.json\"; then
  echo \"resuming an existing embedded-etcd lifecycle operation: \${embedded_etcd_operation}\"
elif command -v zonctl >/dev/null 2>&1 || [[ -x /usr/local/bin/zonctl ]]; then
  echo \"target has an existing zonctl installation; this release will not factory-reset it. Use the qualified migration/recovery workflow.\" >&2
  exit 2
fi

chmod +x \"\${script_path}\"
export PATCH_DEPLOYMENT_CONFIG_JSON=\"\${deployment_config_json}\"
export PATCH_PUBLIC_ORIGIN=\"\${public_origin}\"
export PATCH_PROVIDER_ORIGIN=\"\${provider_origin}\"
export PATCH_OPERATOR_ORIGIN=\"\${operator_origin}\"
export PATCH_CHANNEL_INTEGRATION_ORIGIN=\"\${channel_integration_origin}\"
export PATCH_TLS_TERMINATION=\"\${tls_termination}\"
export PATCH_TLS_SECRET_NAME=\"\${tls_secret_name}\"
export PATCH_CHANNEL_INTEGRATION_RUNTIME_FILE=\"\${channel_integration_runtime_file}\"
export PATCH_CLOUDFLARE_TUNNEL_TOKEN_FILE=\"\${cloudflare_tunnel_token_file}\"
export PATCH_TLS_CERT_FILE=\"\${tls_cert_file}\"
export PATCH_TLS_KEY_FILE=\"\${tls_key_file}\"
export PATCH_GEO_SNAPSHOT_ENABLED=\"\${geo_snapshot_enabled}\"
export PATCH_GEO_SNAPSHOT_ENDPOINT=\"\${geo_snapshot_endpoint}\"
export PATCH_GEO_SNAPSHOT_BUCKET=\"\${geo_snapshot_bucket}\"
export PATCH_GEO_SNAPSHOT_REGION=\"\${geo_snapshot_region}\"
export PATCH_GEO_SNAPSHOT_PREFIX=\"\${geo_snapshot_prefix}\"
export PATCH_GEO_SNAPSHOT_CREDENTIALS_FILE=\"\${geo_snapshot_credentials_file}\"
export PATCH_APPLICATION_ONLY_REFRESH=\"\${application_only_refresh}\"

python3 - \"\${script_path}\" \"\${base_url}\" \"\${bearer}\" \"\${tls_insecure}\" \"\${version}\" \"\${prefix}\" \"\${dns_zone}\" \"\${extra_tls_sans}\" \"\${out_dir}\" \"\${image_pull_registry}\" \"\${image_pull_username_env}\" \"\${image_pull_token_env}\" \"\${image_pull_tls_verify_env}\" \"\${node_name}\" \"\${cluster_init}\" \"\${force_adopt}\" \"\${auth_service_otp_delivery_mode}\" \"\${embedded_etcd_operation}\" \"\${cluster_inventory_file}\" \"\${bootstrap_mode}\" \"\${recovery_set_path}\" \"\${recovery_key_path}\" \"\${recovery_confirm}\" <<'PY'
from pathlib import Path
import json
import os
import re
import sys

(
    path,
    base_url,
    bearer,
    tls_insecure,
    version,
    prefix,
    dns_zone,
    extra_tls_sans,
    out_dir,
    image_pull_registry,
    image_pull_username_env,
    image_pull_token_env,
    image_pull_tls_verify_env,
    node_name,
    cluster_init,
    force_adopt,
    auth_service_otp_delivery_mode,
    embedded_etcd_operation,
    cluster_inventory_file,
    bootstrap_mode,
    recovery_set_path,
    recovery_key_path,
    recovery_confirm,
) = sys.argv[1:]
public_origin = os.environ[\"PATCH_PUBLIC_ORIGIN\"]
provider_origin = os.environ[\"PATCH_PROVIDER_ORIGIN\"]
operator_origin = os.environ[\"PATCH_OPERATOR_ORIGIN\"]
channel_integration_origin = os.environ[\"PATCH_CHANNEL_INTEGRATION_ORIGIN\"]
tls_termination = os.environ[\"PATCH_TLS_TERMINATION\"]
tls_secret_name = os.environ[\"PATCH_TLS_SECRET_NAME\"]
channel_integration_runtime_file = os.environ[\"PATCH_CHANNEL_INTEGRATION_RUNTIME_FILE\"]
cloudflare_tunnel_token_file = os.environ[\"PATCH_CLOUDFLARE_TUNNEL_TOKEN_FILE\"]
tls_cert_file = os.environ[\"PATCH_TLS_CERT_FILE\"]
tls_key_file = os.environ[\"PATCH_TLS_KEY_FILE\"]
deployment_config_json = os.environ[\"PATCH_DEPLOYMENT_CONFIG_JSON\"]
geo_snapshot_enabled = os.environ[\"PATCH_GEO_SNAPSHOT_ENABLED\"]
geo_snapshot_endpoint = os.environ[\"PATCH_GEO_SNAPSHOT_ENDPOINT\"]
geo_snapshot_bucket = os.environ[\"PATCH_GEO_SNAPSHOT_BUCKET\"]
geo_snapshot_region = os.environ[\"PATCH_GEO_SNAPSHOT_REGION\"]
geo_snapshot_prefix = os.environ[\"PATCH_GEO_SNAPSHOT_PREFIX\"]
geo_snapshot_credentials_file = os.environ[\"PATCH_GEO_SNAPSHOT_CREDENTIALS_FILE\"]
application_only_refresh = os.environ[\"PATCH_APPLICATION_ONLY_REFRESH\"]
text = Path(path).read_text(encoding=\"utf-8\")

def set_assign(text, name, value):
    pat = re.compile(r\"^\" + re.escape(name) + r\"=.*$\", re.M)
    repl = f\"{name}={json.dumps(value)}\"
    if pat.search(text):
        return pat.sub(repl, text, count=1)
    return text + (\"\" if text.endswith(\"\\n\") else \"\\n\") + repl + \"\\n\"

text = set_assign(text, \"BASE_URL_EMBEDDED\", base_url)
text = set_assign(text, \"BASE_URL\", base_url)
text = set_assign(text, \"PRODUCT_VERSION_EMBEDDED\", version)
text = set_assign(text, \"PRODUCT_VERSION\", version)
text = set_assign(text, \"PATH_PREFIX_EMBEDDED\", prefix)
text = set_assign(text, \"PATH_PREFIX\", prefix)
text = set_assign(text, \"BEARER_TOKEN\", bearer)
text = set_assign(text, \"TLS_INSECURE\", tls_insecure)
text = set_assign(text, \"DNS_ZONE\", dns_zone)
text = set_assign(text, \"EXTRA_TLS_SANS\", extra_tls_sans)
text = set_assign(text, \"OUT_DIR\", out_dir)
text = set_assign(text, \"IMAGE_PULL_REGISTRY\", image_pull_registry)
text = set_assign(text, \"IMAGE_PULL_USERNAME_ENV\", image_pull_username_env)
text = set_assign(text, \"IMAGE_PULL_TOKEN_ENV\", image_pull_token_env)
text = set_assign(text, \"IMAGE_PULL_TLS_VERIFY_ENV\", image_pull_tls_verify_env)
text = set_assign(text, \"NODE_NAME\", node_name)
text = set_assign(text, \"CLUSTER_INIT\", cluster_init)
text = set_assign(text, \"FORCE_ADOPT\", force_adopt)
text = set_assign(text, \"AUTH_SERVICE_OTP_DELIVERY_MODE\", auth_service_otp_delivery_mode)
import shlex
deployment_pat = re.compile(r\"^DEPLOYMENT_CONFIG_JSON=.*$\", re.M)
deployment_assignment = \"DEPLOYMENT_CONFIG_JSON=\" + shlex.quote(deployment_config_json)
if deployment_pat.search(text):
    text = deployment_pat.sub(lambda _: deployment_assignment, text, count=1)
elif deployment_config_json:
    raise SystemExit(\"published install helper does not support deployment configuration\")
text = set_assign(text, \"PUBLIC_ORIGIN\", public_origin)
text = set_assign(text, \"PROVIDER_ORIGIN\", provider_origin)
text = set_assign(text, \"OPERATOR_ORIGIN\", operator_origin)
text = set_assign(text, \"CHANNEL_INTEGRATION_ORIGIN\", channel_integration_origin)
text = set_assign(text, \"TLS_TERMINATION\", tls_termination)
text = set_assign(text, \"TLS_SECRET_NAME\", tls_secret_name)
text = set_assign(text, \"CHANNEL_INTEGRATION_RUNTIME_FILE\", channel_integration_runtime_file)
text = set_assign(text, \"CLOUDFLARE_TUNNEL_TOKEN_FILE\", cloudflare_tunnel_token_file)
text = set_assign(text, \"TLS_CERT_FILE\", tls_cert_file)
text = set_assign(text, \"TLS_KEY_FILE\", tls_key_file)
text = set_assign(text, \"GEO_SNAPSHOT_ENABLED\", geo_snapshot_enabled)
text = set_assign(text, \"GEO_SNAPSHOT_ENDPOINT\", geo_snapshot_endpoint)
text = set_assign(text, \"GEO_SNAPSHOT_BUCKET\", geo_snapshot_bucket)
text = set_assign(text, \"GEO_SNAPSHOT_REGION\", geo_snapshot_region)
text = set_assign(text, \"GEO_SNAPSHOT_PREFIX\", geo_snapshot_prefix)
text = set_assign(text, \"GEO_SNAPSHOT_CREDENTIALS_FILE\", geo_snapshot_credentials_file)
text = set_assign(text, \"EMBEDDED_ETCD_OPERATION\", embedded_etcd_operation)
text = set_assign(text, \"CLUSTER_INVENTORY_FILE\", cluster_inventory_file)
text = set_assign(text, \"BOOTSTRAP_MODE\", bootstrap_mode)
text = set_assign(text, \"RECOVERY_SET_PATH\", recovery_set_path)
text = set_assign(text, \"CONFIGURATION_ARCHIVE_KEY_FILE\", recovery_key_path)
text = set_assign(text, \"CONFIRM\", recovery_confirm)
text = set_assign(text, \"APPLICATION_ONLY_REFRESH\", application_only_refresh)
Path(path).write_text(text, encoding=\"utf-8\")
PY

echo \"running embedded-etcd install helper via non-interactive sudo\"
# Do not leave the remote command ending directly in the nested sudo/bash
# invocation. Some Ubuntu EC2 SSH configurations report a spurious status 1
# for that shape even when the helper exits successfully. Capture the real
# helper status and make it the explicit status of the outer shell instead.
set +e
printf '%s\\n' ${quoted_sudo_password} | sudo -S -p ''${sudo_preserve} bash \"\${script_path}\" --appliance-name \"\${name}\" --appliance-profile \"\${profile}\"
helper_status=\$?
set -e
${protected_cleanup_command}
exit \"\${helper_status}\"
"

log "running public install helper on ${TARGET_HOST}"
if ! run_ssh_logged "${TARGET_HOST}" "${install_log}" "${remote_cmd}"; then
  fail "target public install failed; see ${install_log}"
fi

python3 - "${RUN_DIR}/metadata/install.json" \
  "${DEVHOST_CONFIG}" \
  "${TARGET_HOST}" \
  "${HELPER_URL}" \
  "${RELEASE_VERSION}" \
  "${BUNDLE_MODE}" \
  "${BUNDLE_TRANSPORT}" \
  "${BASE_URL}" \
  "${PATH_PREFIX}" \
  "$(default_appliance_state_dir)" \
  "${OUT_DIR}" \
  "${APPLIANCE_PROFILE}" \
  "${APPLIANCE_NAME}" \
  "${DNS_ZONE}" \
  "${PUBLIC_ORIGIN}" \
  "${PROVIDER_ORIGIN}" \
  "${OPERATOR_ORIGIN}" \
  "${CHANNEL_INTEGRATION_ORIGIN}" \
  "${TLS_TERMINATION}" \
  "${IMAGE_PULL_REGISTRY}" \
  "${EXTRA_TLS_SANS}" \
  "${EMBEDDED_ETCD_OPERATION}" \
  "${CANDIDATE_RELEASE_ID}" \
  "${TARGET_INSTALLED_VERSION}" \
  "${TARGET_INSTALLED_RELEASE_ID}" \
  "${FORCE_APPLICATION_REFRESH}" \
  "${CLEAN_REINSTALL_DISCARD_DATA}" \
  "${DEPLOYMENT_CONFIG_JSON}" \
  "${install_log}" <<'PY'
import json
import sys
from pathlib import Path

(
    out_path,
    config_path,
    target_host,
    helper_url,
    release_version,
    distribution_mode,
    bundle_transport,
    base_url,
    path_prefix,
    state_dir,
    out_dir,
    appliance_profile,
    appliance_name,
    dns_zone,
    public_origin,
    provider_origin,
    operator_origin,
    channel_integration_origin,
    tls_termination,
    image_pull_registry,
    extra_tls_sans,
    install_operation,
    candidate_release_id,
    target_installed_version,
    target_installed_release_id,
    force_application_refresh,
    clean_reinstall_discard_data,
    deployment_config_json,
    install_log,
) = sys.argv[1:]

payload = {
    "configPath": config_path,
    "targetHost": target_host,
    "helperUrl": helper_url,
    "releaseVersion": release_version,
    "distributionMode": distribution_mode,
    "bundleTransport": bundle_transport,
    "baseUrl": base_url or None,
    "pathPrefix": path_prefix,
    "stateDir": state_dir,
    "outDir": out_dir,
    "bundleDir": f"{out_dir.rstrip('/')}/appliance-{release_version}-foundation",
    "applianceProfile": appliance_profile,
    "applianceName": appliance_name,
    "dnsZone": dns_zone,
    "publicOrigin": public_origin or None,
    "providerOrigin": provider_origin or None,
    "operatorOrigin": operator_origin or None,
    "channelIntegrationOrigin": channel_integration_origin or None,
    "tlsTermination": tls_termination or None,
    "deployment": json.loads(deployment_config_json) if deployment_config_json else None,
    "imagePullRegistry": image_pull_registry or None,
    "extraTlsSans": extra_tls_sans or None,
    "installMode": "public-helper",
    "operation": install_operation,
    "candidateReleaseId": candidate_release_id or None,
    "targetInstalledVersion": target_installed_version or None,
    "targetInstalledReleaseId": target_installed_release_id or None,
    "forceApplicationRefresh": force_application_refresh == "true",
    "cleanReinstallDiscardData": clean_reinstall_discard_data == "true",
    "log": install_log,
    "status": "passed",
    "exitCode": 0,
}
Path(out_path).parent.mkdir(parents=True, exist_ok=True)
Path(out_path).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY

if [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
  trap - EXIT
fi
log "target public install finished; log: ${install_log}"
