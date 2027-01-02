#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_QUERY="${SCRIPT_DIR}/config_query.py"
source "${SCRIPT_DIR}/../../../../scripts/lib/zon-workspace.sh"

timestamp_utc() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

log() {
  printf '[%s] %s\n' "$(timestamp_utc)" "$*" >&2
}

fail() {
  log "ERROR: $*"
  exit 1
}

verify_local_if_requested() {
  local enabled="$1" code_dir="$2" run_dir="$3"
  if ! bool_true "${enabled}"; then
    log "local tests and coverage skipped (opt in with --verify-local)"
    return 0
  fi
  local verification_log="${run_dir}/logs/local-verification.log"
  mkdir -p "${run_dir}/logs"
  # The loop verifies before its commit/push step. Its child still receives
  # --verify-local, but consumes that attempt's completed result exactly once.
  # This internal handoff is never consulted on the default deployment path.
  if [[ -n "${RELEASE_VERIFIED_LOCAL_RUN_DIR:-}" ]]; then
    python3 - "${RELEASE_VERIFIED_LOCAL_RUN_DIR}" "${code_dir}" <<'PY'
import json
from pathlib import Path
import sys
run, code = map(Path, sys.argv[1:])
evidence = json.loads((run / "metadata/local-verification.json").read_text())
if evidence != {"status": "passed", "codeDir": str(code.resolve())}:
    raise SystemExit("invalid local verification handoff")
PY
    cp "${RELEASE_VERIFIED_LOCAL_RUN_DIR}/logs/local-verification.log" "${verification_log}"
    log "local verification passed before commit/push for this attempt; log: ${verification_log}"
    return 0
  fi
  log "running local tests and coverage (make verify-api); log: ${verification_log}"
  # Clear a previous completion before rerunning an explicitly requested suite.
  rm -f "${run_dir}/metadata/local-verification.json"
  make -C "${code_dir}" verify-api >"${verification_log}" 2>&1 \
    || fail "local verification failed; inspect ${verification_log}"
  mkdir -p "${run_dir}/metadata"
  python3 - "${run_dir}" "${code_dir}" <<'PY'
import json
from pathlib import Path
import sys
run, code = map(Path, sys.argv[1:])
(run / "metadata/local-verification.json").write_text(json.dumps(
    {"status": "passed", "codeDir": str(code.resolve())}) + "\n")
PY
}

require_cmd() {
  local cmd="$1"
  command -v "${cmd}" >/dev/null 2>&1 || fail "required command not found on PATH: ${cmd}"
}

# Forward raw install-time origins. Only zonctl resolves audience defaults;
# release validates syntax early so invalid config cannot start remote work.
read_install_origins() {
  local config_path="$1"
  PUBLIC_ORIGIN="$(config_get_optional "${config_path}" install.public_origin || true)"
  PROVIDER_ORIGIN="$(config_get_optional "${config_path}" install.provider_origin || true)"
  OPERATOR_ORIGIN="$(config_get_optional "${config_path}" install.operator_origin || true)"
  CHANNEL_INTEGRATION_ORIGIN="$(config_get_optional "${config_path}" install.channel_integration_origin || true)"
  python3 - "${PUBLIC_ORIGIN}" "${PROVIDER_ORIGIN}" "${OPERATOR_ORIGIN}" "${CHANNEL_INTEGRATION_ORIGIN}" <<'PY'
import ipaddress
import re
import sys
from urllib.parse import urlsplit
for key, raw in zip(("public_origin", "provider_origin", "operator_origin", "channel_integration_origin"), sys.argv[1:]):
    value = raw.strip()
    if not value:
        continue
    try:
        u = urlsplit(value)
        host = u.hostname or ""
        valid = (u.scheme == "https" and host and not u.username and not u.password
                 and "@" not in u.netloc and u.path in ("", "/") and "?" not in value
                 and "#" not in value and not any(c.isspace() for c in value)
                 and not u.netloc.endswith(":") and (u.port is None or 1 <= u.port <= 65535))
        try:
            ipaddress.ip_address(host)
        except ValueError:
            host = host.rstrip(".")
            valid = valid and len(host) <= 253 and all(
                re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?", part)
                for part in host.split("."))
        if not valid:
            raise ValueError()
    except ValueError:
        raise SystemExit(f"install.{key} must be an HTTPS origin with an optional valid port and no credentials, path, query or fragment")
PY
}

# Probe-only transport mapping. An explicit HTTP URL already names the direct
# listener and keeps its port. Cloudflare HTTPS ports belong to the external
# edge; direct target probes use Traefik's HTTP listener (port 80).
verification_target_origin() {
  local origin="$1" termination="$2" connect_ip="$3"
  if [[ "${termination}" != cloudflare || -z "${connect_ip}" || -z "${origin}" ]]; then
    printf '%s\n' "${origin}"
    return
  fi
  python3 - "${origin}" <<'PY'
from urllib.parse import urlsplit, urlunsplit
import sys
raw = sys.argv[1].strip()
origin = urlsplit(raw)
host = origin.hostname
if (not host or origin.scheme not in {"http", "https"} or "@" in origin.netloc
        or origin.path not in {"", "/"} or "?" in raw or "#" in raw
        or any(c.isspace() for c in raw) or origin.netloc.endswith(":")
        or (origin.port is not None and not 1 <= origin.port <= 65535)):
    raise SystemExit("invalid direct verification origin")
if ":" in host:
    host = "[" + host + "]"
if origin.scheme == "http" and origin.port is not None:
    host += ":" + str(origin.port)
print(urlunsplit(("http", host, origin.path, "", "")))
PY
}

resolve_secret() {
  local env_name="$1"
  local prompt_text="$2"
  local value="${!env_name:-}"

  if [[ -n "${value}" ]]; then
    printf '%s' "${value}"
    return 0
  fi

  # Release commands are normally invoked with `bash`, so the user's
  # interactive shell startup files are not loaded. Read only direct
  # assignments for the requested variable from the common local startup
  # files. Do not source them: startup files can run arbitrary commands and
  # may contain unrelated side effects. The parser intentionally supports
  # simple `export NAME=value` / `NAME=value` forms only.
  local startup_file startup_value
  for startup_file in "${HOME}/.zshrc" "${HOME}/.bashrc" "${HOME}/.bash_profile"; do
    startup_value="$(secret_from_startup_file "${startup_file}" "${env_name}" || true)"
    if [[ -n "${startup_value}" ]]; then
      printf '%s' "${startup_value}"
      return 0
    fi
  done

  if [[ -t 0 ]]; then
    local entered
    read -r -s -p "${prompt_text}: " entered
    printf '\n' >&2
    printf '%s' "${entered}"
    return 0
  fi

  fail "missing secret ${env_name}; export it or run interactively"
}

secret_from_startup_file() {
  local file="$1"
  local env_name="$2"
  local line value

  [[ -r "${file}" ]] || return 1
  [[ "${env_name}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1

  while IFS= read -r line || [[ -n "${line}" ]]; do
    if [[ "${line}" =~ ^[[:space:]]*export[[:space:]]+${env_name}[[:space:]]*=(.*)$ ]]; then
      value="${BASH_REMATCH[1]}"
    elif [[ "${line}" =~ ^[[:space:]]*${env_name}[[:space:]]*=(.*)$ ]]; then
      value="${BASH_REMATCH[1]}"
    else
      continue
    fi

    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    case "${value}" in
      \"*\")
        value="${value:1:${#value}-2}"
        value="${value//\\\"/\"}"
        value="${value//\\\\/\\}"
        ;;
      \'*\')
        value="${value:1:${#value}-2}"
        ;;
      *)
        value="${value%%[[:space:]]*}"
        ;;
    esac
    [[ -n "${value}" ]] || continue
    printf '%s' "${value}"
    return 0
  done < "${file}"

  return 1
}

resolve_env_value() {
  local env_name="$1"
  local label="${2:-environment variable}"
  local value="${!env_name:-}"
  [[ -n "${value}" ]] || fail "missing ${label} ${env_name}; export it before running"
  printf '%s' "${value}"
}

normalize_bool_value() {
  local raw="${1:-}"
  raw="$(printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  case "${raw}" in
    1|true|yes|on)
      printf 'true\n'
      ;;
    0|false|no|off)
      printf 'false\n'
      ;;
    *)
      fail "boolean value must be true or false (got ${1:-<empty>})"
      ;;
  esac
}

ensure_file() {
  local path="$1"
  [[ -f "${path}" ]] || fail "required file not found: ${path}"
}

ensure_dir() {
  local path="$1"
  mkdir -p "${path}"
}

shell_quote() {
  python3 - "$1" <<'PY'
import shlex
import sys

print(shlex.quote(sys.argv[1]))
PY
}

# Fixed product appliance state directory (matches zonctl default and
# scripts/install-release.sh STATE_DIR). Not release config —
# operators override only by editing that product install script after download.
default_appliance_state_dir() {
  printf '%s\n' "/var/lib/zon/state"
}

# Select the standalone retained-volume discard preflight. The signed
# reset executable independently validates installed and staged receipts.
standalone_retained_discard_allowed() {
  python3 - "$1" <<'PY'
import json
import sys
from pathlib import Path

receipt = json.loads(Path(sys.argv[1]).read_text())
deployment = receipt.get("installedDeployment") or {}
providers = [deployment[key] for key in ("messaging", "blob_storage") if deployment.get(key)]
allowed = (receipt.get("installedClusterTopology") == "embedded-etcd-v1"
           and receipt.get("installedClusterNodeCount") == 1
           and deployment.get("availability", "standard") == "standard"
           and bool(providers)
           and all(provider.get("mode") == "standalone" for provider in providers))
print("true" if allowed else "false")
PY
}

# The install coordinator and its build preflight read the same durable
# receipt. zonctl still authorizes the actual lifecycle operation.
probe_target_release_state() (
  local host="$1" log_file="$2" password="$3"
  local target_upgrade_probe_python='import json
import sys
from pathlib import Path

root = Path(sys.argv[1])

def read(name):
    path = root / name
    return json.loads(path.read_bytes()) if path.is_file() else {}

installed = read("installed-state.json")
bootstrap = read("cluster-bootstrap-state.json")
transaction = read("transaction.json")
print(json.dumps({
    "installedVersion": installed.get("installedVersion", ""),
    "installedReleaseId": installed.get("installedReleaseId", ""),
    "installedK3sVersion": installed.get("components", {}).get("k3sVersion", ""),
    "installedDeployment": installed.get("deployment"),
    "installedClusterTopology": (installed.get("cluster") or {}).get("deploymentTopology", ""),
    "installedClusterNodeCount": len((installed.get("cluster") or {}).get("nodes") or []),
    "installedApplianceName": installed.get("applianceName", ""),
    "installedApplianceProfile": installed.get("applianceProfile", ""),
    "installedDNSZone": installed.get("dnsZone", ""),
    "cleanReinstallPending": json.loads(Path("/var/lib/zon/recovery/clean-reinstall-pending.json").read_bytes()) if Path("/var/lib/zon/recovery/clean-reinstall-pending.json").is_file() else None,
    "portableCutoverSetId": read("portable-cutover.json") or "",
    "portableRecoveryCompleted": read("portable-recovery-completed.json"),
    "k3sPresent": Path("/usr/local/bin/k3s").is_file(),
    "preparedInfrastructurePolicy": bootstrap.get("infrastructurePolicy", ""),
    "haMigrationPending": (root / "ha-migration.json").is_file(),
    "recoveryPending": any((root / name).is_file() for name in ("ha-backup.json", "ha-restore.json")),
    "bootstrapPhase": bootstrap.get("phase", ""),
    "finalizationInterrupted": transaction.get("type") == "cluster-finalize" and transaction.get("status") == "in-progress",
    "zonctlPresent": Path("/usr/local/bin/zonctl").is_file(),
}))'
  local command="set -euo pipefail
printf '%s\\n' $(shell_quote "${password}") | sudo -S -p '' python3 -c $(shell_quote "${target_upgrade_probe_python}") $(shell_quote "$(default_appliance_state_dir)")"
  run_ssh_captured "${host}" "${log_file}" "${command}"
)

