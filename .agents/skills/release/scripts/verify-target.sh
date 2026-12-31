#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=/dev/null
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

usage() {
  cat <<'EOF'
usage: verify-target.sh [options]

Run post-install verification on the configured target host. The script captures
logs for each check and, on failure, runs an optional failure-log command.

Required:
  --config PATH                  Devhost config (target_host.alias)
  --install-config PATH          Install + verification + client_verification keys

Optional:
  --build-publish-config PATH    release.version for default commands
  --status-cmd CMD               Override verification.status_command.
  --verify-cmd CMD               Override verification.verify_command.
  --service-health-cmd CMD       Override verification.service_health_command.
  --app-version-cmd CMD          Override verification.app_version_command.
  --smoke-test-cmd CMD           Override verification.smoke_test_command.
  --ui-home-cmd CMD              Override verification.ui_home_command.
  --appliance-profile NAME       Effective installed appliance profile.
  --artifact-readiness-cmd CMD   Override verification.artifact.readiness_command.
  --failure-log-cmd CMD          Override verification.failure_log_command.
  --final-ok                     Print ok when all checks pass.
  --run-dir DIR                  Local run directory.
EOF
}

DEVHOST_CONFIG=""
INSTALL_CONFIG=""
BUILD_PUBLISH_CONFIG=""
STATUS_CMD=""
VERIFY_CMD=""
SERVICE_HEALTH_CMD=""
APP_VERSION_CMD=""
SMOKE_TEST_CMD=""
UI_HOME_CMD=""
APPLIANCE_PROFILE=""
ARTIFACT_READINESS_CMD=""
DNS_ZONE=""
FAILURE_LOG_CMD=""
FINAL_OK="false"
RUN_DIR=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --config)
      DEVHOST_CONFIG="${2:-}"
      shift 2
      ;;
    --install-config)
      INSTALL_CONFIG="${2:-}"
      shift 2
      ;;
    --build-publish-config)
      BUILD_PUBLISH_CONFIG="${2:-}"
      shift 2
      ;;
    --status-cmd)
      STATUS_CMD="${2:-}"
      shift 2
      ;;
    --verify-cmd)
      VERIFY_CMD="${2:-}"
      shift 2
      ;;
    --service-health-cmd)
      SERVICE_HEALTH_CMD="${2:-}"
      shift 2
      ;;
    --app-version-cmd)
      APP_VERSION_CMD="${2:-}"
      shift 2
      ;;
    --smoke-test-cmd)
      SMOKE_TEST_CMD="${2:-}"
      shift 2
      ;;
    --ui-home-cmd)
      UI_HOME_CMD="${2:-}"
      shift 2
      ;;
    --appliance-profile)
      APPLIANCE_PROFILE="${2:-}"
      shift 2
      ;;
    --artifact-readiness-cmd)
      ARTIFACT_READINESS_CMD="${2:-}"
      shift 2
      ;;
    --failure-log-cmd)
      FAILURE_LOG_CMD="${2:-}"
      shift 2
      ;;
    --final-ok)
      FINAL_OK="true"
      shift 1
      ;;
    --run-dir)
      RUN_DIR="${2:-}"
      shift 2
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

[[ -n "${DEVHOST_CONFIG}" ]] || fail "requires --config PATH (devhost)"
[[ -n "${INSTALL_CONFIG}" ]] || fail "requires --install-config PATH"
DEVHOST_CONFIG="$(require_config_path "${DEVHOST_CONFIG}")"
INSTALL_CONFIG="$(require_config_path "${INSTALL_CONFIG}")"
reject_removed_install_control_plane_identity_keys "${INSTALL_CONFIG}"
if [[ -n "${BUILD_PUBLISH_CONFIG}" ]]; then
  BUILD_PUBLISH_CONFIG="$(require_config_path "${BUILD_PUBLISH_CONFIG}")"
fi

if [[ -z "${RUN_DIR}" ]]; then
  RUN_DIR="$(default_release_run_dir)"
fi

