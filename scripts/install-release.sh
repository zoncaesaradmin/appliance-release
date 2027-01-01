#!/usr/bin/env bash
# install-release.sh — target-host operation helper for the embedded-etcd runner.
#
# The release runner supplies an inventory-bound `stage`, `preload`, `upgrade`, or
# `finalize` operation. This helper intentionally has no standalone fresh
# install, agent-join, or one-host fallback path.
set -euo pipefail

usage() {
  cat <<'EOF'
usage: install-release.sh --appliance-name NAME [options]
       install-release.sh --help

This helper is run by the signed embedded-etcd release coordinator only. It
requires an inventory-bound EMBEDDED_ETCD_OPERATION of `stage`, `upgrade`, or
`finalize`. Upgrade preserves K3s and persistent data and is only admitted by
zonctl when the signed K3s version is unchanged and the cluster is healthy.
For an explicitly requested clean reinstall, `finalize` may additionally use
BOOTSTRAP_MODE=restore-recovery-set with a verified recovery set. The
coordinator has already created that recovery set before resetting the hosts;
zonctl restores the PostgreSQL database and blob storage during finalization.
When APPLICATION_ONLY_REFRESH=1, zonctl refreshes only the ace-core and
ace-apps rollout releases; infrastructure and host components are untouched.

Required:
  --appliance-name NAME        Single DNS label for this appliance instance.
                               Stable for the life of the install; do not invent
                               a new name on every re-run of the same device.

Optional:
  --appliance-profile NAME     Install profile (default: core). Valid v1 values
                               include core, application-core, storage, landns,
                               storage-landns.
  CHANNEL_INTEGRATION_RUNTIME_FILE
                               Protected JSON descriptor for the
                               channel-integrations capability. The release
                               runner sets this from install.yaml.
  PUBLIC_ORIGIN                External HTTPS origin for application callbacks;
                               independent of the internal appliance identity.
  PROVIDER_ORIGIN              Optional provider HTTPS origin; zonctl derives defaults.
  OPERATOR_ORIGIN              Optional operator HTTPS origin; zonctl derives defaults.
  CHANNEL_INTEGRATION_ORIGIN   External HTTPS origin for channel webhooks;
                               defaults to PUBLIC_ORIGIN.
  TLS_TERMINATION              Public edge for channel integrations: traefik
                               or cloudflare (cloudflare uses Traefik HTTP).
  AUTH_SERVICE_OTP_DELIVERY_MODE
  DEPLOYMENT_CONFIG_JSON      Optional non-secret deployment configuration object.
                               Optional Auth Service OTP delivery mode:
                               event (production default) or local
                               (development/test only).
  TLS_CERT_FILE                Protected public TLS certificate PEM for direct
                               Traefik TLS (cloud installs).
  TLS_KEY_FILE                 Protected public TLS private key PEM for direct
                               Traefik TLS (cloud installs).
  TLS_SECRET_NAME              Kubernetes TLS Secret name for the supplied
                               certificate (default: appliance-tls).
  CLOUDFLARE_TUNNEL_TOKEN_FILE
                               Protected Cloudflare Tunnel token for local
                               LAN installs. Omit for cloud installs.
  GEO_SNAPSHOT_ENABLED         Enable Geo-Zone S3 snapshot export (true/1).
  GEO_SNAPSHOT_ENDPOINT        S3-compatible endpoint URL.
  GEO_SNAPSHOT_BUCKET          Bucket holding Geo-Zone snapshots.
  GEO_SNAPSHOT_REGION          S3 signing region.
  GEO_SNAPSHOT_PREFIX          Object prefix (default: geo/zones).
  GEO_SNAPSHOT_CONSUMER        Consume an explicitly published dataset.
  GEO_SNAPSHOT_SYNC_INTERVAL   Synchronization interval (default: 24h).
  GEO_SNAPSHOT_CREDENTIALS_FILE
                               Protected JSON with accessKey and secretKey.
  --help, -h                   Show this help

The coordinator supplies private store, inventory, and target values through
its protected release-run configuration. It does not create the first
administrator or accept a license (UI or later).
EOF
}

# ---------------------------------------------------------------------------
# Publish-stamped fields (rewritten by publish-release.sh for published copy)
# ---------------------------------------------------------------------------
PRODUCT_VERSION_EMBEDDED=""
PATH_PREFIX_EMBEDDED=""
BASE_URL_EMBEDDED=""

# =============================================================================
# Product defaults (operators usually leave alone)
# Edit only on the *downloaded* script before running, if a special site needs
# a non-default path. Not supplied via release YAML or installer CLI.
# =============================================================================
DNS_ZONE="${DNS_ZONE:-appliance.internal}"
# Product/zonctl state directory (permissions and ownership assume this path).
STATE_DIR="${STATE_DIR:-/var/lib/zon/state}"
# Leave empty to use stamp + /tmp/appliance-<version>
PRODUCT_VERSION="${PRODUCT_VERSION:-}"
PATH_PREFIX="${PATH_PREFIX:-}"
BASE_URL="${BASE_URL:-}"
OUT_DIR="${OUT_DIR:-}"
USE_LATEST="${USE_LATEST:-0}"

# Authenticated distribution (appliance_files). Open static HTTP: leave empty.
BEARER_TOKEN="${BEARER_TOKEN:-}"
TLS_INSECURE="${TLS_INSECURE:-0}"
TLS_CACERT="${TLS_CACERT:-}"

