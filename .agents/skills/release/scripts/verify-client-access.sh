#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/common.sh"

usage() {
  cat <<'EOF'
usage: verify-client-access.sh [options]

Run macOS-side client/API checks against the installed appliance without
storing tokens in logs or metadata.
Set ZON_WS to the absolute workspace containing the appliance-code checkout.

Options:
  --install-config PATH    Install role file (client_verification.*, install.appliance_profile)
  --devhost-config PATH    Optional Mac orchestrator config (target_host.alias → connect IP).
  --connect-ip IP          Force IPv4 for curl --resolve when base_url is a landns FQDN.
  --appliance-profile NAME Effective installed appliance profile.
  --run-dir DIR            Local run directory.
  --final-ok               Print ok when all checks pass.
EOF
}

INSTALL_CONFIG=""
DEVHOST_CONFIG=""
CONNECT_IP=""
APPLIANCE_PROFILE=""
RUN_DIR=""
FINAL_OK="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --install-config|--config)
      INSTALL_CONFIG="${2:-}"
      shift 2
      ;;
    --devhost-config)
      DEVHOST_CONFIG="${2:-}"
      shift 2
      ;;
    --connect-ip)
      CONNECT_IP="${2:-}"
      shift 2
      ;;
    --appliance-profile)
      APPLIANCE_PROFILE="${2:-}"
      shift 2
      ;;
    --run-dir)
      RUN_DIR="${2:-}"
      shift 2
      ;;
    --final-ok)
      FINAL_OK="true"
      shift 1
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

[[ -n "${INSTALL_CONFIG}" ]] || fail "requires --install-config PATH"
INSTALL_CONFIG="$(require_config_path "${INSTALL_CONFIG}")"
require_cmd curl
require_cmd python3

if [[ -z "${RUN_DIR}" ]]; then
  RUN_DIR="$(default_release_run_dir)"
fi
BASE_URL="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.base_url" || true)"
# A fresh-install client check must authenticate as the administrator that the
# bootstrap stage actually created.  A stale client_verification.username
# (often the old default "admin") must not override that account name.
USERNAME="$(config_get_optional "${INSTALL_CONFIG}" "install.bootstrap_admin_username" || true)"
if [[ -z "${USERNAME}" ]]; then
  USERNAME="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.username" || true)"
fi
if [[ -z "${BASE_URL}" ]]; then
  if BASE_URL="$(derive_client_base_url_from_install "${INSTALL_CONFIG}" 2>/dev/null)"; then
    log "derived client_verification.base_url from install.appliance_name + install.dns_zone: ${BASE_URL}"
  else
    BASE_URL="https://192.168.1.101"
  fi
fi
reject_placeholder_client_base_url "${BASE_URL}" "client_verification.base_url"
USERNAME="${USERNAME:-admin}"
PASSWORD="${APPLIANCE_FIRST_ADMIN_PASSWORD:-}"
if [[ -z "${APPLIANCE_PROFILE}" ]]; then
  APPLIANCE_PROFILE="$(config_get_optional "${INSTALL_CONFIG}" "install.appliance_profile" || true)"
fi
APPLIANCE_PROFILE="$(require_appliance_profile "${INSTALL_CONFIG}" "${APPLIANCE_PROFILE}")"
code_repo_dir="$(zon_workspace_repo appliance-code)"

if [[ -z "${CONNECT_IP}" ]]; then
  CONNECT_IP="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.connect_ip" || true)"
fi
if [[ -z "${CONNECT_IP}" && -n "${DEVHOST_CONFIG}" ]]; then
  DEVHOST_CONFIG="$(require_config_path "${DEVHOST_CONFIG}")"
  parse_target_host_cluster "${DEVHOST_CONFIG}"
  if CONNECT_IP="$(ssh_target_ipv4 "${TARGET_BOOTSTRAP_HOST}" 2>/dev/null)"; then
    :
  else
    CONNECT_IP=""
  fi
fi