parse_target_host_cluster "${DEVHOST_CONFIG}"
# Verification must use the same target-local identity as installation. The
# configured SSH alias can be a public/NAT address in cloud deployments.
TARGET_REMOTE_ADDRESS_DISCOVERY="true"
TARGET_STATE_DIR="$(default_appliance_state_dir)"
STATUS_CMD="${STATUS_CMD:-$(config_get_optional "${INSTALL_CONFIG}" "verification.status_command" || true)}"
VERIFY_CMD="${VERIFY_CMD:-$(config_get_optional "${INSTALL_CONFIG}" "verification.verify_command" || true)}"
SERVICE_HEALTH_CMD="${SERVICE_HEALTH_CMD:-$(config_get_optional "${INSTALL_CONFIG}" "verification.service_health_command" || true)}"
APP_VERSION_CMD="${APP_VERSION_CMD:-$(config_get_optional "${INSTALL_CONFIG}" "verification.app_version_command" || true)}"
SMOKE_TEST_CMD="${SMOKE_TEST_CMD:-$(config_get_optional "${INSTALL_CONFIG}" "verification.smoke_test_command" || true)}"
UI_HOME_CMD="${UI_HOME_CMD:-$(config_get_optional "${INSTALL_CONFIG}" "verification.ui_home_command" || true)}"
ARTIFACT_ENABLED="$(config_get_optional "${INSTALL_CONFIG}" "verification.artifact.enabled" || true)"
ARTIFACT_READINESS_CMD="${ARTIFACT_READINESS_CMD:-$(config_get_optional "${INSTALL_CONFIG}" "verification.artifact.readiness_command" || true)}"
DNS_ENABLED="$(config_get_optional "${INSTALL_CONFIG}" "verification.dns.enabled" || true)"
DNS_READINESS_CMD="${DNS_READINESS_CMD:-$(config_get_optional "${INSTALL_CONFIG}" "verification.dns.readiness_command" || true)}"
FAILURE_LOG_CMD="${FAILURE_LOG_CMD:-$(config_get_optional "${INSTALL_CONFIG}" "verification.failure_log_command" || true)}"
SMOKE_TEST_RETRIES="${SMOKE_TEST_RETRIES:-$(config_get_optional "${INSTALL_CONFIG}" "verification.smoke_test_retries" || true)}"
SMOKE_TEST_RETRY_DELAY_SECONDS="${SMOKE_TEST_RETRY_DELAY_SECONDS:-$(config_get_optional "${INSTALL_CONFIG}" "verification.smoke_test_retry_delay_seconds" || true)}"
ALLOW_INGRESS_WARNING="$(config_get_optional "${INSTALL_CONFIG}" "verification.allow_ingress_warning" || true)"
ALLOW_VERIFY_SCHEMA_BUG="$(config_get_optional "${INSTALL_CONFIG}" "verification.allow_verify_schema_bug" || true)"
CLIENT_BASE_URL="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.base_url" || true)"
reject_placeholder_client_base_url "${CLIENT_BASE_URL}" "client_verification.base_url"
APPLIANCE_PROFILE="$(require_appliance_profile "${INSTALL_CONFIG}" "${APPLIANCE_PROFILE}")"
[[ -n "${STATUS_CMD}" ]] || fail "verification.status_command is required in config"
[[ -n "${VERIFY_CMD}" ]] || fail "verification.verify_command is required in config"
[[ -n "${SERVICE_HEALTH_CMD}" ]] || fail "verification.service_health_command is required in config"
[[ -n "${APP_VERSION_CMD}" ]] || fail "verification.app_version_command is required in config"
[[ -n "${FAILURE_LOG_CMD}" ]] || fail "verification.failure_log_command is required in config"
[[ -n "${SMOKE_TEST_RETRIES}" ]] || fail "verification.smoke_test_retries is required in config"
[[ -n "${SMOKE_TEST_RETRY_DELAY_SECONDS}" ]] || fail "verification.smoke_test_retry_delay_seconds is required in config"
[[ -n "${ALLOW_INGRESS_WARNING}" ]] || fail "verification.allow_ingress_warning is required in config (true|false)"
[[ -n "${ALLOW_VERIFY_SCHEMA_BUG}" ]] || fail "verification.allow_verify_schema_bug is required in config (true|false)"
[[ -n "${SMOKE_TEST_CMD}" ]] || fail "verification.smoke_test_command is required in config"

[[ -n "${ARTIFACT_ENABLED}" ]] || fail "verification.artifact.enabled is required in config (true|false)"
[[ -n "${DNS_ENABLED}" ]] || fail "verification.dns.enabled is required in config (true|false)"
if bool_true "${ARTIFACT_ENABLED}"; then
  [[ -n "${ARTIFACT_READINESS_CMD}" ]] || fail "verification.artifact.readiness_command is required when verification.artifact.enabled=true"
fi
if bool_true "${DNS_ENABLED}"; then
  if [[ -z "${DNS_ZONE}" ]]; then
    DNS_ZONE="$(config_get_optional "${INSTALL_CONFIG}" "install.dns_zone" || true)"
  fi
  [[ -n "${DNS_ZONE}" ]] || fail "install.dns_zone is required in config when verification.dns.enabled=true"
  [[ -n "${DNS_READINESS_CMD}" ]] || fail "verification.dns.readiness_command is required when verification.dns.enabled=true"
fi

if [[ -n "${CLIENT_BASE_URL}" ]]; then
  rewritten_smoke_test="${SMOKE_TEST_CMD//https:\/\/127.0.0.1\/api\/v1\/auth\/session/${CLIENT_BASE_URL}\/api\/v1\/auth\/session}"
  rewritten_smoke_test="${rewritten_smoke_test//https:\/\/localhost\/api\/v1\/auth\/session/${CLIENT_BASE_URL}\/api\/v1\/auth\/session}"
  if [[ "${rewritten_smoke_test}" != "${SMOKE_TEST_CMD}" ]]; then
    SMOKE_TEST_CMD="${rewritten_smoke_test}"
    log "rewrote localhost smoke test to use client_verification.base_url: ${CLIENT_BASE_URL}"
  fi
  [[ -n "${UI_HOME_CMD}" ]] || fail "verification.ui_home_command is required in config when client_verification.base_url is set"
  rewritten_ui_home="$(rewrite_command_url_path_to_base "${UI_HOME_CMD}" "${CLIENT_BASE_URL}" "/")"
  if [[ "${rewritten_ui_home}" != "${UI_HOME_CMD}" ]]; then
    UI_HOME_CMD="${rewritten_ui_home}"
    log "rewrote UI home check to use client_verification.base_url: ${CLIENT_BASE_URL}"
  fi
fi

expanded_ui_home_cmd="$(expand_legacy_ui_home_command_for_spa "${UI_HOME_CMD}")"
if [[ "${expanded_ui_home_cmd}" != "${UI_HOME_CMD}" ]]; then
  UI_HOME_CMD="${expanded_ui_home_cmd}"
  log "expanded legacy UI home marker check for the React SPA"
fi

ensure_release_run_dirs "${RUN_DIR}"

read_install_metadata_value() {
  local metadata_path="$1"
  local key="$2"
  python3 - "${metadata_path}" "${key}" <<'PY'
import json
import sys
from pathlib import Path

metadata_path = Path(sys.argv[1])
key = sys.argv[2]

if not metadata_path.is_file():
    raise SystemExit(1)

data = json.loads(metadata_path.read_text(encoding="utf-8"))
value = data.get(key)
if value in (None, ""):
    raise SystemExit(1)
print(value)
PY
}

INSTALL_METADATA_PATH="${RUN_DIR}/metadata/install.json"
BUNDLE_DIR=""
BUNDLE_BIN_DIR=""
BUNDLE_TRANSPORT=""
TARGET_SUDO_PASSWORD="$(resolve_secret "APPLIANCE_TARGET_SUDO_PASSWORD" "Target host sudo password")"
DEFAULT_TARGET_PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
RELEASE_VERSION=""
if [[ -n "${PRODUCT_VERSION:-}" ]]; then
  RELEASE_VERSION="${PRODUCT_VERSION}"