NODE_NAME="${NODE_NAME:-}"
EXTRA_TLS_SANS="${EXTRA_TLS_SANS:-}"
# Optional lab LAN image-pull (K3s registries.yaml). Empty = preload-only.
# The release skill patches host + *_ENV names and preserves credential env
# into sudo; public operators leave these empty.
IMAGE_PULL_REGISTRY="${IMAGE_PULL_REGISTRY:-}"
IMAGE_PULL_USERNAME_ENV="${IMAGE_PULL_USERNAME_ENV:-}"
IMAGE_PULL_TOKEN_ENV="${IMAGE_PULL_TOKEN_ENV:-}"
IMAGE_PULL_TLS_VERIFY_ENV="${IMAGE_PULL_TLS_VERIFY_ENV:-}"
CHANNEL_INTEGRATION_RUNTIME_FILE="${CHANNEL_INTEGRATION_RUNTIME_FILE:-}"
CHANNEL_INTEGRATION_ORIGIN="${CHANNEL_INTEGRATION_ORIGIN:-}"
AUTH_SERVICE_OTP_DELIVERY_MODE="${AUTH_SERVICE_OTP_DELIVERY_MODE:-}"
DEPLOYMENT_CONFIG_JSON="${DEPLOYMENT_CONFIG_JSON:-}"
CLOUDFLARE_TUNNEL_TOKEN_FILE="${CLOUDFLARE_TUNNEL_TOKEN_FILE:-}"
PUBLIC_ORIGIN="${PUBLIC_ORIGIN:-}"
PROVIDER_ORIGIN="${PROVIDER_ORIGIN:-}"
OPERATOR_ORIGIN="${OPERATOR_ORIGIN:-}"
TLS_TERMINATION="${TLS_TERMINATION:-}"
TLS_CERT_FILE="${TLS_CERT_FILE:-}"
TLS_KEY_FILE="${TLS_KEY_FILE:-}"
TLS_SECRET_NAME="${TLS_SECRET_NAME:-}"
GEO_SNAPSHOT_ENABLED="${GEO_SNAPSHOT_ENABLED:-}"
GEO_SNAPSHOT_ENDPOINT="${GEO_SNAPSHOT_ENDPOINT:-}"
GEO_SNAPSHOT_BUCKET="${GEO_SNAPSHOT_BUCKET:-}"
GEO_SNAPSHOT_REGION="${GEO_SNAPSHOT_REGION:-}"
GEO_SNAPSHOT_PREFIX="${GEO_SNAPSHOT_PREFIX:-}"
GEO_SNAPSHOT_CONSUMER="${GEO_SNAPSHOT_CONSUMER:-}"
GEO_SNAPSHOT_SYNC_INTERVAL="${GEO_SNAPSHOT_SYNC_INTERVAL:-}"
GEO_SNAPSHOT_CREDENTIALS_FILE="${GEO_SNAPSHOT_CREDENTIALS_FILE:-}"
BOOTSTRAP_MODE="${BOOTSTRAP_MODE:-fresh}"
RECOVERY_SET_PATH="${RECOVERY_SET_PATH:-}"
CONFIGURATION_ARCHIVE_KEY_FILE="${CONFIGURATION_ARCHIVE_KEY_FILE:-}"
CONFIRM="${CONFIRM:-}"
# Coordinated embedded-etcd install mode. These are deliberately patched only
# by the release runner: the signed bundle selects the topology and zonctl
# verifies the inventory before mutation. Empty is rejected.
EMBEDDED_ETCD_OPERATION="${EMBEDDED_ETCD_OPERATION:-}"
STAGED_RELEASE_REPLACEMENT_ID="${STAGED_RELEASE_REPLACEMENT_ID:-}"
APPLICATION_ONLY_REFRESH="${APPLICATION_ONLY_REFRESH:-0}"
CLUSTER_INVENTORY_FILE="${CLUSTER_INVENTORY_FILE:-}"
SERVER_ENROLLMENT_FILE="${SERVER_ENROLLMENT_FILE:-}"
# Required only for a peer's signed enrollment. It is intentionally absent
# while staging the bootstrap server, so it must be initialized under set -u.
CLUSTER_SIGNER_FINGERPRINT="${CLUSTER_SIGNER_FINGERPRINT:-}"
DRY_RUN="${DRY_RUN:-0}"
OUTPUT_FORMAT="${OUTPUT_FORMAT:-text}"
# =============================================================================

APPLIANCE_NAME=""
APPLIANCE_PROFILE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --appliance-name)
      APPLIANCE_NAME="${2:-}"
      shift 2
      ;;
    --appliance-profile)
      APPLIANCE_PROFILE="${2:-}"
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "install-release: unknown argument: $1" >&2
      echo "Only --appliance-name (required) and --appliance-profile (optional) are accepted." >&2
      echo "See --help." >&2
      exit 2
      ;;
  esac
done

trim_trailing_slashes() {
  local value="$1"
  while [[ "${value}" != "/" && "${value}" == */ ]]; do
    value="${value%/}"
  done
  printf '%s\n' "${value}"
}

require_nonempty() {
  local name="$1"
  local value="$2"
  if [[ -z "${value}" ]]; then
    echo "install-release: ${name} is required" >&2
    exit 2
  fi
}

print_captured_output() {
  local stdout_file="$1"
  local stderr_file="$2"
  if [[ -s "${stdout_file}" ]]; then
    sed 's/^/  /' "${stdout_file}" >&2
  fi
  if [[ -s "${stderr_file}" ]]; then
    echo "  details:" >&2
    sed 's/^/    /' "${stderr_file}" >&2
  fi
}

announce_zonctl_ready() {
  echo "zonctl is now available at /usr/local/bin/zonctl on the target host."
}

capture_zonctl_step() {
  local stdout_file="$1"
  local stderr_file="$2"
  local stdin_payload="$3"
  shift 3

  if [[ -n "${stdin_payload}" ]]; then
    printf '%s' "${stdin_payload}" | "$@" >"${stdout_file}" 2>"${stderr_file}"
    return $?
  fi

  "$@" >"${stdout_file}" 2>"${stderr_file}"
}

print_captured_failure() {
  local failure_message="$1"
  local stdout_file="$2"
  local stderr_file="$3"

  echo "${failure_message}" >&2
  print_captured_output "${stdout_file}" "${stderr_file}"
}

if [[ -z "${APPLIANCE_NAME}" ]]; then
  echo "install-release: --appliance-name NAME is required (stable instance identity)." >&2
  usage >&2
  exit 2
fi
if [[ -z "${APPLIANCE_PROFILE}" ]]; then
  APPLIANCE_PROFILE="core"
fi
if [[ "${EMBEDDED_ETCD_OPERATION}" != "stage" && "${EMBEDDED_ETCD_OPERATION}" != "upgrade" && "${EMBEDDED_ETCD_OPERATION}" != "finalize" && "${EMBEDDED_ETCD_OPERATION}" != "preload" ]]; then
  echo "install-release: this product requires EMBEDDED_ETCD_OPERATION=stage, preload, upgrade, or finalize from the embedded-etcd release coordinator" >&2
  exit 2
fi
if [[ "${BOOTSTRAP_MODE}" != "fresh" && "${BOOTSTRAP_MODE}" != "restore-recovery-set" ]]; then
  echo "install-release: BOOTSTRAP_MODE must be fresh or restore-recovery-set" >&2
  exit 2
fi
if [[ "${BOOTSTRAP_MODE}" == "restore-recovery-set" ]]; then
  if [[ "${EMBEDDED_ETCD_OPERATION}" != "finalize" ]]; then
    echo "install-release: BOOTSTRAP_MODE=restore-recovery-set requires EMBEDDED_ETCD_OPERATION=finalize" >&2
    exit 2
  fi
  require_nonempty "RECOVERY_SET_PATH" "${RECOVERY_SET_PATH}"
  if [[ "${CONFIRM}" != "restore-recovery-set" ]]; then
    echo "install-release: CONFIRM=restore-recovery-set is required for recovery restore" >&2
    exit 2
  fi
fi
if [[ "${APPLICATION_ONLY_REFRESH}" != "0" && "${APPLICATION_ONLY_REFRESH}" != "1" ]]; then
  echo "install-release: APPLICATION_ONLY_REFRESH must be 0 or 1" >&2
  exit 2
fi
if [[ "${APPLICATION_ONLY_REFRESH}" == "1" && "${EMBEDDED_ETCD_OPERATION}" != "upgrade" ]]; then
  echo "install-release: APPLICATION_ONLY_REFRESH=1 requires EMBEDDED_ETCD_OPERATION=upgrade" >&2
  exit 2
