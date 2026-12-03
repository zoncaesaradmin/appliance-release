#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/common.sh"

usage() {
  cat <<'EOF'
usage: bootstrap-default-tenant-member.sh [options]

Create the configured member of the seeded default tenant through the
product-owned control-plane API. Safe to rerun: an existing username is kept.

Options:
  --config PATH            Devhost config (target_host.alias → connect IP)
  --install-config PATH    Install role file
  --run-dir DIR            Local release run directory
EOF
}

DEVHOST_CONFIG=""
INSTALL_CONFIG=""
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

[[ -n "${DEVHOST_CONFIG}" ]] || fail "requires --config PATH"
[[ -n "${INSTALL_CONFIG}" ]] || fail "requires --install-config PATH"
DEVHOST_CONFIG="$(require_config_path "${DEVHOST_CONFIG}")"
INSTALL_CONFIG="$(require_config_path "${INSTALL_CONFIG}")"
require_cmd curl
require_cmd python3

if [[ -z "${RUN_DIR}" ]]; then
  RUN_DIR="$(default_release_run_dir)"
fi
ensure_release_run_dirs "${RUN_DIR}"

BASE_URL="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.base_url" || true)"
if [[ -z "${BASE_URL}" ]]; then
  BASE_URL="$(derive_client_base_url_from_install "${INSTALL_CONFIG}" || true)"
fi
[[ -n "${BASE_URL}" ]] || fail "set client_verification.base_url or install.appliance_name + install.dns_zone"
reject_placeholder_client_base_url "${BASE_URL}" "client_verification.base_url"

parse_target_host_cluster "${DEVHOST_CONFIG}"
CONNECT_IP="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.connect_ip" || true)"
if [[ -z "${CONNECT_IP}" ]]; then
  CONNECT_IP="$(ssh_target_ipv4 "${TARGET_BOOTSTRAP_HOST}" 2>/dev/null || true)"
fi
setup_client_connect_resolve "${BASE_URL}" "${CONNECT_IP}"