setup_client_connect_resolve "${BASE_URL}" "${CONNECT_IP}"
CLIENT_TLS_TERMINATION="$(config_get_optional "${INSTALL_CONFIG}" install.tls_termination || true)"
CLIENT_TLS_TERMINATION="$(printf '%s' "${CLIENT_TLS_TERMINATION}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
DIRECT_TARGET_CONNECT_IP="${CONNECT_IP}"
if [[ -z "${DIRECT_TARGET_CONNECT_IP}" ]] && is_ipv4_literal "${CLIENT_RESOLVE_HOST}"; then
  DIRECT_TARGET_CONNECT_IP="${CLIENT_CONNECT_IP}"
fi
PROBE_BASE_URL="$(verification_target_origin "${BASE_URL}" "${CLIENT_TLS_TERMINATION}" "${DIRECT_TARGET_CONNECT_IP}")"
if [[ "${PROBE_BASE_URL}" != "${BASE_URL}" ]]; then
  BASE_URL="${PROBE_BASE_URL}"
  setup_client_connect_resolve "${BASE_URL}" "${CLIENT_CONNECT_IP}"
fi
if [[ ${#CLIENT_CURL_EXTRA[@]} -gt 0 ]]; then
  log "client verify: mapping ${CLIENT_RESOLVE_HOST} → ${CLIENT_CONNECT_IP} via curl --resolve (Mac may not use appliance landns)"
fi
STRICT_TLS="$(config_get_optional "${INSTALL_CONFIG}" client_verification.strict_tls || true)"
CLIENT_CURL_FLAGS=-skS
if bool_true "${STRICT_TLS}"; then CLIENT_CURL_FLAGS=-sS; fi
client_curl() {
  # bash 3.2 + set -u: empty "${arr[@]}" is unbound.
  if [[ ${#CLIENT_CURL_EXTRA[@]} -gt 0 ]]; then
    curl "${CLIENT_CURL_FLAGS}" "${CLIENT_CURL_EXTRA[@]}" "$@"
  else
    curl "${CLIENT_CURL_FLAGS}" "$@"
  fi
}

ensure_release_run_dirs "${RUN_DIR}"
# Replace prior successful evidence before the first request. A failed rerun
# must never inherit a green metadata file from an earlier attempt.
python3 - "${RUN_DIR}/metadata/client-verify.json" "${RUN_DIR}/metadata/installed-api.json" <<'PY'
import json
from pathlib import Path
import sys
for path in sys.argv[1:]:
    Path(path).write_text(json.dumps({"status": "failed", "reason": "Client verification did not complete"}) + "\n")
PY

if bool_true "$(config_get_optional "${INSTALL_CONFIG}" "install.bootstrap_admin" || true)"; then
  PASSWORD="$(resolve_secret "APPLIANCE_FIRST_ADMIN_PASSWORD" "Appliance first-admin password")"
  [[ -n "${PASSWORD}" ]] || fail "admin bootstrap verification requires a password"
fi

TEMP_PAYLOAD_FILES=()
cleanup_temp_payload_files() {
  local path
  for path in "${TEMP_PAYLOAD_FILES[@]:-}"; do
    if [[ -n "${path}" ]]; then
      rm -f "${path}"
    fi
  done
}
trap cleanup_temp_payload_files EXIT

make_temp_payload_file() {
  local target_var="$1"
  local name="$2"
  local path
  path="$(mktemp "${RUN_DIR}/logs/.${name}.XXXXXX.json")"
  chmod 600 "${path}"
  TEMP_PAYLOAD_FILES+=("${path}")
  printf -v "${target_var}" '%s' "${path}"
}

http_status_code() {
  local meta_file="$1"
  awk '/^HTTP\// {code=$2} END {print code}' "${meta_file}"
}

require_http_success() {
  local name="$1"
  local meta_file="$2"
  local body_file="$3"
  local code
  code="$(http_status_code "${meta_file}")"
  if [[ "${code}" != "200" ]]; then
    fail "${name} returned HTTP ${code:-unknown}; want 200; body: ${body_file}; metadata: ${meta_file}"
  fi
  local media
  media="$(awk 'tolower($1)=="content-type:" {value=tolower($2); sub(/\r/,"",value); sub(/;.*/,"",value)} END {print value}' "${meta_file}")"
  [[ "${media}" == "application/json" ]] || fail "${name} did not return application/json; metadata: ${meta_file}"
}

is_positive_integer() {
  [[ "${1:-}" =~ ^[1-9][0-9]*$ ]]
}

TOKEN=""
if [[ -n "${PASSWORD}" ]]; then
LOGIN_BODY_FILE="${RUN_DIR}/logs/client-login-body.json"
LOGIN_META_FILE="${RUN_DIR}/logs/client-login-meta.txt"
LOGIN_REQUEST_FILE="${RUN_DIR}/logs/client-login-request.json"
make_temp_payload_file LOGIN_PAYLOAD_FILE "client-login-payload"
make_temp_payload_file LOGIN_RAW_BODY_FILE "client-login-response"
make_temp_payload_file LOGIN_RAW_META_FILE "client-login-headers"
SESSION_BODY_FILE="${RUN_DIR}/logs/client-session-body.json"
SESSION_META_FILE="${RUN_DIR}/logs/client-session-meta.txt"
SESSION_REQUEST_FILE="${RUN_DIR}/logs/client-session-request.json"
OPERATORS_BODY_FILE="${RUN_DIR}/logs/client-operators-body.json"
OPERATORS_META_FILE="${RUN_DIR}/logs/client-operators-meta.txt"
OPERATORS_REQUEST_FILE="${RUN_DIR}/logs/client-operators-request.json"
ARTIFACT_ENABLED="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.artifact.enabled" || true)"
ARTIFACT_EXPECT_DENIED_SCOPE="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.artifact.expect_denied_scope" || true)"
ARTIFACT_OCI_SMOKE_CMD="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.artifact.oci_smoke_command" || true)"
ARTIFACT_ORAS_SMOKE_CMD="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.artifact.oras_smoke_command" || true)"
ARTIFACT_OFFLINE_SMOKE_CMD="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.artifact.offline_smoke_command" || true)"
if [[ -z "${ARTIFACT_ENABLED}" ]]; then
  if profile_supports_artifacts "${APPLIANCE_PROFILE}"; then
    ARTIFACT_ENABLED="true"
  else
    ARTIFACT_ENABLED="false"
  fi
elif profile_supports_artifacts "${APPLIANCE_PROFILE}" && ! bool_true "${ARTIFACT_ENABLED}"; then
  fail "client_verification.artifact.enabled=false conflicts with appliance profile ${APPLIANCE_PROFILE}; set it to true or select a profile without artifact capability"
elif ! profile_supports_artifacts "${APPLIANCE_PROFILE}" && bool_true "${ARTIFACT_ENABLED}"; then
  fail "client_verification.artifact.enabled=true conflicts with appliance profile ${APPLIANCE_PROFILE}; set it to false or select an artifact-capable profile"
fi
if [[ -z "${ARTIFACT_EXPECT_DENIED_SCOPE}" ]]; then
  if [[ "${USERNAME}" == "admin" ]]; then
    ARTIFACT_EXPECT_DENIED_SCOPE="false"
  else
    ARTIFACT_EXPECT_DENIED_SCOPE="true"
  fi
fi
CLIENT_LOGIN_PASSWORD="${PASSWORD}" python3 - "${LOGIN_REQUEST_FILE}" "${LOGIN_PAYLOAD_FILE}" "${BASE_URL}/api/v1/auth/login" "${USERNAME}" <<'PY'
import json
import os
from pathlib import Path
import sys

out_path, payload_path, url, username = sys.argv[1:5]
password = os.environ["CLIENT_LOGIN_PASSWORD"]

payload = {
    "method": "POST",
    "url": url,
    "headers": {
        "Content-Type": "application/json",
    },
    "body": {
        "username": username,
        "password": "<redacted>",
    },
    "bodyFields": ["username", "password"],
}

Path(out_path).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
Path(payload_path).write_text(json.dumps({"username": username, "password": password}, separators=(",", ":")) + "\n", encoding="utf-8")
PY

log "running client login check against ${BASE_URL}"
login_curl_code="0"
client_curl \
  -H 'Content-Type: application/json' \
  --data-binary "@${LOGIN_PAYLOAD_FILE}" \
  -o "${LOGIN_RAW_BODY_FILE}" \
  -D "${LOGIN_RAW_META_FILE}" \
  "${BASE_URL}/api/v1/auth/login" || login_curl_code="$?"
# Retain only safe diagnostic headers before status/body assertions, including
# when curl receives partial headers and then fails. Raw cookies stay temporary.
python3 - "${LOGIN_RAW_META_FILE}" "${LOGIN_META_FILE}" <<'PY'
from pathlib import Path
import sys

lines = []
for line in Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace").splitlines():
    if line.startswith("HTTP/"):
        lines.append(" ".join(line.split()[:2]))
    elif line and not line[0].isspace() and ":" in line:
        name, value = line.split(":", 1)
        safe = value.strip() if name.lower() in {"content-type", "content-length"} else "<redacted>"
        lines.append(f"{name}: {safe}")
Path(sys.argv[2]).write_text("\n".join(lines) + "\n", encoding="utf-8")
PY
[[ "${login_curl_code}" == "0" ]] || fail "client login transport failed; metadata: ${LOGIN_META_FILE}"
require_http_success "client login" "${LOGIN_META_FILE}" "${LOGIN_RAW_BODY_FILE}"

TOKEN="$(python3 - "${LOGIN_RAW_BODY_FILE}" "${LOGIN_BODY_FILE}" <<'PY'
import json
from pathlib import Path
import sys

data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
token = data.get("accessToken", "")
if not token:
    raise SystemExit("missing accessToken in login response")
redacted = {key: "<redacted>" if any(part in key.lower() for part in ("token", "password", "secret")) else value
            for key, value in data.items()}
Path(sys.argv[2]).write_text(json.dumps(redacted) + "\n")
print(token)
PY
)"