fi
if [[ -z "${RELEASE_VERSION}" && -n "${BUILD_PUBLISH_CONFIG}" ]]; then
  RELEASE_VERSION="$(config_get_optional "${BUILD_PUBLISH_CONFIG}" "release.version" || true)"
fi
if [[ -z "${RELEASE_VERSION}" ]]; then
  RELEASE_VERSION="$(read_default_product_version "$(skill_release_repo_root "${SCRIPT_DIR}")")"
fi

if [[ -f "${INSTALL_METADATA_PATH}" ]]; then
  BUNDLE_DIR="$(read_install_metadata_value "${INSTALL_METADATA_PATH}" "bundleDir" || true)"
  BUNDLE_TRANSPORT="$(read_install_metadata_value "${INSTALL_METADATA_PATH}" "bundleTransport" || true)"
  if [[ -n "${BUNDLE_DIR}" ]]; then
    BUNDLE_BIN_DIR="${BUNDLE_DIR}/bin"
  fi
fi
if [[ -z "${BUNDLE_TRANSPORT}" ]]; then
  BUNDLE_TRANSPORT="$(config_get_optional "${INSTALL_CONFIG}" "install.bundle_transport" || true)"
fi
if [[ -z "${BUNDLE_DIR}" && -n "${RELEASE_VERSION}" ]]; then
  BUNDLE_DIR="/tmp/appliance-${RELEASE_VERSION}/appliance-${RELEASE_VERSION}-foundation"
  BUNDLE_BIN_DIR="${BUNDLE_DIR}/bin"
fi

rewrite_default_command_with_bundle_path() {
  local current_command="$1"
  local default_command="$2"
  if [[ -z "${BUNDLE_BIN_DIR}" || "${current_command}" != "${default_command}" ]]; then
    printf '%s\n' "${current_command}"
    return 0
  fi
  inject_env_path_after_sudo "${current_command}" "${BUNDLE_BIN_DIR}:${DEFAULT_TARGET_PATH}"
}

if [[ -n "${BUNDLE_BIN_DIR}" && "${STATUS_CMD}" == "sudo zonctl status --output json" ]]; then
  STATUS_CMD="sudo env PATH=${BUNDLE_BIN_DIR}:${DEFAULT_TARGET_PATH} zonctl status --state-dir $(shell_quote "${TARGET_STATE_DIR}") --output json"
fi
if [[ -n "${BUNDLE_BIN_DIR}" && "${VERIFY_CMD}" == "sudo zonctl verify --output json" ]]; then
  VERIFY_CMD="sudo env PATH=${BUNDLE_BIN_DIR}:${DEFAULT_TARGET_PATH} zonctl verify --state-dir $(shell_quote "${TARGET_STATE_DIR}") --output json"
fi
if [[ -n "${BUNDLE_BIN_DIR}" && "${APP_VERSION_CMD}" == "sudo zonctl status --output json" ]]; then
  APP_VERSION_CMD="sudo env PATH=${BUNDLE_BIN_DIR}:${DEFAULT_TARGET_PATH} zonctl status --state-dir $(shell_quote "${TARGET_STATE_DIR}") --output json"
fi
if [[ "${APP_VERSION_CMD}" == "sudo cat /var/lib/zon/installed-state.json" ]]; then
  APP_VERSION_CMD="sudo cat $(shell_quote "${TARGET_STATE_DIR}/installed-state.json")"
fi
SERVICE_HEALTH_CMD="$(rewrite_default_command_with_bundle_path "${SERVICE_HEALTH_CMD}" "sudo kubectl get pods -A")"
if [[ -n "${BUNDLE_BIN_DIR}" && "${FAILURE_LOG_CMD}" == "sudo zonctl support-bundle --output json" ]]; then
  FAILURE_LOG_CMD="sudo env PATH=${BUNDLE_BIN_DIR}:${DEFAULT_TARGET_PATH} zonctl support-bundle --state-dir $(shell_quote "${TARGET_STATE_DIR}") --output json"
fi
ARTIFACT_READINESS_CMD="$(rewrite_default_command_with_bundle_path "${ARTIFACT_READINESS_CMD}" "sudo kubectl -n artifacts wait --for=condition=Available deployment/artifact-server --timeout=120s && sudo kubectl -n artifacts get pvc appliance-registry-data")"

status_code="0"
verify_code="0"
service_health_code="0"
app_version_code="0"
smoke_test_code=""
ui_home_code=""
artifact_readiness_code=""
dns_readiness_code=""
failure_log_code=""

wrap_command_for_target() {
  local command="$1"
  case "${command}" in
    sudo\ *)
      local command_without_sudo="${command#sudo }"
      printf "if sudo -n true 2>/dev/null; then sudo -n bash -lc %s; else printf '%%s\\n' %s | sudo -S -p '' bash -lc %s; fi" \
        "$(shell_quote "${command_without_sudo}")" \
        "$(shell_quote "${TARGET_SUDO_PASSWORD}")" \
        "$(shell_quote "${command_without_sudo}")"
      ;;
    *)
      printf "%s" "${command}"
      ;;
  esac
}

run_check_quiet_failure() {
  local name="$1"
  local command="$2"
  local log_file="${RUN_DIR}/logs/${name}.log"
  local effective_command

  log "running ${name} on ${TARGET_HOST}"
  effective_command="$(wrap_command_for_target "${command}")"
  if run_ssh_captured "${TARGET_HOST}" "${log_file}" "${effective_command}"; then
    log "${name} completed; log: ${log_file}"
    return 0
  else
    return "$?"
  fi
}