select_application_refresh_version() {
  local config="$1" probe="$2" reused_metadata="${3:-}"
  local installed requested reused_version installed_k3s
  installed="$(python3 - "${probe}" <<'PY'
import json, re, sys
with open(sys.argv[1], encoding="utf-8") as file:
    receipt = json.load(file)
version = receipt.get("installedVersion")
if (not isinstance(version, str) or not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9.+_-]*", version)
        or not receipt.get("zonctlPresent") or receipt.get("finalizationInterrupted")
        or receipt.get("bootstrapPhase") not in ("", "finalized")):
    sys.exit("application refresh requires a finalized installed appliance")
print(version)
PY
)" || fail "cannot select an installed application-refresh version; inspect ${probe}"
  requested="${PRODUCT_VERSION:-$(config_get_optional "${config}" release.version || true)}"
  if [[ -n "${reused_metadata}" ]]; then
    reused_version="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["releaseVersion"])' "${reused_metadata}")"
    [[ -z "${requested}" || "${requested}" == "${reused_version}" ]] ||
      fail "requested release version ${requested} does not match reusable bundle ${reused_version}"
    requested="${reused_version}"
  fi
  [[ -z "${requested}" || "${requested}" == "${installed}" ]] ||
    fail "--force-application-refresh requires the installed version (${installed}) to match the bundle version (${requested}); use a normal signed upgrade for a version change"
  installed_k3s="$(python3 - "${probe}" <<'PYK3S'
import json, re, sys
with open(sys.argv[1], encoding="utf-8") as source:
    version = json.load(source).get("installedK3sVersion", "")
if not isinstance(version, str) or not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+\+k3s[0-9]+", version):
    sys.exit("application refresh requires an installed K3s pin")
print(version)
PYK3S
)" || fail "cannot select installed K3s pin; inspect ${probe}"
  [[ -z "${K3S_VERSION_OVERRIDE:-}" || "${K3S_VERSION_OVERRIDE}" == "${installed_k3s}" ]] || fail "application refresh cannot change the installed K3s pin"
  export K3S_VERSION_OVERRIDE="${installed_k3s}"
  export PRODUCT_VERSION="${installed}"
  log "application refresh selected installed release version ${PRODUCT_VERSION}"
}

config_get() {
  local config_path="$1"
  local query="$2"
  python3 "${CONFIG_QUERY}" "${config_path}" "${query}"
}

config_get_optional() {
  local config_path="$1"
  local query="$2"
  if python3 "${CONFIG_QUERY}" "${config_path}" "${query}" >/dev/null 2>&1; then
    python3 "${CONFIG_QUERY}" "${config_path}" "${query}"
  else
    return 1
  fi
}

deployment_config_json() {
  python3 "${CONFIG_QUERY}" --optional-json "$1" install.deployment
}

# Bind an explicit fresh-stage replacement approval to the collected
# signed export receipt. Public distributor aliases cannot authorize this.
approved_staged_release_replacement() {
  local config="$1" run_dir="$2" requested
  requested="$(config_get_optional "${config}" install.resume_staged_release_id || true)"
  if [[ -z "${requested}" ]]; then
    return 0
  fi
  [[ "$(resolve_install_bundle_transport "${config}")" == devhost_scp ]] ||
    fail "staged release replacement requires the exact devhost_scp signed export"
  python3 - "${run_dir}/metadata/build-publish.json" "${requested}" <<'PYAPPROVAL'
import json
import sys
from pathlib import Path
receipt = json.loads(Path(sys.argv[1]).read_text())
requested = sys.argv[2]
if not receipt.get("releaseId") or receipt["releaseId"] != requested:
    raise SystemExit("staged replacement approval does not match verified build receipt")
print(requested)
PYAPPROVAL
}

# Omitted deployment configuration retains the installed policy on every
# enrolled server. An explicit object always remains the operator's request.
deployment_config_for_receipt() {
  local requested="$1" receipt="$2"
  if [[ -n "${requested}" ]]; then
    printf '%s\n' "${requested}"
    return
  fi
  python3 - "${receipt}" <<'PYCONFIG'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    deployment = json.load(source).get("installedDeployment")
if deployment is not None:
    if not isinstance(deployment, dict):
        raise SystemExit("invalid deployment receipt")
    print(json.dumps(deployment, separators=(",", ":")))
PYCONFIG
}

# The coordinator only needs this count to scope protected credential delivery
# and installed verification. zonctl validates the full deployment policy.
deployment_ingress_replica_count() {
  python3 - "$1" "$2" <<'PYCONFIG'
import json, sys
config = json.loads(sys.argv[1]) if sys.argv[1] else {}
nodes = int(sys.argv[2])
ingress = config.get("ingress") or {}
count = ingress.get("replicas")
if count is None:
    count = nodes if config.get("availability") == "ha" else 1
if type(count) is not int or not 1 <= count <= nodes:
    raise SystemExit("invalid ingress replica count for server inventory")
print(count)
PYCONFIG
}

# Send the tunnel token only over SSH stdin into a private, unique remote file.
# No token bytes are ever part of arguments, environment variables, or logs.
stage_cloudflare_token() {
  local host="$1" source="$2" remote_token
  remote_token="$(ssh -q -T "${host}" 'umask 077; token_file=$(mktemp /tmp/zon-cloudflared-token.XXXXXXXX) || exit 1; if cat > "$token_file"; then printf "%s\n" "$token_file"; else rm -f -- "$token_file"; exit 1; fi' < "${source}")" || return 1
  [[ "${remote_token}" =~ ^/tmp/zon-cloudflared-token\.[[:alnum:]]{8}$ ]] || return 1
  printf '%s\n' "${remote_token}"
}

resolve_config_path() {
  local explicit_path="${1:-}"

  if [[ -n "${explicit_path}" ]]; then
    printf '%s\n' "${explicit_path}"
    return 0
  fi

  local search_dirs=(
    "${PWD}"
  )
  local config_dir=""
  config_dir="$(cd "$(dirname "${BASH_SOURCE[1]}")" && pwd 2>/dev/null || true)"
  if [[ -n "${config_dir}" ]]; then
    search_dirs+=("${config_dir}")
  fi

  local candidate
  local dir
  for dir in "${search_dirs[@]}"; do
    for candidate in \
      "${dir}/appliance-release.config.yaml" \
      "${dir}/.codex/appliance-release.config.yaml" \
      "${dir}/appliance-release.config.json"; do
      if [[ -f "${candidate}" ]]; then
        printf '%s\n' "${candidate}"
        return 0
      fi
    done
  done

  return 1
}

require_config_path() {
  local config_path=""
  config_path="$(resolve_config_path "${1:-}" || true)"
  [[ -n "${config_path}" ]] || fail "config not provided; use --config PATH"
  ensure_file "${config_path}"
  printf '%s\n' "${config_path}"
}

default_release_run_dir() {
  # Keep the readable UTC timestamp, but add process/random entropy so two
  # release attempts started in the same second cannot select the same run
  # directory and prune each other's metadata while they are still running.
  printf '%s/.run/appliance-release/%s-%s-%s\n' "${PWD}" "$(date -u +%Y%m%dT%H%M%SZ)" "$$" "${RANDOM}"
}

default_release_run_root() {
  printf '%s/.run/appliance-release\n' "${PWD}"
}

# Return the .../.run/appliance-release root for a run dir, or empty if the path
# is not under that fixed layout (refuse to rm -rf arbitrary trees).
appliance_release_run_root_from_run_dir() {
  local run_dir="${1:-}"
  [[ -n "${run_dir}" ]] || return 0
  local resolved
  resolved="$(cd "$(dirname "${run_dir}")" 2>/dev/null && pwd)/$(basename "${run_dir}")" || resolved="${run_dir}"
  case "${resolved}" in
    */.run/appliance-release)
      printf '%s\n' "${resolved}"
      ;;
    */.run/appliance-release/*)
      printf '%s\n' "${resolved%/.run/appliance-release/*}/.run/appliance-release"
      ;;
  esac
}

# Delete prior skill run artifacts under .../.run/appliance-release.
# Optional keep_run_dir is preserved (used when a parent already created this run).
prune_appliance_release_run_root() {
  local root="${1:-}"
  local keep_run_dir="${2:-}"
  local reason="${3:-fresh build}"
  [[ -n "${root}" ]] || return 0
  case "${root}" in
    */.run/appliance-release) ;;
    *)
      fail "refusing to prune unexpected release run root: ${root}"
      ;;
  esac
  if [[ ! -d "${root}" ]]; then
    return 0
  fi
  local keep_resolved=""
  if [[ -n "${keep_run_dir}" && -e "${keep_run_dir}" ]]; then
    keep_resolved="$(cd "${keep_run_dir}" && pwd)"
  fi
  log "pruning prior release run artifacts under ${root} (${reason})"
  local child child_resolved
  shopt -s nullglob
  for child in "${root}"/*; do
    [[ -e "${child}" ]] || continue
    if [[ -n "${keep_resolved}" ]]; then
      child_resolved="$(cd "${child}" && pwd)"
      if [[ "${child_resolved}" == "${keep_resolved}" ]]; then
        continue
      fi
    fi
    # A clean-reinstall archive, key and its exact signed export are recovery
    # inputs. Ordinary release housekeeping must never delete them.
    if [[ -e "${child}/metadata/clean-reinstall-recovery.json" || -d "${child}/recovery-set" ]]; then
      continue
    fi
    rm -rf "${child}"
  done
  shopt -u nullglob
}

# Refuse unexpected trees before any post-success rm -rf on the build host.
# skill_run_root must be .../.run/appliance-release (or empty to skip).
# remote_build_root must be an absolute path with at least two components
# (e.g. /home/zonsys/appliance-build), never / or /tmp.
validate_cleanup_build_host_work_paths() {
  local skill_run_root="${1:-}"
  local remote_build_root="${2:-}"
  if [[ -n "${skill_run_root}" ]]; then
    case "${skill_run_root}" in
      */.run/appliance-release) ;;
      *)
        fail "refusing to clean unexpected release run root: ${skill_run_root}"
        ;;
    esac
  fi
  if [[ -z "${remote_build_root}" ]]; then
    return 0
  fi
  case "${remote_build_root}" in
    /*) ;;
    *)
      fail "remote_build_root must be an absolute path: ${remote_build_root}"
      ;;
  esac
  if [[ "${remote_build_root}" == "/" ]]; then
    fail "refusing to clean remote_build_root=/"
  fi
  local root="${remote_build_root%/}"
  local depth
  depth="$(awk -F/ '{print NF-1}' <<<"${root}")"
  if ((depth < 2)); then
    fail "refusing to clean a shallow remote_build_root: ${root}"
  fi
}

# Delete build-host skill run copies and packaging intermediates after a
# successful e2e. Never deletes the release checkout, repos trees, export/,
# or third-party freeze cache. Safe to call when paths are absent.
cleanup_build_host_work_paths() {
  local skill_run_root="${1:-}"
  local remote_build_root="${2:-}"
  validate_cleanup_build_host_work_paths "${skill_run_root}" "${remote_build_root}"
  if [[ -n "${skill_run_root}" ]]; then
    log "removing skill run artifacts ${skill_run_root}"
    rm -rf "${skill_run_root}"
  fi
  if [[ -z "${remote_build_root}" ]]; then
    return 0
  fi
  local root="${remote_build_root%/}"
  local checkout_run="${root}/release/.run/appliance-release"
  local code_run="${root}/repos/appliance-code/.run"
  local workspace="${root}/workspace"
  local artifacts="${root}/artifacts"
  local p
  for p in "${checkout_run}" "${code_run}" "${workspace}" "${artifacts}"; do
    case "${p}" in
      "${root}"/*) ;;
      *)
        fail "internal cleanup path escaped build root: ${p}"
        ;;
    esac
  done
  log "removing build-host intermediates under ${root}"
  rm -rf "${checkout_run}" "${code_run}" "${workspace}" "${artifacts}"
}

# Self-contained remote snippet: same deletes as cleanup_build_host_work_paths.
render_cleanup_build_host_work_cmd() {
  local skill_run_root="${1:-}"
  local remote_build_root="${2:-}"
  validate_cleanup_build_host_work_paths "${skill_run_root}" "${remote_build_root}"
  local root="${remote_build_root%/}"
  printf 'set -euo pipefail\n'
  if [[ -n "${skill_run_root}" ]]; then
    printf 'rm -rf %s\n' "$(shell_quote "${skill_run_root}")"
  fi
  if [[ -n "${remote_build_root}" ]]; then
    printf 'rm -rf %s\n' "$(shell_quote "${root}/release/.run/appliance-release")"
    printf 'rm -rf %s\n' "$(shell_quote "${root}/repos/appliance-code/.run")"
    printf 'rm -rf %s\n' "$(shell_quote "${root}/workspace")"
    printf 'rm -rf %s\n' "$(shell_quote "${root}/artifacts")"
  fi
}

# SSH to the build host and remove leftover .run / workspace trees after a
# successful build+install. Failed runs keep those trees for inspection.
cleanup_build_host_after_successful_release() {
  local build_host="$1"
  local build_publish_config="$2"
  local remote_run_dir_override="${3:-}"
  [[ -n "${build_host}" ]] || fail "cleanup_build_host_after_successful_release requires a build host"
  [[ -n "${build_publish_config}" ]] || fail "cleanup_build_host_after_successful_release requires a build-publish config"
  require_cmd ssh
  local remote_run_root remote_build_root remote_cmd
  remote_build_root="$(resolve_build_publish_remote_build_root "${build_publish_config}")"
  remote_run_root="${remote_build_root}/.run/appliance-release"
  if [[ -n "${remote_run_dir_override}" ]]; then
    local from_override
    from_override="$(appliance_release_run_root_from_run_dir "${remote_run_dir_override}" || true)"
    if [[ -n "${from_override}" ]]; then
      remote_run_root="${from_override}"
    fi
  fi
  remote_cmd="$(render_cleanup_build_host_work_cmd "${remote_run_root}" "${remote_build_root}")"
  log "cleaning build-host work after successful e2e on ${build_host} (${remote_run_root} + intermediates under ${remote_build_root})"
  ssh -q -T "${build_host}" "${remote_cmd}"
}

ensure_release_run_dirs() {
  local run_dir="$1"
  shift
  ensure_dir "${run_dir}"
  ensure_dir "${run_dir}/logs"
  ensure_dir "${run_dir}/metadata"
  while [[ $# -gt 0 ]]; do
    ensure_dir "${run_dir}/$1"
    shift
  done
}

require_appliance_profile() {
  local config_path="$1"
  local appliance_profile="${2:-}"
  if [[ -z "${appliance_profile}" ]]; then
    appliance_profile="$(config_get_optional "${config_path}" "install.appliance_profile" || true)"
  fi
  # Omit defaults to the built-in base profile (core). Licensing is post-install only.
  if [[ -z "${appliance_profile}" ]]; then
    appliance_profile="core"
  fi
  printf '%s\n' "${appliance_profile}"
}

bool_true() {
  local value="${1:-}"
  local normalized
  normalized="$(printf '%s' "${value}" | tr '[:upper:]' '[:lower:]')"
  case "${normalized}" in
    1|true|yes|on) return 0 ;;
    *) return 1 ;;
  esac
}

# Read a required boolean config key; print "true" or "false". Fail closed.
config_require_bool() {
  local config_path="$1"
  local query="$2"
  local value=""
  if ! value="$(config_get "${config_path}" "${query}" 2>/dev/null)"; then
    fail "missing required config key: ${query} (must be true or false)"
  fi
  local normalized
  normalized="$(printf '%s' "${value}" | tr '[:upper:]' '[:lower:]')"
  case "${normalized}" in
    1|true|yes|on)
      printf 'true\n'
      ;;
    0|false|no|off)
      printf 'false\n'
      ;;
    *)
      fail "${query} must be a boolean (true/false), got: ${value}"
      ;;
  esac
}

profile_supports_artifacts() {
  case "${1:-}" in
    storage|storage-landns) return 0 ;;
    *) return 1 ;;
  esac
}

profile_supports_inference() {
  case "${1:-}" in
    lanllm) return 0 ;;
    *) return 1 ;;
  esac
}

profile_supports_dns() {
  case "${1:-}" in
    landns|storage-landns) return 0 ;;
    *) return 1 ;;
  esac
}

csv_items_trimmed() {
  local input="${1:-}"
  local item=""
  local csv_items=()
  [[ -n "${input}" ]] || return 0
  IFS=',' read -r -a csv_items <<<"${input}"
  for item in "${csv_items[@]}"; do
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [[ -n "${item}" ]] && printf '%s\n' "${item}"
  done
}

# DNS-1123 node name from an SSH alias (user@host or host). IPv4 becomes
# dash-separated so enrollment --node-name stays a valid Kubernetes name.
target_node_name_from_alias() {
  local alias="${1:-}"
  local host=""
  alias="$(printf '%s' "${alias}" | tr -d '[:space:]')"
  [[ -n "${alias}" ]] || fail "target node name: empty SSH alias"
  host="${alias##*@}"
  host="$(printf '%s' "${host}" | tr '[:upper:]' '[:lower:]')"
  if [[ "${host}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    printf '%s\n' "${host//./-}"
    return 0
  fi
  host="${host%%.*}"
  host="$(printf '%s' "${host}" | tr -c 'a-z0-9-' '-')"
  host="$(printf '%s' "${host}" | sed -e 's/^-*//' -e 's/-*$//')"
  [[ -n "${host}" ]] || fail "target node name: could not derive a DNS label from ${alias}"
  printf '%s\n' "${host}"
}