make_temp_payload_file CLIENT_AUTH_CONFIG "client-auth"
CLIENT_SESSION_TOKEN="${TOKEN}" python3 - "${CLIENT_AUTH_CONFIG}" <<'PY'
import json
import os
from pathlib import Path
import sys
value = os.environ["CLIENT_SESSION_TOKEN"]
if "\r" in value or "\n" in value:
    raise SystemExit("invalid session token")
Path(sys.argv[1]).write_text("header = " + json.dumps("Authorization: Bearer " + value) + "\n")
PY

python3 - "${SESSION_REQUEST_FILE}" "${BASE_URL}/api/v1/auth/session" <<'PY'
import json
from pathlib import Path
import sys

out_path, url = sys.argv[1:3]

payload = {
    "method": "GET",
    "url": url,
    "headers": {
        "Authorization": "Bearer <redacted>",
    },
}

Path(out_path).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY

log "running client session check"
client_curl \
  --config "${CLIENT_AUTH_CONFIG}" \
  -o "${SESSION_BODY_FILE}" \
  -D "${SESSION_META_FILE}" \
  "${BASE_URL}/api/v1/auth/session"
require_http_success "client session" "${SESSION_META_FILE}" "${SESSION_BODY_FILE}"

python3 - "${OPERATORS_REQUEST_FILE}" "${BASE_URL}/api/v1/operators" <<'PY'
import json
from pathlib import Path
import sys