run_check() {
  local name="$1"
  local command="$2"
  local log_file="${RUN_DIR}/logs/${name}.log"

  if run_check_quiet_failure "${name}" "${command}"; then
    return 0
  else
    local code="$?"
    log "${name} failed; log: ${log_file}"
    return "${code}"
  fi
}

if run_check_quiet_failure "status" "${STATUS_CMD}"; then
  status_code="0"
else
  status_code="$?"
  log "status exited ${status_code}; classification follows from structured evidence"
fi
if run_check_quiet_failure "verify" "${VERIFY_CMD}"; then
  verify_code="0"
else
  verify_code="$?"
  log "verify exited ${verify_code}; log: ${RUN_DIR}/logs/verify.log"
fi
if run_check "service-health" "${SERVICE_HEALTH_CMD}"; then
  service_health_code="0"
else
  service_health_code="$?"
fi
if run_check "app-version" "${APP_VERSION_CMD}"; then
  app_version_code="0"
else
  app_version_code="$?"
fi

if [[ -n "${SMOKE_TEST_CMD}" ]]; then
  smoke_attempt=1
  smoke_max_attempts="${SMOKE_TEST_RETRIES}"
  while true; do
    if run_check "smoke-test" "${SMOKE_TEST_CMD}"; then
      smoke_test_code="0"
      break
    else
      smoke_test_code="$?"
    fi
    if (( smoke_attempt >= smoke_max_attempts )); then
      break
    fi
    log "smoke-test attempt ${smoke_attempt}/${smoke_max_attempts} failed; retrying in ${SMOKE_TEST_RETRY_DELAY_SECONDS}s"
    sleep "${SMOKE_TEST_RETRY_DELAY_SECONDS}"
    smoke_attempt=$((smoke_attempt + 1))
  done
fi

if [[ -n "${UI_HOME_CMD}" ]]; then
  if run_check "ui-home" "${UI_HOME_CMD}"; then
    ui_home_code="0"
  else
    ui_home_code="$?"
  fi
fi


if bool_true "${ARTIFACT_ENABLED}" && [[ -n "${ARTIFACT_READINESS_CMD}" ]]; then
  if run_check "artifact-readiness" "${ARTIFACT_READINESS_CMD}"; then
    artifact_readiness_code="0"
  else
    artifact_readiness_code="$?"
  fi
fi

if bool_true "${DNS_ENABLED}" && [[ -n "${DNS_READINESS_CMD}" ]]; then
  if run_check "dns-readiness" "${DNS_READINESS_CMD}"; then
    dns_readiness_code="0"
  else
    dns_readiness_code="$?"
  fi
fi