fi

# Coordinated embedded-etcd upgrades preserve the K3s/containerd registry
# already configured on the target. Never pass a registry override to zonctl
# for this operation, even when a shared install config supplies one for a
# fresh stage. This is also a final guard for callers other than the release
# runner.
if [[ "${EMBEDDED_ETCD_OPERATION}" == "upgrade" && -n "${IMAGE_PULL_REGISTRY}" ]]; then
  echo "install-release: embedded-etcd upgrade preserves the existing image-pull registry; ignoring the configured override" >&2
  IMAGE_PULL_REGISTRY=""
  IMAGE_PULL_USERNAME_ENV=""
  IMAGE_PULL_TOKEN_ENV=""
  IMAGE_PULL_TLS_VERIFY_ENV=""
fi

# Optional soft env only when SETTINGS left empty (private store automation
# on a machine that already has DEV_REGISTRY_*). Public static installs leave
# both empty and need neither env nor bearer.
if [[ -z "${BEARER_TOKEN}" ]]; then
  if [[ -n "${ARTIFACT_BEARER_TOKEN:-}" ]]; then
    BEARER_TOKEN="${ARTIFACT_BEARER_TOKEN}"
  elif [[ -n "${DEV_REGISTRY_TOKEN:-}" ]]; then
    BEARER_TOKEN="${DEV_REGISTRY_TOKEN}"
  fi
fi
if [[ "${TLS_INSECURE}" != "1" && "${TLS_INSECURE}" != "true" ]]; then
  if [[ -n "${APPLIANCE_RELEASE_TLS_INSECURE:-}" ]]; then
    TLS_INSECURE="${APPLIANCE_RELEASE_TLS_INSECURE}"
  elif [[ -n "${DEV_REGISTRY_TLS_VERIFY:-}" ]]; then
    case "$(printf '%s' "${DEV_REGISTRY_TLS_VERIFY}" | tr '[:upper:]' '[:lower:]')" in
      0|false|no|off) TLS_INSECURE="1" ;;
    esac
  fi
fi

if [[ -z "${PRODUCT_VERSION}" ]]; then
  PRODUCT_VERSION="${PRODUCT_VERSION_EMBEDDED}"
fi
if [[ -z "${PATH_PREFIX}" ]]; then
  PATH_PREFIX="${PATH_PREFIX_EMBEDDED}"
fi
if [[ -z "${BASE_URL}" ]]; then
  BASE_URL="${BASE_URL_EMBEDDED}"
fi
# If stamp missing and private registry env exists on this host (automation).
if [[ -z "${BASE_URL}" && -n "${DEV_REGISTRY:-}" ]]; then
  reg="${DEV_REGISTRY#https://}"
  reg="${reg#http://}"
  reg="${reg%/}"
  BASE_URL="https://${reg}/api/v1/files"
fi
if [[ -z "${OUT_DIR}" && -n "${PRODUCT_VERSION}" ]]; then
  OUT_DIR="/tmp/appliance-${PRODUCT_VERSION}"
fi

require_nonempty "PRODUCT_VERSION (publish stamp)" "${PRODUCT_VERSION}"
require_nonempty "PATH_PREFIX (publish stamp)" "${PATH_PREFIX}"
require_nonempty "BASE_URL (publish stamp)" "${BASE_URL}"
require_nonempty "STATE_DIR" "${STATE_DIR}"
require_nonempty "OUT_DIR" "${OUT_DIR}"
require_nonempty "DNS_ZONE" "${DNS_ZONE}"

BASE_URL="$(trim_trailing_slashes "${BASE_URL}")"
PATH_PREFIX="$(trim_trailing_slashes "${PATH_PREFIX}")"
STATE_DIR="$(trim_trailing_slashes "${STATE_DIR}")"
OUT_DIR="$(trim_trailing_slashes "${OUT_DIR}")"

TLS_SANS=()
if [[ -n "${EXTRA_TLS_SANS}" ]]; then
  # shellcheck disable=SC2206
  TLS_SANS=(${EXTRA_TLS_SANS})
fi

if [[ -n "${IMAGE_PULL_REGISTRY}" ]]; then
  require_nonempty "IMAGE_PULL_USERNAME_ENV (when IMAGE_PULL_REGISTRY is set)" "${IMAGE_PULL_USERNAME_ENV}"
  require_nonempty "IMAGE_PULL_TOKEN_ENV (when IMAGE_PULL_REGISTRY is set)" "${IMAGE_PULL_TOKEN_ENV}"
  if [[ -z "${!IMAGE_PULL_USERNAME_ENV}" ]]; then
    echo "install-release: image pull username env ${IMAGE_PULL_USERNAME_ENV} is empty" >&2
    exit 2
  fi
  if [[ -z "${!IMAGE_PULL_TOKEN_ENV}" ]]; then
    echo "install-release: image pull token env ${IMAGE_PULL_TOKEN_ENV} is empty" >&2
    exit 2
  fi
  if [[ -n "${IMAGE_PULL_TLS_VERIFY_ENV}" && -z "${!IMAGE_PULL_TLS_VERIFY_ENV}" ]]; then
    echo "install-release: image pull TLS verify env ${IMAGE_PULL_TLS_VERIFY_ENV} is empty" >&2
    exit 2
  fi
fi
if [[ -n "${CHANNEL_INTEGRATION_RUNTIME_FILE}" && ! -f "${CHANNEL_INTEGRATION_RUNTIME_FILE}" ]]; then
  echo "install-release: channel integration runtime descriptor is not a file: ${CHANNEL_INTEGRATION_RUNTIME_FILE}" >&2
  exit 2
fi
AUTH_SERVICE_OTP_DELIVERY_MODE="$(printf '%s' "${AUTH_SERVICE_OTP_DELIVERY_MODE}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
if [[ -n "${AUTH_SERVICE_OTP_DELIVERY_MODE}" && "${AUTH_SERVICE_OTP_DELIVERY_MODE}" != "local" && "${AUTH_SERVICE_OTP_DELIVERY_MODE}" != "event" ]]; then
  echo "install-release: AUTH_SERVICE_OTP_DELIVERY_MODE must be local or event" >&2
  exit 2
fi
if [[ -n "${CLOUDFLARE_TUNNEL_TOKEN_FILE}" && ! -f "${CLOUDFLARE_TUNNEL_TOKEN_FILE}" ]]; then
  echo "install-release: Cloudflare Tunnel token file is not a file: ${CLOUDFLARE_TUNNEL_TOKEN_FILE}" >&2
  exit 2
fi
GEO_SNAPSHOT_ENABLED="$(printf '%s' "${GEO_SNAPSHOT_ENABLED}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
if [[ -n "${GEO_SNAPSHOT_ENABLED}" && "${GEO_SNAPSHOT_ENABLED}" != "true" && "${GEO_SNAPSHOT_ENABLED}" != "false" && "${GEO_SNAPSHOT_ENABLED}" != "1" && "${GEO_SNAPSHOT_ENABLED}" != "0" ]]; then
  echo "install-release: GEO_SNAPSHOT_ENABLED must be true or false" >&2
  exit 2