out_path, url = sys.argv[1:3]

payload = {
    "method": "GET",
    "url": url,
    "headers": {
        "Authorization": "Bearer <redacted>",
    },
}

Path(out_path).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY

log "running client operators check"
client_curl \
  --config "${CLIENT_AUTH_CONFIG}" \
  -o "${OPERATORS_BODY_FILE}" \
  -D "${OPERATORS_META_FILE}" \
  "${BASE_URL}/api/v1/operators"
require_http_success "client operators" "${OPERATORS_META_FILE}" "${OPERATORS_BODY_FILE}"

python3 - "${RUN_DIR}/metadata/client-verify.json" "${INSTALL_CONFIG}" "${BASE_URL}" "${USERNAME}" \
  "${LOGIN_BODY_FILE}" "${LOGIN_META_FILE}" "${LOGIN_REQUEST_FILE}" \
  "${SESSION_BODY_FILE}" "${SESSION_META_FILE}" "${SESSION_REQUEST_FILE}" \
  "${OPERATORS_BODY_FILE}" "${OPERATORS_META_FILE}" "${OPERATORS_REQUEST_FILE}" <<'PY'
import json
from pathlib import Path
import sys

(
    out_path,
    config_path,
    base_url,
    username,
    login_body,
    login_meta,
    login_request,
    session_body,
    session_meta,
    session_request,
    operators_body,
    operators_meta,
    operators_request,
) = sys.argv[1:]