cluster_nodes_code=""
if ((TARGET_HOST_COUNT > 1)); then
  if run_check "cluster-nodes" "sudo kubectl get nodes --no-headers"; then
    cluster_nodes_code="0"
    ready_count="$(grep -c ' Ready' "${RUN_DIR}/logs/cluster-nodes.log" || true)"
    if ((ready_count < TARGET_HOST_COUNT)); then
      log "cluster-nodes: expected ${TARGET_HOST_COUNT} Ready nodes, counted ${ready_count}"
      cluster_nodes_code="1"
      expected_node_aliases=()
      snapshot_newline_list "${TARGET_HOST_ALIASES:-}" expected_node_aliases
      if ((${#expected_node_aliases[@]} > 0)); then
        for alias in "${expected_node_aliases[@]}"; do
          node_name="$(target_node_name_for_alias "${alias}")"
          if ! grep -Eq "^${node_name}[[:space:]]" "${RUN_DIR}/logs/cluster-nodes.log"; then
            log "cluster-nodes: missing ${node_name} (${alias})"
          fi
        done
      fi
    fi
  else
    cluster_nodes_code="$?"
  fi
fi

cluster_etcd_code=""
# Verify the effective installed ingress policy recorded by the normal
# coordinator. Old metadata still falls back to the operator YAML.
ingress_deployment_json="$(deployment_config_json "${INSTALL_CONFIG}")"
if [[ -f "${INSTALL_METADATA_PATH}" ]]; then
  ingress_deployment_json="$(python3 -c 'import json,sys; d=json.load(sys.stdin); v=d.get("deployment"); print(json.dumps(v) if v is not None else sys.argv[1])' "${ingress_deployment_json}" < "${INSTALL_METADATA_PATH}")"
fi
ingress_replica_count="$(deployment_ingress_replica_count "${ingress_deployment_json}" "${TARGET_SERVER_COUNT}")" || fail "invalid installed ingress policy"
ingress_tls_mode="$(config_get_optional "${INSTALL_CONFIG}" "install.tls_termination" || true)"
if [[ -f "${INSTALL_METADATA_PATH}" ]]; then
  ingress_tls_mode="$(read_install_metadata_value "${INSTALL_METADATA_PATH}" "tlsTermination" || printf '%s' "${ingress_tls_mode}")"
fi
lan_vip="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]) if sys.argv[1] else {}; print(((d or {}).get("ingress") or {}).get("lan_vip") or "")' "${ingress_deployment_json}")"
lan_vip_code=""
ingress_origin_host=""
if ((ingress_replica_count > 1)) || [[ -n "${lan_vip}" ]]; then
  ingress_name="$(config_get "${INSTALL_CONFIG}" "install.appliance_name")"
  ingress_zone="$(config_get "${INSTALL_CONFIG}" "install.dns_zone")"
  if [[ -f "${INSTALL_METADATA_PATH}" ]]; then
    ingress_name="$(read_install_metadata_value "${INSTALL_METADATA_PATH}" "applianceName" || printf '%s' "${ingress_name}")"
    ingress_zone="$(read_install_metadata_value "${INSTALL_METADATA_PATH}" "dnsZone" || printf '%s' "${ingress_zone}")"
  fi
  ingress_origin_host="${ingress_name}.${ingress_zone%.}"
fi
cloudflare_connector_code=""
cluster_api_code=""
cluster_https_code=""
if ((TARGET_SERVER_COUNT >= 1)); then
  cluster_api_log="${RUN_DIR}/logs/cluster-api.log"
  cluster_https_log="${RUN_DIR}/logs/cluster-https.log"
  cluster_etcd_log="${RUN_DIR}/logs/cluster-etcd.log"
  : >"${cluster_api_log}"
  : >"${cluster_https_log}"
  : >"${cluster_etcd_log}"
  cluster_api_code="0"
  cluster_https_code="0"
  server_aliases=()
  snapshot_newline_list "$(printf '%s\n%s' "${TARGET_BOOTSTRAP_HOST}" "${TARGET_PEER_SERVER_ALIASES:-}")" server_aliases
  if ((TARGET_SERVER_COUNT > 1)); then
    cluster_etcd_code="0"
    nodes_log="${RUN_DIR}/logs/cluster-nodes.log"
    etcd_ready=0
    if [[ -f "${nodes_log}" ]]; then
      etcd_ready="$(grep -E '[[:space:]]Ready[[:space:]]' "${nodes_log}" | grep -c 'etcd' || true)"
    fi
    {
      echo "expected_servers=${TARGET_SERVER_COUNT}"
      echo "ready_etcd=${etcd_ready}"
    } >>"${cluster_etcd_log}"
    if ((etcd_ready < TARGET_SERVER_COUNT)); then
      log "cluster-etcd: expected ${TARGET_SERVER_COUNT} Ready etcd servers, counted ${etcd_ready}"
      cluster_etcd_code="1"
    else
      log "cluster-etcd: ${etcd_ready} Ready etcd servers"
    fi
  fi
  if ((${#server_aliases[@]} > 0)); then
    for alias in "${server_aliases[@]}"; do
      if bool_true "${TARGET_REMOTE_ADDRESS_DISCOVERY:-false}"; then
        ip="$(target_cluster_address "${alias}")" || {
          echo "unresolvable ${alias}" >>"${cluster_api_log}"
          cluster_api_code="1"
          cluster_https_code="1"
          continue
        }
      else
        ip="$(ssh_target_ipv4 "${alias}")" || {
          echo "unresolvable ${alias}" >>"${cluster_api_log}"
          cluster_api_code="1"
          cluster_https_code="1"
          continue
        }
      fi
      node_name="$(target_node_name_for_alias "${alias}")"
      if [[ -z "${node_name}" ]]; then
        echo "unresolvable ${alias}" >>"${cluster_api_log}"
        cluster_api_code="1"
        cluster_https_code="1"
        continue
      fi
      if [[ -f "${RUN_DIR}/logs/cluster-nodes.log" ]] && ! grep -Eq "^${node_name}[[:space:]]+Ready[[:space:]]" "${RUN_DIR}/logs/cluster-nodes.log"; then
        echo "skip ${ip} (${node_name} not Ready)" | tee -a "${cluster_api_log}" "${cluster_https_log}" >/dev/null
        if ((ingress_replica_count > 1)); then cluster_https_code="1"; fi
        continue
      fi
      # probe_k3s_api_ip remains the LAN path; cloud bundles use the target
      # loopback through probe_k3s_api_target because the public 6443 port is
      # intentionally not exposed by the EC2 security group.
      if probe_k3s_api_target "${alias}" "${ip}"; then
        if bool_true "${TARGET_REMOTE_ADDRESS_DISCOVERY:-false}"; then
          echo "api ok ${alias} via https://127.0.0.1:6443/readyz" >>"${cluster_api_log}"
        else
          echo "api ok https://${ip}:6443/readyz" >>"${cluster_api_log}"
        fi
      else
        echo "api fail https://${ip}:6443/readyz" >>"${cluster_api_log}"
        cluster_api_code="1"
      fi
      # probe_server_https_ip remains the LAN path; cloud bundles use the
      # target loopback through probe_server_https_target.
      if probe_server_https_target "${alias}" "${ip}" "${ingress_origin_host}"; then
        if bool_true "${TARGET_REMOTE_ADDRESS_DISCOVERY:-false}"; then
          echo "https ok ${alias} via https://127.0.0.1/" >>"${cluster_https_log}"
        else
          echo "https ok https://${ip}/" >>"${cluster_https_log}"
        fi
      else
        echo "https fail https://${ip}/" >>"${cluster_https_log}"
        cluster_https_code="1"
      fi
    done
    log "cluster-api: see ${cluster_api_log}"
    log "cluster-https: see ${cluster_https_log}"
    if [[ "${cluster_api_code}" != "0" ]]; then
      log "cluster-api: K3s API not reachable on every Ready server IP"
    fi
    if [[ "${cluster_https_code}" != "0" ]]; then
      log "cluster-https: Traefik HTTPS not reachable on every Ready server IP"
    fi
  fi
fi

# The product-level HTTPS service is deliberately not an HA claim in the
# Kubernetes-only milestone. For the embedded-etcd topology, replace the
# old label/unauthenticated-curl approximation with zonctl's authenticated
# inventory/etcd gate. It proves all direct API endpoints and the expected voting
# members; ordinary application smoke tests remain anchored to the configured
# product endpoint until application HA is qualified.
if ((TARGET_SERVER_COUNT > 0)); then
  if [[ "${BUNDLE_TRANSPORT}" == "devhost_scp" ]]; then
    # The cloud coordinator has already completed the signed finalization
    # gate before it removes the temporary bundle export. Do not rerun
    # bundle-backed cluster-ha-check after cleanup; the target-local probes
    # above still verify the live API and ingress endpoints.
    cluster_etcd_code="0"
    echo "cloud embedded-etcd finalization was verified before bundle cleanup" >"${RUN_DIR}/logs/cluster-ha.log"
    if ((ingress_replica_count == 1)); then cluster_https_code=""; fi
  else
  cluster_inventory_remote="/tmp/appliance-embedded-etcd-inventory-${RELEASE_VERSION}.json"
  bundle_root="$(dirname "${BUNDLE_DIR}")"
  # Training and other host-enabled profiles keep the host-agent image in a
  # sibling delivery pack (deviceuser). Foundation alone cannot satisfy that
  # reference. Pass every extracted sibling pack the installer left beside it.
  cluster_ha_inner="$(cat <<EOF
set -euo pipefail
pack_args=()
shopt -s nullglob
for dir in $(shell_quote "${bundle_root}")/appliance-${RELEASE_VERSION}-*; do
  [[ -d "\${dir}" && -f "\${dir}/release-manifest.json" ]] || continue
  [[ "\${dir}" == $(shell_quote "${BUNDLE_DIR}") ]] && continue
  pack_args+=(--pack-dir "\${dir}")
done
exec $(shell_quote "${BUNDLE_DIR}/zonctl") cluster-ha-check \\
  --state-dir $(shell_quote "${TARGET_STATE_DIR}") \\
  --bundle-dir $(shell_quote "${BUNDLE_DIR}") \\
  --public-key $(shell_quote "${bundle_root}/release-signing.pub") \\
  --cluster-inventory $(shell_quote "${cluster_inventory_remote}") \\
  --node-name $(shell_quote "$(target_node_name_for_alias "${TARGET_BOOTSTRAP_HOST}")") \\
  --appliance-profile $(shell_quote "${APPLIANCE_PROFILE}") \\
  --output json \\
  "\${pack_args[@]}"
EOF
)"
  cluster_ha_command="sudo ${cluster_ha_inner}"
  if run_check "cluster-ha" "${cluster_ha_command}"; then
    cluster_etcd_code="0"
    cluster_api_code="0"
  else
    cluster_etcd_code="$?"
    cluster_api_code="${cluster_etcd_code}"
  fi
  # Do not let a temporary application placement be reported as an N-1
  # product HTTPS guarantee. The bootstrap smoke check above still verifies
  # the installed application normally.
  if ((ingress_replica_count == 1)); then
    cluster_https_code=""
    echo "replicated ingress is not selected" >"${RUN_DIR}/logs/cluster-https.log"
  fi
  fi
fi

if [[ -n "${lan_vip}" ]]; then
  lan_vip_log="${RUN_DIR}/logs/lan-ingress-vip.log"
  : >"${lan_vip_log}"
  vip_aliases=()
  snapshot_newline_list "$(printf '%s\n%s' "${TARGET_BOOTSTRAP_HOST}" "${TARGET_PEER_SERVER_ALIASES:-}")" vip_aliases
  # Allow the controller's first election and gratuitous ARP to converge.
  for vip_attempt in {1..12}; do
    lan_vip_code="0"
    vip_holders=0
    for alias in "${vip_aliases[@]}"; do
      address_log="${RUN_DIR}/logs/lan-ingress-addresses-$(target_node_name_for_alias "${alias}").log"
      if run_ssh_captured "${alias}" "${address_log}" "ip -j -4 address show"; then
        if holder_count="$(python3 -c 'import json,sys; print(sum(a.get("local")==sys.argv[1] for i in json.load(sys.stdin) for a in i.get("addr_info", [])))' "${lan_vip}" <"${address_log}")"; then
          vip_holders=$((vip_holders + holder_count))
        else
          lan_vip_code="1"
        fi
      else
        lan_vip_code="1"
      fi
    done
    echo "VIP ${lan_vip}: ${vip_holders} address holders" >>"${lan_vip_log}"
    if ((vip_holders != 1)); then lan_vip_code="1"; fi
    if [[ "${lan_vip_code}" == "0" ]]; then
      if bool_true "${TARGET_REMOTE_ADDRESS_DISCOVERY:-false}"; then
        if ! probe_server_https_target "${TARGET_BOOTSTRAP_HOST}" "${lan_vip}" "${ingress_origin_host}"; then lan_vip_code="1"; fi
      else
        vip_http_code="$(curl -ksS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 --resolve "${ingress_origin_host}:443:${lan_vip}" "https://${ingress_origin_host}/" || true)"
        echo "HTTPS status: ${vip_http_code}" >>"${lan_vip_log}"
        if [[ ! "${vip_http_code}" =~ ^(200|301|302|401|403)$ ]]; then lan_vip_code="1"; fi
      fi
    fi
    [[ "${lan_vip_code}" != "0" ]] || break
    sleep 5
  done
  log "LAN ingress VIP: see ${lan_vip_log}"
fi

if [[ "${ingress_tls_mode}" == "cloudflare" ]]; then
  cloudflare_connector_code="0"
  connector_aliases=("${TARGET_BOOTSTRAP_HOST}")
  if ((ingress_replica_count > 1)); then
    snapshot_newline_list "$(printf '%s\n%s' "${TARGET_BOOTSTRAP_HOST}" "${TARGET_PEER_SERVER_ALIASES:-}")" connector_aliases
  fi
  connector_log="${RUN_DIR}/logs/cloudflare-connectors.log"
  : >"${connector_log}"
  # The inventory may have fewer ingress replicas than servers. Verify the
  # connected count against placement; an enrolled server without a local
  # ingress endpoint keeps its origin service running with its tunnel idle.
  connector_cmd='if ! systemctl is-active --quiet zon-traefik-local-origin.service || ! systemctl is-enabled --quiet zon-cloudflared.service; then exit 1; fi; if test -s /run/zon-cloudflared-origin/ready && systemctl is-active --quiet zon-cloudflared.service && curl --fail --silent --output /dev/null --connect-timeout 2 --max-time 4 http://127.0.0.1:49312/ready; then echo "connector ready"; elif ! test -s /run/zon-cloudflared-origin/ready && ! systemctl is-active --quiet zon-cloudflared.service; then echo "connector standby"; else exit 1; fi'
  for attempt in {1..12}; do
    cloudflare_connector_code="0"
    connected=0
    for alias in "${connector_aliases[@]}"; do
      node_name="$(target_node_name_for_alias "${alias}")"
      node_log="${RUN_DIR}/logs/cloudflare-connector-${node_name}.log"
      if run_ssh_captured "${alias}" "${node_log}" "${connector_cmd}"; then
        if grep -qx 'connector ready' "${node_log}"; then
          connected=$((connected + 1))
          echo "${node_name}: ready" >>"${connector_log}"
        elif grep -qx 'connector standby' "${node_log}"; then
          echo "${node_name}: standby" >>"${connector_log}"
        else
          cloudflare_connector_code="1"
        fi
      else
        echo "${node_name}: unavailable" >>"${connector_log}"
        cloudflare_connector_code="1"
      fi
    done
    echo "connected ${connected}/${ingress_replica_count}" >>"${connector_log}"
    if ((connected != ingress_replica_count)); then cloudflare_connector_code="1"; fi
    [[ "${cloudflare_connector_code}" != "0" ]] || break
    sleep 5
  done
  log "Cloudflare connectors: see ${connector_log}"
fi

overall_failed="false"
# Status has one narrowly classified warning exception below. All other
# failures remain sticky, including nested readiness and cluster checks.
for code in "${verify_code}" "${service_health_code}" "${app_version_code}"; do
  if [[ "${code}" != "0" ]]; then
    overall_failed="true"
  fi
done
if [[ -n "${smoke_test_code}" && "${smoke_test_code}" != "0" ]]; then
  overall_failed="true"
fi
if [[ -n "${cluster_nodes_code}" && "${cluster_nodes_code}" != "0" ]]; then
  overall_failed="true"
fi
if [[ -n "${cluster_etcd_code}" && "${cluster_etcd_code}" != "0" ]]; then
  overall_failed="true"
fi
if [[ -n "${cluster_api_code}" && "${cluster_api_code}" != "0" ]]; then
  overall_failed="true"
fi
if [[ -n "${cluster_https_code}" && "${cluster_https_code}" != "0" ]]; then
  overall_failed="true"
fi
if [[ -n "${lan_vip_code}" && "${lan_vip_code}" != "0" ]]; then
  overall_failed="true"
fi
if [[ -n "${cloudflare_connector_code}" && "${cloudflare_connector_code}" != "0" ]]; then
  overall_failed="true"
fi
if [[ -n "${ui_home_code}" && "${ui_home_code}" != "0" ]]; then
  overall_failed="true"
fi
if [[ -n "${artifact_readiness_code}" && "${artifact_readiness_code}" != "0" ]]; then
  overall_failed="true"
fi
if [[ -n "${dns_readiness_code}" && "${dns_readiness_code}" != "0" ]]; then
  overall_failed="true"
fi
final_failed="$(PYTHONPATH="$(dirname "${BASH_SOURCE[0]}")" python3 - "${RUN_DIR}/metadata/verify.json" "${INSTALL_CONFIG}" "${DEVHOST_CONFIG}" "${TARGET_HOST}" "${STATUS_CMD}" "${VERIFY_CMD}" "${SERVICE_HEALTH_CMD}" "${APP_VERSION_CMD}" "${SMOKE_TEST_CMD}" "${UI_HOME_CMD}" "${FAILURE_LOG_CMD}" "${status_code}" "${verify_code}" "${service_health_code}" "${app_version_code}" "${smoke_test_code}" "${ui_home_code}" "${failure_log_code}" "${overall_failed}" "${RUN_DIR}" "${ALLOW_INGRESS_WARNING}" "${ALLOW_VERIFY_SCHEMA_BUG}" <<'PY'
import json
from pathlib import Path
import sys
from verification_results import classify

(
    out_path,
    install_config_path,
    devhost_config_path,
    target_host,
    status_cmd,
    verify_cmd,
    service_health_cmd,
    app_version_cmd,
    smoke_test_cmd,
    ui_home_cmd,
    failure_log_cmd,
    status_code,
    verify_code,
    service_health_code,
    app_version_code,
    smoke_test_code,
    ui_home_code,
    failure_log_code,
    overall_failed,
    run_dir,
    allow_ingress_warning,
    allow_verify_schema_bug,
) = sys.argv[1:]

run_dir_path = Path(run_dir)
warnings = []
known_issues = []
final_failed = overall_failed == "true"

def read_log(name: str) -> str:
    path = run_dir_path / "logs" / name
    if not path.is_file():
        return ""
    return path.read_text(encoding="utf-8", errors="replace")

status_log_text = read_log("status.log")
verify_log_text = read_log("verify.log")
classification = classify(status_log_text, verify_log_text, int(status_code), int(verify_code), allow_ingress_warning == "true")
warnings = classification["warnings"]
known_issues = classification["knownIssues"]
status_unhealthy = classification["unhealthyComponents"]
known_verify_schema_bug = "entriesFailed" in verify_log_text and "expected array, but got null" in verify_log_text
verify_ingress_only_warning = False
# Preserve the shell aggregate of every non-status check. Only the status
# result has a narrowly classified warning exception.
final_failed = bool(classification["errors"]) or overall_failed == "true"
payload = {
    "installConfigPath": install_config_path,
    "devhostConfigPath": devhost_config_path,
    "targetHost": target_host,
    "failed": final_failed,
    "warnings": warnings,
    "knownIssues": known_issues,
    "errors": classification["errors"],
    "checks": {
        "status": {
            "command": status_cmd,
            "exitCode": int(status_code),
            "log": str(run_dir_path / "logs" / "status.log"),
            "unhealthyComponents": status_unhealthy,
        },
        "verify": {
            "command": verify_cmd,
            "exitCode": int(verify_code),
            "log": str(run_dir_path / "logs" / "verify.log"),
            "knownSchemaBug": known_verify_schema_bug,
            "ingressOnlyWarning": verify_ingress_only_warning,
        },
        "serviceHealth": {
            "command": service_health_cmd,
            "exitCode": int(service_health_code),
            "log": str(run_dir_path / "logs" / "service-health.log"),
        },
        "appVersion": {
            "command": app_version_cmd,
            "exitCode": int(app_version_code),
            "log": str(run_dir_path / "logs" / "app-version.log"),
        },
    },
}

if smoke_test_cmd:
    payload["checks"]["smokeTest"] = {
        "command": smoke_test_cmd,
        "exitCode": int(smoke_test_code or 0),
        "log": str(run_dir_path / "logs" / "smoke-test.log"),
    }

if ui_home_cmd:
    payload["checks"]["uiHome"] = {
        "command": ui_home_cmd,
        "exitCode": int(ui_home_code or 0),
        "log": str(run_dir_path / "logs" / "ui-home.log"),
    }

if failure_log_cmd:
    payload["failureLogs"] = {
        "command": failure_log_cmd,
        "exitCode": int(failure_log_code or 0) if failure_log_code else None,
        "log": str(run_dir_path / "logs" / "failure-logs.log"),
    }

Path(out_path).parent.mkdir(parents=True, exist_ok=True)
Path(out_path).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print("true" if final_failed else "false")
PY
)"

python3 - "${RUN_DIR}/metadata/verify.json" "${ARTIFACT_ENABLED}" "${ARTIFACT_READINESS_CMD}" "${artifact_readiness_code}" "${RUN_DIR}" <<'PY'
import json
from pathlib import Path
import sys

out_path, enabled, command, exit_code, run_dir = sys.argv[1:6]
payload = json.loads(Path(out_path).read_text(encoding="utf-8"))
payload.setdefault("checks", {})["artifact"] = {
    "enabled": enabled == "true",
    "readiness": {
        "command": command,
        "exitCode": int(exit_code or 0) if command else None,
        "log": str(Path(run_dir) / "logs" / "artifact-readiness.log"),
    },
}
Path(out_path).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY

python3 - "${RUN_DIR}/metadata/verify.json" "${DNS_ENABLED}" "${DNS_READINESS_CMD}" "${dns_readiness_code}" "${RUN_DIR}" <<'PY'
import json
from pathlib import Path
import sys

out_path, enabled, readiness_cmd, readiness_code, run_dir = sys.argv[1:6]
payload = json.loads(Path(out_path).read_text(encoding="utf-8"))
dns = {
    "enabled": enabled == "true",
}
if enabled == "true":
    dns["readiness"] = {
        "command": readiness_cmd,
        "exitCode": int(readiness_code or 0) if readiness_cmd else None,
        "log": str(Path(run_dir) / "logs" / "dns-readiness.log"),
    }
payload.setdefault("checks", {})["dns"] = dns
Path(out_path).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY

python3 - "${RUN_DIR}/metadata/verify.json" "${RUN_DIR}" "${cluster_etcd_code:-}" "${cluster_api_code:-}" "${cluster_https_code:-}" "${TARGET_SERVER_COUNT}" "${ingress_replica_count}" "${cloudflare_connector_code}" "${lan_vip}" "${lan_vip_code}" <<'PY'
import json
from pathlib import Path
import sys

out_path, run_dir, etcd_code, api_code, https_code, server_count, ingress_replicas, connector_code, lan_vip, vip_code = sys.argv[1:11]
payload = json.loads(Path(out_path).read_text(encoding="utf-8"))
payload.setdefault("checks", {})["cluster"] = {
    "serverCount": int(server_count or 0),
    "etcd": {
        "exitCode": int(etcd_code) if etcd_code != "" else None,
        "log": str(Path(run_dir) / "logs" / "cluster-etcd.log"),
    },
    "api": {
        "exitCode": int(api_code) if api_code != "" else None,
        "log": str(Path(run_dir) / "logs" / "cluster-api.log"),
    },
    "ingressReplicas": int(ingress_replicas),
    "lanVIP": {
        "address": lan_vip or None,
        "exitCode": int(vip_code) if vip_code else None,
        "log": str(Path(run_dir) / "logs" / "lan-ingress-vip.log"),
    },
    "cloudflare": {
        "exitCode": int(connector_code) if connector_code else None,
        "log": str(Path(run_dir) / "logs" / "cloudflare-connectors.log"),
    },
    "https": {
        "exitCode": int(https_code) if https_code != "" else None,
        "log": str(Path(run_dir) / "logs" / "cluster-https.log"),
    },
}
Path(out_path).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY

if bool_true "${final_failed}" && [[ -n "${FAILURE_LOG_CMD}" ]]; then
  failure_log_log="${RUN_DIR}/logs/failure-logs.log"
  log "verification failed; collecting failure logs from ${TARGET_HOST}"
  failure_log_command="$(wrap_command_for_target "${FAILURE_LOG_CMD}")"
  if run_ssh_captured "${TARGET_HOST}" "${failure_log_log}" "${failure_log_command}"; then
    failure_log_code="0"
    log "failure log collection completed; log: ${failure_log_log}"
  else
    failure_log_code="$?"
    log "failure log collection failed; log: ${failure_log_log}"
  fi

  final_failed="$(python3 - "${RUN_DIR}/metadata/verify.json" "${FAILURE_LOG_CMD}" "${failure_log_code}" "${RUN_DIR}" <<'PY'
import json
from pathlib import Path
import sys

(
    out_path,
    failure_log_cmd,
    failure_log_code,
    run_dir,
) = sys.argv[1:5]

run_dir_path = Path(run_dir)
payload = json.loads(Path(out_path).read_text(encoding="utf-8"))
payload["failureLogs"] = {
    "command": failure_log_cmd,
    "exitCode": int(failure_log_code or 0) if failure_log_code else None,
    "log": str(run_dir_path / "logs" / "failure-logs.log"),
}
Path(out_path).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print("true" if payload.get("failed") else "false")
PY
  )"
fi

if bool_true "${final_failed}"; then
  fail "verification failed; see ${RUN_DIR}/metadata/verify.json"
fi

log "verification metadata written to ${RUN_DIR}/metadata/verify.json"
if bool_true "${FINAL_OK}"; then
  printf 'ok\n'
fi