fi
if [[ -n "${GEO_SNAPSHOT_CONSUMER}" && "${GEO_SNAPSHOT_CONSUMER}" != "true" && "${GEO_SNAPSHOT_CONSUMER}" != "false" && "${GEO_SNAPSHOT_CONSUMER}" != "1" && "${GEO_SNAPSHOT_CONSUMER}" != "0" ]]; then
  echo "install-release: GEO_SNAPSHOT_CONSUMER must be true or false" >&2; exit 2
fi
if [[ -n "${GEO_SNAPSHOT_ENDPOINT}" || -n "${GEO_SNAPSHOT_BUCKET}" || -n "${GEO_SNAPSHOT_REGION}" || -n "${GEO_SNAPSHOT_PREFIX}" || -n "${GEO_SNAPSHOT_CONSUMER}" || -n "${GEO_SNAPSHOT_SYNC_INTERVAL}" || -n "${GEO_SNAPSHOT_CREDENTIALS_FILE}" || "${GEO_SNAPSHOT_ENABLED}" == "true" || "${GEO_SNAPSHOT_ENABLED}" == "1" ]]; then
  if [[ "${GEO_SNAPSHOT_ENABLED}" != "true" && "${GEO_SNAPSHOT_ENABLED}" != "1" ]]; then
    echo "install-release: GEO_SNAPSHOT_ENABLED must be true when Geo snapshot settings are supplied" >&2
    exit 2
  fi
  [[ "${GEO_SNAPSHOT_ENDPOINT}" =~ ^https?://[^[:space:]]+$ ]] || { echo "install-release: GEO_SNAPSHOT_ENDPOINT must be an absolute http(s) URL" >&2; exit 2; }
  [[ -n "${GEO_SNAPSHOT_BUCKET}" && -n "${GEO_SNAPSHOT_REGION}" && -n "${GEO_SNAPSHOT_CREDENTIALS_FILE}" ]] || { echo "install-release: Geo snapshot bucket, region, and credentials file are required" >&2; exit 2; }
  [[ -f "${GEO_SNAPSHOT_CREDENTIALS_FILE}" ]] || { echo "install-release: Geo snapshot credentials file is not a regular file" >&2; exit 2; }
fi
if [[ -n "${TLS_CERT_FILE}" || -n "${TLS_KEY_FILE}" ]]; then
  if [[ -z "${TLS_CERT_FILE}" || -z "${TLS_KEY_FILE}" ]]; then
    echo "install-release: TLS_CERT_FILE and TLS_KEY_FILE must be supplied together" >&2
    exit 2
  fi
  if [[ ! -f "${TLS_CERT_FILE}" || ! -f "${TLS_KEY_FILE}" ]]; then
    echo "install-release: TLS_CERT_FILE and TLS_KEY_FILE must name regular files" >&2
    exit 2
  fi
  if [[ "${TLS_TERMINATION}" == "cloudflare" ]]; then
    echo "install-release: TLS_CERT_FILE/TLS_KEY_FILE are for direct Traefik TLS; omit them with cloudflare termination" >&2
    exit 2
  fi
fi

echo "install-release: using settings"
echo "  appliance-name:    ${APPLIANCE_NAME}"
echo "  appliance-profile: ${APPLIANCE_PROFILE}"
echo "  dns-zone:          ${DNS_ZONE}"
if [[ "${GEO_SNAPSHOT_ENABLED}" == "true" || "${GEO_SNAPSHOT_ENABLED}" == "1" ]]; then
  echo "  geo-snapshot:      ${GEO_SNAPSHOT_ENDPOINT}/${GEO_SNAPSHOT_BUCKET}/${GEO_SNAPSHOT_PREFIX:-geo/zones}"
fi
echo "  product-version:   ${PRODUCT_VERSION}"
echo "  path-prefix:       ${PATH_PREFIX}"
echo "  base-url:          ${BASE_URL}"
echo "  state-dir:         ${STATE_DIR}"
echo "  out-dir:           ${OUT_DIR}"
echo "  use-latest:        ${USE_LATEST}"
echo "  bearer-token:      $([[ -n "${BEARER_TOKEN}" ]] && echo set || echo empty)"
echo "  tls-insecure:      ${TLS_INSECURE}"
echo "  tls-cacert:        ${TLS_CACERT:-empty}"
echo "  image-pull-registry: ${IMAGE_PULL_REGISTRY:-disabled}"
echo "  extra-tls-sans:    ${EXTRA_TLS_SANS:-none}"
echo "  auth-otp-delivery: ${AUTH_SERVICE_OTP_DELIVERY_MODE:-event (default)}"
echo "  node-name:         ${NODE_NAME:-host-hostname}"

case "$(uname -m)" in
  amd64|x86_64) HOST_ARCH=amd64 ;;
  arm64|aarch64) HOST_ARCH=arm64 ;;
  *) echo 'install-release: host architecture must be amd64 or arm64' >&2; exit 2 ;;
esac

REMOTE_DIR="${BASE_URL}/${PATH_PREFIX}/${PRODUCT_VERSION}/${HOST_ARCH}"
if [[ "${USE_LATEST}" == "1" ]]; then
  REMOTE_DIR="${BASE_URL}/${PATH_PREFIX}/latest/${HOST_ARCH}"
fi
mkdir -p "${OUT_DIR}"

BUNDLE_ARCHIVE=""
RELEASE_INDEX_FILE="release-index.yaml"
PUBLIC_KEY_FILE="release-signing.pub"
CHECKSUM_FILE="sha256sum.txt"
BUNDLE_DIR=""
PUBLIC_KEY="${OUT_DIR}/release-signing.pub"
ZONCTL=""
RELEASE_METADATA_FILES=(
  "${RELEASE_INDEX_FILE}"
  "${PUBLIC_KEY_FILE}"
  "${CHECKSUM_FILE}"
)