# Resolve the appliance node identity from the address the target actually
# owns. A cloud SSH alias may be a public/NAT address which is not assigned to
# any local interface; using that alias as the K3s node name makes the local
# receipt look like a worker during day-two lifecycle checks. Release
# coordinators enable TARGET_REMOTE_ADDRESS_DISCOVERY before calling this
# helper. LAN aliases retain the historical direct-address behavior.
target_node_name_for_alias() {
  local alias="$1"
  local address=""
  if bool_true "${TARGET_REMOTE_ADDRESS_DISCOVERY:-false}"; then
    address="$(target_cluster_address "${alias}")" || return 1
    target_node_name_from_alias "${address}"
    return 0
  fi
  target_node_name_from_alias "${alias}"
}

# The signed embedded-etcd-v1 product currently qualifies odd inventories up
# to three servers. Keep that boundary separate from the peer-list machinery.
qualified_embedded_etcd_server_count() {
  local count="$1"
  [[ "${count}" =~ ^[0-9]+$ ]] && (( count >= 1 && count <= 3 && count % 2 == 1 ))
}

# Parse the product's embedded-etcd target inventory. The first alias is the
# bootstrap server; subsequent entries are peers. Roles are
# not an operator input because every target is an active K3s server and etcd
# member.
#
parse_target_host_cluster() {
  local config_path="$1"
  local alias_csv roles_csv
  local -a aliases=()
  local item
  TARGET_HOST_ALIASES=""
  TARGET_PEER_SERVER_ALIASES=""
  TARGET_BOOTSTRAP_HOST=""
  TARGET_HOST=""
  TARGET_SERVER_COUNT=0
  TARGET_HOST_COUNT=0
  TARGET_CLUSTER_KIND=""

  alias_csv="$(config_get "${config_path}" "target_host.alias")"
  roles_csv="$(config_get_optional "${config_path}" "target_host.roles" || true)"
  if [[ -n "$(printf '%s' "${roles_csv}" | tr -d '[:space:]')" ]]; then
    fail "target_host.roles is obsolete: remove it; every configured target is an active K3s server/etcd node"
  fi
  while IFS= read -r item; do
    [[ -n "${item}" ]] || continue
    aliases+=("${item}")
  done < <(csv_items_trimmed "${alias_csv}")
  TARGET_HOST_COUNT="${#aliases[@]}"
  if ! qualified_embedded_etcd_server_count "${TARGET_HOST_COUNT}"; then
    fail "this product release requires exactly one or three active server targets in target_host.alias (got ${TARGET_HOST_COUNT})"
  fi
  TARGET_BOOTSTRAP_HOST="${aliases[0]}"
  TARGET_CLUSTER_KIND="embedded-etcd-v1"
  for item in "${aliases[@]:1}"; do
    TARGET_PEER_SERVER_ALIASES+="${item}"$'\n'
  done
  TARGET_SERVER_COUNT="${TARGET_HOST_COUNT}"
  for item in "${aliases[@]}"; do
    TARGET_HOST_ALIASES+="${item}"$'\n'
  done
  TARGET_HOST="${TARGET_BOOTSTRAP_HOST}"
}

# require_embedded_etcd_product_targets is the signed release boundary.
# parse_target_host_cluster already establishes the one- or three-server
# inventory invariant from target_host.alias.
require_embedded_etcd_product_targets() {
  qualified_embedded_etcd_server_count "${TARGET_HOST_COUNT:-0}" && \
    [[ "${TARGET_SERVER_COUNT:-0}" == "${TARGET_HOST_COUNT:-0}" ]] || \
    fail "this product release requires exactly one or three active server targets"
}