def status_code(path: str):
    code = None
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        if line.startswith("HTTP/"):
            parts = line.split()
            if len(parts) >= 2 and parts[1].isdigit():
                code = int(parts[1])
    return code

def summarize_json(path: str):
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    if isinstance(data, dict):
      summary = {"keys": sorted(data.keys())}
      if "accessToken" in data:
        summary["hasAccessToken"] = True
      if "items" in data and isinstance(data["items"], list):
        summary["operatorCount"] = len(data["items"])
      return summary
    if isinstance(data, list):
      return {"type": "list", "count": len(data)}
    return {"type": type(data).__name__}

def load_json_object(path: str):
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise SystemExit(f"{path} did not contain a JSON object")
    return data

def load_request(path: str):
    return json.loads(Path(path).read_text(encoding="utf-8"))

payload = {
    "installConfigPath": config_path,
    "status": "failed",
    "baseUrl": base_url,
    "username": username,
    "checks": {
        "login": {
            "request": load_request(login_request),
            "requestLog": login_request,
            "statusCode": status_code(login_meta),
            "summary": summarize_json(login_body),
            "bodyLog": login_body,
            "metaLog": login_meta,
        },
        "session": {
            "request": load_request(session_request),
            "requestLog": session_request,
            "statusCode": status_code(session_meta),
            "summary": summarize_json(session_body),
            "bodyLog": session_body,
            "metaLog": session_meta,
        },
        "operators": {
            "request": load_request(operators_request),
            "requestLog": operators_request,
            "statusCode": status_code(operators_meta),
            "summary": summarize_json(operators_body),
            "bodyLog": operators_body,
            "metaLog": operators_meta,
        },
    },
}

for key in ("login", "session", "operators"):
    code = payload["checks"][key]["statusCode"]
    if code != 200:
        raise SystemExit(f"{key} returned HTTP {code}; want 200")

session = load_json_object(session_body)
if session.get("username") != username or session.get("authMethod") != "session":
    raise SystemExit("session does not identify the requested session user")
operators = load_json_object(operators_body)
if not isinstance(operators.get("items"), list):
    raise SystemExit("operators response must contain an items array")

Path(out_path).write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY


artifact_args=(
  --base-url "${BASE_URL}"
  --username "${USERNAME}"
  --run-dir "${RUN_DIR}"
  --oci-smoke-command "${ARTIFACT_OCI_SMOKE_CMD}"
  --oras-smoke-command "${ARTIFACT_ORAS_SMOKE_CMD}"
  --offline-smoke-command "${ARTIFACT_OFFLINE_SMOKE_CMD}"
)
if [[ -n "${CLIENT_CONNECT_IP}" ]] && ! is_ipv4_literal "${CLIENT_RESOLVE_HOST}"; then
  artifact_args+=(--connect-ip "${CLIENT_CONNECT_IP}")
fi
if bool_true "${ARTIFACT_ENABLED}"; then
  artifact_args+=(--enabled)
fi
if bool_true "${ARTIFACT_EXPECT_DENIED_SCOPE}"; then
  artifact_args+=(--expect-denied-scope)
fi
APPLIANCE_ACCESS_TOKEN="${TOKEN}" python3 "${SCRIPT_DIR}/verify-artifact-access.py" \
  "${artifact_args[@]}" >"${RUN_DIR}/logs/client-artifact-verification.json"
else
  log "console credentials not supplied; authenticated console and artifact checks will be reported as unrun"
fi

# Keep console and operator audiences distinct. Login creates a session only;
# the product smoke client itself performs GET requests exclusively.
OPERATOR_TOKEN="${APPLIANCE_OPERATOR_TOKEN:-}"
OPERATOR_USERNAME="$(config_get_optional "${INSTALL_CONFIG}" "install.bootstrap_operator_username" || true)"
if [[ -z "${OPERATOR_TOKEN}" ]] && bool_true "$(config_get_optional "${INSTALL_CONFIG}" "install.bootstrap_operator" || true)"; then
  APPLIANCE_FIRST_OPERATOR_PASSWORD="$(resolve_secret "APPLIANCE_FIRST_OPERATOR_PASSWORD" "Appliance first-operator password")"
  [[ -n "${APPLIANCE_FIRST_OPERATOR_PASSWORD}" ]] || fail "operator bootstrap verification requires a password"
  export APPLIANCE_FIRST_OPERATOR_PASSWORD