# Optional packages required by profile, derived from the catalog-projected
# release-index profiles and capabilityPacks. Foundation is handled separately.
# Prints one package id per line, sorted for stable behavior.
required_packs_for_profile_from_index() {
  local index_path="$1"
  local profile="$2"
  python3 - "${index_path}" "${profile}" <<'PY'
from pathlib import Path
import json
import sys

index_path = Path(sys.argv[1])
profile = str(sys.argv[2] or "").strip()
if not profile:
    raise SystemExit("install-release: appliance profile must not be empty")
text = index_path.read_text(encoding="utf-8")


def parse_release_index(raw: str) -> dict:
    try:
        import yaml  # type: ignore
    except ImportError:
        yaml = None
    if yaml is not None:
        data = yaml.safe_load(raw) or {}
        if not isinstance(data, dict):
            raise SystemExit("install-release: release-index root must be a mapping")
        return data

    # Minimal fallback parser for the fixed release-index shape (no PyYAML).
    profiles = {}
    capability_packs = {}
    section = ""
    current_profile = ""
    for line in raw.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if line.startswith("packs:"):
            section = "packs"
            current_profile = ""
            continue
        if line.startswith("capabilityPacks:"):
            section = "capabilityPacks"
            current_profile = ""
            if line.strip() == "capabilityPacks: {}":
                continue
            continue
        if line.startswith("profiles:"):
            section = "profiles"
            current_profile = ""
            continue
        if section == "capabilityPacks" and line.startswith("  ") and ":" in line and not line.startswith("    "):
            key, value = line.strip().split(":", 1)
            capability_packs[key.strip()] = value.strip()
            continue
        if section == "profiles":
            if line.startswith("  ") and not line.startswith("    ") and line.strip().endswith(":"):
                current_profile = line.strip().rstrip(":")
                profiles[current_profile] = {"capabilities": []}
                continue
            if current_profile and "capabilities:" in line:
                raw_caps = line.split(":", 1)[1].strip()
                if raw_caps.startswith("[") and raw_caps.endswith("]"):
                    caps = [c.strip() for c in raw_caps[1:-1].split(",") if c.strip()]
                    profiles[current_profile]["capabilities"] = caps
    return {"profiles": profiles, "capabilityPacks": capability_packs}


data = parse_release_index(text)
profiles = data.get("profiles") or {}
if not isinstance(profiles, dict) or not profiles:
    raise SystemExit(f"install-release: {index_path} is missing profiles (rebuild with a current release skill)")
entry = profiles.get(profile)
if not isinstance(entry, dict):
    known = ", ".join(sorted(profiles))
    raise SystemExit(f"install-release: unknown appliance profile {profile!r} (index profiles: {known})")
caps = entry.get("capabilities") or []
if not isinstance(caps, list) or not caps:
    raise SystemExit(f"install-release: profile {profile!r} has no capabilities in {index_path}")
capability_packs = data.get("capabilityPacks") or {}
if capability_packs is None:
    capability_packs = {}
if not isinstance(capability_packs, dict):
    raise SystemExit(f"install-release: {index_path} capabilityPacks must be a mapping")

wanted = set()
for name in caps:
    if not isinstance(name, str) or not name:
        raise SystemExit("install-release: invalid profile capability")
    package = capability_packs.get(name)
    if not isinstance(package, str) or not package or package.strip() != package or "," in package:
        raise SystemExit(f"install-release: capability {name!r} has no unambiguous delivery pack mapping")
    wanted.add(package)

# Stable optional-package order for download/verify. Package ownership comes
# from the catalog-derived index, not from a hardcoded package list.
for pack_id in sorted(wanted - {"foundation"}):
    print(pack_id)
PY
}

# Print space-separated pack ids listed in release-index.yaml (fail closed).
published_pack_ids_from_index() {
  local index_path="$1"
  python3 - "${index_path}" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
ids = []
try:
    import yaml  # type: ignore
except ImportError:
    yaml = None
if yaml is not None:
    data = yaml.safe_load(text) or {}
    for item in data.get("packs") or []:
        pack_id = str((item or {}).get("id") or "").strip()
        if pack_id:
            ids.append(pack_id)
else:
    in_packs = False
    current_id = ""
    for line in text.splitlines():
        if line.startswith("packs:"):
            in_packs = True
            continue
        if in_packs and line and not line.startswith(" ") and not line.startswith("\t"):
            break
        if not in_packs:
            continue
        stripped = line.strip()
        if stripped.startswith("- id:"):
            current_id = stripped.split(":", 1)[1].strip()
            if current_id:
                ids.append(current_id)
        elif stripped.startswith("id:") and current_id == "":
            current_id = stripped.split(":", 1)[1].strip()
            if current_id:
                ids.append(current_id)
if not ids:
    raise SystemExit(f"install-release: {path} lists no packs")
if len(ids) != len(set(ids)):
    raise SystemExit("install-release: duplicate delivery package in release index")
print(" ".join(ids))
PY
}

# Print the archive filename for a published package from the signed release
# index. Archive selection is therefore driven by catalog-derived metadata.
pack_filename_from_index() {
  local index_path="$1"
  local wanted_pack="$2"
  local host_arch="$3"
  python3 - "${index_path}" "${wanted_pack}" "${host_arch}" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
wanted = str(sys.argv[2] or "").strip()
try:
    import yaml  # type: ignore
except ImportError:
    yaml = None

filename = ""
architecture = ""
if yaml is not None:
    data = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    architecture = str(data.get("architecture") or "").strip()
    for item in data.get("packs") or []:
        if isinstance(item, dict) and str(item.get("id") or "").strip() == wanted:
            filename = str(item.get("filename") or "").strip()
            break
else:
    in_packs = False
    current_id = ""
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.startswith("architecture:"):
            architecture = line.split(":", 1)[1].strip()
            continue
        if line.startswith("packs:"):
            in_packs = True
            continue
        if in_packs and line and not line.startswith((" ", "\t")):
            break
        if not in_packs:
            continue
        stripped = line.strip()
        if stripped.startswith("- id:"):
            current_id = stripped.split(":", 1)[1].strip()
        elif current_id == wanted and stripped.startswith("filename:"):
            filename = stripped.split(":", 1)[1].strip()
            break
if architecture != sys.argv[3]:
    raise SystemExit(f"install-release: {path} targets {architecture or 'unknown'}, expected {sys.argv[3]}")
if not filename:
    raise SystemExit(f"install-release: package {wanted!r} is not published in {path}")
if "/" in filename or not filename.endswith(f"-{architecture}.tar.gz"):
    raise SystemExit(f"install-release: invalid archive filename for package {wanted!r}")
print(filename)
PY
}

# Return the one top-level directory in a verified pack archive. This avoids
# encoding package-specific extraction paths in the installer.
pack_bundle_dirname_from_archive() {
  local archive_path="$1"
  python3 - "${archive_path}" <<'PY'
from pathlib import PurePosixPath
import sys
import tarfile

archive = sys.argv[1]
roots = set()
with tarfile.open(archive, "r:gz") as tar:
    for member in tar.getmembers():
        path = PurePosixPath(member.name)
        if path.is_absolute() or ".." in path.parts or not path.parts:
            raise SystemExit(f"install-release: unsafe pack archive member {member.name!r}")
        # BSD tar on macOS writes AppleDouble sidecars for local test archives.
        # They are metadata, not a second bundle root.
        if any(part.startswith("._") for part in path.parts):
            continue
        roots.add(path.parts[0])
if len(roots) != 1:
    raise SystemExit(f"install-release: pack archive {archive} must contain exactly one top-level directory")
print(next(iter(roots)))
PY
}

pack_id_is_published() {
  local want="$1"
  local published="$2"
  local item=""
  # shellcheck disable=SC2086
  for item in ${published}; do
    if [[ "${item}" == "${want}" ]]; then
      return 0
    fi
  done
  return 1
}