client_curl() {
  if [[ ${#CLIENT_CURL_EXTRA[@]} -gt 0 ]]; then
    curl -skS "${CLIENT_CURL_EXTRA[@]}" "$@"
  else
    curl -skS "$@"
  fi
}

ADMIN_USERNAME="$(config_get_optional "${INSTALL_CONFIG}" "install.bootstrap_admin_username" || true)"
ADMIN_USERNAME="${ADMIN_USERNAME:-$(config_get_optional "${INSTALL_CONFIG}" "client_verification.username" || true)}"
ADMIN_USERNAME="${ADMIN_USERNAME:-admin}"
MEMBER_USERNAME="$(config_get_optional "${INSTALL_CONFIG}" "install.bootstrap_default_tenant_member_username" || true)"
MEMBER_DISPLAY_NAME="$(config_get_optional "${INSTALL_CONFIG}" "install.bootstrap_default_tenant_member_display_name" || true)"
MEMBER_DISPLAY_NAME="${MEMBER_DISPLAY_NAME:-Default Tenant Member}"
[[ -n "${MEMBER_USERNAME}" ]] || fail "install.bootstrap_default_tenant_member_username is required"

ADMIN_PASSWORD="$(resolve_secret "APPLIANCE_FIRST_ADMIN_PASSWORD" "Appliance first-admin password")"
MEMBER_PASSWORD="$(resolve_secret "APPLIANCE_DEFAULT_TENANT_MEMBER_PASSWORD" "Default tenant member password")"

TEMP_FILES=()
cleanup_temp_files() {
  local path
  for path in "${TEMP_FILES[@]:-}"; do
    [[ -z "${path}" ]] || rm -f "${path}"
  done
}
trap cleanup_temp_files EXIT

new_temp_file() {
  local name="$1"
  local path
  path="$(mktemp "${RUN_DIR}/logs/.${name}.XXXXXX")"
  chmod 600 "${path}"
  TEMP_FILES+=("${path}")
  printf '%s\n' "${path}"
}

request_json() {
  local method="$1"
  local path="$2"
  local body_file="$3"
  local payload_file="${4:-}"
  local status
  local rc
  set +e
  if [[ -n "${payload_file}" ]]; then
    status="$(client_curl --config "${ADMIN_AUTH_CONFIG}" -X "${method}" -H 'Content-Type: application/json' --data-binary "@${payload_file}" -o "${body_file}" -w '%{http_code}' "${BASE_URL}${path}")"
  else
    status="$(client_curl --config "${ADMIN_AUTH_CONFIG}" -X "${method}" -o "${body_file}" -w '%{http_code}' "${BASE_URL}${path}")"
  fi
  rc=$?
  set -e
  [[ "${rc}" -eq 0 ]] || fail "control-plane request failed: ${method} ${path}"
  printf '%s\n' "${status}"
}

LOGIN_PAYLOAD="$(new_temp_file "default-tenant-login")"
LOGIN_BODY="$(new_temp_file "default-tenant-login-response")"
MEMBERS_BODY="$(new_temp_file "default-tenant-members")"
CREATE_PAYLOAD="$(new_temp_file "default-tenant-member-create")"
CREATE_BODY="$(new_temp_file "default-tenant-member-response")"

ADMIN_USERNAME="${ADMIN_USERNAME}" ADMIN_PASSWORD="${ADMIN_PASSWORD}" python3 - "${LOGIN_PAYLOAD}" <<'PY'
import json
import os
import sys

with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump({
        "username": os.environ["ADMIN_USERNAME"],
        "password": os.environ["ADMIN_PASSWORD"],
        "domain": "local",
    }, handle)
PY

set +e
LOGIN_STATUS="$(client_curl -X POST -H 'Content-Type: application/json' --data-binary "@${LOGIN_PAYLOAD}" -o "${LOGIN_BODY}" -w '%{http_code}' "${BASE_URL}/api/v1/auth/login")"
LOGIN_RC=$?
set -e
[[ "${LOGIN_RC}" -eq 0 ]] || fail "control-plane administrator login failed"
[[ "${LOGIN_STATUS}" == "200" ]] || fail "control-plane administrator login returned HTTP ${LOGIN_STATUS}"
ADMIN_TOKEN="$(python3 - "${LOGIN_BODY}" <<'PY'
import json
import sys

body = json.loads(open(sys.argv[1], encoding="utf-8").read())
token = body.get("accessToken", "")
if not token:
    raise SystemExit("login response did not contain accessToken")
print(token)
PY
)"
ADMIN_AUTH_CONFIG="$(new_temp_file "default-tenant-admin-auth")"
ADMIN_TOKEN="${ADMIN_TOKEN}" python3 - "${ADMIN_AUTH_CONFIG}" <<'PY'
import os
import sys

with open(sys.argv[1], "w", encoding="utf-8") as handle:
    handle.write(f'header = "Authorization: Bearer {os.environ["ADMIN_TOKEN"]}"\n')
PY

MEMBERS_STATUS="$(request_json GET "/api/v1/tenants/${DEFAULT_TENANT_ID:-default-tenant}/members" "${MEMBERS_BODY}")"
[[ "${MEMBERS_STATUS}" == "200" ]] || fail "listing default-tenant members returned HTTP ${MEMBERS_STATUS}"
MEMBER_EXISTS="$(python3 - "${MEMBERS_BODY}" "${MEMBER_USERNAME}" <<'PY'
import json
import sys

body = json.loads(open(sys.argv[1], encoding="utf-8").read())
username = sys.argv[2]
print("true" if any(item.get("username") == username for item in body.get("items", [])) else "false")
PY
)"

if [[ "${MEMBER_EXISTS}" == "true" ]]; then
  log "default tenant member already exists: ${MEMBER_USERNAME}"
  RESULT="existing"
else
  MEMBER_USERNAME="${MEMBER_USERNAME}" MEMBER_DISPLAY_NAME="${MEMBER_DISPLAY_NAME}" MEMBER_PASSWORD="${MEMBER_PASSWORD}" python3 - "${CREATE_PAYLOAD}" <<'PY'
import json
import os
import sys

with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump({
        "username": os.environ["MEMBER_USERNAME"],
        "displayName": os.environ["MEMBER_DISPLAY_NAME"],
        "password": os.environ["MEMBER_PASSWORD"],
    }, handle)
PY
  CREATE_STATUS="$(request_json POST "/api/v1/tenants/default-tenant/members" "${CREATE_BODY}" "${CREATE_PAYLOAD}")"
  [[ "${CREATE_STATUS}" == "201" ]] || fail "creating default tenant member returned HTTP ${CREATE_STATUS}"
  log "created default tenant member: ${MEMBER_USERNAME}"
  RESULT="created"
fi

python3 - "${RUN_DIR}/metadata/bootstrap-default-tenant-member.json" "${INSTALL_CONFIG}" "${MEMBER_USERNAME}" "${RESULT}" <<'PY'
import json
import sys
from datetime import datetime, timezone

output, install_config, username, result = sys.argv[1:]
with open(output, "w", encoding="utf-8") as handle:
    json.dump({
        "installConfig": install_config,
        "tenantId": "default-tenant",
        "username": username,
        "result": result,
        "completedAt": datetime.now(timezone.utc).isoformat(),
    }, handle, indent=2)
    handle.write("\n")
PY