fi
if [[ -z "${OPERATOR_TOKEN}" && -n "${APPLIANCE_FIRST_OPERATOR_PASSWORD:-}" && -z "${OPERATOR_USERNAME}" ]]; then
  fail "operator verification password requires install.bootstrap_operator_username"
fi
if [[ -z "${OPERATOR_TOKEN}" && -n "${OPERATOR_USERNAME}" && -n "${APPLIANCE_FIRST_OPERATOR_PASSWORD:-}" ]]; then
  make_temp_payload_file OPERATOR_LOGIN_PAYLOAD "operator-client-login"
  make_temp_payload_file OPERATOR_LOGIN_BODY "operator-client-login-response"
  make_temp_payload_file OPERATOR_LOGIN_META "operator-client-login-meta"
  OPERATOR_LOGIN_USERNAME="${OPERATOR_USERNAME}" python3 - "${OPERATOR_LOGIN_PAYLOAD}" <<'PY'
import json
import os
from pathlib import Path
import sys
Path(sys.argv[1]).write_text(json.dumps({"username": os.environ["OPERATOR_LOGIN_USERNAME"],
    "password": os.environ["APPLIANCE_FIRST_OPERATOR_PASSWORD"], "domain": "local"}))
PY
  client_curl -H 'Content-Type: application/json' --data-binary "@${OPERATOR_LOGIN_PAYLOAD}" \
    -o "${OPERATOR_LOGIN_BODY}" -D "${OPERATOR_LOGIN_META}" "${BASE_URL}/api/v1/operator/auth/login"
  require_http_success "operator client login" "${OPERATOR_LOGIN_META}" "${OPERATOR_LOGIN_BODY}"
  OPERATOR_TOKEN="$(python3 - "${OPERATOR_LOGIN_BODY}" <<'PY'
import json
from pathlib import Path
import sys
token = json.loads(Path(sys.argv[1]).read_text()).get("accessToken")
if not isinstance(token, str) or not token:
    raise SystemExit("operator login did not return an access token")
print(token)
PY
)"
fi
# Product APIs may be host-scoped even when console checks use a LAN IP.
# Keep the installed public hostname (HTTP Host and TLS SNI) and dial the
# already-resolved target IP; do not change ingress or authorization policy.
PRODUCT_BASE_URL="$(config_get_optional "${INSTALL_CONFIG}" "install.public_origin" || true)"
PRODUCT_BASE_URL="$(printf '%s' "${PRODUCT_BASE_URL}" | tr -d '[:space:]')"
read_install_origins "${INSTALL_CONFIG}"
PRODUCT_PROVIDER_ORIGIN="${PROVIDER_ORIGIN}"
PRODUCT_OPERATOR_ORIGIN="${OPERATOR_ORIGIN}"
if [[ -z "${PRODUCT_BASE_URL}" ]]; then
  PRODUCT_BASE_URL="$(derive_client_base_url_from_install "${INSTALL_CONFIG}" 2>/dev/null || printf '%s' "${BASE_URL}")"
fi
# Apply the same direct-listener mapping to console, public and audience probes.
# Configured business origins are never changed or written back to config.
PRODUCT_BASE_URL="$(verification_target_origin "${PRODUCT_BASE_URL}" "${CLIENT_TLS_TERMINATION}" "${DIRECT_TARGET_CONNECT_IP}")"
PRODUCT_PROVIDER_ORIGIN="$(verification_target_origin "${PRODUCT_PROVIDER_ORIGIN}" "${CLIENT_TLS_TERMINATION}" "${DIRECT_TARGET_CONNECT_IP}")"
PRODUCT_OPERATOR_ORIGIN="$(verification_target_origin "${PRODUCT_OPERATOR_ORIGIN}" "${CLIENT_TLS_TERMINATION}" "${DIRECT_TARGET_CONNECT_IP}")"
log "running product API checks against ${PRODUCT_BASE_URL} (target IP: ${CLIENT_CONNECT_IP:-DNS})"
product_args=(--code-dir "${code_repo_dir}" --run-dir "${RUN_DIR}" --base-url "${PRODUCT_BASE_URL}"
  --expected-profile "${APPLIANCE_PROFILE}")