curl_download() {
  local out_file="$1"
  local url="$2"
  local -a curl_args=(
    -fLo "${out_file}"
    # Force HTTP/1.1. Large multi-GB GETs over Traefik HTTP/2 fail mid-stream
    # with: curl: (92) HTTP/2 stream 1 was not closed cleanly: PROTOCOL_ERROR.
    --http1.1
  )
  if [[ -n "${TLS_CACERT}" ]]; then
    curl_args+=(--cacert "${TLS_CACERT}")
  elif [[ "${TLS_INSECURE}" == "1" || "${TLS_INSECURE}" == "true" ]]; then
    curl_args+=(-k)
  fi
  if [[ -n "${BEARER_TOKEN}" ]]; then
    curl_args+=(-H "Authorization: Bearer ${BEARER_TOKEN}")
  fi
  curl "${curl_args[@]}" "${url}"
}

echo "[1/5] Downloading release metadata from ${REMOTE_DIR} ..."
for payload in "${RELEASE_METADATA_FILES[@]}"; do
  curl_download "${OUT_DIR}/${payload}" "${REMOTE_DIR}/${payload}"
done

BUNDLE_ARCHIVE="$(pack_filename_from_index "${OUT_DIR}/${RELEASE_INDEX_FILE}" "foundation" "${HOST_ARCH}")"

REQUIRED_PACKS_TEXT="$(required_packs_for_profile_from_index "${OUT_DIR}/${RELEASE_INDEX_FILE}" "${APPLIANCE_PROFILE}")"
REQUIRED_PACKS=()
while IFS= read -r pack_id; do
  [[ -n "${pack_id}" ]] || continue
  REQUIRED_PACKS+=("${pack_id}")
done <<<"${REQUIRED_PACKS_TEXT}"

PUBLISHED_PACKS="$(published_pack_ids_from_index "${OUT_DIR}/${RELEASE_INDEX_FILE}")"
if ! pack_id_is_published "foundation" "${PUBLISHED_PACKS}"; then
  echo "install-release: release ${PRODUCT_VERSION} is missing required foundation pack (index packs: ${PUBLISHED_PACKS})" >&2
  exit 1
fi
for pack_id in "${REQUIRED_PACKS[@]}"; do
  if ! pack_id_is_published "${pack_id}" "${PUBLISHED_PACKS}"; then
    echo "install-release: profile '${APPLIANCE_PROFILE}' requires delivery pack '${pack_id}', but release ${PRODUCT_VERSION} only publishes: ${PUBLISHED_PACKS}" >&2
    echo "install-release: rebuild/publish with APPLIANCE_PACKS including '${pack_id}', or choose a profile that only needs those packs" >&2
    exit 1
  fi
done

REQUIRED_PACK_ARCHIVES=()
for pack_id in "${REQUIRED_PACKS[@]}"; do
  archive="$(pack_filename_from_index "${OUT_DIR}/${RELEASE_INDEX_FILE}" "${pack_id}" "${HOST_ARCH}")"
  REQUIRED_PACK_ARCHIVES+=("${archive}")
done

echo "[1/5] Downloading delivery packs from ${REMOTE_DIR} ..."
curl_download "${OUT_DIR}/${BUNDLE_ARCHIVE}" "${REMOTE_DIR}/${BUNDLE_ARCHIVE}"
for archive in "${REQUIRED_PACK_ARCHIVES[@]}"; do
  curl_download "${OUT_DIR}/${archive}" "${REMOTE_DIR}/${archive}"
done
echo "[1/5] Release files downloaded (packs: foundation${REQUIRED_PACKS[*]:+ ${REQUIRED_PACKS[*]}})."

echo "[2/5] Verifying release checksums..."
# Verify only the files we downloaded (foundation + pubkey + index + needed packs).
VERIFY_LIST=(
  "${BUNDLE_ARCHIVE}"
  "${RELEASE_INDEX_FILE}"
  "${PUBLIC_KEY_FILE}"
)
for archive in "${REQUIRED_PACK_ARCHIVES[@]}"; do
  VERIFY_LIST+=("${archive}")
done
tmp_checksums="${OUT_DIR}/.sha256sum.selected"
: > "${tmp_checksums}"
for payload in "${VERIFY_LIST[@]}"; do
  if ! awk -v f="${payload}" '$2 == f { print; found=1 } END { exit(found ? 0 : 1) }' "${OUT_DIR}/${CHECKSUM_FILE}" >> "${tmp_checksums}"; then
    echo "install-release: checksum entry missing for ${payload}" >&2
    exit 1
  fi
done
if command -v sha256sum >/dev/null 2>&1; then
  (cd "${OUT_DIR}" && sha256sum -c "$(basename "${tmp_checksums}")")
else
  if ! command -v shasum >/dev/null 2>&1; then
    echo "install-release: need sha256sum or shasum to verify checksums" >&2
    exit 1
  fi
  awk '{print $1 "  " $2}' "${tmp_checksums}" > "${OUT_DIR}/.sha256sum.tmp"
  (cd "${OUT_DIR}" && shasum -a 256 -c .sha256sum.tmp)
  rm -f "${OUT_DIR}/.sha256sum.tmp"
fi
rm -f "${tmp_checksums}"
echo "[2/5] Release checksums verified."

echo "[3/5] Extracting packs..."
foundation_dirname="$(pack_bundle_dirname_from_archive "${OUT_DIR}/${BUNDLE_ARCHIVE}")"
BUNDLE_DIR="${OUT_DIR}/${foundation_dirname}"
ZONCTL="${BUNDLE_DIR}/zonctl"
rm -rf "${BUNDLE_DIR}"
tar -C "${OUT_DIR}" -xzf "${OUT_DIR}/${BUNDLE_ARCHIVE}"
PACK_DIRS=()
for archive in "${REQUIRED_PACK_ARCHIVES[@]}"; do
  pack_dirname="$(pack_bundle_dirname_from_archive "${OUT_DIR}/${archive}")"
  rm -rf "${OUT_DIR:?}/${pack_dirname}"
  tar -C "${OUT_DIR}" -xzf "${OUT_DIR}/${archive}"
  PACK_DIRS+=("${OUT_DIR}/${pack_dirname}")
done
# The signed archives have been checksum-verified and extracted. They are no
# longer inputs to zonctl (which consumes the extracted bundle and pack
# directories), so remove them before host preflight. Keeping both archives
# and extracted contents on a small target root filesystem can consume enough
# transient space to make the installer fail its own 20 GiB data-dir gate.
rm -f "${OUT_DIR}/${BUNDLE_ARCHIVE}"
for archive in "${REQUIRED_PACK_ARCHIVES[@]}"; do
  rm -f "${OUT_DIR}/${archive}"
done
echo "[3/5] Bundle extracted to ${BUNDLE_DIR}."

chmod +x "${ZONCTL}"