# target_cluster_address returns the address assigned to the target's local
# interface when remote address discovery is active. A public EC2 address is
# an SSH destination, not an address assigned to the instance itself.
target_cluster_address() {
  local alias="$1"
  local host=""
  local quoted_host=""
  local detected=""
  if bool_true "${TARGET_REMOTE_ADDRESS_DISCOVERY:-false}"; then
    # Prefer the source selected by the target's routing table. Once K3s
    # starts, its CNI bridge can become the first `scope global` address (for
    # example 10.44.0.0), even though it is not the host address used to reach
    # the SSH target. Route selection remains stable before and after K3s
    # startup and avoids changing the inventory fingerprint during finalize.
    host="${alias##*@}"
    if [[ "${host}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      quoted_host="$(printf '%q' "${host}")"
      detected="$(ssh -q -T -n "${alias}" "ip -4 route get ${quoted_host} 2>/dev/null | sed -n 's/.* src \\([0-9.]*\\).*/\\1/p' | head -n1" </dev/null 2>/dev/null)"
    fi
    if [[ ! "${detected}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      detected="$(ssh -q -T -n "${alias}" 'ip -4 route get 1.1.1.1 2>/dev/null' </dev/null 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}')"
    fi
    if [[ ! "${detected}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      detected="$(ssh -q -T -n "${alias}" 'ip -4 -o addr show scope global 2>/dev/null' </dev/null 2>/dev/null | awk '$2 !~ /^(cni|flannel|docker|br-|veth|tun|virbr|podman)/ {print $4}' | cut -d/ -f1 | head -n1)"
    fi
    if [[ "${detected}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s\n' "${detected}"
      return 0
    fi
    fail "could not determine a local IPv4 interface on target ${alias}; cloud embedded-etcd inventory cannot use its public SSH address"
  fi
  ssh_target_ipv4 "${alias}"
}

# write_embedded_etcd_inventory writes the operator-owned, install-time
# inventory consumed by the signed embedded-etcd bundle. It deliberately derives
# only names and directly reachable IPv4 addresses from the devhost target
# configuration; no target identity is written into the portable bundle.
write_embedded_etcd_inventory() {
  local destination="$1"
  local alias node_name address
  local -a pairs=()
  require_embedded_etcd_product_targets
  while IFS= read -r alias; do
    [[ -n "${alias}" ]] || continue
    node_name="$(target_node_name_for_alias "${alias}")"
    address="$(target_cluster_address "${alias}")" || fail "embedded-etcd inventory requires a reachable IPv4 target alias (${alias})"
    pairs+=("${node_name}" "${address}")
  done <<<"${TARGET_HOST_ALIASES}"
  python3 - "${destination}" "${TARGET_SERVER_COUNT}" "${pairs[@]}" <<'PY'
import json
import sys
from pathlib import Path

out = Path(sys.argv[1])
expected = int(sys.argv[2])
pairs = sys.argv[3:]
if len(pairs) != 2 * expected:
    raise SystemExit(f"expected {expected} node/address pairs")
nodes = [{"name": pairs[i], "address": pairs[i + 1]} for i in range(0, len(pairs), 2)]
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(json.dumps({"topology": "embedded-etcd-v1", "bootstrapNode": nodes[0]["name"], "nodes": nodes}, indent=2) + "\n", encoding="utf-8")
PY
}

probe_k3s_api_ip() {
  local ip="$1"
  local code=""
  # K3s often returns 401 on /readyz without a kubeconfig. That still proves
  # the apiserver is reachable on this server's existing LAN IP.
  code="$(curl -ksS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 "https://${ip}:6443/readyz" || true)"
  [[ "${code}" =~ ^(200|401|403)$ ]]
}

probe_server_https_ip() {
  local ip="$1"
  local code=""
  code="$(curl -ksS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 "https://${ip}/")"
  [[ "${code}" =~ ^(200|301|302|401|403)$ ]]
}

probe_k3s_api_target() {
  local alias="$1"
  local ip="$2"
  if bool_true "${TARGET_REMOTE_ADDRESS_DISCOVERY:-false}"; then
    local code=""
    code="$(ssh -q -T -n "${alias}" 'curl -ksS -o /dev/null -w "%{http_code}" --connect-timeout 8 --max-time 15 https://127.0.0.1:6443/readyz' 2>/dev/null || true)"
    [[ "${code}" =~ ^(200|401|403)$ ]]
    return
  fi
  probe_k3s_api_ip "${ip}"
}

probe_server_https_target() {
  local alias="$1"
  local ip="$2"
  local origin_host="${3:-}"
  if [[ -n "${origin_host}" ]]; then
    local code=""
    code="$(ssh -q -T -n "${alias}" "curl -ksS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 --resolve $(shell_quote "${origin_host}:443:${ip}") $(shell_quote "https://${origin_host}/")" 2>/dev/null || true)"
    [[ "${code}" =~ ^(200|301|302|401|403)$ ]]
    return
  fi
  if bool_true "${TARGET_REMOTE_ADDRESS_DISCOVERY:-false}"; then
    local code=""
    # Traefik is exposed on the node address, not on loopback. The K3s API
    # probe intentionally uses loopback, but applying that assumption to the
    # ingress probe makes cloud verification fail even when the public and
    # private node addresses serve HTTPS correctly.
    code="$(ssh -q -T -n "${alias}" "curl -ksS -o /dev/null -w '%{http_code}' --connect-timeout 8 --max-time 15 $(shell_quote "https://${ip}/")" 2>/dev/null || true)"
    [[ "${code}" =~ ^(200|301|302|401|403)$ ]]
    return
  fi
  probe_server_https_ip "${ip}"
}

# Copy a newline list into a named array so later ssh/scp cannot steal remaining
# items from the caller's stdin (OpenSSH reads stdin unless -n / </dev/null).
snapshot_newline_list() {
  local list="$1"
  local dest="$2"
  local item
  case "${dest}" in
    ''|*[!A-Za-z0-9_]*|[0-9]*) fail "invalid snapshot dest: ${dest}" ;;
  esac
  eval "${dest}=()"
  while IFS= read -r item; do
    [[ -n "${item}" ]] || continue
    eval "${dest}+=($(printf '%q' "${item}"))"
  done <<<"${list}"
}

# Operator-facing plan for the supported embedded-etcd release flow. When
# remote address discovery is enabled, node names are resolved through SSH so
# the plan matches the inventory that will be staged.
emit_embedded_etcd_stage_plan() {
  local alias node_name
  local -a peers=()
  require_embedded_etcd_product_targets
  printf 'kind=%s bootstrap=%s\n' "${TARGET_CLUSTER_KIND}" "${TARGET_BOOTSTRAP_HOST}"
  if [[ -n "${TARGET_PEER_SERVER_ALIASES:-}" ]]; then
    snapshot_newline_list "${TARGET_PEER_SERVER_ALIASES}" peers
    for alias in "${peers[@]}"; do
      node_name="$(target_node_name_for_alias "${alias}")"
      printf 'server-stage node=%s host=%s\n' "${node_name}" "${alias}"
    done
  fi
  printf 'cluster-finalize host=%s\n' "${TARGET_BOOTSTRAP_HOST}"
}

# Append every alias IPv4 onto EXTRA_TLS_SANS (space-separated).
append_cluster_alias_tls_sans() {
  local alias host local_host
  while IFS= read -r alias; do
    [[ -n "${alias}" ]] || continue
    host=""
    if host="$(ssh_target_ipv4 "${alias}" 2>/dev/null)"; then
      if [[ " ${EXTRA_TLS_SANS:-} " != *" ${host} "* ]]; then
        EXTRA_TLS_SANS="${EXTRA_TLS_SANS:+${EXTRA_TLS_SANS} }${host}"
      fi
    fi
    if bool_true "${TARGET_REMOTE_ADDRESS_DISCOVERY:-false}"; then
      local_host="$(target_cluster_address "${alias}")"
      if [[ " ${EXTRA_TLS_SANS:-} " != *" ${local_host} "* ]]; then
        EXTRA_TLS_SANS="${EXTRA_TLS_SANS:+${EXTRA_TLS_SANS} }${local_host}"
      fi
    fi
  done <<<"${TARGET_HOST_ALIASES:-}"
}

append_env_assignment() {
  local current="$1"
  local name="$2"
  local value="$3"
  if [[ -z "${value}" ]]; then
    printf '%s' "${current}"
    return 0
  fi
  printf '%s%s=%s ' "${current}" "${name}" "$(shell_quote "${value}")"
}

append_env_assignments() {
  local current="$1"
  local name=""
  local value=""
  shift
  if (( $# % 2 != 0 )); then
    fail "append_env_assignments requires NAME VALUE pairs"
  fi
  while [[ $# -gt 0 ]]; do
    name="$1"
    value="$2"
    current="$(append_env_assignment "${current}" "${name}" "${value}")"
    shift 2
  done
  printf '%s' "${current}"
}

inject_env_path_after_sudo() {
  local command="${1:-}"
  local env_path="${2:-}"
  if [[ -z "${env_path}" ]]; then
    printf '%s\n' "${command}"
    return 0
  fi
  printf '%s\n' "${command//sudo /sudo env PATH=${env_path} }"
}

protected_ssh_receiver() {
  local mode="$1"
  local receiver
  receiver="$(cat <<'EOF'
set -e
zon_release_script="$(umask 077; mktemp)"
trap 'rm -f -- "$zon_release_script"' EXIT
cat >"$zon_release_script"
if [[ "$1" == tty ]]; then
  printf -v command 'env -u BASH_ENV bash -l %q' "$zon_release_script"
  script -q -e -c "$command" /dev/null </dev/null
else
  env -u BASH_ENV bash -l "$zon_release_script" </dev/null
fi
EOF
)"
  printf 'bash -c %s zon-release-ssh %s' "$(shell_quote "${receiver}")" "$(shell_quote "${mode}")"
}

run_ssh_logged() {
  local host="$1"
  local log_file="$2"
  local remote_command="$3"
  local cmd_status=0

  ensure_dir "$(dirname "${log_file}")"
  set +e
  # Receive the program before allocating a remote TTY. Sudo can reuse its
  # per-TTY session and credentials travel on stdin without terminal echo.
  ssh -T "${host}" "$(protected_ssh_receiver tty)" <<<"${remote_command}" 2>&1 \
    | python3 -c 'import sys; [sys.stdout.write(line) for line in sys.stdin if not line.startswith("Connection to ") or " closed." not in line]' \
    | tee "${log_file}"
  # Capture status before any other command overwrites PIPESTATUS (incl. `local`).
  cmd_status=${PIPESTATUS[0]}
  # Do not re-enable set -e here: a non-zero return would exit the *caller*
  # under set -e before it can capture $? (e.g. bootstrap "already initialized").
  return "${cmd_status}"
}

run_ssh_captured() {
  local host="$1"
  local log_file="$2"
  local remote_command="$3"
  local cmd_status=0
  # Optional hard cap (seconds). Default 0 = no extra timeout beyond OpenSSH.
  # Used for short post-install kubectl stages so a stuck attach cannot stall e2e forever.
  local timeout_sec="${RUN_SSH_CAPTURED_TIMEOUT_SEC:-0}"

  ensure_dir "$(dirname "${log_file}")"
  set +e
  if [[ "${timeout_sec}" =~ ^[1-9][0-9]*$ ]]; then
    # portable timeout (macOS has no GNU timeout by default)
    python3 -c "$(cat <<'PY'
import subprocess
import sys

timeout_sec = int(sys.argv[1])
host = sys.argv[2]
log_file = sys.argv[3]
remote = sys.argv[4]
with open(log_file, "wb") as handle:
    try:
        completed = subprocess.run(
            [
                "ssh",
                "-q",
                "-T",
                "-o",
                "BatchMode=yes",
                "-o",
                "ServerAliveInterval=15",
                "-o",
                "ServerAliveCountMax=4",
                host,
                remote,
            ],
            input=sys.stdin.buffer.read(),
            stdout=handle,
            stderr=subprocess.STDOUT,
            timeout=timeout_sec,
        )
    except subprocess.TimeoutExpired:
        handle.write(
            f"\nrun_ssh_captured: timed out after {timeout_sec}s\n".encode()
        )
        sys.exit(124)
    sys.exit(completed.returncode)
PY
)" "${timeout_sec}" "${host}" "${log_file}" "$(protected_ssh_receiver plain)" <<<"${remote_command}"
    cmd_status=$?
  else
    ssh -q -T \
      -o BatchMode=yes \
      -o ServerAliveInterval=15 \
      -o ServerAliveCountMax=4 \
      "${host}" "$(protected_ssh_receiver plain)" <<<"${remote_command}" >"${log_file}" 2>&1
    cmd_status=$?
  fi
  # Leave set -e off (see run_ssh_logged). Caller decides whether non-zero is fatal.
  return "${cmd_status}"
}

# Build a bash fragment that exports the given env var names from *this* process
# (devhost). Fails if any name is missing or empty. Values are shell-quoted.
# Example result:  DEV_REGISTRY='…' export DEV_REGISTRY; …
render_export_assignments_from_current_env() {
  local name value fragment=""
  for name in "$@"; do
    [[ -n "${name}" ]] || continue
    value="${!name:-}"
    [[ -n "${value}" ]] || fail "missing env ${name} on the devhost; export it before run-release-from-devhost.sh"
    fragment+="${name}=$(shell_quote "${value}") export ${name}; "
  done
  printf '%s' "${fragment}"
}

# Product-fixed control-plane identity (not operator install YAML).
# Namespace:  appliance-ctl cmd/zonctl/main.go defaultChartNamespace = "ace-control"
# Deployment: appliance-code deploy/charts/appliance-control-plane:
#   templates/_helpers.tpl nameOverride|default "controlplane"
#   chart_test.go controlPlaneDeploymentName
#   selectorLabels app.kubernetes.io/name (same basename)
# zonctl install/upgrade always use defaultChartNamespace; bootstrap scripts
# must match so kubectl exec targets the product workload, not skill invention.
PRODUCT_CONTROL_PLANE_NAMESPACE="ace-control"
PRODUCT_CONTROL_PLANE_DEPLOYMENT="controlplane"

reject_removed_install_control_plane_identity_keys() {
  local config_path="$1"
  local removed=()
  if [[ -n "$(config_get_optional "${config_path}" "install.kubernetes_namespace" || true)" ]]; then
    removed+=("install.kubernetes_namespace")
  fi
  if [[ -n "$(config_get_optional "${config_path}" "install.control_plane_deployment" || true)" ]]; then
    removed+=("install.control_plane_deployment")
  fi
  if ((${#removed[@]} > 0)); then
    fail "removed install identity keys: ${removed[*]}. Control-plane namespace is product-fixed (${PRODUCT_CONTROL_PLANE_NAMESPACE}; zonctl defaultChartNamespace) and deployment is product-fixed (${PRODUCT_CONTROL_PLANE_DEPLOYMENT}; chart appliance-control-plane fullname). Remove them from install config."
  fi
}

# Literal install.image_pull_registry.registry was removed; host comes from registry_env.
reject_removed_install_image_pull_literal_registry() {
  local config_path="$1"
  if [[ -n "$(config_get_optional "${config_path}" "install.image_pull_registry.registry" || true)" ]]; then
    fail "install.image_pull_registry.registry was removed; use install.image_pull_registry.registry_env (for example DEV_REGISTRY)"
  fi
}

# Optional K3s image-pull registry for public-helper install.
# Sets globals (empty IMAGE_PULL_REGISTRY = disabled / preload-only):
#   IMAGE_PULL_REGISTRY, IMAGE_PULL_USERNAME_ENV, IMAGE_PULL_TOKEN_ENV,
#   IMAGE_PULL_TLS_VERIFY_ENV, IMAGE_PULL_USERNAME, IMAGE_PULL_TOKEN,
#   IMAGE_PULL_TLS_VERIFY, IMAGE_PULL_PRESERVE_ENV
resolve_install_image_pull_registry() {
  local config_path="$1"
  local registry_env=""
  local username_env=""
  local token_env=""
  local tls_verify_env=""

  reject_removed_install_image_pull_literal_registry "${config_path}"

  IMAGE_PULL_REGISTRY=""
  IMAGE_PULL_USERNAME_ENV=""
  IMAGE_PULL_TOKEN_ENV=""
  IMAGE_PULL_TLS_VERIFY_ENV=""
  IMAGE_PULL_USERNAME=""
  IMAGE_PULL_TOKEN=""
  IMAGE_PULL_TLS_VERIFY=""
  IMAGE_PULL_PRESERVE_ENV=""

  registry_env="$(config_get_optional "${config_path}" "install.image_pull_registry.registry_env" || true)"
  username_env="$(config_get_optional "${config_path}" "install.image_pull_registry.username_env" || true)"
  token_env="$(config_get_optional "${config_path}" "install.image_pull_registry.token_env" || true)"
  tls_verify_env="$(config_get_optional "${config_path}" "install.image_pull_registry.tls_verify_env" || true)"
  registry_env="$(printf '%s' "${registry_env}" | tr -d '[:space:]')"
  username_env="$(printf '%s' "${username_env}" | tr -d '[:space:]')"
  token_env="$(printf '%s' "${token_env}" | tr -d '[:space:]')"
  tls_verify_env="$(printf '%s' "${tls_verify_env}" | tr -d '[:space:]')"

  if [[ -z "${registry_env}" ]]; then
    if [[ -n "${username_env}" || -n "${token_env}" || -n "${tls_verify_env}" ]]; then
      fail "install.image_pull_registry.registry_env is required when username_env/token_env/tls_verify_env are set"
    fi
    return 0
  fi

  [[ -n "${username_env}" ]] || fail "install.image_pull_registry.username_env is required when registry_env is set"
  [[ -n "${token_env}" ]] || fail "install.image_pull_registry.token_env is required when registry_env is set"

  IMAGE_PULL_REGISTRY="$(resolve_env_value "${registry_env}" "Image pull registry env")"
  IMAGE_PULL_USERNAME="$(resolve_env_value "${username_env}" "Image pull registry username env")"
  IMAGE_PULL_TOKEN="$(resolve_secret "${token_env}" "Image pull registry token env")"
  IMAGE_PULL_USERNAME_ENV="${username_env}"
  IMAGE_PULL_TOKEN_ENV="${token_env}"
  IMAGE_PULL_PRESERVE_ENV="${username_env},${token_env}"
  if [[ -n "${tls_verify_env}" ]]; then
    IMAGE_PULL_TLS_VERIFY="$(resolve_env_value "${tls_verify_env}" "Image pull registry TLS verify env")"
    IMAGE_PULL_TLS_VERIFY_ENV="${tls_verify_env}"
    IMAGE_PULL_PRESERVE_ENV="${IMAGE_PULL_PRESERVE_ENV},${tls_verify_env}"
  fi
}

# Space-separated EXTRA_TLS_SANS from install.additional_tls_sans_csv (empty OK).
resolve_install_extra_tls_sans() {
  local config_path="$1"
  local csv=""
  local -a items=()
  local item=""
  EXTRA_TLS_SANS=""
  csv="$(config_get_optional "${config_path}" "install.additional_tls_sans_csv" || true)"
  while IFS= read -r item; do
    [[ -n "${item}" ]] || continue
    items+=("${item}")
  done < <(csv_items_trimmed "${csv}")
  if ((${#items[@]} > 0)); then
    EXTRA_TLS_SANS="${items[*]}"
  fi
}

# Bundle transport used by the target-side embedded-etcd coordinator. The
# default keeps the existing authenticated distributor path. Cloud targets
# may select devhost_scp so the runner copies the already-validated export to
# the target and the helper reads it through file:// without reaching a LAN
# Artifact Server.
resolve_install_bundle_transport() {
  local config_path="$1"
  local transport=""
  transport="$(config_get_optional "${config_path}" "install.bundle_transport" || true)"
  transport="$(printf '%s' "${transport}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  if [[ -z "${transport}" ]]; then
    transport="distributor"
  fi
  case "${transport}" in
    distributor|devhost_scp) printf '%s\n' "${transport}" ;;
    *) fail "install.bundle_transport must be distributor or devhost_scp (got ${transport})" ;;
  esac
}

# The build-and-publish worker collects this exact export on the devhost under
# RUN_DIR. Validate the small signed-file contract before copying it to a
# target; install-release.sh performs the authoritative checksum verification.
resolve_target_bundle_export_dir() {
  local run_dir="$1"
  local export_dir="${2:-${run_dir}/artifacts/export}"
  [[ -d "${export_dir}" ]] || fail "devhost_scp requires collected bundle export: ${export_dir}"
  [[ -f "${export_dir}/release-index.yaml" ]] || fail "devhost_scp bundle export is missing release-index.yaml: ${export_dir}"
  [[ -f "${export_dir}/release-signing.pub" ]] || fail "devhost_scp bundle export is missing release-signing.pub: ${export_dir}"
  [[ -f "${export_dir}/sha256sum.txt" ]] || fail "devhost_scp bundle export is missing sha256sum.txt: ${export_dir}"
  find "${export_dir}" -maxdepth 1 -type f -name '*foundation*.tar.gz' -print -quit | grep -q . || \
    fail "devhost_scp bundle export is missing a foundation pack archive: ${export_dir}"
  printf '%s\n' "${export_dir}"
}

target_bundle_remote_root() {
  local release_version="$1"
  local run_dir="$2"
  local version_component=""
  local run_id="${run_dir##*/}"
  version_component="$(printf '%s' "${release_version}" | tr -cd 'A-Za-z0-9._-')"
  [[ -n "${version_component}" ]] || fail "release version cannot form a target bundle path: ${release_version}"
  run_id="$(printf '%s' "${run_id}" | tr -cd 'A-Za-z0-9._-')"
  [[ -n "${run_id}" ]] || run_id="run"
  printf '/tmp/zon-appliance-bundle-%s-%s\n' "${version_component}" "${run_id}"
}

stage_target_bundle_export() {
  local export_dir="$1"
  local target="$2"
  local remote_root="$3"
  local release_version="$4"
  local release_arch="$5"
  local sudo_password="${6:-}"
  local remote_release_dir="${remote_root}/appliance/${release_version}/${release_arch}"
  local remove_cmd=""
  [[ "${remote_root}" == /tmp/zon-appliance-bundle-* ]] || fail "refusing unsafe target bundle root: ${remote_root}"
  if [[ -n "${sudo_password}" ]]; then
    remove_cmd="if sudo -n true 2>/dev/null; then sudo -n rm -rf -- $(shell_quote "${remote_root}"); else printf '%s\\n' $(shell_quote "${sudo_password}") | sudo -S -p '' rm -rf -- $(shell_quote "${remote_root}"); fi"
  else
    remove_cmd="rm -rf -- $(shell_quote "${remote_root}")"
  fi
  ssh -q -T "${target}" "$(protected_ssh_receiver plain)" <<<"${remove_cmd} && mkdir -p -- $(shell_quote "${remote_release_dir}")"
  scp -q -r "${export_dir}/." "${target}:${remote_release_dir}/"
}

cleanup_target_bundle_export() {
  local target="$1"
  local remote_root="$2"
  local sudo_password="${3:-}"
  local remove_cmd=""
  [[ "${remote_root}" == /tmp/zon-appliance-bundle-* ]] || fail "refusing unsafe target bundle root: ${remote_root}"
  if [[ -n "${sudo_password}" ]]; then
    remove_cmd="if sudo -n true 2>/dev/null; then sudo -n rm -rf -- $(shell_quote "${remote_root}"); else printf '%s\\n' $(shell_quote "${sudo_password}") | sudo -S -p '' rm -rf -- $(shell_quote "${remote_root}"); fi"
  else
    remove_cmd="rm -rf -- $(shell_quote "${remote_root}")"
  fi
  ssh -q -T "${target}" "$(protected_ssh_receiver plain)" <<<"${remove_cmd}"
}

product_control_plane_namespace() {
  printf '%s\n' "${PRODUCT_CONTROL_PLANE_NAMESPACE}"
}

product_control_plane_deployment() {
  printf '%s\n' "${PRODUCT_CONTROL_PLANE_DEPLOYMENT}"
}

# Env names referenced by a build-publish config (mode + image pull + bundle_store).
# Deduped. Always includes APPLIANCE_BUILD_SUDO_PASSWORD.
# Skill-fixed layout under release_workspace.remote_build_root (build host only).
SKILL_REMOTE_BUILD_ROOT_CHECKOUT_SUBDIR="release"
SKILL_REMOTE_BUILD_ROOT_EXPORT_SUBDIR="export"

skill_remote_build_root_layout_message() {
  cat <<'EOF'
Skill-fixed layout under release_workspace.remote_build_root:
  release/ — appliance-release git checkout (REMOTE_CWD)
  export/ — bundle export output ($RELEASE_WORK_ROOT/export)
  workspace/inputs/ — K3s inputs staged by the bundle build
Packaging mode (build_flow.mode) selects which pull block to read:
  online  — online_image_pull (ONLINE_*) → unified to DEV_* for packaging
  offline — offline_image_pull (DEV_* LAN; no OFFLINE_* family)
After that mapping, bootstrap/build use only DEV_* + OFFLINE_BUILD.
Publish uses bundle_store: appliance_files maps to DEV_*; first-appliance
bootstrap may use a build-host static_http document root.
EOF
}

# Normalize build_flow.mode → online|offline (fail closed).
resolve_build_flow_mode() {
  local config_path="$1"
  local mode=""
  mode="$(config_get_optional "${config_path}" "build_flow.mode" || true)"
  mode="$(printf '%s' "${mode}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  case "${mode}" in
    online|offline)
      printf '%s\n' "${mode}"
      ;;
    "")
      fail "build_flow.mode is required (online|offline). Exactly one packaging source policy — no mix of LAN and public pulls."
      ;;
    *)
      fail "build_flow.mode must be online or offline (got: ${mode:-empty})"
      ;;
  esac
}

# Resolve pack selection for product scripts.
# Config: build_flow.appliance_packs (literal value, like build_flow.mode).
# Empty/omitted → all. Skill exports APPLIANCE_PACKS into product scripts.
resolve_appliance_packs_from_config() {
  local config_path="$1"
  local value=""
  value="$(config_get_optional "${config_path}" "build_flow.appliance_packs" || true)"
  value="$(printf '%s' "${value}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  if [[ -z "${value}" ]]; then
    value="all"
  fi
  printf '%s' "${value}"
}

# Resolve product TARGET_ARCH (one build = one arch). Required in config.
# Config: build_flow.target_arch must be amd64|arm64 — empty/omitted fails closed.
resolve_target_arch_from_config() {
  local config_path="$1"
  local value=""
  value="$(config_get_optional "${config_path}" "build_flow.target_arch" || true)"
  value="$(printf '%s' "${value}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  if [[ -z "${value}" ]]; then
    fail "build_flow.target_arch is required (amd64|arm64); no default"
  fi
  case "${value}" in
    amd64|x86_64|x86-64) printf '%s' "amd64" ;;
    arm64|aarch64) printf '%s' "arm64" ;;
    *)
      fail "build_flow.target_arch must be amd64|arm64 (got: ${value})"
      ;;
  esac
}

# Seed only reviewed, locked application assets on the devhost. The offline
# build host continues to consume exclusively from the configured LAN files API.
mirror_locked_zonapps_for_offline_build() (
  local config="$1" release_root="$2" revision="$3" lock_file="$4"
  local mode
  mode="$(resolve_build_flow_mode "${config}")"
  [[ "${mode}" == offline ]] || return 0
  [[ -z "$(config_get_optional "${config}" build_flow.mini_app_input_dir || true)" ]] || return 0
  local packs registry_env token_env tls_env
  packs="$(resolve_appliance_packs_from_config "${config}")"
  case ",${packs}," in
    *,all,*|*,app-stack,*) ;;
    *) return 0 ;;
  esac
  registry_env="$(config_get "${config}" build_flow.offline_image_pull.registry_env)"
  token_env="$(config_get "${config}" build_flow.offline_image_pull.token_env)"
  tls_env="$(config_get "${config}" build_flow.offline_image_pull.tls_verify_env)"
  DEV_REGISTRY="$(resolve_env_value "${registry_env}" "offline registry")"
  DEV_REGISTRY_TOKEN="$(resolve_secret "${token_env}" "offline registry token")"
  DEV_REGISTRY_TLS_VERIFY="$(normalize_bool_value "$(resolve_env_value "${tls_env}" "offline registry TLS verify")")"
  export DEV_REGISTRY DEV_REGISTRY_TOKEN DEV_REGISTRY_TLS_VERIFY
  git -C "${release_root}" show "${revision}:configs/zonapps.lock.json" > "${lock_file}"
  log "checking locked Zonapp assets in the offline files API"
  python3 "${release_root}/scripts/stage-zonapps.py" --lock "${lock_file}" --arch "$(resolve_target_arch_from_config "${config}")" mirror
)

# Detect a wrong build/target pairing before any target lifecycle operation.
require_target_host_architectures() {
  local expected="$1"
  local alias machine actual
  while IFS= read -r alias; do
    [[ -n "${alias}" ]] || continue
    machine="$(ssh -q -T -o BatchMode=yes -o ConnectTimeout=10 "${alias}" 'uname -m')" || \
      fail "could not determine target architecture on ${alias}"
    case "${machine}" in
      amd64|x86_64) actual=amd64 ;;
      arm64|aarch64) actual=arm64 ;;
      *) fail "unsupported target architecture '${machine}' on ${alias}" ;;
    esac
    [[ "${actual}" == "${expected}" ]] || \
      fail "target ${alias} is ${actual}, but build_flow.target_arch selects ${expected}"
  done <<<"${TARGET_HOST_ALIASES}"
}

# Config: build_flow.third_party_freeze.{mode,root}
# mode: ignore (default) | auto | require
# root: absolute path on the build host; required when mode is auto|require
resolve_third_party_freeze_from_config() {
  local config_path="$1"
  local mode root
  mode="$(config_get_optional "${config_path}" "build_flow.third_party_freeze.mode" || true)"
  root="$(config_get_optional "${config_path}" "build_flow.third_party_freeze.root" || true)"
  mode="$(printf '%s' "${mode}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  root="$(printf '%s' "${root}" | tr -d '[:space:]')"
  if [[ -z "${mode}" ]]; then
    mode="ignore"
  fi
  case "${mode}" in
    ignore|auto|require) ;;
    *)
      fail "build_flow.third_party_freeze.mode must be ignore|auto|require (got: ${mode})"
      ;;
  esac
  if [[ "${mode}" != "ignore" ]]; then
    [[ -n "${root}" ]] || fail "build_flow.third_party_freeze.root is required when mode=${mode}"
    [[ "${root}" == /* ]] || fail "build_flow.third_party_freeze.root must be an absolute path (got: ${root})"
  fi
  THIRD_PARTY_FREEZE_MODE="${mode}"
  THIRD_PARTY_FREEZE_ROOT="${root}"
  export THIRD_PARTY_FREEZE_MODE THIRD_PARTY_FREEZE_ROOT
}

# Repo-owned default product version (configs/default-product-version).
# PRODUCT_VERSION / release.version may override it.
read_default_product_version() {
  local repo_root="$1"
  local version_file="${repo_root}/configs/default-product-version"
  local version=""
  [[ -f "${version_file}" ]] || fail "missing ${version_file}"
  version="$(tr -d '[:space:]' < "${version_file}")"
  [[ -n "${version}" ]] || fail "empty product version in ${version_file}"
  printf '%s\n' "${version}"
}

join_remote_build_root_path() {
  local root="$1"
  local subpath="$2"
  root="${root%/}"
  printf '%s/%s\n' "${root}" "${subpath}"
}

reject_removed_build_publish_path_keys() {
  local config_path="$1"
  local removed=()
  if [[ -n "$(config_get_optional "${config_path}" "release_workspace.remote_repo_path" || true)" ]]; then
    removed+=("release_workspace.remote_repo_path")
  fi
  if [[ -n "$(config_get_optional "${config_path}" "release_workspace.remote_export_dir" || true)" ]]; then
    removed+=("release_workspace.remote_export_dir")
  fi
  if ((${#removed[@]} > 0)); then
    fail "removed build-publish path keys: ${removed[*]}. Set release_workspace.remote_build_root only. $(skill_remote_build_root_layout_message)"
  fi
}

# Fail closed on knobs the skill no longer forwards. Product scripts own
# Artifact Server/DNS defaults; install-role owns verification.*.
reject_removed_build_publish_packaging_keys() {
  local config_path="$1"

  if [[ -n "$(config_get_optional "${config_path}" "build_flow.bootstrap_command" || true)" ]]; then
    fail "build_flow.bootstrap_command was removed; skill always runs: bash scripts/bootstrap-build-host.sh"
  fi
  if [[ -n "$(config_get_optional "${config_path}" "build_flow.build_command" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.publish_command" || true)" ]]; then
    fail "build_flow.build_command and build_flow.publish_command were removed; skill always runs: bash scripts/build-full-bundle.sh then bash scripts/publish-release.sh"
  fi
  if [[ -n "$(config_get_optional "${config_path}" "build_flow.bootstrap_needs_sudo" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.build_needs_sudo" || true)" ]]; then
    fail "build_flow.bootstrap_needs_sudo and build_flow.build_needs_sudo were removed; skill always wraps bootstrap/build with sudo (APPLIANCE_BUILD_SUDO_PASSWORD)"
  fi
  if [[ -n "$(config_get_optional "${config_path}" "release_workspace.remote_release_input_path" || true)" \
    || -n "$(config_get_optional "${config_path}" "release_workspace.remote_bundle_dir" || true)" ]]; then
    fail "release_workspace.remote_release_input_path and remote_bundle_dir were removed; build-and-publish now auto-detects release-input and bundle paths from the build log"
  fi
  if [[ -n "$(config_get_optional "${config_path}" "build_flow.dev_container_image_registry.pull_ref" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dev_container_image_registry.registry_user_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dev_container_image_registry.registry_token_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dev_container_image_registry.tls_insecure" || true)" ]]; then
    fail "build_flow.dev_container_image_registry.* was removed; use build_flow.mode plus online_image_pull or offline_image_pull"
  fi
  if [[ -n "$(config_get_optional "${config_path}" "build_flow.registry_user_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.registry_token_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.registry_user" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.registry_token" || true)" ]]; then
    fail "legacy build_flow.registry_* keys are no longer supported; use build_flow.mode plus online_image_pull or offline_image_pull"
  fi
  if [[ -n "$(config_get_optional "${config_path}" "build_flow.dev_image_pull.registry_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dev_image_pull.image_repo_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dev_image_pull.image_name_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dev_image_pull.image_tag" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dev_image_pull.username_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dev_image_pull.token_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dev_image_pull.tls_verify_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dev_image_pull.image_repo" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dev_image_pull.image_name" || true)" ]]; then
    fail "build_flow.dev_image_pull.* was removed; set build_flow.mode (online|offline) and use online_image_pull / offline_image_pull (skill unifies to DEV_* for packaging)"
  fi
  if [[ -n "$(config_get_optional "${config_path}" "build_flow.online_image_pull.image_tag" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.offline_image_pull.image_tag" || true)" ]]; then
    fail "build_flow.*.image_tag literal was removed; use image_tag_env (ONLINE_IMAGE_TAG or DEV_IMAGE_TAG)"
  fi
  if [[ -n "$(config_get_optional "${config_path}" "build_flow.host_packages_dir_source" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.zot.image_archive_source" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dns.image_archive_source" || true)" ]]; then
    fail "offline/local archive path inputs under build_flow were removed; package always pulls from the network. Remove host_packages_dir_source, zot/dns image_archive_source keys"
  fi
  if [[ -n "$(config_get_optional "${config_path}" "build_flow.product_publish.registry" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.product_publish.image_repo" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.product_publish.image_repo_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.product_publish.image_name" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.product_publish.image_name_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.product_publish.image_tag" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.product_publish.username_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.product_publish.token_env" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.product_publish.tls_verify_env" || true)" ]]; then
    fail "build_flow.product_publish.* was removed (destination fields were unused). Publish uses bundle_store / DEV_* (LAN Artifact Server); remove the product_publish block from config"
  fi
  # Packaging pins / install-role keys must not appear on build-publish YAML.
  if [[ -n "$(config_get_optional "${config_path}" "build_flow.zot.version" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.zot.image_pull_ref" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dns.version" || true)" \
    || -n "$(config_get_optional "${config_path}" "build_flow.dns.image_pull_ref" || true)" ]]; then
    fail "build_flow Zot/DNS pin keys were removed from build-publish config; product scripts/build-full-bundle.sh owns those defaults"
  fi
  if [[ -n "$(config_get_optional "${config_path}" "build_flow.appliance_packs_env" || true)" ]]; then
    fail "build_flow.appliance_packs_env was removed; set build_flow.appliance_packs to a literal value (all|foundation|foundation,app-stack|foundation,geo-stack|foundation,app-stack,geo-stack,storage-network,deviceuser|foundation,std-llm|foundation,std-llm,open-webui|foundation,acc-llm)"
  fi
  if [[ -n "$(config_get_optional "${config_path}" "install.appliance_profile" || true)" ]]; then
    fail "verification.* and install.* belong on the install-role config, not build-publish"
  fi
}

resolve_build_publish_remote_build_root() {
  local config_path="$1"
  local root=""
  reject_removed_build_publish_path_keys "${config_path}"
  root="$(config_get "${config_path}" "release_workspace.remote_build_root")"
  [[ -n "${root}" ]] || fail "release_workspace.remote_build_root is required in config. $(skill_remote_build_root_layout_message)"
  printf '%s\n' "${root}"
}

derive_remote_repo_path_from_build_root() {
  join_remote_build_root_path "$1" "${SKILL_REMOTE_BUILD_ROOT_CHECKOUT_SUBDIR}"
}

derive_remote_export_dir_from_build_root() {
  join_remote_build_root_path "$1" "${SKILL_REMOTE_BUILD_ROOT_EXPORT_SUBDIR}"
}

collect_build_publish_env_names() {
  local config_path="$1"
  local names=()
  local key candidate seen="|" n
  local mode=""
  mode="$(resolve_build_flow_mode "${config_path}")"

  # Collect *_env names from the active pull block. Bundle-store credentials
  # are needed only by appliance_files; static_http is a local build-host copy.
  if [[ "${mode}" == "online" ]]; then
    for key in \
      "build_flow.online_image_pull.registry_env" \
      "build_flow.online_image_pull.image_repo_env" \
      "build_flow.online_image_pull.image_name_env" \
      "build_flow.online_image_pull.image_tag_env" \
      "build_flow.online_image_pull.username_env" \
      "build_flow.online_image_pull.token_env" \
      "build_flow.online_image_pull.tls_verify_env" \
      "build_flow.online_dockerhub_auth.username_env" \
      "build_flow.online_dockerhub_auth.token_env"
    do
      candidate="$(config_get_optional "${config_path}" "${key}" || true)"
      if [[ -n "${candidate}" ]]; then
        names+=("${candidate}")
      fi
    done
  else
    for key in \
      "build_flow.offline_image_pull.registry_env" \
      "build_flow.offline_image_pull.image_repo_env" \
      "build_flow.offline_image_pull.image_name_env" \
      "build_flow.offline_image_pull.image_tag_env" \
      "build_flow.offline_image_pull.username_env" \
      "build_flow.offline_image_pull.token_env" \
      "build_flow.offline_image_pull.tls_verify_env"
    do
      candidate="$(config_get_optional "${config_path}" "${key}" || true)"
      if [[ -n "${candidate}" ]]; then
        names+=("${candidate}")
      fi
    done
  fi

  if [[ "$(resolve_bundle_store_mode "${config_path}")" == "appliance_files" ]]; then
    for key in \
      "bundle_store.registry_env" \
      "bundle_store.username_env" \
      "bundle_store.token_env" \
      "bundle_store.tls_verify_env"
    do
      candidate="$(config_get_optional "${config_path}" "${key}" || true)"
      if [[ -n "${candidate}" ]]; then
        names+=("${candidate}")
      fi
    done
  fi

  # Bootstrap/build always use sudo on the build host.
  names+=("APPLIANCE_BUILD_SUDO_PASSWORD")
  for n in "${names[@]}"; do
    case "${seen}" in
      *"|${n}|"*) continue ;;
    esac
    seen+="${n}|"
    printf '%s\n' "${n}"
  done
}

# Run a command on this host, teeing stdout/stderr into log_file.
run_local_logged() {
  local log_file="$1"
  local command="$2"

  ensure_dir "$(dirname "${log_file}")"
  set +e
  bash -s <<<"${command}" 2>&1 | tee "${log_file}"
  local cmd_status="${PIPESTATUS[0]}"
  set -e
  return "${cmd_status}"
}

skill_release_repo_root() {
  local script_dir="$1"
  (cd "${script_dir}/../../../.." && pwd)
}

resolve_local_git_origin() {
  local repo_root="$1"
  if git -C "${repo_root}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "${repo_root}" remote get-url origin 2>/dev/null || true
  fi
}

normalize_readonly_git_source() {
  local source="${1:-}"
  case "${source}" in
    git@github.com:*)
      printf 'https://github.com/%s\n' "${source#git@github.com:}"
      ;;
    ssh://git@github.com/*)
      printf 'https://github.com/%s\n' "${source#ssh://git@github.com/}"
      ;;
    ssh://git@github.com:22/*)
      printf 'https://github.com/%s\n' "${source#ssh://git@github.com:22/}"
      ;;
    *)
      printf '%s\n' "${source}"
      ;;
  esac
}

require_devhost_release_checkout() {
  local expected actual
  expected="$(zon_workspace_repo appliance-release)" || return
  actual="$(cd "$(skill_release_repo_root "$1")" && pwd -P)"
  [[ "${actual}" == "${expected}" ]] || fail "run the release command from the checkout at ${expected}"
}

# Returns 0 when a dirty path could change what the remote live build/install
# stages from Git (bundle scripts, configs, product code, Makefiles, etc.).
# Docs, Cursor rules and run artifacts do not affect the product build.
live_release_path_affects_remote_build() {
  local path="${1#./}"
  path="${path//\"/}"
  case "${path}" in
    .agents/skills/release/scripts/*)
      return 0
      ;;
    .agents/skills/*/references/*|.agents/skills/*/SKILL.md)
      return 1
      ;;
    docs/*|.cursor/*|.run/*)
      return 1
      ;;
    scripts/*|configs/*|cmd/*|internal/*|pkg/*|schemas/*|deploy/*|services/*|tests/*|test/*)
      return 0
      ;;
    Makefile|makefile|go.mod|go.sum|package.json|package-lock.json|pnpm-lock.yaml|yarn.lock)
      return 0
      ;;
    *.go|*.sh|*.py|*.mk)
      return 0
      ;;
    Dockerfile|Dockerfile.*|*.dockerfile)
      return 0
      ;;
  esac
  return 1
}

assert_local_repo_clean_for_remote_ref() {
  local repo_path="$1"
  local label="$2"
  local remote_ref="${3:-main}"

  if [[ ! -d "${repo_path}" ]]; then
    log "live release preflight: ${label} not found at ${repo_path}; skipping local repo guard"
    return 0
  fi
  if ! git -C "${repo_path}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    log "live release preflight: ${label} at ${repo_path} is not a git checkout; skipping local repo guard"
    return 0
  fi

  local head branch short_head status_lines remote_tracking ahead_count
  local allow_dirty build_affecting_dirty=() local_only_dirty=()
  head="$(git -C "${repo_path}" rev-parse HEAD 2>/dev/null || true)"
  short_head="${head:0:12}"
  branch="$(git -C "${repo_path}" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  status_lines="$(git -C "${repo_path}" status --short 2>/dev/null || true)"
  allow_dirty="$(printf '%s' "${APPLIANCE_RELEASE_ALLOW_DIRTY:-}" | tr '[:upper:]' '[:lower:]')"

  if [[ -n "${status_lines}" ]]; then
    if [[ "${allow_dirty}" == "1" || "${allow_dirty}" == "true" || "${allow_dirty}" == "yes" ]]; then
      log "live release preflight: ${label} has uncommitted changes; continuing because APPLIANCE_RELEASE_ALLOW_DIRTY=${APPLIANCE_RELEASE_ALLOW_DIRTY} (the build uses committed sources)"
    else
      local line path
      while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        path="${line:3}"
        if [[ "${path}" == *" -> "* ]]; then
          path="${path##* -> }"
        fi
        path="${path#\"}"
        path="${path%\"}"
        if live_release_path_affects_remote_build "${path}"; then
          build_affecting_dirty+=("${path}")
        else
          local_only_dirty+=("${path}")
        fi
      done <<< "${status_lines}"

      if ((${#build_affecting_dirty[@]} > 0)); then
        fail "live release preflight: ${label} at ${repo_path} has uncommitted build-affecting changes (branch ${branch:-detached}, HEAD ${short_head:-unknown}). Dirty paths: ${build_affecting_dirty[*]}. Commit/push or stash these, or set APPLIANCE_RELEASE_ALLOW_DIRTY=1 to use the committed sources."
      fi
      if ((${#local_only_dirty[@]} > 0)); then
        log "live release preflight: ${label} has local-only uncommitted changes that do not affect the remote ${remote_ref} build (e.g. docs/.cursor/.run); continuing. Paths: ${local_only_dirty[*]}"
      fi
    fi
  fi

  remote_tracking="origin/${remote_ref}"
  if ! git -C "${repo_path}" rev-parse --verify --quiet "${remote_tracking}^{commit}" >/dev/null 2>&1; then
    log "live release preflight: ${label} has no local ${remote_tracking} ref; skipping ahead-of-remote check"
    return 0
  fi

  ahead_count="$(git -C "${repo_path}" rev-list --count "${remote_tracking}..HEAD" 2>/dev/null || true)"
  if [[ -z "${ahead_count}" || "${ahead_count}" == "0" ]]; then
    return 0
  fi

  fail "live release preflight: ${label} at ${repo_path} is ahead of ${remote_tracking} by ${ahead_count} commit(s) (branch ${branch:-detached}, HEAD ${short_head:-unknown}). Push them before rerunning the live release flow."
}

preflight_live_release_inputs() {
  local release_repo_root="$1"
  local release_ref="${2:-main}"
  local ctl_ref="${3:-main}"
  local ctl_repo_dir
  ctl_repo_dir="$(zon_workspace_repo appliance-ctl)" || return

  assert_local_repo_clean_for_remote_ref "${release_repo_root}" "appliance-release" "${release_ref}"
  assert_local_repo_clean_for_remote_ref "${ctl_repo_dir}" "appliance-ctl" "${ctl_ref}"
}

# Fail closed when client_verification.base_url is still the example placeholder
# (or similarly unusable). A set-but-wrong URL rewrites working target-local
# https://127.0.0.1 smoke checks into curl failures against a fake hostname.
reject_placeholder_client_base_url() {
  local base_url="$1"
  local source_label="${2:-client_verification.base_url}"
  base_url="$(printf '%s' "${base_url}" | tr '[:upper:]' '[:lower:]')"
  case "${base_url}" in
    ""|https://127.0.0.1|http://127.0.0.1|https://localhost|http://localhost)
      return 0
      ;;
    *target-ip-or-dns*|*example.invalid*|*example.com*|*replace-me*|*changeme*)
      fail "${source_label} is still an example placeholder (${1}); set it to the real appliance URL (for example https://192.168.1.103 or https://name.appliance.internal with target_host IP for --resolve), or omit it so target-side smoke checks keep using https://127.0.0.1"
      ;;
  esac
  return 0
}

# Extract IPv4 from SSH targets like "user@192.168.1.151" or bare IPs.
# Returns 1 when the alias is a hostname without a literal IPv4 (e.g. ssh config Host).
ssh_target_ipv4() {
  local alias="$1"
  local host=""
  alias="$(printf '%s' "${alias}" | tr -d '[:space:]')"
  [[ -n "${alias}" ]] || return 1
  host="${alias##*@}"
  if [[ "${host}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    printf '%s\n' "${host}"
    return 0
  fi
  return 1
}

# Print host and port for a URL (default ports 443/80). Used for curl --resolve.
client_url_host_port() {
  local base_url="$1"
  python3 - "${base_url}" <<'PY'
import sys
from urllib.parse import urlparse

raw = sys.argv[1].strip()
parsed = urlparse(raw if "://" in raw else f"https://{raw}")
host = parsed.hostname or ""
if not host:
    raise SystemExit(f"client URL has no host: {raw!r}")
if parsed.port:
    port = parsed.port
elif (parsed.scheme or "https").lower() == "http":
    port = 80
else:
    port = 443
print(f"{host}\n{port}")
PY
}

# True when the name is a literal IPv4.
is_ipv4_literal() {
  [[ "${1:-}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

# Map FQDN client URLs to a connect IP for Mac-side curls/python when the
# landns name is not in the Mac's global resolver (normal lab case).
# Sets CLIENT_CURL_EXTRA (array of curl args) and CLIENT_CONNECT_IP / HOST / PORT.
CLIENT_CURL_EXTRA=()
CLIENT_CONNECT_IP=""
CLIENT_RESOLVE_HOST=""
CLIENT_RESOLVE_PORT=""
setup_client_connect_resolve() {
  local base_url="$1"
  local connect_ip="${2:-}"
  local host=""
  local port=""
  local hp=""

  CLIENT_CURL_EXTRA=()
  CLIENT_CONNECT_IP=""
  CLIENT_RESOLVE_HOST=""
  CLIENT_RESOLVE_PORT=""

  hp="$(client_url_host_port "${base_url}")"
  host="$(printf '%s\n' "${hp}" | sed -n '1p')"
  port="$(printf '%s\n' "${hp}" | sed -n '2p')"
  CLIENT_RESOLVE_HOST="${host}"
  CLIENT_RESOLVE_PORT="${port}"

  if is_ipv4_literal "${host}"; then
    CLIENT_CONNECT_IP="${host}"
    return 0
  fi

  connect_ip="$(printf '%s' "${connect_ip}" | tr -d '[:space:]')"
  if [[ -z "${connect_ip}" ]]; then
    # Try OS resolver first (operator already pointed DNS at landns).
    if getent hosts "${host}" >/dev/null 2>&1 \
      || host "${host}" >/dev/null 2>&1 \
      || dig +short "${host}" A 2>/dev/null | grep -Eq '^[0-9.]+$'; then
      return 0
    fi
    fail "client_verification base URL host ${host} does not resolve on this machine. For landns profiles the Mac usually is not using the appliance as DNS. Pass --connect-ip <target-ip> (or use run-release-from-devhost with target_host.alias user@IP), or set client_verification.connect_ip. Optionally point Mac DNS at the appliance landns."
  fi
  if ! is_ipv4_literal "${connect_ip}"; then
    fail "client connect IP must be an IPv4 address (got: ${connect_ip})"
  fi
  CLIENT_CONNECT_IP="${connect_ip}"
  CLIENT_CURL_EXTRA=(--resolve "${host}:${port}:${connect_ip}")
  # Also map default https when base_url used a non-default port for odd tests.
  if [[ "${port}" != "443" ]]; then
    CLIENT_CURL_EXTRA+=(--resolve "${host}:443:${connect_ip}")
  fi
  if [[ "${port}" != "80" ]]; then
    CLIENT_CURL_EXTRA+=(--resolve "${host}:80:${connect_ip}")
  fi
}

derive_client_base_url_from_install() {
  local install_config="$1"
  local name=""
  local zone=""
  name="$(config_get_optional "${install_config}" "install.appliance_name" || true)"
  zone="$(config_get_optional "${install_config}" "install.dns_zone" || true)"
  name="$(printf '%s' "${name}" | tr -d '[:space:]')"
  zone="$(printf '%s' "${zone}" | tr -d '[:space:]')"
  if [[ -n "${name}" && -n "${zone}" ]]; then
    printf 'https://%s.%s\n' "${name}" "${zone}"
    return 0
  fi
  return 1
}

derive_mdns_tls_san_from_hostname() {
  local raw_hostname="${1:-}"
  local short_hostname=""
  if [[ -z "${raw_hostname}" ]]; then
    return 1
  fi
  short_hostname="${raw_hostname%%.*}"
  short_hostname="$(printf '%s' "${short_hostname}" | tr '[:upper:]' '[:lower:]')"
  if [[ ! "${short_hostname}" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
    return 1
  fi
  printf '%s.local\n' "${short_hostname}"
}

# Rewrite https?://<any-host><path> → <client_base><path> inside a shell command.
# Used so verification curls follow client_verification.base_url instead of a
# stale hardcoded target IP left in config.
rewrite_command_url_path_to_base() {
  local command="$1"
  local client_base="$2"
  local api_path="$3"
  python3 - "${command}" "${client_base}" "${api_path}" <<'PY'
import re
import sys

command = sys.argv[1]
client_base = sys.argv[2].rstrip("/")
api_path = sys.argv[3]
if not api_path.startswith("/"):
    api_path = "/" + api_path
pattern = re.compile(r"https?://[^/\s'\"\\]+" + re.escape(api_path))
replacement = client_base + api_path
print(pattern.sub(replacement, command), end="")
PY
}

expand_legacy_ui_home_command_for_spa() {
  local command="$1"
  local legacy_markers="Zon Appliance|Sign in to continue|Appliance status|Create first administrator"
  local spa_markers="Appliance Control Plane UI|appliance-controlplane-ui|/src/main.tsx|/assets/index-|/assets/main-"
  if [[ "${command}" == *"${legacy_markers}"* ]]; then
    command="${command//${legacy_markers}/${legacy_markers}|${spa_markers}}"
  fi
  printf '%s' "${command}"
}


# Normalize bundle distribution mode. Empty keeps the production default.
normalize_bundle_store_mode() {
  local mode
  mode="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  case "${mode}" in
    ""|appliance_files)
      printf 'appliance_files\n'
      ;;
    static_http)
      printf 'static_http\n'
      ;;
    *)
      echo "bundle_store.mode must be appliance_files or static_http (got ${mode})" >&2
      return 2
      ;;
  esac
}

bundle_store_get_optional() {
  local config_path="$1"
  local suffix="$2"
  config_get_optional "${config_path}" "bundle_store.${suffix}"
}

resolve_bundle_store_mode() {
  local config_path="$1"
  local mode normalized key
  mode="$(bundle_store_get_optional "${config_path}" "mode" || true)"
  if [[ -n "$(bundle_store_get_optional "${config_path}" "publish_server_alias" || true)" || \
        -n "$(bundle_store_get_optional "${config_path}" "publish_remote_root" || true)" ]]; then
    fail "bundle_store.publish_server_alias / publish_remote_root are obsolete; static_http copies locally on the build host via bundle_store.publish_directory"
  fi
  normalized="$(normalize_bundle_store_mode "${mode}")" || fail "bundle_store.mode must be appliance_files or static_http"
  if [[ "${normalized}" == "static_http" ]]; then
    for key in registry_env username_env token_env tls_verify_env files_path access_token cacert_path tls_insecure; do
      [[ -z "$(bundle_store_get_optional "${config_path}" "${key}" || true)" ]] || \
        fail "bundle_store.mode=static_http cannot include appliance_files key bundle_store.${key}"
    done
    resolve_static_http_base_url "${config_path}" >/dev/null
    resolve_static_http_publish_directory "${config_path}" >/dev/null
  elif [[ -n "$(bundle_store_get_optional "${config_path}" "publish_directory" || true)" ]]; then
    fail "bundle_store.publish_directory is only valid when mode=static_http"
  fi
  printf '%s\n' "${normalized}"
}

resolve_static_http_base_url() {
  local config_path="$1"
  local base_url=""
  base_url="$(bundle_store_get_optional "${config_path}" "base_url" || true)"
  base_url="$(printf '%s' "${base_url}" | tr -d '[:space:]')"
  base_url="${base_url%/}"
  case "${base_url}" in
    http://*|https://*) printf '%s' "${base_url}" ;;
    *) fail "bundle_store.mode=static_http requires base_url using http:// or https://" ;;
  esac
}

resolve_static_http_publish_directory() {
  local config_path="$1"
  local directory=""
  directory="$(bundle_store_get_optional "${config_path}" "publish_directory" || true)"
  directory="${directory%/}"
  [[ "${directory}" == /* && "${directory}" != "/" ]] || \
    fail "bundle_store.mode=static_http requires an absolute publish_directory other than /"
  printf '%s' "${directory}"
}

# Fixed path prefix under the file API (matches publish-release.sh).
resolve_bundle_store_release_path_prefix() {
  local config_path="$1"
  local prefix=""
  prefix="$(bundle_store_get_optional "${config_path}" "release_path_prefix" || true)"
  prefix="$(printf '%s' "${prefix}" | tr -d '[:space:]')"
  if [[ -z "${prefix}" ]]; then
    prefix="appliance"
  fi
  if [[ "${prefix}" != "appliance" ]]; then
    fail "bundle_store.release_path_prefix must be 'appliance' (or omitted); got ${prefix}"
  fi
  printf '%s\n' "${prefix}"
}

# Path suffix for the authenticated files API (default /api/v1/files).
resolve_appliance_files_files_path() {
  local config_path="$1"
  local files_path=""
  files_path="$(bundle_store_get_optional "${config_path}" "files_path" || true)"
  files_path="$(printf '%s' "${files_path}" | tr -d '[:space:]')"
  if [[ -z "${files_path}" ]]; then
    files_path="/api/v1/files"
  fi
  case "${files_path}" in
    /*) ;;
    *) files_path="/${files_path}" ;;
  esac
  # Strip trailing slash for stable join/compare.
  printf '%s' "${files_path%/}"
}

require_appliance_files_base_url() {
  local base_url="$1"
  local files_path="${2:-/api/v1/files}"
  files_path="$(printf '%s' "${files_path}" | tr -d '[:space:]')"
  files_path="${files_path%/}"
  case "${base_url}" in
    *"${files_path}"|*"${files_path}/")
      return 0
      ;;
    *)
      fail "bundle_store requires base URL ending in ${files_path} (authenticated API). Got: ${base_url}. Omit bundle_store.base_url so the skill derives https://\$DEV_REGISTRY${files_path}."
      ;;
  esac
}

# Build https://<DEV_REGISTRY>/api/v1/files from env (preferred).
# Optional override: bundle_store.base_url ONLY when it already ends in files_path
# (tests/advanced).
# Optional: bundle_store.registry_env (default DEV_REGISTRY), bundle_store.files_path.
resolve_appliance_files_base_url() {
  local config_path="$1"
  local base_url=""
  local files_path=""
  local registry_env=""
  local registry_host=""

  files_path="$(resolve_appliance_files_files_path "${config_path}")"

  base_url="$(bundle_store_get_optional "${config_path}" "base_url" || true)"
  base_url="$(printf '%s' "${base_url}" | tr -d '[:space:]')"
  if [[ -n "${base_url}" ]]; then
    require_appliance_files_base_url "${base_url}" "${files_path}"
    printf '%s' "${base_url%/}"
    return 0
  fi

  registry_env="$(bundle_store_get_optional "${config_path}" "registry_env" || true)"
  registry_env="$(printf '%s' "${registry_env}" | tr -d '[:space:]')"
  if [[ -z "${registry_env}" ]]; then
    registry_env="DEV_REGISTRY"
  fi
  registry_host="$(resolve_env_value "${registry_env}" "bundle_store registry env")"
  registry_host="$(printf '%s' "${registry_host}" | tr -d '[:space:]')"
  registry_host="${registry_host#https://}"
  registry_host="${registry_host#http://}"
  registry_host="${registry_host%/}"
  [[ -n "${registry_host}" ]] || fail "bundle_store registry env ${registry_env} resolved empty"
  base_url="https://${registry_host}${files_path}"
  require_appliance_files_base_url "${base_url}" "${files_path}"
  printf '%s' "${base_url}"
}

# Fill BUNDLE_STORE_CURL_TLS_ARGS for appliance_files HTTPS curls.
# Prefer cacert_path when set; else optional tls_insecure override; else
# invert tls_verify_env (default DEV_REGISTRY_TLS_VERIFY): false → -k.
# Uses a global array because macOS ships bash 3.2 (no namerefs).
BUNDLE_STORE_CURL_TLS_ARGS=()
bundle_store_fill_curl_tls_args() {
  local config_path="$1"
  local cacert=""
  local insecure=""
  local tls_verify_env=""
  local tls_verify=""
  BUNDLE_STORE_CURL_TLS_ARGS=()
  cacert="$(bundle_store_get_optional "${config_path}" "cacert_path" || true)"
  insecure="$(bundle_store_get_optional "${config_path}" "tls_insecure" || true)"
  if [[ -n "${cacert}" ]]; then
    ensure_file "${cacert}"
    BUNDLE_STORE_CURL_TLS_ARGS+=(--cacert "${cacert}")
    return 0
  fi
  if [[ -n "${insecure}" ]]; then
    if bool_true "${insecure}"; then
      BUNDLE_STORE_CURL_TLS_ARGS+=(-k)
    fi
    return 0
  fi
  tls_verify_env="$(bundle_store_get_optional "${config_path}" "tls_verify_env" || true)"
  tls_verify_env="$(printf '%s' "${tls_verify_env}" | tr -d '[:space:]')"
  if [[ -z "${tls_verify_env}" ]]; then
    tls_verify_env="DEV_REGISTRY_TLS_VERIFY"
  fi
  tls_verify="$(printf '%s' "${!tls_verify_env:-}" | tr -d '[:space:]')"
  [[ -n "${tls_verify}" ]] || fail "bundle_store requires ${tls_verify_env} (or optional bundle_store.tls_insecure / cacert_path)"
  tls_verify="$(normalize_bool_value "${tls_verify}")"
  if [[ "${tls_verify}" == "false" ]]; then
    BUNDLE_STORE_CURL_TLS_ARGS+=(-k)
  fi
}

# Build a remote bash assignment like: curl_args=(-fsSIL -k)
# Mac-local --cacert paths are rewritten to -k for remote curl.
bundle_store_remote_curl_array_init() {
  local array_name="$1"
  shift
  local init="${array_name}=("
  local arg=""
  local tls_joined=""
  for arg in "$@"; do
    init+=" $(shell_quote "${arg}")"
  done
  if [[ ${#BUNDLE_STORE_CURL_TLS_ARGS[@]} -gt 0 ]]; then
    tls_joined="${BUNDLE_STORE_CURL_TLS_ARGS[*]}"
    if [[ "${tls_joined}" == *"--cacert"* ]]; then
      init+=" -k"
    else
      for arg in "${BUNDLE_STORE_CURL_TLS_ARGS[@]}"; do
        init+=" $(shell_quote "${arg}")"
      done
    fi
  fi
  init+=")"
  printf '%s' "${init}"
}

# Resolve the bearer token for appliance_files publish/install.
# Prefer optional bundle_store.access_token; otherwise read token_env
# (default DEV_REGISTRY_TOKEN — same long-lived distributor API token).
resolve_appliance_files_bearer_token() {
  local config_path="$1"
  local base_url="${2:-}"
  local token=""
  local token_env=""
  local files_path=""

  if [[ -z "${base_url}" ]]; then
    base_url="$(resolve_appliance_files_base_url "${config_path}")"
  else
    files_path="$(resolve_appliance_files_files_path "${config_path}")"
    require_appliance_files_base_url "${base_url}" "${files_path}"
  fi
  token="$(bundle_store_get_optional "${config_path}" "access_token" || true)"
  token="$(printf '%s' "${token}" | tr -d '[:space:]')"
  if [[ -z "${token}" ]]; then
    token_env="$(bundle_store_get_optional "${config_path}" "token_env" || true)"
    token_env="$(printf '%s' "${token_env}" | tr -d '[:space:]')"
    if [[ -z "${token_env}" ]]; then
      token_env="DEV_REGISTRY_TOKEN"
    fi
    token="$(printf '%s' "${!token_env:-}" | tr -d '[:space:]')"
    if [[ -z "${token}" ]]; then
      fail "bundle_store requires ${token_env} (or optional bundle_store.access_token) — long-lived API token from the distributor Dashboard → API tokens"

    fi
  fi
  printf '%s' "${token}"
}