if ! bool_true "${STRICT_TLS}"; then product_args+=(--insecure); fi
if [[ -n "$(config_get_optional "${INSTALL_CONFIG}" install.recovery_set_path || true)" ]]; then
  recovery_archive="$(config_get_optional "${INSTALL_CONFIG}" install.recovery_bundle_export_dir || true)"
  if [[ -n "${recovery_archive}" ]]; then
    product_args+=(--recovery-archive-dir "${recovery_archive}")
  fi
fi
if [[ -n "${CLIENT_CONNECT_IP}" ]]; then
  product_args+=(--connect-ip "${CLIENT_CONNECT_IP}")
fi
if [[ -n "${PRODUCT_PROVIDER_ORIGIN}" ]]; then
  product_args+=(--provider-origin "${PRODUCT_PROVIDER_ORIGIN}")
fi
if [[ -n "${PRODUCT_OPERATOR_ORIGIN}" ]]; then
  product_args+=(--operator-origin "${PRODUCT_OPERATOR_ORIGIN}")
fi
MINI_APP_SESSIONS_FILE="${APPLIANCE_MINI_APP_SESSIONS_FILE:-$(config_get_optional "${INSTALL_CONFIG}" "client_verification.mini_apps.sessions_file" || true)}"
MINI_APP_LOCAL_ACTORS="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.mini_apps.local_otp_actors_file" || true)"
MINI_APP_REQUIRE_AUTH="$(config_get_optional "${INSTALL_CONFIG}" "client_verification.mini_apps.require_authenticated" || true)"
if [[ -n "${MINI_APP_REQUIRE_AUTH}" ]]; then
  MINI_APP_REQUIRE_AUTH="$(config_require_bool "${INSTALL_CONFIG}" "client_verification.mini_apps.require_authenticated")"
fi
if bool_true "${MINI_APP_REQUIRE_AUTH}"; then
  product_args+=(--require-mini-app-auth)
fi
if [[ -n "${MINI_APP_LOCAL_ACTORS}" ]]; then
  # The adapter checks these inputs only when supported mini-apps are installed.
  product_args+=(--local-otp-actors-file "${MINI_APP_LOCAL_ACTORS}"
    --local-otp-mode "$(config_get_optional "${INSTALL_CONFIG}" install.auth_service_otp_delivery_mode || true)")
  if [[ -n "${DEVHOST_CONFIG}" ]]; then
    parse_target_host_cluster "${DEVHOST_CONFIG}"
    product_args+=(--local-otp-target "${TARGET_BOOTSTRAP_HOST}")
  fi
fi
APPLIANCE_ACCESS_TOKEN="${TOKEN}" APPLIANCE_OPERATOR_TOKEN="${OPERATOR_TOKEN}" \
  APPLIANCE_MINI_APP_SESSIONS_FILE="${MINI_APP_SESSIONS_FILE}" \
  python3 "${SCRIPT_DIR}/installed-api-checks.py" "${product_args[@]}"

python3 - "${RUN_DIR}/metadata/client-verify.json" "${RUN_DIR}/metadata/artifact-client-verify.json" "${RUN_DIR}/metadata/installed-api.json" "${BASE_URL}" "${TOKEN:+authenticated}" <<'PY'
import json
from pathlib import Path
import sys

client_path, artifact_path, product_path = map(Path, sys.argv[1:4])
if sys.argv[5]:
    client = json.loads(client_path.read_text(encoding="utf-8"))
    client.setdefault("checks", {})["artifact"] = json.loads(artifact_path.read_text(encoding="utf-8"))
else:
    client = {"baseUrl": sys.argv[4], "checks": {},
              "unrunAuthenticatedChecks": ["login", "session", "operators", "artifact"]}
client["checks"]["productAPI"] = json.loads(product_path.read_text())
client["status"] = "warning" if client.get("unrunAuthenticatedChecks") else client["checks"]["productAPI"]["status"]
client_path.write_text(json.dumps(client, indent=2, sort_keys=True) + "\n", encoding="utf-8")
PY

log "client verification metadata written to ${RUN_DIR}/metadata/client-verify.json"
if bool_true "${FINAL_OK}"; then
  printf 'ok\n'
fi