# A fresh retry normally reuses the original release ID. Only an explicit
# approval of an exact, verified replacement can authorize a rebuilt bundle
# for the same unfinished product version. zonctl still verifies signatures,
# inventory, enrolled membership and the pinned K3s substrate.
if [[ "${EMBEDDED_ETCD_OPERATION}" != "preload" && ! -f "${STATE_DIR}/installed-state.json" && -f "${STATE_DIR}/cluster-bootstrap-state.json" ]]; then
  python3 - "${STATE_DIR}/cluster-bootstrap-state.json" "${BUNDLE_DIR}/release-manifest.json" "${EMBEDDED_ETCD_OPERATION}" "${STAGED_RELEASE_REPLACEMENT_ID:-}" <<'PY'
import json
from pathlib import Path
import sys

state_path, manifest_path, operation, approved = sys.argv[1:]
state, manifest = (json.loads(Path(path).read_bytes()) for path in (state_path, manifest_path))
source_id, candidate_id = state.get("releaseId"), manifest.get("releaseId")
state_dir = Path(state_path).parent
pending = any((state_dir / name).exists() for name in ("ha-backup.json", "ha-restore.json", "ha-migration.json", "portable-cutover.json"))
same_release = bool(source_id and source_id == candidate_id)
replacement = (
    bool(source_id and candidate_id and approved == candidate_id)
    and operation == "stage"
    and state.get("topology") == "embedded-etcd-v1"
    and state.get("phase") in ("server-ready", "joined")
    and bool(state.get("bundleVersion"))
    and state["bundleVersion"] == manifest.get("bundleVersion")
    and not pending
)
if not (same_release or replacement):
    raise SystemExit("install-release: fresh staged release differs from the selected bundle; resume the original signed release")
if replacement and not same_release:
    print("install-release: approved same-version staged release replacement")
PY
fi

# cluster-server-stage performs the signed embedded-etcd host preflight;
# finalize performs its stricter live Kubernetes/etcd gate. Do not run the old
# single-host preflight against an already staged server.
echo "[4/5] Embedded-etcd operation uses its topology-specific preflight/gate."

lifecycle_args=(
  --bundle-dir "${BUNDLE_DIR}"
  --public-key "${PUBLIC_KEY}"
  --state-dir "${STATE_DIR}"
  --output "${OUTPUT_FORMAT}"
  --appliance-profile "${APPLIANCE_PROFILE}"
  --appliance-name "${APPLIANCE_NAME}"
  --dns-zone "${DNS_ZONE}"
)
for pack_dir in "${PACK_DIRS[@]}"; do
  lifecycle_args+=(--pack-dir "${pack_dir}")
done
if [[ -n "${NODE_NAME}" ]]; then
  lifecycle_args+=(--node-name "${NODE_NAME}")
fi
if ((${#TLS_SANS[@]} > 0)); then
  for tls_san in "${TLS_SANS[@]}"; do
    lifecycle_args+=(--tls-san "${tls_san}")
  done
fi
if [[ -n "${IMAGE_PULL_REGISTRY}" ]]; then
  lifecycle_args+=(--image-pull-registry "${IMAGE_PULL_REGISTRY}")
  lifecycle_args+=(--image-pull-registry-username-env "${IMAGE_PULL_USERNAME_ENV}")
  lifecycle_args+=(--image-pull-registry-token-env "${IMAGE_PULL_TOKEN_ENV}")
  if [[ -n "${IMAGE_PULL_TLS_VERIFY_ENV}" ]]; then
    lifecycle_args+=(--image-pull-registry-tls-verify-env "${IMAGE_PULL_TLS_VERIFY_ENV}")
  fi
fi
if [[ -n "${CHANNEL_INTEGRATION_RUNTIME_FILE}" ]]; then
  lifecycle_args+=(--channel-integration-runtime-file "${CHANNEL_INTEGRATION_RUNTIME_FILE}")
fi
if [[ -n "${DEPLOYMENT_CONFIG_JSON}" ]]; then
  lifecycle_args+=(--deployment-config "${DEPLOYMENT_CONFIG_JSON}")
fi
if [[ -n "${AUTH_SERVICE_OTP_DELIVERY_MODE}" ]]; then
  lifecycle_args+=(--auth-service-otp-delivery-mode "${AUTH_SERVICE_OTP_DELIVERY_MODE}")
fi
if [[ -n "${PUBLIC_ORIGIN}" ]]; then
  lifecycle_args+=(--public-origin "${PUBLIC_ORIGIN}")
fi
if [[ -n "${PROVIDER_ORIGIN}" ]]; then
  lifecycle_args+=(--provider-origin "${PROVIDER_ORIGIN}")
fi
if [[ -n "${OPERATOR_ORIGIN}" ]]; then
  lifecycle_args+=(--operator-origin "${OPERATOR_ORIGIN}")
fi
if [[ -n "${CHANNEL_INTEGRATION_ORIGIN}" ]]; then
  lifecycle_args+=(--channel-integration-origin "${CHANNEL_INTEGRATION_ORIGIN}")
fi
if [[ -n "${TLS_TERMINATION}" ]]; then
  lifecycle_args+=(--tls-termination "${TLS_TERMINATION}")
fi
if [[ -n "${TLS_CERT_FILE}" ]]; then
  lifecycle_args+=(--tls-cert-file "${TLS_CERT_FILE}")
  lifecycle_args+=(--tls-key-file "${TLS_KEY_FILE}")
fi
if [[ -n "${TLS_SECRET_NAME}" ]]; then
  lifecycle_args+=(--tls-secret-name "${TLS_SECRET_NAME}")
fi
if [[ -n "${CLOUDFLARE_TUNNEL_TOKEN_FILE}" ]]; then
  lifecycle_args+=(--cloudflare-tunnel-token-file "${CLOUDFLARE_TUNNEL_TOKEN_FILE}")
fi
if [[ "${GEO_SNAPSHOT_ENABLED}" == "true" || "${GEO_SNAPSHOT_ENABLED}" == "1" ]]; then
  lifecycle_args+=(--geo-snapshot-enabled)
  lifecycle_args+=(--geo-snapshot-endpoint "${GEO_SNAPSHOT_ENDPOINT}")
  lifecycle_args+=(--geo-snapshot-bucket "${GEO_SNAPSHOT_BUCKET}")
  lifecycle_args+=(--geo-snapshot-region "${GEO_SNAPSHOT_REGION}")
  if [[ -n "${GEO_SNAPSHOT_PREFIX}" ]]; then
    lifecycle_args+=(--geo-snapshot-prefix "${GEO_SNAPSHOT_PREFIX}")
  fi
  if [[ "${GEO_SNAPSHOT_CONSUMER}" == "true" || "${GEO_SNAPSHOT_CONSUMER}" == "1" ]]; then
    lifecycle_args+=(--geo-snapshot-consumer)
  fi
  if [[ -n "${GEO_SNAPSHOT_SYNC_INTERVAL}" ]]; then
    lifecycle_args+=(--geo-snapshot-sync-interval "${GEO_SNAPSHOT_SYNC_INTERVAL}")
  fi
  lifecycle_args+=(--geo-snapshot-credentials-file "${GEO_SNAPSHOT_CREDENTIALS_FILE}")
fi
if [[ "${DRY_RUN}" == "1" ]]; then
  lifecycle_args+=(--dry-run)
fi

zonctl_sudo=(sudo)
if [[ -n "${IMAGE_PULL_REGISTRY}" ]]; then
  preserve_env="${IMAGE_PULL_USERNAME_ENV},${IMAGE_PULL_TOKEN_ENV}"
  if [[ -n "${IMAGE_PULL_TLS_VERIFY_ENV}" ]]; then
    preserve_env="${preserve_env},${IMAGE_PULL_TLS_VERIFY_ENV}"
  fi
  zonctl_sudo+=(--preserve-env="${preserve_env}")
fi

install_stdout="$(mktemp "${OUT_DIR}/.zonctl-install-stdout.XXXXXX")"
install_stderr="$(mktemp "${OUT_DIR}/.zonctl-install-stderr.XXXXXX")"

case "${EMBEDDED_ETCD_OPERATION}" in
  stage)
    require_nonempty "CLUSTER_INVENTORY_FILE" "${CLUSTER_INVENTORY_FILE}"
    [[ -f "${CLUSTER_INVENTORY_FILE}" ]] || { echo "install-release: cluster inventory is not a file: ${CLUSTER_INVENTORY_FILE}" >&2; exit 2; }
    stage_args=(cluster-server-stage "${lifecycle_args[@]}" --cluster-inventory "${CLUSTER_INVENTORY_FILE}")
    if [[ -n "${SERVER_ENROLLMENT_FILE}" ]]; then
      require_nonempty "CLUSTER_SIGNER_FINGERPRINT" "${CLUSTER_SIGNER_FINGERPRINT}"
      stage_args+=(--enrollment-file "${SERVER_ENROLLMENT_FILE}" --cluster-signer-fingerprint "${CLUSTER_SIGNER_FINGERPRINT}")
    elif [[ -n "${CLUSTER_SIGNER_FINGERPRINT}" ]]; then
      echo "install-release: CLUSTER_SIGNER_FINGERPRINT requires SERVER_ENROLLMENT_FILE for a staged peer" >&2
      exit 2
    fi
    echo "[5/5] Staging this host as an embedded-etcd K3s server."
    if capture_zonctl_step "${install_stdout}" "${install_stderr}" "" "${zonctl_sudo[@]}" "${ZONCTL}" "${stage_args[@]}"; then
      echo "[5/5] K3s server staging completed; appliance finalization remains pending."
      rm -f "${install_stdout}" "${install_stderr}"
      exit 0
    fi
    print_captured_failure "[5/5] K3s server staging failed." "${install_stdout}" "${install_stderr}"
    rm -f "${install_stdout}" "${install_stderr}"
    exit 1
    ;;
  finalize)
    require_nonempty "CLUSTER_INVENTORY_FILE" "${CLUSTER_INVENTORY_FILE}"
    [[ -f "${CLUSTER_INVENTORY_FILE}" ]] || { echo "install-release: cluster inventory is not a file: ${CLUSTER_INVENTORY_FILE}" >&2; exit 2; }
    finalize_args=(cluster-finalize "${lifecycle_args[@]}" --cluster-inventory "${CLUSTER_INVENTORY_FILE}")
    if [[ "${BOOTSTRAP_MODE}" == "restore-recovery-set" ]]; then
      finalize_args+=(
        --bootstrap-mode restore-recovery-set
        --recovery-set "${RECOVERY_SET_PATH}"
        --confirm restore-recovery-set
        --acknowledge-data-loss
      )
      if [[ -n "${CONFIGURATION_ARCHIVE_KEY_FILE}" ]]; then
        finalize_args+=(--configuration-archive-key-file "${CONFIGURATION_ARCHIVE_KEY_FILE}")
      fi
    fi
    echo "[5/5] Finalizing the embedded-etcd Kubernetes substrate."
    if capture_zonctl_step "${install_stdout}" "${install_stderr}" "" "${zonctl_sudo[@]}" "${ZONCTL}" "${finalize_args[@]}"; then
      echo "[5/5] Embedded-etcd appliance finalization completed."
      rm -f "${install_stdout}" "${install_stderr}"
      announce_zonctl_ready
      exit 0
    fi
    print_captured_failure "[5/5] Embedded-etcd appliance finalization failed." "${install_stdout}" "${install_stderr}"
    rm -f "${install_stdout}" "${install_stderr}"
    exit 1
    ;;
  preload)
    require_nonempty "CLUSTER_INVENTORY_FILE" "${CLUSTER_INVENTORY_FILE}"
    [[ -f "${CLUSTER_INVENTORY_FILE}" ]] || { echo "install-release: cluster inventory is not a file" >&2; exit 2; }
    preload_args=(cluster-server-stage "${lifecycle_args[@]}" --cluster-inventory "${CLUSTER_INVENTORY_FILE}" --application-only)
    echo "[5/5] Preparing verified application images on an enrolled server."
    if capture_zonctl_step "${install_stdout}" "${install_stderr}" "" "${zonctl_sudo[@]}" "${ZONCTL}" "${preload_args[@]}"; then
      echo "[5/5] Application image preparation completed."
      rm -f "${install_stdout}" "${install_stderr}"
      exit 0
    fi
    print_captured_failure "[5/5] Application image preparation failed." "${install_stdout}" "${install_stderr}"
    rm -f "${install_stdout}" "${install_stderr}"
    exit 1
    ;;
  upgrade)
    require_nonempty "CLUSTER_INVENTORY_FILE" "${CLUSTER_INVENTORY_FILE}"
    [[ -f "${CLUSTER_INVENTORY_FILE}" ]] || { echo "install-release: cluster inventory is not a file: ${CLUSTER_INVENTORY_FILE}" >&2; exit 2; }
    upgrade_args=(upgrade "${lifecycle_args[@]}" --cluster-inventory "${CLUSTER_INVENTORY_FILE}")
    if [[ "${APPLICATION_ONLY_REFRESH}" == "1" ]]; then
      upgrade_args+=(--application-only)
      echo "[5/5] Requesting application refresh; zonctl validates the installed deployment policy."
    else
      echo "[5/5] Coordinating an in-place embedded-etcd workload upgrade (K3s and persistent data are preserved)."
    fi
    if capture_zonctl_step "${install_stdout}" "${install_stderr}" "" "${zonctl_sudo[@]}" "${ZONCTL}" "${upgrade_args[@]}"; then
      echo "[5/5] Embedded-etcd workload upgrade completed."
      rm -f "${install_stdout}" "${install_stderr}"
      announce_zonctl_ready
      exit 0
    fi
    print_captured_failure "[5/5] Embedded-etcd workload upgrade failed." "${install_stdout}" "${install_stderr}"
    rm -f "${install_stdout}" "${install_stderr}"
    exit 1
    ;;
  *)
    echo "install-release: EMBEDDED_ETCD_OPERATION must be stage, preload, upgrade, or finalize" >&2
    exit 2
    ;;
esac
