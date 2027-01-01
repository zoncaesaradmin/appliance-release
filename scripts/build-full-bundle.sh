#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
usage: build-full-bundle.sh

Single build-machine entrypoint for the full appliance bundle flow.

Expected model:
1. appliance-release is already checked out
2. this script clones appliance-code and appliance-ctl
3. appliance-code produces the prepared release-input tarball
4. this script writes the resolved bundle config
5. appliance-release assembles and verifies the final bundle
6. this script exports the customer-facing delivery files

Run this from the checked-out appliance-release repo root:

  bash ./scripts/build-full-bundle.sh

Configuration is taken from environment variables. Exactly one mode — online or
offline — selects every third-party source together (no LAN+internet mix).

Two build-host modes (one policy for all third-party inputs — not a mix):
  Online (default, OFFLINE_BUILD unset/0): public internet for third-party inputs.
  Offline (OFFLINE_BUILD=1): LAN Artifact Server only after make seed-build-deps.

After the release skill (or the operator) chooses online vs offline inputs, packaging
uses one fixed DEV_* set for the tooling image / registry login. Do not pass
ONLINE_* into this script — unify first (offline already uses DEV_*).

  DEV_REGISTRY / DEV_IMAGE_REPO / DEV_IMAGE_NAME / DEV_IMAGE_TAG
  DEV_REGISTRY_USER / DEV_REGISTRY_TOKEN / DEV_REGISTRY_TLS_VERIFY
  DOCKERHUB_USER / DOCKERHUB_TOKEN (online mode; Docker Hub base-image pulls)
  OFFLINE_BUILD=0|1

Example online (DEV_* already pointed at GHCR):
  DEV_REGISTRY=ghcr.io \
  DEV_IMAGE_REPO=zoncaesaradmin/development-container \
  DEV_IMAGE_NAME=dev-build DEV_IMAGE_TAG=latest \
  DEV_REGISTRY_USER=... DEV_REGISTRY_TOKEN=... \
  bash ./scripts/build-full-bundle.sh

Example offline (after make seed-build-deps; DEV_* = LAN):
  OFFLINE_BUILD=1 \
  DEV_REGISTRY=artifact-dns-1.appliance.internal \
  DEV_IMAGE_REPO=development-container \
  DEV_REGISTRY_USER=... DEV_REGISTRY_TOKEN=... DEV_REGISTRY_TLS_VERIFY=false \
  bash ./scripts/build-full-bundle.sh

PRODUCT_VERSION defaults from configs/default-product-version.
DEV_IMAGE_NAME/TAG default to dev-build/latest.
K3s: online from GitHub releases; offline from LAN files API
  https://\$DEV_REGISTRY/api/v1/files/k3s/\$K3S_VERSION/…
K3S_VERSION comes from configs/product-bundle.ci.env (or K3S_VERSION_OVERRIDE).

See docs/offline-build-deps.md.

Optional overrides:
  PRODUCT_VERSION=0.1.0         # overrides configs/default-product-version
  SUPPORTED_UPGRADE_SOURCES=0.1.0,0.1.1  # optional exact previous versions to sign
  RELEASE_SIGNING_KEY_DIR=/abs/path/to/keys  # reuse an existing key pair for a signed upgrade
  RELEASE_WORK_ROOT=${TMPDIR:-/tmp}/appliance-build
  K3S_VERSION_OVERRIDE=v1.30.4+k3s1
  HELM_VERSION=v3.21.1
  HELM_BINARY=/abs/path/to/linux-amd64/helm
  VALUES_FILE_SOURCE=/ci/inputs/values-minimal.yaml
  ZON_MINI_APP_INPUT_DIR=/abs/path/to/reviewed-mini-apps  # optional override of the release lock
  CODE_REPO_SOURCE=/abs/path/to/appliance-code          # defaults to RELEASE_WORK_ROOT/sources/appliance-code
  UI_REPO_SOURCE=/abs/path/to/appliance-ui               # defaults to RELEASE_WORK_ROOT/sources/appliance-ui
  ZON_UI_CANDIDATE_ARCHIVE=/abs/path/to/appliance-ui.oci.tar  # optional standalone UI candidate
  ZON_UI_CANDIDATE_SHA256=<64 lowercase hex>                  # SHA-256 of that reviewed archive
  # Host packages: always export-host-packages for mdns + wifi-client + wifi-ap under OS_VERSION
  # (ubuntu/<version>/amd64/*.deb). Install stages debs; enablement is day-2 only.
  # COMPONENT_CACHE_DIR=/var/cache/appliance-build/components  # optional dirty-only rebuild cache
  # THIRD_PARTY_FREEZE_ROOT=/var/cache/zon-third-party  # durable third-party OCI/host-packages freeze
  # THIRD_PARTY_FREEZE_MODE=ignore|auto|require          # default ignore; see docs/offline-build-deps.md
  # FREEZE_THIRD_PARTY_ONLY=1                            # package+store third-party only (make freeze-third-party)
  # ARCHIVE_RELEASE_INPUT_WRITE_TARBALL=1                # also write multi-GB release-input-*.tar.gz (default: dir only)
  # PACK_GZIP_LEVEL=1                                    # pigz/gzip level for pack .tar.gz (default 1=fast)
  # DEV_* tooling image (dev-build) builds product images on the build host only.
  # It is NOT packaged into the appliance bundle; operators supply builder images.
  ARTIFACT_SERVER_VERSION=2.1.8
  MESSAGE_BROKER_SOURCE_IMAGE=docker.io/library/nats:2.10.26-alpine
  # Default ARTIFACT_SERVER_SOURCE_IMAGE is derived after TARGET_ARCH resolve:
  # ghcr.io/project-zot/zot-linux-${TARGET_ARCH}:v${ARTIFACT_SERVER_VERSION}
  # Artifact server: always wrap upstream via appliance-code
  # package-artifact-server-image-archive (dev-run has buildah+skopeo);
  # annotate registry.local/artifact-server:bundled and derive
  # registry.local/artifact-server@sha256:<platform-digest> from index.json
  # (existing install OCI contract name).
  DNS_VERSION=1.14.4
  DNS_IMAGE_PULL_REF=docker.io/coredns/coredns:1.14.4
  # DNS server: always wrap upstream CoreDNS via appliance-code package-dns-server-image-archive
  # (dev-run has buildah+skopeo); digest from index.json.
  INFERENCE_VERSION=0.17.1
  INFERENCE_IMAGE_PULL_REF=docker.io/ollama/ollama:0.17.1
  VLLM_VERSION=0.17.1
  VLLM_IMAGE_PULL_REF=docker.io/vllm/vllm-openai-cpu:v0.17.1-x86_64
  VLLM_ARM64_VERSION=0.29.0
  VLLM_ARM64_IMAGE_PULL_REF=docker.io/vllm/vllm-openai:v0.29.0
  # Inference: package upstream runtime + thin manager (no wrap);
  # package-inference-runtime-image-archive + package-inference-manager-image-archive.
  APPLIANCE_PACKS=all                   # default: every delivery pack
EOF
}
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/appliance-packs.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/target-arch.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/ui-npm-deps.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/fs-link.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/third-party-freeze.sh"
# The host-native local Cloudflare connector is a pinned release input. It is
# bundled for portable offline installs, but activated only when an operator
# supplies a local tunnel token at install time.
# shellcheck disable=SC1091
source "${RELEASE_REPO_DIR}/deps/cloudflared/pins.env"
DEFAULTS_FILE="${RELEASE_REPO_DIR}/configs/product-bundle.ci.env"

USER_PRODUCT_VERSION="${PRODUCT_VERSION-}"
USER_CODE_REPO_SOURCE="${CODE_REPO_SOURCE-}"
USER_CTL_REPO_SOURCE="${CTL_REPO_SOURCE-}"
USER_HELM_BINARY="${HELM_BINARY-}"
USER_HELM_VERSION="${HELM_VERSION-}"
USER_VALUES_FILE_SOURCE="${VALUES_FILE_SOURCE-}"
USER_RELEASE_WORK_ROOT="${RELEASE_WORK_ROOT-}"
USER_OS_VERSION="${OS_VERSION-}"
USER_K3S_VERSION_OVERRIDE="${K3S_VERSION_OVERRIDE-}"
USER_DEPLOYMENT_TOPOLOGY="${DEPLOYMENT_TOPOLOGY-}"
USER_ARTIFACT_SERVER_VERSION="${ARTIFACT_SERVER_VERSION-}"
USER_ARTIFACT_SERVER_SOURCE_IMAGE="${ARTIFACT_SERVER_SOURCE_IMAGE-}"
USER_DNS_VERSION="${DNS_VERSION-}"
USER_DNS_IMAGE_PULL_REF="${DNS_IMAGE_PULL_REF-}"
USER_INFERENCE_VERSION="${INFERENCE_VERSION-}"
USER_INFERENCE_IMAGE_PULL_REF="${INFERENCE_IMAGE_PULL_REF-}"
USER_VLLM_VERSION="${VLLM_VERSION-}"
USER_VLLM_IMAGE_PULL_REF="${VLLM_IMAGE_PULL_REF-}"
USER_VLLM_ARM64_VERSION="${VLLM_ARM64_VERSION-}"
USER_VLLM_ARM64_IMAGE_PULL_REF="${VLLM_ARM64_IMAGE_PULL_REF-}"
USER_DEV_REGISTRY="${DEV_REGISTRY-}"
USER_DEV_IMAGE_REPO="${DEV_IMAGE_REPO-}"
USER_DEV_IMAGE_NAME="${DEV_IMAGE_NAME-}"
USER_DEV_IMAGE_TAG="${DEV_IMAGE_TAG-}"
USER_APPLIANCE_PACKS="${APPLIANCE_PACKS-}"
USER_TARGET_ARCH="${TARGET_ARCH-}"
USER_BUNDLE_IMAGE_ARCH="${BUNDLE_IMAGE_ARCH-}"
USER_BUNDLE_IMAGE_OS="${BUNDLE_IMAGE_OS-}"

set -a
# shellcheck disable=SC1090
source "${DEFAULTS_FILE}"
set +a
source "${RELEASE_REPO_DIR}/configs/signed-sources.env"
source "${SCRIPT_DIR}/lib/pinned-source.sh"
source "${SCRIPT_DIR}/lib/release-signing.sh"

# Reject removed offline/local archive path knobs.
_removed_offline_build_inputs=(
  ARTIFACT_SERVER_IMAGE_ARCHIVE_SOURCE
  DNS_IMAGE_ARCHIVE_SOURCE
  HOST_PACKAGES_DIR_SOURCE
)
for _var in "${_removed_offline_build_inputs[@]}"; do
  if [[ -n "${!_var-}" ]]; then
    echo "build-full-bundle: ${_var} is no longer supported (no offline/local archive path inputs)." >&2
    echo "build-full-bundle: use build_flow.mode online (public) or offline (LAN after seed-build-deps)." >&2
    exit 2
  fi
done
unset _var _removed_offline_build_inputs

if [[ -n "${EXPORT_DIR-}" ]]; then
  echo "build-full-bundle: EXPORT_DIR is no longer supported." >&2
  echo "build-full-bundle: set RELEASE_WORK_ROOT; export output is always \$RELEASE_WORK_ROOT/export." >&2
  exit 2
fi

# Fixed LAN build-cache policy (offline mode only).
LAN_BUILD_CACHE_PREFIX="build-cache"
LAN_BUILD_CACHE_TIMEOUT_SECONDS="15"
# When OFFLINE_BUILD=1, packaging must not fall back to public upstreams
# (Docker Hub/GHCR/Quay/GitHub/get.helm.sh/apt). Seeds come from
# deps/* → DEV_REGISTRY (OCI build-cache + files API).
# When OFFLINE_BUILD=0 (online), DEV_* is the public tooling registry only;
# files API / LAN build-cache paths stay disabled.
OFFLINE_BUILD="${OFFLINE_BUILD:-0}"
export OFFLINE_BUILD
HOST_PACKAGES_FINGERPRINT="${HOST_PACKAGES_FINGERPRINT:-mdns-wifi-client-wifi-ap-v1}"

offline_build_enabled() {
  case "$(printf '%s' "${OFFLINE_BUILD}" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on) return 0 ;;
    *) return 1 ;;
  esac
}

# files API is offline-only (OFFLINE_BUILD=1). Online packaging never probes it.
files_api_download() {
  local remote_path="$1"
  local dest="$2"
  local registry token tls_verify insecure=()
  if ! offline_build_enabled; then
    return 1
  fi
  registry="$(printf '%s' "${DEV_REGISTRY:-}" | tr -d '[:space:]')"
  registry="${registry#https://}"
  registry="${registry#http://}"
  registry="${registry%/}"
  token="$(printf '%s' "${DEV_REGISTRY_TOKEN:-}" | tr -d '[:space:]')"
  if [[ -z "${registry}" || -z "${token}" ]]; then
    return 1
  fi
  case "$(printf '%s' "${DEV_REGISTRY_TLS_VERIFY:-true}" | tr '[:upper:]' '[:lower:]')" in
    0|false|no|off) insecure=(-k) ;;
  esac
  mkdir -p "$(dirname "${dest}")"
  curl -fsSL "${insecure[@]}" \
    -H "Authorization: Bearer ${token}" \
    -o "${dest}" \
    "https://${registry}/api/v1/files/${remote_path#/}"
}

lan_cache_ref() {
  local short_name="$1"
  local tag="$2"
  local host
  host="$(printf '%s' "${DEV_REGISTRY:-}" | sed 's#/*$##; s#^https\?://##')"
  printf '%s/%s/%s:%s' "${host}" "${LAN_BUILD_CACHE_PREFIX}" "${short_name}" "${tag}"
}

# Fail closed when an offline packaging input is missing from the LAN
# Artifact Server. Prefer a cheap skopeo inspect; if skopeo is absent on the
# host, packaging inside the tooling container will still fail later.
require_lan_docker_ref() {
  local ref="$1"
  local arch="$2"
  local seed_hint="${3:-make seed-build-deps}"
  local skopeo_bin tls_verify
  local -a inspect_cmd=()
  skopeo_bin="$(command -v skopeo || true)"
  [[ -n "${skopeo_bin}" ]] || return 0
  tls_verify="${DEV_REGISTRY_TLS_VERIFY:-true}"
  inspect_cmd=(sudo -n "${skopeo_bin}" inspect --override-os linux --override-arch "${arch}")
  case "$(printf '%s' "${tls_verify}" | tr '[:upper:]' '[:lower:]')" in
    0|false|no|off) inspect_cmd+=(--tls-verify=false) ;;
  esac
  if [[ -n "${DEV_REGISTRY_USER:-}" && -n "${DEV_REGISTRY_TOKEN:-}" ]]; then
    inspect_cmd+=(--creds "${DEV_REGISTRY_USER}:${DEV_REGISTRY_TOKEN}")
  fi
  if ! "${inspect_cmd[@]}" "docker://${ref}" >/dev/null 2>&1; then
    cat >&2 <<EOF
build-full-bundle: missing LAN build-cache image ${ref} (arch=${arch})
build-full-bundle: seed it first (${seed_hint}), then retry freeze/packaging
EOF
    exit 1
  fi
}

require_seed_package() {
  local package="$1"
  local pins="${RELEASE_REPO_DIR}/deps/${package}/pins.env"
  if [[ ! -f "${pins}" ]]; then
    cat >&2 <<EOF
build-full-bundle: offline dependency seed package is missing: deps/${package}
build-full-bundle: sync the complete appliance-release checkout before building
EOF
    exit 1
  fi
}

# The installer checkout retains its own release source configuration.
ctl_git_ref="main"

# Product version: PRODUCT_VERSION env overrides configs/default-product-version.
default_product_version="$(tr -d '[:space:]' < "${RELEASE_REPO_DIR}/configs/default-product-version" 2>/dev/null || true)"
if [[ -z "${default_product_version}" ]]; then
  echo "build-full-bundle: missing or empty ${RELEASE_REPO_DIR}/configs/default-product-version" >&2
  exit 2
fi
PRODUCT_VERSION="${USER_PRODUCT_VERSION:-${default_product_version}}"
# The reviewed default release declares its exact upgrade sources. A version
# override or explicitly selected signing key still requires its own sources.
if [[ "${PRODUCT_VERSION}" == "${default_product_version}" && -z "${SUPPORTED_UPGRADE_SOURCES:-}" && -z "${RELEASE_SIGNING_KEY_DIR:-}" ]]; then
  SUPPORTED_UPGRADE_SOURCES="$(tr -d '[:space:]' < "${RELEASE_REPO_DIR}/configs/default-supported-upgrade-sources")"
fi
SUPPORTED_UPGRADE_ARGS=""
if [[ -n "${SUPPORTED_UPGRADE_SOURCES:-}" ]]; then
  version_pattern='[a-zA-Z0-9][a-zA-Z0-9.+_-]*'
  if [[ ! "${SUPPORTED_UPGRADE_SOURCES}" =~ ^${version_pattern}(,${version_pattern})*$ ]]; then
    echo 'build-full-bundle: SUPPORTED_UPGRADE_SOURCES must be comma-separated exact versions without spaces' >&2
    exit 2
  fi
  IFS=, read -r -a upgrade_sources <<< "${SUPPORTED_UPGRADE_SOURCES}"
  for upgrade_source in "${upgrade_sources[@]}"; do
    SUPPORTED_UPGRADE_ARGS+=" --supported-upgrade-source ${upgrade_source}"
  done
fi
CTL_REPO_SOURCE="${USER_CTL_REPO_SOURCE:-${CTL_REPO_SOURCE:-}}"
HELM_BINARY="${USER_HELM_BINARY:-${HELM_BINARY:-}}"
HELM_VERSION="${USER_HELM_VERSION:-${HELM_VERSION:-}}"
VALUES_FILE_SOURCE="${USER_VALUES_FILE_SOURCE:-${VALUES_FILE:-}}"
RELEASE_WORK_ROOT="${USER_RELEASE_WORK_ROOT:-${RELEASE_WORK_ROOT:-${TMPDIR:-/tmp}/appliance-build}}"
if [[ -n "${RELEASE_SIGNING_KEY_DIR:-}" ]]; then
  if [[ -z "${SUPPORTED_UPGRADE_ARGS}" ]]; then
    echo 'build-full-bundle: RELEASE_SIGNING_KEY_DIR requires explicit SUPPORTED_UPGRADE_SOURCES' >&2
    exit 2
  fi
  RELEASE_SIGNING_KEY_DIR="$(resolve_release_signing_key_dir "${RELEASE_SIGNING_KEY_DIR}" "${RELEASE_WORK_ROOT}")"
fi
CODE_REPO_SOURCE="${USER_CODE_REPO_SOURCE:-${RELEASE_WORK_ROOT}/sources/appliance-code}"
UI_REPO_SOURCE="${UI_REPO_SOURCE:-${RELEASE_WORK_ROOT}/sources/appliance-ui}"
EXPORT_DIR="${RELEASE_WORK_ROOT}/export"
OS_VERSION="${USER_OS_VERSION:-${OS_VERSION:-24.04}}"
K3S_VERSION_OVERRIDE="${USER_K3S_VERSION_OVERRIDE:-}"
DEPLOYMENT_TOPOLOGY="${USER_DEPLOYMENT_TOPOLOGY:-${DEPLOYMENT_TOPOLOGY:-}}"
if [[ "${DEPLOYMENT_TOPOLOGY}" != "embedded-etcd-v1" ]]; then
  echo "build-full-bundle: DEPLOYMENT_TOPOLOGY must be embedded-etcd-v1" >&2
  exit 2
fi
# compatibility.artifactServerVersion is unprefixed (2.1.8). Chart appVersion
# and GHCR tags use a leading v (v2.1.8). Normalize before constructing the
# pull ref.
ARTIFACT_SERVER_VERSION="${USER_ARTIFACT_SERVER_VERSION:-${ARTIFACT_SERVER_VERSION:-2.1.8}}"
ARTIFACT_SERVER_VERSION="${ARTIFACT_SERVER_VERSION#v}"
ARTIFACT_SERVER_SOURCE_IMAGE="${USER_ARTIFACT_SERVER_SOURCE_IMAGE:-${ARTIFACT_SERVER_SOURCE_IMAGE:-}}"
MESSAGE_BROKER_SOURCE_IMAGE="${USER_MESSAGE_BROKER_SOURCE_IMAGE:-${MESSAGE_BROKER_SOURCE_IMAGE:-docker.io/library/nats:2.10.26-alpine}}"
# compatibility.dnsVersion and the official CoreDNS Docker Hub tag are both
# unprefixed (1.14.4). Use the project's own public image instead of the
# registry.k8s.io mirror so online bootstrap does not depend on that mirror's
# redirects/backends.
DNS_VERSION="${USER_DNS_VERSION:-${DNS_VERSION:-1.14.4}}"
DNS_VERSION="${DNS_VERSION#v}"
DNS_IMAGE_PULL_REF="${USER_DNS_IMAGE_PULL_REF:-${DNS_IMAGE_PULL_REF:-docker.io/coredns/coredns:${DNS_VERSION}}}"
# compatibility.inferenceVersion is unprefixed (0.17.1). Chart appVersion and
# the upstream docker.io/ollama/ollama tag are unprefixed as well.
# Use a fully qualified registry host so podman short-name resolution is not required.
INFERENCE_VERSION="${USER_INFERENCE_VERSION:-${INFERENCE_VERSION:-0.17.1}}"
INFERENCE_VERSION="${INFERENCE_VERSION#v}"
INFERENCE_IMAGE_PULL_REF="${USER_INFERENCE_IMAGE_PULL_REF:-${INFERENCE_IMAGE_PULL_REF:-docker.io/ollama/ollama:${INFERENCE_VERSION}}}"
VLLM_VERSION="${USER_VLLM_VERSION:-${VLLM_VERSION:-0.17.1}}"
VLLM_VERSION="${VLLM_VERSION#v}"
VLLM_IMAGE_PULL_REF="${USER_VLLM_IMAGE_PULL_REF:-${VLLM_IMAGE_PULL_REF:-docker.io/vllm/vllm-openai-cpu:v${VLLM_VERSION}-x86_64}}"
VLLM_ARM64_VERSION="${USER_VLLM_ARM64_VERSION:-${VLLM_ARM64_VERSION:-0.29.0}}"
VLLM_ARM64_VERSION="${VLLM_ARM64_VERSION#v}"
VLLM_ARM64_IMAGE_PULL_REF="${USER_VLLM_ARM64_IMAGE_PULL_REF:-${VLLM_ARM64_IMAGE_PULL_REF:-docker.io/vllm/vllm-openai:v${VLLM_ARM64_VERSION}}}"
# The foundation blob implementation has one pinned source. Deployments may
# later replace its S3 endpoint without changing consumer object keys or APIs.
BLOB_STORAGE_PINS_FILE="${RELEASE_REPO_DIR}/deps/blob-storage/pins.env"
if [[ ! -f "${BLOB_STORAGE_PINS_FILE}" ]]; then
  echo "build-full-bundle: missing blob-storage seed pin: ${BLOB_STORAGE_PINS_FILE}" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "${BLOB_STORAGE_PINS_FILE}"
BLOB_STORAGE_VERSION="${MINIO_RELEASE}"
BLOB_STORAGE_MANIFEST_AMD64="${MINIO_OCI_DIGEST_AMD64}"
BLOB_STORAGE_MANIFEST_ARM64="${MINIO_OCI_DIGEST_ARM64}"
BLOB_STORAGE_ARCHIVE_SHA_AMD64="${MINIO_ARCHIVE_SHA256_AMD64}"
BLOB_STORAGE_ARCHIVE_SHA_ARM64="${MINIO_ARCHIVE_SHA256_ARM64}"
unset UPSTREAM_IMAGE CACHE_NAME CACHE_TAG_BASE MINIO_RELEASE MINIO_BINARY_URL_BASE MINIO_SHA256_AMD64 MINIO_SHA256_ARM64

POSTGIS_PINS_FILE="${RELEASE_REPO_DIR}/deps/postgis/pins.env"
if [[ ! -f "${POSTGIS_PINS_FILE}" ]]; then
  echo "build-full-bundle: missing PostGIS seed pin: ${POSTGIS_PINS_FILE}" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "${POSTGIS_PINS_FILE}"
POSTGIS_SOURCE_IMAGE="${USER_POSTGIS_SOURCE_IMAGE:-${POSTGIS_SOURCE_IMAGE:-${UPSTREAM_IMAGE}}}"
POSTGIS_CACHE_NAME="${CACHE_NAME}"
POSTGIS_CACHE_TAG_BASE="${CACHE_TAG_BASE}"
unset UPSTREAM_IMAGE CACHE_NAME CACHE_TAG_BASE POSTGIS_VERSION

# One build = one TARGET_ARCH (product-level; pack IDs stay arch-agnostic).
# Required — no amd64 default; fail closed when unset so arch misses surface early.
TARGET_ARCH="${USER_TARGET_ARCH:-${TARGET_ARCH-}}"
if [[ -z "${TARGET_ARCH}" ]]; then
  echo "build-full-bundle: TARGET_ARCH is required (amd64|arm64); set env or build_flow.target_arch" >&2
  exit 2
fi
BUNDLE_IMAGE_OS="${USER_BUNDLE_IMAGE_OS:-${BUNDLE_IMAGE_OS:-}}"
BUNDLE_IMAGE_ARCH="${USER_BUNDLE_IMAGE_ARCH:-${BUNDLE_IMAGE_ARCH:-}}"
target_arch_resolve
case "${TARGET_ARCH}" in
  amd64) BLOB_STORAGE_EXPECTED_DIGEST="${BLOB_STORAGE_MANIFEST_AMD64}"; BLOB_STORAGE_ARCHIVE_SHA256="${BLOB_STORAGE_ARCHIVE_SHA_AMD64}" ;;
  arm64) BLOB_STORAGE_EXPECTED_DIGEST="${BLOB_STORAGE_MANIFEST_ARM64}"; BLOB_STORAGE_ARCHIVE_SHA256="${BLOB_STORAGE_ARCHIVE_SHA_ARM64}" ;;
  *) exit 2 ;;
esac
echo "build-full-bundle: TARGET_ARCH=${TARGET_ARCH} BUNDLE_IMAGE_ARCH=${BUNDLE_IMAGE_ARCH}"

# Durable third-party freeze (optional). Product images always rebuild.
THIRD_PARTY_FREEZE_ROOT="${THIRD_PARTY_FREEZE_ROOT:-}"
THIRD_PARTY_FREEZE_MODE="${THIRD_PARTY_FREEZE_MODE:-ignore}"
FREEZE_THIRD_PARTY_ONLY="${FREEZE_THIRD_PARTY_ONLY:-0}"
export THIRD_PARTY_FREEZE_ROOT THIRD_PARTY_FREEZE_MODE TARGET_ARCH
tpf_normalize_env
if tpf_active; then
  echo "build-full-bundle: third-party-freeze mode=$(tpf_mode) root=${THIRD_PARTY_FREEZE_ROOT}"
  tpf_ensure_root_writable
fi
case "$(printf '%s' "${FREEZE_THIRD_PARTY_ONLY}" | tr '[:upper:]' '[:lower:]')" in
  1|true|yes|on)
    if ! tpf_active; then
      echo "build-full-bundle: FREEZE_THIRD_PARTY_ONLY=1 requires an active third-party freeze (set ROOT + mode auto|require)" >&2
      exit 2
    fi
    ;;
esac

# Upstream zot publishes per-arch image names (zot-linux-amd64 / zot-linux-arm64).
if [[ -z "${USER_ARTIFACT_SERVER_SOURCE_IMAGE}" ]]; then
  ARTIFACT_SERVER_SOURCE_IMAGE="ghcr.io/project-zot/zot-linux-${TARGET_ARCH}:v${ARTIFACT_SERVER_VERSION}"
fi

# Pack selection (default all = foundation + app-stack + provider-stack + storage-network + deviceuser + std-llm;
# open-webui stays opt-in even for all).
APPLIANCE_PACKS="${USER_APPLIANCE_PACKS:-${APPLIANCE_PACKS:-all}}"
appliance_packs_resolve
echo "build-full-bundle: APPLIANCE_PACKS=${APPLIANCE_PACKS} → ${APPLIANCE_PACKS_RESOLVED}"

# Unified tooling identity.
# Skill already maps ONLINE_* → DEV_* before invoke. For hand-run online with both
# families exported, refuse a hybrid (LAN DEV_* + public third-party).
DEV_REGISTRY="${USER_DEV_REGISTRY:-${DEV_REGISTRY:-}}"
DEV_IMAGE_REPO="${USER_DEV_IMAGE_REPO:-${DEV_IMAGE_REPO:-}}"
DEV_IMAGE_NAME="${USER_DEV_IMAGE_NAME:-${DEV_IMAGE_NAME:-dev-build}}"
DEV_IMAGE_TAG="${USER_DEV_IMAGE_TAG:-${DEV_IMAGE_TAG:-latest}}"

if ! offline_build_enabled; then
  if [[ -n "${ONLINE_REGISTRY:-}" ]]; then
    if [[ -z "${DEV_REGISTRY}" ]]; then
      DEV_REGISTRY="${ONLINE_REGISTRY}"
      DEV_IMAGE_REPO="${ONLINE_IMAGE_REPO:-${DEV_IMAGE_REPO}}"
      DEV_IMAGE_NAME="${ONLINE_IMAGE_NAME:-${DEV_IMAGE_NAME}}"
      DEV_IMAGE_TAG="${ONLINE_IMAGE_TAG:-${DEV_IMAGE_TAG}}"
      DEV_REGISTRY_USER="${ONLINE_REGISTRY_USER:-${DEV_REGISTRY_USER:-}}"
      DEV_REGISTRY_TOKEN="${ONLINE_REGISTRY_TOKEN:-${DEV_REGISTRY_TOKEN:-}}"
      DEV_REGISTRY_TLS_VERIFY="${ONLINE_REGISTRY_TLS_VERIFY:-${DEV_REGISTRY_TLS_VERIFY:-true}}"
    elif [[ "${DEV_REGISTRY}" != "${ONLINE_REGISTRY}" ]] \
      || [[ -n "${ONLINE_IMAGE_REPO:-}" && "${DEV_IMAGE_REPO}" != "${ONLINE_IMAGE_REPO}" ]]; then
      echo "build-full-bundle: online mode env clash: DEV_* is '${DEV_REGISTRY}/${DEV_IMAGE_REPO}' but ONLINE_* is '${ONLINE_REGISTRY}/${ONLINE_IMAGE_REPO:-}'" >&2
      echo "build-full-bundle: unify first (export DEV_*=ONLINE_* values), or use the release skill which maps online_image_pull → DEV_*." >&2
      exit 2
    fi
  fi
fi

if [[ -z "${DEV_REGISTRY}" ]]; then
  echo "build-full-bundle: DEV_REGISTRY is required (unified tooling registry after mode selection)" >&2
  exit 2
fi
if [[ -z "${DEV_IMAGE_REPO}" ]]; then
  echo "build-full-bundle: DEV_IMAGE_REPO is required (e.g. zoncaesaradmin/development-container or development-container)" >&2
  exit 2
fi
export PRODUCT_VERSION
export DEV_REGISTRY DEV_IMAGE_REPO DEV_IMAGE_NAME DEV_IMAGE_TAG
export DEV_REGISTRY_USER="${DEV_REGISTRY_USER:-}"
export DEV_REGISTRY_TOKEN="${DEV_REGISTRY_TOKEN:-}"
export DEV_REGISTRY_TLS_VERIFY="${DEV_REGISTRY_TLS_VERIFY:-true}"
BUILDER_LOCAL_REF="registry.local/dev-build"
# Tooling pull for build-host product image builds only (not packaged).
BUILDER_PULL_REF=""

if [[ -n "${K3S_VERSION_OVERRIDE}" ]]; then
  K3S_VERSION="${K3S_VERSION_OVERRIDE}"
fi

# Optional per-component cache for incremental rebuilds.
COMPONENT_CACHE_DIR="${COMPONENT_CACHE_DIR:-}"

component_fingerprint() {
  local component_id="$1"
  shift
  local parts=("${component_id}")
  local input digest
  for input in "$@"; do
    if [[ -f "${input}" ]]; then
      if command -v sha256sum >/dev/null 2>&1; then
        digest="$(sha256sum "${input}" | awk '{print $1}')"
      else
        digest="$(shasum -a 256 "${input}" | awk '{print $1}')"
      fi
      parts+=("file:${input}:${digest}")
    elif [[ -d "${input}" ]]; then
      if command -v sha256sum >/dev/null 2>&1; then
        digest="$(find "${input}" -type f -print0 | sort -z | xargs -0 sha256sum 2>/dev/null | sha256sum | awk '{print $1}')"
      else
        digest="$(find "${input}" -type f -print0 | sort -z | xargs -0 shasum -a 256 2>/dev/null | shasum -a 256 | awk '{print $1}')"
      fi
      parts+=("dir:${input}:${digest}")
    else
      parts+=("str:${input}")
    fi
  done
  local joined
  joined="$(printf '%s\n' "${parts[@]}")"
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "${joined}" | sha256sum | awk '{print $1}'
  else
    printf '%s' "${joined}" | shasum -a 256 | awk '{print $1}'
  fi
}

component_cache_try_restore() {
  local component_id="$1"
  local dest="$2"
  shift 2
  [[ -n "${COMPONENT_CACHE_DIR:-}" ]] || return 1
  local fp cache_root stamp payload
  fp="$(component_fingerprint "${component_id}" "$@")"
  cache_root="${COMPONENT_CACHE_DIR}/${component_id}/${fp}"
  stamp="${cache_root}/.fingerprint"
  payload="${cache_root}/payload"
  [[ -f "${stamp}" && -d "${payload}" ]] || return 1
  [[ "$(tr -d '[:space:]' <"${stamp}")" == "${fp}" ]] || return 1
  rm -rf "${dest}"
  mkdir -p "${dest}"
  cp -a "${payload}/." "${dest}/"
  echo "component-cache: hit ${component_id} (${fp:0:12}…)" >&2
  return 0
}

component_cache_store() {
  local component_id="$1"
  local source="$2"
  shift 2
  [[ -n "${COMPONENT_CACHE_DIR:-}" ]] || return 0
  if [[ ! -d "${source}" ]]; then
    echo "component-cache: store skipped (not a directory): ${source}" >&2
    return 0
  fi
  local fp cache_root
  fp="$(component_fingerprint "${component_id}" "$@")"
  cache_root="${COMPONENT_CACHE_DIR}/${component_id}/${fp}"
  rm -rf "${cache_root}"
  mkdir -p "${cache_root}/payload"
  cp -a "${source}/." "${cache_root}/payload/"
  printf '%s\n' "${fp}" >"${cache_root}/.fingerprint"
  echo "component-cache: stored ${component_id} (${fp:0:12}…)" >&2
}

REPOS_DIR="${RELEASE_WORK_ROOT}/repos"
ARTIFACTS_DIR="${RELEASE_WORK_ROOT}/artifacts"
WORKSPACE="${RELEASE_WORK_ROOT}/workspace"
INPUTS_DIR="${WORKSPACE}/inputs"
GENERATED_DIR="${WORKSPACE}/generated"
CONFIG_OUT="${GENERATED_DIR}/product-bundle.env"
BUNDLE_DIR="${WORKSPACE}/out/appliance-${PRODUCT_VERSION}-foundation"
APP_STACK_BUNDLE_DIR="${WORKSPACE}/out/appliance-${PRODUCT_VERSION}-app-stack"
PROVIDER_STACK_BUNDLE_DIR="${WORKSPACE}/out/appliance-${PRODUCT_VERSION}-provider-stack"
GEO_STACK_BUNDLE_DIR="${WORKSPACE}/out/appliance-${PRODUCT_VERSION}-geo-stack"
STORAGE_NETWORK_BUNDLE_DIR="${WORKSPACE}/out/appliance-${PRODUCT_VERSION}-storage-network"
DEVICEUSER_BUNDLE_DIR="${WORKSPACE}/out/appliance-${PRODUCT_VERSION}-deviceuser"
CPU_LLM_BUNDLE_DIR="${WORKSPACE}/out/appliance-${PRODUCT_VERSION}-std-llm"
ACC_LLM_BUNDLE_DIR="${WORKSPACE}/out/appliance-${PRODUCT_VERSION}-acc-llm"
OPEN_WEBUI_BUNDLE_DIR="${WORKSPACE}/out/appliance-${PRODUCT_VERSION}-open-webui"
BUNDLE_ARCHIVE="${EXPORT_DIR}/$(appliance_pack_archive_name "${PRODUCT_VERSION}" foundation)"
APP_STACK_ARCHIVE="${EXPORT_DIR}/$(appliance_pack_archive_name "${PRODUCT_VERSION}" app-stack)"
PROVIDER_STACK_ARCHIVE="${EXPORT_DIR}/$(appliance_pack_archive_name "${PRODUCT_VERSION}" provider-stack)"
GEO_STACK_ARCHIVE="${EXPORT_DIR}/$(appliance_pack_archive_name "${PRODUCT_VERSION}" geo-stack)"
STORAGE_NETWORK_ARCHIVE="${EXPORT_DIR}/$(appliance_pack_archive_name "${PRODUCT_VERSION}" storage-network)"
DEVICEUSER_ARCHIVE="${EXPORT_DIR}/$(appliance_pack_archive_name "${PRODUCT_VERSION}" deviceuser)"
CPU_LLM_ARCHIVE="${EXPORT_DIR}/$(appliance_pack_archive_name "${PRODUCT_VERSION}" std-llm)"
ACC_LLM_ARCHIVE="${EXPORT_DIR}/$(appliance_pack_archive_name "${PRODUCT_VERSION}" acc-llm)"
OPEN_WEBUI_ARCHIVE="${EXPORT_DIR}/$(appliance_pack_archive_name "${PRODUCT_VERSION}" open-webui)"
RELEASE_INDEX="${EXPORT_DIR}/release-index.yaml"
PUBLIC_KEY_EXPORT="${EXPORT_DIR}/release-signing.pub"

CODE_REPO_DIR="${REPOS_DIR}/appliance-code"
CTL_REPO_DIR="${REPOS_DIR}/appliance-ctl"
RELEASE_INPUT_TAR="${ARTIFACTS_DIR}/release-input-${PRODUCT_VERSION}.tar.gz"
CODE_RELEASE_INPUT_TAR="${CODE_REPO_DIR}/.run/release-input-${PRODUCT_VERSION}.tar.gz"
CODE_RELEASE_INPUT_DIR="${CODE_REPO_DIR}/.run/release-input-${PRODUCT_VERSION}"
CODE_DEV_SCRIPT_REL=".run/package-release-input-in-dev-container.sh"
CODE_DEV_SCRIPT_PATH="${CODE_REPO_DIR}/${CODE_DEV_SCRIPT_REL}"

bool_true() {
  local value="${1:-}"
  case "$(printf '%s' "${value}" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on) return 0 ;;
    *) return 1 ;;
  esac
}

# Always resolve the build-host tooling image from DEV_*. This image builds
# control-plane/UI/etc. on the packaging host and is never exported into the
# signed appliance bundle (operator-supplied builder images at runtime).
# Nested buildah/skopeo under qemu-foreign tooling fails (CLONE_NEWUSER). Use
# host-native tooling; product TARGET_ARCH still drives GOARCH / image --arch.
case "$(uname -m)" in
  x86_64|amd64) HOST_ARCH=amd64 ;;
  aarch64|arm64) HOST_ARCH=arm64 ;;
  *)
    echo "build-full-bundle: unsupported build-host machine $(uname -m) (want x86_64|aarch64)" >&2
    exit 2
    ;;
esac
TOOLING_ARCH="${HOST_ARCH}"
if [[ "${TARGET_ARCH}" != "${HOST_ARCH}" ]]; then
  echo "build-full-bundle: cross-arch packaging host=${HOST_ARCH} TARGET_ARCH=${TARGET_ARCH}; using host-native tooling (nested buildah under qemu unsupported)" >&2
fi
# Fail-closed: tooling tags are arch-suffixed (latest-amd64 / latest-arm64).
# Force the host tooling suffix even if a foreign-arch tag was supplied.
case "${DEV_IMAGE_TAG}" in
  *-amd64|*-arm64)
    DEV_IMAGE_TAG="${DEV_IMAGE_TAG%-amd64}"
    DEV_IMAGE_TAG="${DEV_IMAGE_TAG%-arm64}-${TOOLING_ARCH}"
    ;;
  *)
    DEV_IMAGE_TAG="${DEV_IMAGE_TAG}-${TOOLING_ARCH}"
    ;;
esac
BUILDER_PULL_REF="${DEV_REGISTRY}/${DEV_IMAGE_REPO}/${DEV_IMAGE_NAME}:${DEV_IMAGE_TAG}"
echo "build-full-bundle: tooling image ${BUILDER_PULL_REF} (tooling=${TOOLING_ARCH} TARGET_ARCH=${TARGET_ARCH})"

shell_quote() {
  printf '%q' "${1:-}"
}

require_var() {
  local name="$1"
  if [[ -z "${!name:-}" ]]; then
    echo "build-full-bundle: ${name} is required" >&2
    usage >&2
    exit 2
  fi
}

require_file() {
  local path="$1"
  local label="$2"
  if [[ ! -f "${path}" ]]; then
    echo "build-full-bundle: missing ${label}: ${path}" >&2
    exit 1
  fi
}

require_dir() {
  local path="$1"
  local label="$2"
  if [[ ! -d "${path}" ]]; then
    echo "build-full-bundle: missing ${label}: ${path}" >&2
    exit 1
  fi
}

split_csv() {
  local input="$1"
  local -n out_ref="$2"
  local item

  out_ref=()
  if [[ -z "${input}" ]]; then
    return 0
  fi

  IFS=',' read -r -a out_ref <<<"${input}"
  for idx in "${!out_ref[@]}"; do
    item="${out_ref[idx]}"
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    out_ref[idx]="${item}"
  done
}

stage_file() {
  local source="$1"
  local dest="$2"
  local label="$3"

  mkdir -p "$(dirname "${dest}")"

  if [[ -f "${source}" ]]; then
    cp "${source}" "${dest}"
    return 0
  fi

  case "${source}" in
    http://*|https://*)
      curl -fsSL "${source}" -o "${dest}"
      return 0
      ;;
    file://*)
      cp "${source#file://}" "${dest}"
      return 0
      ;;
  esac

  echo "build-full-bundle: unsupported ${label} source: ${source}" >&2
  exit 1
}

# Offline only: read K3s inputs seeded to the LAN files API by deps/platform-inputs.
fetch_k3s_inputs_from_files_api() {
  local dest_dir="$1"
  local registry=""
  local token=""
  local files_base=""
  local remote_prefix=""
  local -a curl_tls=()
  local bin_dest=""
  local airgap_dest=""

  registry="$(printf '%s' "${DEV_REGISTRY:-}" | tr -d '[:space:]')"
  token="$(printf '%s' "${DEV_REGISTRY_TOKEN:-}" | tr -d '[:space:]')"
  registry="${registry#https://}"
  registry="${registry#http://}"
  registry="${registry%/}"
  if [[ -z "${registry}" ]]; then
    echo "build-full-bundle: DEV_REGISTRY is required to download K3s inputs from the appliance files API" >&2
    exit 2
  fi
  if [[ -z "${token}" ]]; then
    echo "build-full-bundle: DEV_REGISTRY_TOKEN is required to download K3s inputs from the appliance files API" >&2
    exit 2
  fi
  case "$(printf '%s' "${DEV_REGISTRY_TLS_VERIFY:-true}" | tr '[:upper:]' '[:lower:]')" in
    0|false|no|off) curl_tls=(-k) ;;
  esac

  require_var K3S_VERSION
  files_base="https://${registry}/api/v1/files"
  remote_bin="${files_base}/k3s/${K3S_VERSION}/${TARGET_ARCH}/k3s"
  remote_bin_legacy="${files_base}/k3s/${K3S_VERSION}/k3s"
  remote_airgap="${files_base}/k3s/${K3S_VERSION}/k3s-airgap-images-${TARGET_ARCH}.tar.zst"
  bin_dest="${dest_dir}/k3s"
  airgap_dest="${dest_dir}/k3s-airgap-images-${TARGET_ARCH}.tar.zst"
  mkdir -p "${dest_dir}"
  rm -f "${bin_dest}" "${airgap_dest}"

  echo "build-full-bundle: downloading K3s ${K3S_VERSION} (${TARGET_ARCH}) from files API" >&2
  if curl -fsSL "${curl_tls[@]}" \
    -H "Authorization: Bearer ${token}" \
    -o "${bin_dest}" \
    "${remote_bin}"; then
    :
  elif [[ "${TARGET_ARCH}" == "amd64" ]] && curl -fsSL "${curl_tls[@]}" \
    -H "Authorization: Bearer ${token}" \
    -o "${bin_dest}" \
    "${remote_bin_legacy}"; then
    echo "build-full-bundle: used legacy k3s files path ${remote_bin_legacy} (re-seed with TARGET_ARCH=${TARGET_ARCH} to publish the arch-scoped path)" >&2
  else
    echo "build-full-bundle: failed to download k3s binary from ${remote_bin} (seed with make -C deps/platform-inputs release TARGET_ARCH=${TARGET_ARCH})" >&2
    exit 1
  fi
  chmod +x "${bin_dest}"
  if ! curl -fsSL "${curl_tls[@]}" \
    -H "Authorization: Bearer ${token}" \
    -o "${airgap_dest}" \
    "${remote_airgap}"; then
    echo "build-full-bundle: failed to download airgap images from ${remote_airgap} (seed with make -C deps/platform-inputs release TARGET_ARCH=${TARGET_ARCH})" >&2
    exit 1
  fi
  require_file "${bin_dest}" "k3s binary"
  require_file "${airgap_dest}" "k3s airgap images"
}

# Online mode: public GitHub releases (same URLs as deps/platform-inputs).
fetch_k3s_inputs_from_github() {
  local dest_dir="$1"
  local ver_enc=""
  local k3s_base=""
  local bin_dest=""
  local airgap_dest=""
  local k3s_asset=""

  require_var K3S_VERSION
  ver_enc="${K3S_VERSION//+/%2B}"
  k3s_base="https://github.com/k3s-io/k3s/releases/download/${ver_enc}"
  k3s_asset="$(k3s_binary_asset_name)"
  bin_dest="${dest_dir}/k3s"
  airgap_dest="${dest_dir}/k3s-airgap-images-${TARGET_ARCH}.tar.zst"
  mkdir -p "${dest_dir}"
  rm -f "${bin_dest}" "${airgap_dest}"

  echo "build-full-bundle: downloading K3s ${K3S_VERSION} (${TARGET_ARCH}) from ${k3s_base}/" >&2
  if ! curl -fsSL -o "${bin_dest}" "${k3s_base}/${k3s_asset}"; then
    echo "build-full-bundle: failed to download k3s binary from ${k3s_base}/${k3s_asset}" >&2
    exit 1
  fi
  chmod +x "${bin_dest}"
  if ! curl -fsSL -o "${airgap_dest}" "${k3s_base}/k3s-airgap-images-${TARGET_ARCH}.tar.zst"; then
    echo "build-full-bundle: failed to download airgap images from ${k3s_base}/k3s-airgap-images-${TARGET_ARCH}.tar.zst" >&2
    exit 1
  fi
  require_file "${bin_dest}" "k3s binary"
  require_file "${airgap_dest}" "k3s airgap images"
}

fetch_k3s_inputs() {
  local dest_dir="$1"
  if offline_build_enabled; then
    fetch_k3s_inputs_from_files_api "${dest_dir}"
  else
    fetch_k3s_inputs_from_github "${dest_dir}"
  fi
}

require_appliance_code_bootstrap() {
  local podman_path
  local probe_user="build-full-bundle-user-probe-$$"
  local probe_tag="build-full-bundle-tag-probe-$$"

  if ! command -v podman >/dev/null 2>&1; then
    echo "build-full-bundle: podman is required on PATH for appliance-code dev-run" >&2
    exit 1
  fi
  podman_path="$(command -v podman)"

  if sudo -n "${podman_path}" --version >/dev/null 2>&1 \
    && [[ "$(DEV_REGISTRY_USER="${probe_user}" sudo -n env 2>/dev/null | sed -n 's/^DEV_REGISTRY_USER=//p')" == "${probe_user}" ]] \
    && [[ "$(DEV_IMAGE_TAG="${probe_tag}" sudo -n env 2>/dev/null | sed -n 's/^DEV_IMAGE_TAG=//p')" == "${probe_tag}" ]]; then
    return 0
  fi

  cat >&2 <<EOF
build-full-bundle: appliance-code host bootstrap is missing for non-interactive CI
build-full-bundle: this script will not prompt for sudo in CI
build-full-bundle:
build-full-bundle: run this once on the build host (DEV_* already unified for the mode):
build-full-bundle:   export DEV_REGISTRY=<tooling-registry-host>
build-full-bundle:   export DEV_IMAGE_REPO=<tooling-image-repo>
build-full-bundle:   export DEV_IMAGE_NAME=dev-build
build-full-bundle:   export DEV_IMAGE_TAG=latest
build-full-bundle:   export DEV_REGISTRY_USER=<username>
build-full-bundle:   export DEV_REGISTRY_TOKEN=<token>
build-full-bundle:   export DEV_REGISTRY_TLS_VERIFY=true   # false for typical LAN
build-full-bundle:   # offline packaging also needs: export OFFLINE_BUILD=1
build-full-bundle:   bash ${RELEASE_REPO_DIR}/scripts/bootstrap-build-host.sh
build-full-bundle:
build-full-bundle: then rerun:
build-full-bundle:   bash ${RELEASE_REPO_DIR}/scripts/build-full-bundle.sh
EOF
  exit 1
}

export_container_image_archive() {
  local image_ref="$1"
  local output_path="$2"
  local dest_name="${3:-$(basename "${image_ref%%:*}")}"
  local artifact_id rc

  artifact_id="oci-${dest_name//\//-}"
  TPF_FP_INPUTS=("${image_ref}" "${dest_name}" "${TARGET_ARCH}" "${BUNDLE_IMAGE_OS:-linux}")
  set +e
  tpf_try_restore_oci "${artifact_id}" "${output_path}"
  rc=$?
  set -e
  if [[ "${rc}" -eq 0 ]]; then
    return 0
  fi
  if [[ "${rc}" -eq 2 ]]; then
    exit 2
  fi

  # Prefer the same LAN build-cache path as other OCI exports.
  skopeo_copy_oci_archive "docker://${image_ref#docker://}" "${output_path}" "${dest_name}"
  TPF_FP_INPUTS=("${image_ref}" "${dest_name}" "${TARGET_ARCH}" "${BUNDLE_IMAGE_OS:-linux}")
  tpf_store_oci "${artifact_id}" "${output_path}" || true
}

# Target platform for bundled OCI images. One build = one TARGET_ARCH
# (target_arch_resolve sets BUNDLE_IMAGE_OS / BUNDLE_IMAGE_ARCH).
# skopeo inspect of a multi-arch tag often returns the *index* digest even with
# overrides; skopeo copy materializes a *platform* manifest. Never trust inspect
# Digests as bundle pins. Always copy for the target platform, then derive
# registry.local/<name>@sha256:<archived-manifest-digest> from index.json.
: "${BUNDLE_IMAGE_OS:?BUNDLE_IMAGE_OS unset; call target_arch_resolve first}"
: "${BUNDLE_IMAGE_ARCH:?BUNDLE_IMAGE_ARCH unset; call target_arch_resolve first}"

# Strip optional @sha256:... from a bundle imageReference, leaving the local name
# (e.g. registry.local/dev-build).
oci_bundle_local_name() {
  local ref="${1#docker://}"
  if [[ "${ref}" == *@sha256:* ]]; then
    printf '%s' "${ref%@sha256:*}"
    return
  fi
  printf '%s' "${ref}"
}

oci_archive_manifest_digest() {
  local archive_path="$1"

  python3 - "${archive_path}" <<'PY'
import json
import sys
import tarfile

archive = sys.argv[1]
with tarfile.open(archive) as tar:
    member = next(
        (entry for entry in tar.getmembers() if entry.isfile() and entry.name.lstrip("./") == "index.json"),
        None,
    )
    if member is None:
        raise SystemExit(f"oci archive {archive} is missing index.json")
    idx = json.load(tar.extractfile(member))
manifests = idx.get("manifests") or []
if not manifests:
    raise SystemExit(f"oci archive {archive} has no manifests in index.json")
digest = str(manifests[0].get("digest") or "").strip()
if not digest.startswith("sha256:") or len(digest) != len("sha256:") + 64:
    raise SystemExit(f"oci archive {archive} has invalid manifest digest {digest!r}")
print(digest)
PY
}

# Rewrite <archive>.reference from the archive index.json digest. Freeze restore
# can leave a stale sidecar next to a newly restored tar; archive-release-input
# fail-closes when they disagree.
sync_bundled_oci_reference_sidecar() {
  local archive_path="$1"
  local local_name="$2"
  local digest ref stem

  if [[ ! -f "${archive_path}" ]]; then
    echo "build-full-bundle: sync reference: missing archive ${archive_path}" >&2
    return 1
  fi
  local_name="$(oci_bundle_local_name "${local_name}")"
  digest="$(oci_archive_manifest_digest "${archive_path}")"
  ref="${local_name}@${digest}"
  stem="${archive_path%.tar}"
  printf '%s\n' "${ref}" >"${stem}.reference"
  echo "build-full-bundle: synced $(basename "${stem}.reference") -> ${ref}" >&2
  printf '%s' "${ref}"
}

# Rewrite org.opencontainers.image.ref.name to a tag-form local name. Digest-
# pinned names (name@sha256:...) are applied at install with `ctr image tag`
# because ctr import often ignores digest-form annotations and creates
# import-DATE@sha256:... names that kubelet/CRI cannot resolve.
relabel_oci_archive_reference() {
  local archive_path="$1"
  local annotation_ref="$2"

  python3 - "${archive_path}" "${annotation_ref}" <<'PY'
import io
import json
import os
import sys
import tarfile

archive, annotation_ref = sys.argv[1], sys.argv[2]

with tarfile.open(archive) as tar:
    members = tar.getmembers()
    index_member_name = None
    index_bytes = None
    for member in members:
        if member.isfile() and member.name.lstrip("./") == "index.json":
            extracted = tar.extractfile(member)
            if extracted is None:
                raise SystemExit(f"failed to read {member.name} from {archive}")
            index_member_name = member.name
            index_bytes = extracted.read()
            break
    if index_member_name is None or index_bytes is None:
        raise SystemExit(f"oci archive {archive} is missing index.json")

    index = json.loads(index_bytes)
    manifests = index.get("manifests") or []
    if not manifests:
        raise SystemExit(f"oci archive {archive} has no manifests in index.json")
    annotations = dict(manifests[0].get("annotations") or {})
    if annotations.get("org.opencontainers.image.ref.name") == annotation_ref:
        # Already labeled; skip the multi-gigabyte rewrite.
        sys.exit(0)

    files = {index_member_name: index_bytes}
    for member in members:
        if member.isfile() and member.name != index_member_name:
            extracted = tar.extractfile(member)
            if extracted is None:
                raise SystemExit(f"failed to read {member.name} from {archive}")
            files[member.name] = extracted.read()

annotations["org.opencontainers.image.ref.name"] = annotation_ref
manifests[0]["annotations"] = annotations
index["manifests"] = manifests
files[index_member_name] = json.dumps(index, separators=(",", ":"), sort_keys=False).encode("utf-8")

tmp_path = archive + ".relabel.tmp"
with tarfile.open(tmp_path, "w") as out:
    for member in members:
        name = member.name
        if name in files and member.isfile():
            data = files[name]
            info = tarfile.TarInfo(name=name)
            info.size = len(data)
            info.mode = member.mode
            info.mtime = member.mtime
            info.uid = member.uid
            info.gid = member.gid
            out.addfile(info, io.BytesIO(data))
        else:
            out.addfile(member)

os.replace(tmp_path, archive)
PY
}

validate_bundled_oci_archive_reference() {
  local archive_path="$1"
  local bundle_ref="$2"

  python3 - "${archive_path}" "${bundle_ref}" <<'PY'
import json
import sys
import tarfile

archive, expected_ref = sys.argv[1], sys.argv[2]
if "@" not in expected_ref:
    raise SystemExit(f"bundle reference {expected_ref!r} is not digest-pinned")
expected_digest = expected_ref.split("@", 1)[1]
with tarfile.open(archive) as tar:
    member = next(
        (entry for entry in tar.getmembers() if entry.isfile() and entry.name.lstrip("./") == "index.json"),
        None,
    )
    if member is None:
        raise SystemExit(f"oci archive {archive} is missing index.json")
    idx = json.load(tar.extractfile(member))
manifests = idx.get("manifests") or []
if not manifests:
    raise SystemExit(f"oci archive {archive} has no manifests in index.json")
chosen = None
for manifest in manifests:
    ann = (manifest.get("annotations") or {}).get("org.opencontainers.image.ref.name")
    if ann == expected_ref:
        chosen = manifest
        break
if chosen is None:
    chosen = manifests[0]
content_digest = str(chosen.get("digest") or "").strip()
if content_digest != expected_digest:
    raise SystemExit(
        f"oci archive {archive} manifest digest {content_digest} does not match "
        f"bundle reference digest {expected_digest} (ref {expected_ref}). "
        "Export must archive the platform manifest whose digest is embedded in the bundle ref."
    )
ann = (chosen.get("annotations") or {}).get("org.opencontainers.image.ref.name") or ""
local_name = expected_ref.split("@", 1)[0]
allowed = {expected_ref, local_name, f"{local_name}:bundled"}
if ann and ann not in allowed and not (
    ann.startswith(local_name + ":") and "@" not in ann
):
    raise SystemExit(
        f"oci archive {archive} annotation ref {ann!r} is incompatible with bundle reference {expected_ref!r} "
        f"(expected one of {sorted(allowed)} or {local_name}:<tag>)"
    )
PY
}

skopeo_tls_args_for() {
  # prints space-separated skopeo flags for a side (src|dest); default verify on
  local side="$1"
  local verify_flag="$2"
  case "$(printf '%s' "${verify_flag}" | tr '[:upper:]' '[:lower:]')" in
    0|false|no|off)
      if [[ "${side}" == "src" ]]; then
        printf '%s' "--src-tls-verify=false"
      else
        printf '%s' "--dest-tls-verify=false"
      fi
      ;;
  esac
}

# Map an upstream docker ref to the LAN build-cache repository on DEV_REGISTRY.
# Example: ghcr.io/project-zot/zot-linux-amd64:v2.1.8
#   →  ${DEV_REGISTRY}/build-cache/zot-linux-amd64:v2.1.8
# (arm64 uses zot-linux-arm64 likewise)
lan_build_cache_ref_for() {
  local source_ref="$1"
  local registry prefix bare name tag digest
  registry="$(printf '%s' "${DEV_REGISTRY:-}" | sed 's#/*$##')"
  prefix="$(printf '%s' "${LAN_BUILD_CACHE_PREFIX}" | sed 's#^/*##; s#/*$##')"
  if [[ -z "${registry}" || -z "${prefix}" ]]; then
    return 1
  fi
  bare="${source_ref#docker://}"
  if [[ "${bare}" == *@sha256:* ]]; then
    name="${bare%@sha256:*}"
    digest="${bare##*@}"
    name="${name##*/}"
    printf '%s/%s/%s@%s' "${registry}" "${prefix}" "${name}" "${digest}"
    return 0
  fi
  if [[ "${bare}" == *:* ]]; then
    name="${bare%:*}"
    tag="${bare##*:}"
    # ignore port ambiguity when tag has no / and host has :port
    if [[ "${tag}" == */* ]]; then
      name="${bare}"
      tag="latest"
    fi
  else
    name="${bare}"
    tag="latest"
  fi
  name="${name##*/}"
  printf '%s/%s/%s:%s' "${registry}" "${prefix}" "${name}" "${tag}"
}

# LAN build-cache is offline-only. Online mode never probes or seeds LAN
# even when DEV_REGISTRY is set for publish.
lan_build_cache_enabled() {
  offline_build_enabled
}

# Parse oci-archive:path[:reference] (first colon after transport separates
# path from optional reference). References often contain further colons
# (registry.local/artifact-server:bundled). Linux archive paths never contain ':'.
oci_archive_path_of() {
  local rest="${1#oci-archive:}"
  printf '%s' "${rest%%:*}"
}

oci_archive_ref_of() {
  local rest="${1#oci-archive:}"
  if [[ "${rest}" == *:* ]]; then
    printf '%s' "${rest#*:}"
  fi
}

# Low-level skopeo/podman-skopeo copy. Returns non-zero on failure (no exit).
# Args: source_ref dest_spec timeout_secs src_tls dest_tls quiet src_user src_token dest_user dest_token
# quiet=true → discard stdout/stderr (LAN probe); quiet=false → keep stderr visible.
skopeo_try_copy() {
  local source_ref="$1"
  local dest_spec="$2" # oci-archive:path:name or docker://...
  local timeout_secs="${3:-0}"
  local src_tls_verify="${4:-true}"
  local dest_tls_verify="${5:-true}"
  local quiet="${6:-true}"
  local src_user="${7:-}"
  local src_token="${8:-}"
  local dest_user="${9:-}"
  local dest_token="${10:-}"
  local skopeo_bin podman_bin auth_file skopeo_image
  local -a overrides=(--override-os "${BUNDLE_IMAGE_OS}" --override-arch "${BUNDLE_IMAGE_ARCH}")
  local -a tls_args=()
  local -a cred_args=()
  local -a copy_cmd=()
  local -a wrapped=()
  local src_flag dest_flag
  local out_path out_ref out_dir out_base src_spec container_dest

  src_flag="$(skopeo_tls_args_for src "${src_tls_verify}")"
  dest_flag="$(skopeo_tls_args_for dest "${dest_tls_verify}")"
  [[ -n "${src_flag}" ]] && tls_args+=("${src_flag}")
  [[ -n "${dest_flag}" ]] && tls_args+=("${dest_flag}")
  if [[ -n "${src_user}" && -n "${src_token}" ]]; then
    cred_args+=(--src-creds "${src_user}:${src_token}")
  fi
  if [[ -n "${dest_user}" && -n "${dest_token}" ]]; then
    cred_args+=(--dest-creds "${dest_user}:${dest_token}")
  fi

  skopeo_bin="$(command -v skopeo || true)"
  if [[ -n "${skopeo_bin}" ]]; then
    if [[ "${source_ref}" == oci-archive:* ]] || [[ "${source_ref}" == docker-archive:* ]]; then
      copy_cmd=(sudo -n "${skopeo_bin}" copy "${overrides[@]}" "${tls_args[@]}" "${cred_args[@]}" "${source_ref}" "${dest_spec}")
    else
      copy_cmd=(sudo -n "${skopeo_bin}" copy "${overrides[@]}" "${tls_args[@]}" "${cred_args[@]}" "docker://${source_ref#docker://}" "${dest_spec}")
    fi
  else
    podman_bin="$(command -v podman || true)"
    if [[ -z "${podman_bin}" ]]; then
      return 127
    fi
    skopeo_image="quay.io/skopeo/stable:latest"
    auth_file="${HOME}/.config/containers/auth.json"
    mkdir -p "$(dirname "${auth_file}")"
    # Dest oci-archive: must stay under mounted /out when using containerized skopeo.
    # --network host so GHCR/public pulls match bare-host skopeo/podman (lab default
    # bridge DNS sometimes cannot resolve ghcr.io).
    copy_cmd=(
      sudo -n "${podman_bin}" run --rm
      --network host
      -v "${auth_file}:/tmp/auth.json:ro,Z"
    )
    if [[ "${dest_spec}" == oci-archive:* ]]; then
      out_path="$(oci_archive_path_of "${dest_spec}")"
      out_ref="$(oci_archive_ref_of "${dest_spec}")"
      out_dir="$(dirname "${out_path}")"
      out_base="$(basename "${out_path}")"
      if [[ "${source_ref}" == oci-archive:* ]] || [[ "${source_ref}" == docker-archive:* ]]; then
        src_spec="${source_ref}"
      else
        src_spec="docker://${source_ref#docker://}"
      fi
      if [[ -n "${out_ref}" ]]; then
        container_dest="oci-archive:/out/${out_base}:${out_ref}"
      else
        container_dest="oci-archive:/out/${out_base}"
      fi
      copy_cmd+=(
        -v "${out_dir}:/out:Z"
        "${skopeo_image}"
        copy --authfile /tmp/auth.json
        "${overrides[@]}"
        "${tls_args[@]}"
        "${cred_args[@]}"
        "${src_spec}"
        "${container_dest}"
      )
    else
      if [[ "${source_ref}" == oci-archive:* ]] || [[ "${source_ref}" == docker-archive:* ]]; then
        src_spec="${source_ref}"
      else
        src_spec="docker://${source_ref#docker://}"
      fi
      copy_cmd+=(
        "${skopeo_image}"
        copy --authfile /tmp/auth.json
        "${overrides[@]}"
        "${tls_args[@]}"
        "${cred_args[@]}"
        "${src_spec}"
        "${dest_spec}"
      )
    fi
  fi

  if [[ "${timeout_secs}" =~ ^[1-9][0-9]*$ ]]; then
    if command -v timeout >/dev/null 2>&1; then
      wrapped=(timeout --signal=TERM "${timeout_secs}" "${copy_cmd[@]}")
    else
      wrapped=("${copy_cmd[@]}")
    fi
  else
    wrapped=("${copy_cmd[@]}")
  fi

  case "$(printf '%s' "${quiet}" | tr '[:upper:]' '[:lower:]')" in
    0|false|no|off)
      # Progress must go to stderr. call sites assign $(export_bundled...) and
      # stdout pollution corrupts registry.local/<name>@sha256:<digest> refs.
      if "${wrapped[@]}" 1>&2; then
        return 0
      fi
      return 1
      ;;
    *)
      if "${wrapped[@]}" >/dev/null 2>&1; then
        return 0
      fi
      return 1
      ;;
  esac
}

# Host-network podman pull/save for OCI exports.
# Used as upstream fallback when skopeo copy fails so LAN mirror work does not
# regress plain internet pulls.
podman_export_oci_archive() {
  local source_ref="$1"
  local output_path="$2"
  local podman_bin
  local bare="${source_ref#docker://}"

  podman_bin="$(command -v podman || true)"
  [[ -n "${podman_bin}" ]] || return 127
  mkdir -p "$(dirname "${output_path}")"
  rm -f "${output_path}"
  # stdout → stderr: same as skopeo_try_copy; outer $(...) must only see digest pins
  if ! sudo -n "${podman_bin}" pull "${bare}" 1>&2; then
    return 1
  fi
  if ! sudo -n "${podman_bin}" save --format oci-archive -o "${output_path}" "${bare}" 1>&2; then
    rm -f "${output_path}"
    return 1
  fi
  [[ -f "${output_path}" && -s "${output_path}" ]]
}

ensure_lan_build_cache_login() {
  local registry user token tls_verify podman_bin skopeo_bin
  local -a login_tls=()
  if ! lan_build_cache_enabled; then
    return 0
  fi
  registry="$(printf '%s' "${DEV_REGISTRY:-}" | sed 's#/*$##')"
  user="${DEV_REGISTRY_USER:-}"
  token="${DEV_REGISTRY_TOKEN:-}"
  tls_verify="${DEV_REGISTRY_TLS_VERIFY:-true}"
  echo "build-full-bundle: LAN build-cache enabled registry=${registry} prefix=${LAN_BUILD_CACHE_PREFIX} timeout=${LAN_BUILD_CACHE_TIMEOUT_SECONDS}s" >&2
  if [[ -z "${user}" || -z "${token}" ]]; then
    echo "build-full-bundle: warning: LAN build-cache has no DEV_REGISTRY_USER/TOKEN; relying on existing registry auth" >&2
    return 0
  fi
  case "$(printf '%s' "${tls_verify}" | tr '[:upper:]' '[:lower:]')" in
    0|false|no|off) login_tls=(--tls-verify=false) ;;
  esac
  podman_bin="$(command -v podman || true)"
  if [[ -n "${podman_bin}" ]]; then
    if printf '%s\n' "${token}" | "${podman_bin}" login "${login_tls[@]}" --username "${user}" --password-stdin "${registry}" >/dev/null 2>&1; then
      return 0
    fi
  fi
  skopeo_bin="$(command -v skopeo || true)"
  if [[ -n "${skopeo_bin}" ]]; then
    if printf '%s\n' "${token}" | "${skopeo_bin}" login "${login_tls[@]}" --username "${user}" --password-stdin "${registry}" >/dev/null 2>&1; then
      return 0
    fi
  fi
  echo "build-full-bundle: warning: could not login to LAN build-cache ${registry}; pulls may rely on --src-creds" >&2
}

skopeo_copy_oci_archive() {
  # Offline mode: try LAN build-cache on DEV_REGISTRY first; miss fails closed
  # (no public upstream). Online mode: pull source_ref from public upstream only
  # (never probes LAN even if DEV_REGISTRY is set for publish).
  local source_ref="$1"
  local output_path="$2"
  local dest_name="$3"
  local mirror_ref=""
  local mirror_timeout="${LAN_BUILD_CACHE_TIMEOUT_SECONDS}"
  # Public/upstream registries always verify TLS. LAN pulls use DEV_REGISTRY_TLS_VERIFY.
  local upstream_tls="true"
  local mirror_tls="${DEV_REGISTRY_TLS_VERIFY:-true}"
  local mirror_user="${DEV_REGISTRY_USER:-}"
  local mirror_token="${DEV_REGISTRY_TOKEN:-}"
  local dest_spec
  local fetched_from_upstream=0
  local bare_source mirror_host
  local tmp_labeled

  bare_source="${source_ref#docker://}"
  mirror_host="$(printf '%s' "${DEV_REGISTRY:-}" | sed 's#/*$##; s#^https\?://##')"
  if [[ -n "${mirror_host}" && ( "${bare_source}" == "${mirror_host}"/* || "${bare_source}" == "${mirror_host}:"* ) ]]; then
    upstream_tls="${DEV_REGISTRY_TLS_VERIFY:-true}"
  fi

  mkdir -p "$(dirname "${output_path}")"
  rm -f "${output_path}"
  dest_spec="oci-archive:${output_path}:${dest_name}"

  if lan_build_cache_enabled; then
    mirror_ref="$(lan_build_cache_ref_for "${source_ref}" || true)"
    if [[ -z "${mirror_ref}" ]]; then
      echo "build-full-bundle: LAN build-cache could not map ${source_ref}; fetching upstream" >&2
    else
      echo "build-full-bundle: LAN build-cache try ${mirror_ref} (timeout ${mirror_timeout}s) for ${dest_name}" >&2
      # quiet probe: miss/timeout is normal when the cache is cold
      if skopeo_try_copy "${mirror_ref}" "${dest_spec}" "${mirror_timeout}" "${mirror_tls}" "true" \
        "true" "${mirror_user}" "${mirror_token}" "" ""; then
        if [[ -f "${output_path}" && -s "${output_path}" ]]; then
          echo "build-full-bundle: LAN build-cache hit for ${dest_name} (${mirror_ref})" >&2
          return 0
        fi
        echo "build-full-bundle: LAN build-cache returned empty archive for ${mirror_ref}; treating as miss" >&2
        rm -f "${output_path}"
      else
        echo "build-full-bundle: LAN build-cache miss/timeout/unreachable for ${mirror_ref}" >&2
        rm -f "${output_path}"
      fi
      if offline_build_enabled; then
        cat >&2 <<EOF
build-full-bundle: OFFLINE_BUILD=1 and LAN build-cache miss for ${dest_name}
build-full-bundle: seed with make -C deps/<pkg> release then retry
build-full-bundle: expected mirror: ${mirror_ref}
EOF
        exit 1
      fi
      echo "build-full-bundle: falling back to upstream (internet/pull-ref) ${source_ref}" >&2
    fi
  fi

  if offline_build_enabled; then
    cat >&2 <<EOF
build-full-bundle: OFFLINE_BUILD=1 refuses upstream pull for ${dest_name}
build-full-bundle: source_ref=${source_ref}
build-full-bundle: seed LAN build-cache via make seed-build-deps and ensure DEV_REGISTRY is set
EOF
    exit 1
  fi

  # Upstream: show skopeo errors (do not swallow 2>&1). Optional podman
  # fallback matches export_container_image_archive — host network.
  if ! skopeo_try_copy "${source_ref}" "${dest_spec}" "0" "${upstream_tls}" "true" "false"; then
    echo "build-full-bundle: skopeo upstream copy failed for ${source_ref}; trying sudo podman pull/save fallback" >&2
    if ! podman_export_oci_archive "${source_ref}" "${output_path}"; then
      cat >&2 <<EOF
build-full-bundle: failed to export ${dest_name} from upstream ${source_ref}
build-full-bundle: skopeo and podman pull both failed (see logs above)
build-full-bundle: ensure the build host can reach the registry (LAN build-cache is automatic from DEV_REGISTRY)
EOF
      if ! command -v skopeo >/dev/null 2>&1 && ! command -v podman >/dev/null 2>&1; then
        echo "build-full-bundle: skopeo or podman is required to export ${dest_name}" >&2
      fi
      exit 1
    fi
    # Relabel platform archive for finalize (name annotation may be missing from podman save).
    if command -v skopeo >/dev/null 2>&1; then
      tmp_labeled="${output_path}.labeled"
      rm -f "${tmp_labeled}"
      if sudo -n "$(command -v skopeo)" copy \
        --override-os "${BUNDLE_IMAGE_OS}" --override-arch "${BUNDLE_IMAGE_ARCH}" \
        "oci-archive:${output_path}" "oci-archive:${tmp_labeled}:${dest_name}" >/dev/null 2>&1; then
        mv -f "${tmp_labeled}" "${output_path}"
      else
        rm -f "${tmp_labeled}"
      fi
    fi
  fi
  if [[ ! -f "${output_path}" || ! -s "${output_path}" ]]; then
    echo "build-full-bundle: upstream export for ${dest_name} produced empty archive at ${output_path}" >&2
    exit 1
  fi
  fetched_from_upstream=1
  echo "build-full-bundle: fetched ${dest_name} from upstream ${source_ref}" >&2

  # Seed LAN Artifact Server only after a successful upstream fetch (not on mirror hit).
  if [[ "${fetched_from_upstream}" -eq 1 ]] && lan_build_cache_enabled && [[ -n "${mirror_ref}" ]]; then
    echo "build-full-bundle: seeding LAN build-cache ${mirror_ref} with ${dest_name}" >&2
    if skopeo_push_oci_archive_to_lan_cache "${output_path}" "${dest_name}" "${mirror_ref}" "${mirror_tls}"; then
      echo "build-full-bundle: seeded LAN build-cache ${mirror_ref}" >&2
    else
      echo "build-full-bundle: warning: failed to seed LAN build-cache ${mirror_ref} (build continues; next build may re-fetch upstream)" >&2
    fi
  fi
}

skopeo_push_oci_archive_to_lan_cache() {
  local archive_path="$1"
  local dest_name="$2"
  local mirror_ref="$3"
  local mirror_tls="$4"
  local mirror_user="${DEV_REGISTRY_USER:-}"
  local mirror_token="${DEV_REGISTRY_TOKEN:-}"
  local skopeo_bin podman_bin auth_file skopeo_image
  local -a overrides=(--override-os "${BUNDLE_IMAGE_OS}" --override-arch "${BUNDLE_IMAGE_ARCH}")
  local -a dest_tls=()
  local -a cred_args=()
  local dest_flag

  dest_flag="$(skopeo_tls_args_for dest "${mirror_tls}")"
  [[ -n "${dest_flag}" ]] && dest_tls+=("${dest_flag}")
  if [[ -n "${mirror_user}" && -n "${mirror_token}" ]]; then
    cred_args+=(--dest-creds "${mirror_user}:${mirror_token}")
  fi

  skopeo_bin="$(command -v skopeo || true)"
  if [[ -n "${skopeo_bin}" ]]; then
    sudo -n "${skopeo_bin}" copy "${overrides[@]}" "${dest_tls[@]}" "${cred_args[@]}" \
      "oci-archive:${archive_path}:${dest_name}" "docker://${mirror_ref#docker://}" >/dev/null 2>&1
    return $?
  fi
  podman_bin="$(command -v podman || true)"
  [[ -n "${podman_bin}" ]] || return 1
  skopeo_image="quay.io/skopeo/stable:latest"
  auth_file="${HOME}/.config/containers/auth.json"
  mkdir -p "$(dirname "${auth_file}")"
  sudo -n "${podman_bin}" run --rm \
    -v "${auth_file}:/tmp/auth.json:ro,Z" \
    -v "$(dirname "${archive_path}"):/out:Z" \
    "${skopeo_image}" \
    copy --authfile /tmp/auth.json \
    "${overrides[@]}" \
    "${dest_tls[@]}" \
    "${cred_args[@]}" \
    "oci-archive:/out/$(basename "${archive_path}"):${dest_name}" \
    "docker://${mirror_ref#docker://}" >/dev/null 2>&1
}

# Finalize any OCI archive so imageReference equals the archived platform
# manifest digest and the annotation is the :bundled local name.
# Prints the canonical registry.local/<name>@sha256:… bundle ref.
finalize_bundled_oci_archive() {
  local archive_path="$1"
  local local_name="$2"
  local optional_expected_ref="${3:-}"
  local content_digest bundle_ref expected_digest

  local_name="$(oci_bundle_local_name "${local_name}")"
  if [[ -z "${local_name}" || "${local_name}" == *@* ]]; then
    echo "build-full-bundle: invalid local OCI name '${local_name}'" >&2
    exit 2
  fi
  if [[ ! -f "${archive_path}" ]]; then
    echo "build-full-bundle: missing OCI archive ${archive_path}" >&2
    exit 1
  fi

  content_digest="$(oci_archive_manifest_digest "${archive_path}")"
  bundle_ref="${local_name}@${content_digest}"
  annotation_ref="${local_name}:bundled"

  if [[ -n "${optional_expected_ref}" && "${optional_expected_ref}" == *@sha256:* ]]; then
    expected_digest="${optional_expected_ref##*@}"
    if [[ "${expected_digest}" != "${content_digest}" ]]; then
      cat >&2 <<EOF
build-full-bundle: configured pin ${optional_expected_ref} does not match archived platform manifest ${content_digest}
build-full-bundle: using content-derived reference ${bundle_ref} (update your config pin to this digest to silence this warning)
EOF
    fi
  fi

  # Annotate with a tag-form name for reliable ctr import. Install-time zonctl
  # then runs `ctr image tag` to create the digest-pinned bundle_ref workloads use.
  relabel_oci_archive_reference "${archive_path}" "${annotation_ref}"
  validate_bundled_oci_archive_reference "${archive_path}" "${bundle_ref}"
  printf '%s' "${bundle_ref}"
}

# Online export for a registry.local/* load name; returns digest-pinned ref.
export_bundled_oci_archive() {
  local pull_ref="$1"
  local local_or_expected_ref="$2"
  local output_path="$3"
  local local_name artifact_id rc bundle_ref

  local_name="$(oci_bundle_local_name "${local_or_expected_ref}")"
  if [[ "${local_name}" != registry.local/* ]]; then
    echo "build-full-bundle: bundle local name must be under registry.local/ (got ${local_name})" >&2
    exit 2
  fi

  artifact_id="bundled-${local_name#registry.local/}"
  artifact_id="${artifact_id//\//-}"
  # The expected runtime reference is part of the frozen artifact contract.
  # Without it, changing a catalog pin can restore an older archive whose
  # platform-manifest digest no longer matches the signed metadata bundle.
  TPF_FP_INPUTS=("${pull_ref}" "${local_name}" "${local_or_expected_ref}" "${TARGET_ARCH}" "${BUNDLE_IMAGE_OS:-linux}")
  set +e
  tpf_try_restore_oci "${artifact_id}" "${output_path}"
  rc=$?
  set -e
  if [[ "${rc}" -eq 0 ]]; then
    # A freeze entry may predate a corrected digest pin. Validate the restored
    # archive before treating it as a usable hit or writing it back.
    bundle_ref="$(finalize_bundled_oci_archive "${output_path}" "${local_name}" "${local_or_expected_ref}")"
    if [[ "${local_or_expected_ref}" == *@sha256:* && "${bundle_ref}" != "${local_or_expected_ref}" ]]; then
      echo "build-full-bundle: ignoring frozen ${artifact_id}: archived platform manifest ${bundle_ref##*@} does not match configured pin ${local_or_expected_ref##*@}" >&2
      rm -f "${output_path}" "${output_path%.tar}.reference" "${output_path%.tar}.source-id"
      if [[ "$(tpf_mode)" == "require" ]]; then
        echo "build-full-bundle: required third-party freeze contains no archive matching ${local_or_expected_ref}" >&2
        return 2
      fi
    else
      printf '%s' "${bundle_ref}"
      return 0
    fi
  fi
  if [[ "${rc}" -eq 2 ]]; then
    exit 2
  fi

  skopeo_copy_oci_archive "${pull_ref}" "${output_path}" "${local_name}:bundled"
  bundle_ref="$(finalize_bundled_oci_archive "${output_path}" "${local_name}" "${local_or_expected_ref}")"
  if [[ "${local_or_expected_ref}" == *@sha256:* && "${bundle_ref}" != "${local_or_expected_ref}" ]]; then
    echo "build-full-bundle: refusing to freeze ${artifact_id}: exported platform manifest ${bundle_ref##*@} does not match configured pin ${local_or_expected_ref##*@}" >&2
    rm -f "${output_path}" "${output_path%.tar}.reference" "${output_path%.tar}.source-id"
    return 1
  fi
  TPF_FP_INPUTS=("${pull_ref}" "${local_name}" "${local_or_expected_ref}" "${TARGET_ARCH}" "${BUNDLE_IMAGE_OS:-linux}")
  tpf_store_oci "${artifact_id}" "${output_path}" || true
  printf '%s' "${bundle_ref}"
}

set_env_var() {
  local file="$1"
  local name="$2"
  local value="$3"
  local escaped
  local tmp

  printf -v escaped '%q' "${value}"
  tmp="${file}.tmp"
  ZON_RELEASE_CONFIG_VALUE="${escaped}" awk -v key="${name}" '
    BEGIN { done = 0; val = ENVIRON["ZON_RELEASE_CONFIG_VALUE"] }
    $0 ~ ("^" key "=") { print key "=" val; done = 1; next }
    { print }
    END {
      if (!done) {
        print key "=" val
      }
    }
  ' "${file}" >"${tmp}"
  mv "${tmp}" "${file}"
}

normalize_clone_source() {
  local source="$1"
  if [[ -d "${source}" ]]; then
    if offline_build_enabled || [[ "${USE_LOCAL_CHECKOUTS:-0}" == "1" ]]; then
      # Offline / explicit: use the synced working tree as-is (no remote fetch).
      printf '%s\n' "${source}"
      return 0
    fi
    if [[ -d "${source}/.git" ]]; then
      if git -C "${source}" remote get-url origin >/dev/null 2>&1; then
        git -C "${source}" remote get-url origin
        return 0
      fi
      echo "build-full-bundle: local repo source ${source} has no origin remote configured" >&2
      exit 1
    fi
    echo "build-full-bundle: local source ${source} is not a git checkout with an origin remote" >&2
    exit 1
  else
    printf '%s\n' "${source}"
  fi
}

warn_if_local_repo_source() {
  local source="$1"
  local label="$2"

  if [[ -d "${source}" ]]; then
    if offline_build_enabled || [[ "${USE_LOCAL_CHECKOUTS:-0}" == "1" ]]; then
      cat >&2 <<EOF
build-full-bundle: ${label} source is a local directory (OFFLINE_BUILD/USE_LOCAL_CHECKOUTS):
build-full-bundle:   ${source}
build-full-bundle: using the local working tree contents as the bundle input source
EOF
      return 0
    fi
    cat >&2 <<EOF
build-full-bundle: ${label} source is a local directory:
build-full-bundle:   ${source}
build-full-bundle: this run will resolve that checkout's origin remote and clone/fetch from the remote URL
build-full-bundle: the local working tree contents themselves will not be used as the bundle input source
EOF
  fi
}

to_abs_lexical_path() {
  local path="$1"

  case "${path}" in
    /*) ;;
    *) path="${PWD}/${path}" ;;
  esac

  while [[ "${path}" != "/" && "${path}" == */ ]]; do
    path="${path%/}"
  done

  printf '%s\n' "${path}"
}

is_within_dir() {
  local path="$1"
  local root="$2"

  path="$(to_abs_lexical_path "${path}")"
  root="$(to_abs_lexical_path "${root}")"

  case "${path}" in
    "${root}"|"${root}"/*) return 0 ;;
    *) return 1 ;;
  esac
}

clone_repo() {
  local source="$1"
  local ref="$2"
  local dest="$3"
  local clone_source

  clone_source="$(normalize_clone_source "${source}")"
  mkdir -p "$(dirname "${dest}")"

  # Offline / local checkouts: copy or reuse the synced tree without fetching.
  if [[ -d "${clone_source}" ]] && { offline_build_enabled || [[ "${USE_LOCAL_CHECKOUTS:-0}" == "1" ]]; }; then
    if [[ "${clone_source}" == "${dest}" ]]; then
      echo "build-full-bundle: using local checkout in place at ${dest}" >&2
      return 0
    fi
    rm -rf "${dest}"
    if command -v rsync >/dev/null 2>&1; then
      mkdir -p "${dest}"
      rsync -a --delete "${clone_source}/" "${dest}/"
    else
      cp -a "${clone_source}" "${dest}"
    fi
    echo "build-full-bundle: copied local checkout ${clone_source} -> ${dest}" >&2
    return 0
  fi

  if [[ -d "${dest}/.git" ]]; then
    git -C "${dest}" remote set-url origin "${clone_source}"
    if [[ -n "${ref}" ]]; then
      git -C "${dest}" fetch --prune --depth 1 origin "${ref}"
      git -C "${dest}" checkout --detach FETCH_HEAD
    else
      git -C "${dest}" fetch --prune --depth 1 origin
      git -C "${dest}" checkout --detach origin/HEAD
    fi
    return 0
  fi

  rm -rf "${dest}"
  if [[ -n "${ref}" ]]; then
    git clone --depth 1 --branch "${ref}" "${clone_source}" "${dest}"
  else
    git clone --depth 1 "${clone_source}" "${dest}"
  fi
}

require_var CODE_REPO_SOURCE
require_var CTL_REPO_SOURCE
require_var K3S_VERSION

warn_if_local_repo_source "${CTL_REPO_SOURCE}" "CTL_REPO"
if { [[ "${CODE_REPO_SOURCE}" == /* ]] || offline_build_enabled; } && [[ ! -d "${CODE_REPO_SOURCE}" ]]; then
  echo "build-full-bundle: synchronize the pinned platform source to ${CODE_REPO_SOURCE} or set CODE_REPO_SOURCE" >&2
  exit 2
fi
if [[ -z "${ZON_UI_CANDIDATE_ARCHIVE:-}" ]] && ! bool_true "${FREEZE_THIRD_PARTY_ONLY}" &&
   { [[ "${UI_REPO_SOURCE}" == /* ]] || offline_build_enabled; } && [[ ! -d "${UI_REPO_SOURCE}" ]]; then
  echo "build-full-bundle: synchronize the pinned UI source to ${UI_REPO_SOURCE} or set UI_REPO_SOURCE" >&2
  exit 2
fi

# K3s inputs: downloaded into workspace after dirs exist (mkdir below).
if [[ -n "${VALUES_FILE_SOURCE}" ]]; then
  require_file "${VALUES_FILE_SOURCE}" "values file"
fi
if appliance_pack_wanted storage-network; then
  if [[ -z "${ARTIFACT_SERVER_VERSION}" || "${ARTIFACT_SERVER_VERSION}" == *latest* ]]; then
    echo "build-full-bundle: ARTIFACT_SERVER_VERSION must be an exact non-latest version" >&2
    exit 2
  fi
  if [[ "${ARTIFACT_SERVER_SOURCE_IMAGE}" == *:latest || "${ARTIFACT_SERVER_SOURCE_IMAGE}" == registry.local/* ]]; then
    echo "build-full-bundle: ARTIFACT_SERVER_SOURCE_IMAGE must be a version-pinned upstream image ref" >&2
    exit 2
  fi
fi
if appliance_pack_wanted deviceuser; then
  if [[ -z "${DNS_VERSION}" || "${DNS_VERSION}" == *latest* ]]; then
    echo "build-full-bundle: DNS_VERSION must be an exact non-latest version" >&2
    exit 2
  fi
  if [[ "${DNS_IMAGE_PULL_REF}" == *:latest || "${DNS_IMAGE_PULL_REF}" == registry.local/* ]]; then
    echo "build-full-bundle: DNS_IMAGE_PULL_REF must be a version-pinned upstream image ref" >&2
    exit 2
  fi
fi
if appliance_pack_wanted std-llm; then
  if [[ -z "${INFERENCE_VERSION}" || "${INFERENCE_VERSION}" == *latest* ]]; then
    echo "build-full-bundle: INFERENCE_VERSION must be an exact non-latest version" >&2
    exit 2
  fi
  if [[ "${INFERENCE_IMAGE_PULL_REF}" == *:latest || "${INFERENCE_IMAGE_PULL_REF}" == registry.local/* ]]; then
    echo "build-full-bundle: INFERENCE_IMAGE_PULL_REF must be a version-pinned upstream image ref" >&2
    exit 2
  fi
fi
if appliance_pack_wanted acc-llm; then
  if [[ "${TARGET_ARCH}" == "arm64" ]]; then
    if [[ -z "${VLLM_ARM64_VERSION}" || "${VLLM_ARM64_VERSION}" == *latest* ]] || [[ "${VLLM_ARM64_IMAGE_PULL_REF}" == *:latest* || "${VLLM_ARM64_IMAGE_PULL_REF}" == registry.local/* ]]; then
      echo "build-full-bundle: VLLM_ARM64 image must be an exact pinned upstream ref for TARGET_ARCH=arm64" >&2
      exit 2
    fi
  else
    if [[ -z "${VLLM_VERSION}" || "${VLLM_VERSION}" == *latest* ]]; then
      echo "build-full-bundle: VLLM_VERSION must be an exact non-latest version" >&2
      exit 2
    fi
    if [[ "${VLLM_IMAGE_PULL_REF}" == *:latest* || "${VLLM_IMAGE_PULL_REF}" == registry.local/* ]]; then
      echo "build-full-bundle: VLLM_IMAGE_PULL_REF must be a version-pinned upstream image ref" >&2
      exit 2
    fi
  fi
fi
if [[ -n "${ZON_UI_CANDIDATE_ARCHIVE:-}${ZON_UI_CANDIDATE_SHA256:-}" ]]; then
  if [[ "${ZON_UI_CANDIDATE_ARCHIVE:-}" != /* || ! -f "${ZON_UI_CANDIDATE_ARCHIVE}" ||
        ! "${ZON_UI_CANDIDATE_SHA256:-}" =~ ^[0-9a-f]{64}$ ]] || bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
    echo 'build-full-bundle: UI candidate requires an absolute OCI archive path and SHA-256 in a product build' >&2
    exit 2
  fi
  ZON_UI_CANDIDATE_ARCHIVE="$(realpath -- "${ZON_UI_CANDIDATE_ARCHIVE}")"
  if is_within_dir "${ZON_UI_CANDIDATE_ARCHIVE}" "$(realpath -m -- "${RELEASE_WORK_ROOT}")" ||
     is_within_dir "${ZON_UI_CANDIDATE_ARCHIVE}" "$(realpath -m -- "${EXPORT_DIR}")"; then
    echo 'build-full-bundle: store the UI candidate outside the release work and export directories' >&2
    exit 2
  fi
fi

rm -rf "${ARTIFACTS_DIR}" "${WORKSPACE}"
if is_within_dir "${EXPORT_DIR}" "${RELEASE_WORK_ROOT}"; then
  rm -rf "${EXPORT_DIR}"
else
  mkdir -p "${EXPORT_DIR}"
  find "${EXPORT_DIR}" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
fi
mkdir -p "${REPOS_DIR}" "${ARTIFACTS_DIR}" "${INPUTS_DIR}" "${GENERATED_DIR}" "${EXPORT_DIR}"

# The locked selection is the default input for a normal application bundle.
# An explicit review directory still selects the inputs for a lab candidate.
if [[ -z "${ZON_MINI_APP_INPUT_DIR:-}" ]] && ! bool_true "${FREEZE_THIRD_PARTY_ONLY}" && appliance_pack_wanted app-stack; then
  mini_app_source=github
  if offline_build_enabled; then
    mini_app_source=lan
  fi
  locked_mini_apps="${WORKSPACE}/reviewed-mini-apps"
  python3 "${SCRIPT_DIR}/stage-zonapps.py" --arch "${TARGET_ARCH}" stage \
    --source "${mini_app_source}" --destination "${locked_mini_apps}"
  if [[ -d "${locked_mini_apps}" ]]; then
    ZON_MINI_APP_INPUT_DIR="${locked_mini_apps}"
  fi
fi

stage_pinned_source "${CODE_REPO_SOURCE}" "${PLATFORM_GIT_REVISION}" "${CODE_REPO_DIR}"
python3 "${CODE_REPO_DIR}/scripts/developer-sources.py" verify
clone_repo "${CTL_REPO_SOURCE}" "${ctl_git_ref}" "${CTL_REPO_DIR}"

UI_NPM_SOURCE_DIR=""
UI_WEB_DEPS_CACHE_TAG=""
platform_public_contract="${CODE_REPO_DIR}/docs/openapi/public/api-contract-v1.json"
if [[ -n "${ZON_UI_CANDIDATE_ARCHIVE:-}" ]]; then
  mkdir -p "${CODE_REPO_DIR}/.run"
  ui_candidate_stage="$(mktemp "${CODE_REPO_DIR}/.run/ui-candidate.XXXXXX")"
  if ! cp -- "${ZON_UI_CANDIDATE_ARCHIVE}" "${ui_candidate_stage}" ||
    ! python3 "${SCRIPT_DIR}/lib/validate-ui-candidate.py" "${ui_candidate_stage}" "${ZON_UI_CANDIDATE_SHA256}" \
      "${TARGET_ARCH}" "localhost/appliance-ui:${PRODUCT_VERSION}" \
      "$(git -C "${CODE_REPO_DIR}" rev-parse HEAD)" \
      "${platform_public_contract}"; then
    rm -f -- "${ui_candidate_stage}"
    exit 2
  fi
  mv -f -- "${ui_candidate_stage}" "${CODE_REPO_DIR}/.run/appliance-ui-candidate.tar"
elif ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
  UI_NPM_SOURCE_DIR="${CODE_REPO_DIR}/.run/standalone-ui"
  stage_pinned_source "${UI_REPO_SOURCE}" "${UI_GIT_REVISION}" "${UI_NPM_SOURCE_DIR}"
  if [[ "$(cat "${UI_NPM_SOURCE_DIR}/openapi/PLATFORM_REVISION")" != "${PLATFORM_GIT_REVISION}" ]] ||
    ! cmp -s "${UI_NPM_SOURCE_DIR}/public/api-contract-v1.json" "${platform_public_contract}"; then
    echo 'build-full-bundle: pinned appliance-ui does not match the platform revision and API contract' >&2
    exit 2
  fi
  UI_WEB_DEPS_CACHE_TAG="$(ui_npm_deps_cache_tag "${UI_NPM_SOURCE_DIR}" "${HOST_ARCH}")"
fi

# Catalog SSOT: selected packs → capabilities → artifacts.required.
eval "$(python3 "${SCRIPT_DIR}/lib/resolve-pack-artifacts.py" \
  --packages "${CODE_REPO_DIR}/metadata-bundle/base/packages/catalog.yaml" \
  --capabilities "${CODE_REPO_DIR}/metadata-bundle/base/capabilities/catalog.yaml" \
  --packs "${APPLIANCE_PACKS_RESOLVED}" \
  --format shell)"
echo "build-full-bundle: catalog-required artifacts: ${PACK_REQUIRED_ARTIFACTS}" >&2

# Open WebUI is source-built with appliance patches. Its source identity lives
# with appliance-code, while deps/open-webui seeds that exact checkout through
# the LAN files API for OFFLINE_BUILD. Do this before generating the dev-run
# script so only the verified checkout is mounted into the product builder.
OPEN_WEBUI_SOURCE_DIR="${CODE_REPO_DIR}/.run/open-webui-source"
if [[ "${NEED_OPEN_WEBUI_IMAGE:-0}" == "1" || "${NEED_OPEN_WEBUI_GATEWAY_IMAGE:-0}" == "1" ]]; then
  if [[ "${NEED_OPEN_WEBUI_IMAGE:-0}" != "${NEED_OPEN_WEBUI_GATEWAY_IMAGE:-0}" ]]; then
    echo "build-full-bundle: Open WebUI and gateway artifacts must be selected together" >&2
    exit 2
  fi
  # shellcheck disable=SC1090
  source "${CODE_REPO_DIR}/services/open-webui/source.lock"
  [[ -n "${UPSTREAM_URL:-}" && -n "${UPSTREAM_REF:-}" && -n "${UPSTREAM_COMMIT:-}" ]] || {
    echo "build-full-bundle: invalid Open WebUI source.lock" >&2; exit 2;
  }
  rm -rf "${OPEN_WEBUI_SOURCE_DIR}"
  if offline_build_enabled; then
    require_seed_package open-webui
    _owui_archive="${CODE_REPO_DIR}/.run/open-webui-source.tar.gz"
    _owui_sum="${_owui_archive}.sha256"
    _owui_remote="build-deps/open-webui/${UPSTREAM_COMMIT}/open-webui-source.tar.gz"
    files_api_download "${_owui_remote}" "${_owui_archive}" || {
      echo "build-full-bundle: missing offline Open WebUI source seed ${_owui_remote}" >&2; exit 1;
    }
    files_api_download "${_owui_remote}.sha256" "${_owui_sum}" || {
      echo "build-full-bundle: missing offline Open WebUI source checksum" >&2; exit 1;
    }
    (cd "${CODE_REPO_DIR}/.run" && sha256sum -c "$(basename "${_owui_sum}")")
    tar -xzf "${_owui_archive}" -C "${CODE_REPO_DIR}/.run"
    mv "${CODE_REPO_DIR}/.run/source" "${OPEN_WEBUI_SOURCE_DIR}"
  else
    git clone --no-checkout --depth 1 --branch "${UPSTREAM_REF}" "${UPSTREAM_URL}" "${OPEN_WEBUI_SOURCE_DIR}"
    git -C "${OPEN_WEBUI_SOURCE_DIR}" checkout --detach "${UPSTREAM_COMMIT}"
  fi
  _owui_actual="$(git -C "${OPEN_WEBUI_SOURCE_DIR}" rev-parse HEAD)"
  [[ "${_owui_actual}" == "${UPSTREAM_COMMIT}" ]] || {
    echo "build-full-bundle: Open WebUI source commit ${_owui_actual} does not match lock ${UPSTREAM_COMMIT}" >&2; exit 1;
  }
  git -C "${OPEN_WEBUI_SOURCE_DIR}" diff --quiet || {
    echo "build-full-bundle: Open WebUI source checkout is not clean" >&2; exit 1;
  }
fi

if [[ "${NEED_ARTIFACT_SERVER_IMAGE:-0}" == "1" || "${NEED_ARTIFACT_SERVER_CHART:-0}" == "1" ]]; then
  ARTIFACT_SERVER_CHART_APP_VERSION="$(sed -n 's/^appVersion: *"\{0,1\}\([^"[:space:]]*\)"\{0,1\}[[:space:]]*$/\1/p' "${CODE_REPO_DIR}/deploy/charts/appliance-registry/Chart.yaml")"
  # Chart.yaml may use Helm/upstream form v2.1.8 while ARTIFACT_SERVER_VERSION is 2.1.8.
  if [[ -z "${ARTIFACT_SERVER_CHART_APP_VERSION}" || "${ARTIFACT_SERVER_CHART_APP_VERSION#v}" != "${ARTIFACT_SERVER_VERSION}" ]]; then
    echo "build-full-bundle: ARTIFACT_SERVER_VERSION ${ARTIFACT_SERVER_VERSION} must match appliance-registry chart appVersion ${ARTIFACT_SERVER_CHART_APP_VERSION:-<missing>}" >&2
    exit 2
  fi
fi

if [[ "${NEED_DNS_IMAGE:-0}" == "1" || "${NEED_DNS_CHART:-0}" == "1" ]]; then
  DNS_CHART_APP_VERSION="$(sed -n 's/^appVersion: *"\{0,1\}\([^"[:space:]]*\)"\{0,1\}[[:space:]]*$/\1/p' "${CODE_REPO_DIR}/deploy/charts/appliance-dns/Chart.yaml")"
  # Chart.yaml may use Helm/upstream form v1.14.4 while DNS_VERSION is 1.14.4.
  if [[ -z "${DNS_CHART_APP_VERSION}" || "${DNS_CHART_APP_VERSION#v}" != "${DNS_VERSION}" ]]; then
    echo "build-full-bundle: DNS_VERSION ${DNS_VERSION} must match appliance-dns chart appVersion ${DNS_CHART_APP_VERSION:-<missing>}" >&2
    exit 2
  fi
fi

INFERENCE_CHART_APP_VERSION="$(sed -n 's/^appVersion: *"\{0,1\}\([^"[:space:]]*\)"\{0,1\}[[:space:]]*$/\1/p' "${CODE_REPO_DIR}/deploy/charts/appliance-inference/Chart.yaml")"
# Chart.yaml may use Helm/upstream form v0.9.0 while INFERENCE_VERSION is 0.9.0.
if appliance_pack_wanted std-llm; then
  if [[ -z "${INFERENCE_CHART_APP_VERSION}" || "${INFERENCE_CHART_APP_VERSION#v}" != "${INFERENCE_VERSION}" ]]; then
    echo "build-full-bundle: INFERENCE_VERSION ${INFERENCE_VERSION} must match appliance-inference chart appVersion ${INFERENCE_CHART_APP_VERSION:-<missing>}" >&2
    exit 2
  fi
fi

require_appliance_code_bootstrap

# When offline (or when DEV_REGISTRY is available and refs still point at
# public upstreams), prefer LAN build-cache (deps/*) names.
if offline_build_enabled; then
  require_var DEV_REGISTRY
  require_seed_package message-broker
  require_seed_package blob-storage
  require_seed_package postgis
  POSTGIS_SOURCE_IMAGE="$(lan_cache_ref "${POSTGIS_CACHE_NAME}" "${POSTGIS_CACHE_TAG_BASE}-${TARGET_ARCH}")"
  if appliance_pack_wanted std-llm || appliance_pack_wanted acc-llm; then
    require_seed_package inference
  fi
  if [[ "${NEED_ARTIFACT_SERVER_IMAGE:-0}" == "1" ]]; then
    ARTIFACT_SERVER_SOURCE_IMAGE="$(lan_cache_ref "zot-linux-${TARGET_ARCH}" "v${ARTIFACT_SERVER_VERSION}")"
  fi
  MESSAGE_BROKER_SOURCE_IMAGE="$(lan_cache_ref nats "2.10.26-alpine-${TARGET_ARCH}")"
  if [[ "${NEED_DNS_IMAGE:-0}" == "1" ]]; then
    DNS_IMAGE_PULL_REF="$(lan_cache_ref coredns "v${DNS_VERSION}-${TARGET_ARCH}")"
  fi
  if appliance_pack_wanted std-llm; then
    INFERENCE_IMAGE_PULL_REF="$(lan_cache_ref ollama "${INFERENCE_VERSION}-${TARGET_ARCH}")"
  fi
  if appliance_pack_wanted acc-llm; then
    if [[ "${TARGET_ARCH}" == "arm64" ]]; then
      VLLM_ARM64_IMAGE_PULL_REF="$(lan_cache_ref vllm-openai "${VLLM_ARM64_VERSION}-arm64")"
    else
      VLLM_IMAGE_PULL_REF="$(lan_cache_ref vllm-openai-cpu "${VLLM_VERSION}-x86_64")"
    fi
  fi
  CP_GO_IMAGE="$(lan_cache_ref golang "1.26-${HOST_ARCH}")"
  CP_RUNTIME_IMAGE="$(lan_cache_ref alpine-3.24.1-runtime "3.24.1-${TARGET_ARCH}")"
  UI_NODE_IMAGE="$(lan_cache_ref node "22-alpine-${HOST_ARCH}")"
  UI_GO_IMAGE="$(lan_cache_ref golang "1.26-${HOST_ARCH}")"
  UI_RUNTIME_IMAGE="$(lan_cache_ref alpine-3.24.1-runtime "3.24.1-${TARGET_ARCH}")"
  UI_WEB_DEPS_IMAGE="$(lan_cache_ref controlplane-ui-web-deps "${UI_WEB_DEPS_CACHE_TAG}")"
  ARTIFACT_RUNTIME_SOURCE_IMAGE="$(lan_cache_ref debian-bookworm-slim-runtime "bookworm-slim-${TARGET_ARCH}")"
  OPEN_WEBUI_NODE_IMAGE="$(lan_cache_ref open-webui-node "22-alpine3.20-${HOST_ARCH}")"
  OPEN_WEBUI_PYTHON_IMAGE="$(lan_cache_ref open-webui-python "3.11-slim-bookworm-${TARGET_ARCH}")"
  OPEN_WEBUI_UV_IMAGE="$(lan_cache_ref open-webui-uv "0.12.10-${TARGET_ARCH}")"
  if [[ "${NEED_OPEN_WEBUI_IMAGE:-0}" == "1" ]]; then
    # Frontend base is HOST_ARCH (BUILDPLATFORM); python/uv are TARGET_ARCH.
    # Cross-arch freezes need both deps/open-webui seeds.
    require_lan_docker_ref "${OPEN_WEBUI_NODE_IMAGE}" "${HOST_ARCH}" \
      "TARGET_ARCH=${HOST_ARCH} make -C deps/open-webui release"
    require_lan_docker_ref "${OPEN_WEBUI_PYTHON_IMAGE}" "${TARGET_ARCH}" \
      "TARGET_ARCH=${TARGET_ARCH} make -C deps/open-webui release"
    require_lan_docker_ref "${OPEN_WEBUI_UV_IMAGE}" "${TARGET_ARCH}" \
      "TARGET_ARCH=${TARGET_ARCH} make -C deps/open-webui release"
  fi
  RUNTIME_PACKAGES_INSTALLED=1
  echo "build-full-bundle: OFFLINE_BUILD=1 using LAN build-cache refs on ${DEV_REGISTRY}" >&2
  echo "build-full-bundle: service build bases compile=${HOST_ARCH} runtime=${TARGET_ARCH} (BUILDPLATFORM native cross-compile)" >&2
else
  # Online defaults.
  OPEN_WEBUI_NODE_IMAGE="${OPEN_WEBUI_NODE_IMAGE:-docker.io/library/node:22-alpine3.20}"
  OPEN_WEBUI_PYTHON_IMAGE="${OPEN_WEBUI_PYTHON_IMAGE:-docker.io/library/python:3.11-slim-bookworm}"
  OPEN_WEBUI_UV_IMAGE="${OPEN_WEBUI_UV_IMAGE:-ghcr.io/astral-sh/uv:0.12.10}"
  CP_GO_IMAGE="${CP_GO_IMAGE:-}"
  CP_RUNTIME_IMAGE="${CP_RUNTIME_IMAGE:-}"
  UI_NODE_IMAGE="${UI_NODE_IMAGE:-}"
  UI_GO_IMAGE="${UI_GO_IMAGE:-}"
  UI_RUNTIME_IMAGE="${UI_RUNTIME_IMAGE:-}"
  UI_WEB_DEPS_IMAGE="${UI_WEB_DEPS_IMAGE:-}"
  ARTIFACT_RUNTIME_SOURCE_IMAGE="${RUNTIME_SOURCE_IMAGE:-debian:bookworm-slim}"
  RUNTIME_PACKAGES_INSTALLED="${RUNTIME_PACKAGES_INSTALLED:-0}"
fi

mkdir -p "${CODE_REPO_DIR}/.run"

# Cloudflared is a host binary, not a product container. Acquire it with the
# same single online/offline source policy as every other third-party input,
# then pass the verified file into appliance-code's release-input archive.
CLOUDFLARED_BINARY_PATH="${CODE_REPO_DIR}/.run/cloudflared"
case "${TARGET_ARCH}" in
  amd64) CLOUDFLARED_SHA256="${CLOUDFLARED_SHA256_AMD64}"; CLOUDFLARED_ASSET_ARCH=amd64 ;;
  arm64) CLOUDFLARED_SHA256="${CLOUDFLARED_SHA256_ARM64}"; CLOUDFLARED_ASSET_ARCH=arm64 ;;
  *) echo "build-full-bundle: unsupported TARGET_ARCH ${TARGET_ARCH} for cloudflared" >&2; exit 2 ;;
esac
if offline_build_enabled; then
  CLOUDFLARED_REMOTE="cloudflared/${CLOUDFLARED_VERSION}/${TARGET_ARCH}/cloudflared"
  files_api_download "${CLOUDFLARED_REMOTE}" "${CLOUDFLARED_BINARY_PATH}" || {
    echo "build-full-bundle: missing offline cloudflared seed ${CLOUDFLARED_REMOTE}" >&2
    echo "build-full-bundle: run TARGET_ARCH=${TARGET_ARCH} make -C deps/cloudflared release" >&2
    exit 1
  }
else
  curl -fsSL -o "${CLOUDFLARED_BINARY_PATH}" \
    "https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/cloudflared-linux-${CLOUDFLARED_ASSET_ARCH}"
fi
printf '%s  %s\n' "${CLOUDFLARED_SHA256}" "${CLOUDFLARED_BINARY_PATH}" | sha256sum -c -
chmod 0755 "${CLOUDFLARED_BINARY_PATH}"

rm -rf "${CODE_REPO_DIR}/.run/host-packages"
# Complete product super-set always packages both host capability closures by
# export on the build host (no external host-packages tree override).
HOST_PACKAGES_DIR_FOR_DEV="/workspace/.run/host-packages"
HOST_CAPABILITIES=(mdns wifi-client wifi-ap)
mkdir -p "${CODE_REPO_DIR}/.run/host-packages"
host_packages_fingerprint_inputs=("${OS_VERSION}" "${TARGET_ARCH}" "mdns" "wifi-client" "wifi-ap" "${HOST_PACKAGES_FINGERPRINT}")
host_packages_restored=0
TPF_FP_INPUTS=("${host_packages_fingerprint_inputs[@]}")
set +e
tpf_try_restore_dir "host-packages" "${CODE_REPO_DIR}/.run/host-packages"
_tpf_hp_rc=$?
set -e
if [[ "${_tpf_hp_rc}" -eq 0 ]]; then
  host_packages_restored=1
elif [[ "${_tpf_hp_rc}" -eq 2 ]]; then
  exit 2
elif component_cache_try_restore "host-packages" "${CODE_REPO_DIR}/.run/host-packages" "${host_packages_fingerprint_inputs[@]}"; then
  host_packages_restored=1
fi
if [[ "${host_packages_restored}" != "1" ]]; then
  host_pkg_archive="${CODE_REPO_DIR}/.run/host-packages-seed.tar.zst"
  host_pkg_remote="host-packages/ubuntu-${OS_VERSION}/${TARGET_ARCH}/${HOST_PACKAGES_FINGERPRINT}/host-packages.tar.zst"
  if files_api_download "${host_pkg_remote}" "${host_pkg_archive}"; then
    echo "build-full-bundle: unpacking host-packages from files API ${host_pkg_remote}" >&2
    if tar --help 2>&1 | grep -q zstd; then
      tar --zstd -xf "${host_pkg_archive}" -C "${CODE_REPO_DIR}/.run/host-packages"
    else
      zstd -dc "${host_pkg_archive}" | tar -xf - -C "${CODE_REPO_DIR}/.run/host-packages"
    fi
    rm -f "${host_pkg_archive}"
  elif offline_build_enabled; then
    echo "build-full-bundle: OFFLINE_BUILD=1 and files API miss for ${host_pkg_remote}" >&2
    echo "build-full-bundle: seed deps/host-packages (TARGET_ARCH=${TARGET_ARCH} make -C deps/host-packages release)" >&2
    exit 1
  else
    CAP_ARGS=()
    for cap in "${HOST_CAPABILITIES[@]}"; do
      CAP_ARGS+=(--capability "${cap}")
    done
    bash "${CODE_REPO_DIR}/scripts/package/export-host-packages.sh" \
      --out-dir "${CODE_REPO_DIR}/.run/host-packages" \
      --os-version "${OS_VERSION}" \
      --arch "${TARGET_ARCH}" \
      "${CAP_ARGS[@]}"
  fi
  component_cache_store "host-packages" "${CODE_REPO_DIR}/.run/host-packages" "${host_packages_fingerprint_inputs[@]}"
  TPF_FP_INPUTS=("${host_packages_fingerprint_inputs[@]}")
  tpf_store_dir "host-packages" "${CODE_REPO_DIR}/.run/host-packages" || true
fi

# Bundled supplemental images for release-input (--extra-oci-image flags):
# application-owned service images selected by the metadata catalog.
BUNDLED_IMAGE_ARCHIVES=()
BUNDLED_IMAGE_REFS=()
CNPG_CHART_ARG=""

ensure_lan_build_cache_login
source "${RELEASE_REPO_DIR}/deps/cloudnative-pg/pins.env"
if [[ "${K3S_VERSION}" == "${CNPG_K3S_VERSION}" ]]; then
  cnpg_operator_source="${CNPG_OPERATOR_IMAGE}"
  cnpg_postgis_source="${CNPG_POSTGIS_IMAGE}"
  cnpg_chart_name="cloudnative-pg-${CNPG_CHART_VERSION}.tgz"
  cnpg_chart_path="${CODE_REPO_DIR}/.run/${cnpg_chart_name}"
  if offline_build_enabled; then
    require_seed_package cloudnative-pg
    cnpg_operator_source="$(lan_cache_ref cnpg-operator "${CNPG_VERSION}-${TARGET_ARCH}")"
    cnpg_postgis_source="$(lan_cache_ref cnpg-postgis "${CNPG_POSTGIS_TAG}-${TARGET_ARCH}")"
    files_api_download "cloudnative-pg/${CNPG_CHART_VERSION}/${cnpg_chart_name}" "${cnpg_chart_path}" || {
      echo "build-full-bundle: missing seeded CNPG operator chart" >&2
      exit 1
    }
  else
    curl -fsSL "${CNPG_CHART_URL}" -o "${cnpg_chart_path}"
  fi
  printf '%s  %s\n' "${CNPG_CHART_SHA256}" "${cnpg_chart_path}" | sha256sum -c -
  for cnpg_component in operator postgis; do
    cnpg_source_var="cnpg_${cnpg_component}_source"
    cnpg_archive="${CODE_REPO_DIR}/.run/cnpg-${cnpg_component}-image.tar"
    cnpg_ref="$(export_bundled_oci_archive "${!cnpg_source_var}" "registry.local/cnpg-${cnpg_component}" "${cnpg_archive}")"
    BUNDLED_IMAGE_ARCHIVES+=("/workspace/.run/cnpg-${cnpg_component}-image.tar")
    BUNDLED_IMAGE_REFS+=("${cnpg_ref}")
  done
  CNPG_CHART_ARG="--cnpg-operator-chart /workspace/.run/${cnpg_chart_name}"
fi

# kube-vip is bundled with the qualified embedded-etcd candidate, but is
# only deployed when a site reserves a LAN ingress address.
if [[ "${K3S_VERSION}" == "${CNPG_K3S_VERSION}" ]]; then
  source "${RELEASE_REPO_DIR}/deps/kube-vip/pins.env"
  case "${TARGET_ARCH}" in
    amd64) kube_vip_digest="${KUBE_VIP_DIGEST_AMD64}" ;;
    arm64) kube_vip_digest="${KUBE_VIP_DIGEST_ARM64}" ;;
    *) exit 2 ;;
  esac
  kube_vip_archive="${CODE_REPO_DIR}/.run/kube-vip-image.tar"
  kube_vip_expected="registry.local/kube-vip@${kube_vip_digest}"
  if offline_build_enabled; then
    require_seed_package kube-vip
    files_api_download "kube-vip/${KUBE_VIP_VERSION}/${TARGET_ARCH}/kube-vip-image.tar" "${kube_vip_archive}" || {
      echo "build-full-bundle: missing seeded kube-vip OCI archive" >&2
      exit 1
    }
    kube_vip_ref="$(finalize_bundled_oci_archive "${kube_vip_archive}" registry.local/kube-vip "${kube_vip_expected}")"
    [[ "${kube_vip_ref}" == "${kube_vip_expected}" ]] || { echo "build-full-bundle: seeded kube-vip manifest digest mismatch" >&2; exit 1; }
  else
    kube_vip_ref="$(export_bundled_oci_archive "${UPSTREAM_IMAGE}" "${kube_vip_expected}" "${kube_vip_archive}")"
  fi
  BUNDLED_IMAGE_ARCHIVES+=("/workspace/.run/kube-vip-image.tar")
  BUNDLED_IMAGE_REFS+=("${kube_vip_ref}")
  unset UPSTREAM_IMAGE CACHE_NAME CACHE_TAG_BASE
fi

ARTIFACT_SERVER_IMAGE_ARCHIVE_FOR_DEV=""
ARTIFACT_SERVER_IMAGE_REF=""

DNS_IMAGE_ARCHIVE_FOR_DEV=""
DNS_IMAGE_REF=""

INFERENCE_IMAGE_ARCHIVE_FOR_DEV="/workspace/.run/inference-runtime-image.tar"
INFERENCE_IMAGE_REF=""
INFERENCE_MANAGER_IMAGE_ARCHIVE_FOR_DEV="/workspace/.run/inference-manager-image.tar"
INFERENCE_MANAGER_IMAGE_REF=""
OPEN_WEBUI_IMAGE_ARCHIVE="/workspace/.run/open-webui-image.tar"
OPEN_WEBUI_GATEWAY_IMAGE_ARCHIVE="/workspace/.run/open-webui-gateway-image.tar"
OPEN_WEBUI_IMAGE_REF=""
OPEN_WEBUI_GATEWAY_IMAGE_REF=""

BLOB_STORAGE_IMAGE_ARCHIVE_FOR_DEV="/workspace/.run/blob-storage-image.tar"
BLOB_STORAGE_IMAGE_REF=""
CHANNEL_INTEGRATION_IMAGE_OUT="/workspace/.run/channel-integration-image.tar"
CHANNEL_INTEGRATION_IMAGE_REF_FILE="/workspace/.run/channel-integration-image.reference"
CHANNEL_INTEGRATION_IMAGE_REF=""
OFFERING_SVC_IMAGE_OUT="/workspace/.run/offering-svc-image.tar"
OFFERING_SVC_IMAGE_REF_FILE="/workspace/.run/offering-svc-image.reference"
OFFERING_SVC_IMAGE_REF=""
PROVIDER_SVC_IMAGE_OUT="/workspace/.run/provider-svc-image.tar"
PROVIDER_SVC_IMAGE_REF_FILE="/workspace/.run/provider-svc-image.reference"
PROVIDER_SVC_IMAGE_REF=""
APPLICATION_IDENTITY_IMAGE_OUT="/workspace/.run/application-identity-image.tar"
APPLICATION_IDENTITY_IMAGE_REF_FILE="/workspace/.run/application-identity-image.reference"
APPLICATION_IDENTITY_IMAGE_REF=""
AUTH_SERVICE_IMAGE_OUT="/workspace/.run/auth-service-image.tar"
AUTH_SERVICE_IMAGE_REF_FILE="/workspace/.run/auth-service-image.reference"
AUTH_SERVICE_IMAGE_REF=""

# Note: registry.local/dev-build is intentionally NOT packaged. The DEV_* image
# remains build-host tooling only; runtime builder images are operator-supplied.

BUNDLED_IMAGE_ARG_LINES=""
for idx in "${!BUNDLED_IMAGE_ARCHIVES[@]}"; do
  BUNDLED_IMAGE_ARG_LINES+="  BUNDLED_IMAGE_ARGS+=(--extra-oci-image $(shell_quote "${BUNDLED_IMAGE_ARCHIVES[idx]}") --extra-oci-image-reference $(shell_quote "${BUNDLED_IMAGE_REFS[idx]}"))"$'\n'
done

INFERENCE_PACKAGE_LINES=""
INFERENCE_ARCHIVE_ARG_LINES=""
OPEN_WEBUI_PACKAGE_LINES=""
OPEN_WEBUI_ARCHIVE_ARG_LINES=""
INFERENCE_RUNTIME_FREEZE_HIT=0
if appliance_pack_wanted std-llm || appliance_pack_wanted acc-llm; then
  if appliance_pack_wanted acc-llm; then
    if [[ "${TARGET_ARCH}" == "arm64" ]]; then
      _inf_version="${VLLM_ARM64_VERSION}"
      _inf_image="${VLLM_ARM64_IMAGE_PULL_REF}"
    else
      _inf_version="${VLLM_VERSION}"
      _inf_image="${VLLM_IMAGE_PULL_REF}"
    fi
    _inf_engine=vllm
  else
    _inf_version="${INFERENCE_VERSION}"
    _inf_image="${INFERENCE_IMAGE_PULL_REF}"
    _inf_engine=ollama
  fi
  TPF_FP_INPUTS=("${_inf_image}" "${_inf_engine}" "${_inf_version}" "${TARGET_ARCH}")
  set +e
  tpf_try_restore_oci "inference-runtime" "${CODE_REPO_DIR}/.run/inference-runtime-image.tar"
  _tpf_inf_rc=$?
  set -e
  if [[ "${_tpf_inf_rc}" -eq 0 ]]; then
    INFERENCE_RUNTIME_FREEZE_HIT=1
    sync_bundled_oci_reference_sidecar \
      "${CODE_REPO_DIR}/.run/inference-runtime-image.tar" \
      "registry.local/inference-runtime" >/dev/null
  elif [[ "${_tpf_inf_rc}" -eq 2 ]]; then
    exit 2
  fi
fi
if appliance_pack_wanted std-llm; then
  if [[ "${INFERENCE_RUNTIME_FREEZE_HIT}" == "1" ]]; then
    INFERENCE_PACKAGE_LINES="# third-party-freeze hit: inference-runtime (ollama)
INFERENCE_IMAGE_ARCHIVE_FOR_DEV=\"/workspace/.run/inference-runtime-image.tar\"
INFERENCE_IMAGE_REF=\"\$(tr -d '\r\n' </workspace/.run/inference-runtime-image.reference)\"
"
    if ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
      INFERENCE_PACKAGE_LINES+="make package-inference-manager-image-archive \\
  OUT_FILE=\"/workspace/.run/inference-manager-image.tar\"
INFERENCE_MANAGER_IMAGE_ARCHIVE_FOR_DEV=\"/workspace/.run/inference-manager-image.tar\"
INFERENCE_MANAGER_IMAGE_REF=\"\$(tr -d '\r\n' </workspace/.run/inference-manager-image.reference)\"
"
    fi
  else
    INFERENCE_PACKAGE_LINES="# Appliance inference: upstream runtime + thin manager (no wrap).
make package-inference-runtime-image-archive \\
  OUT_FILE=\"/workspace/.run/inference-runtime-image.tar\" \\
  INFERENCE_VERSION=$(shell_quote "${INFERENCE_VERSION}") \\
  INFERENCE_SOURCE_IMAGE=$(shell_quote "${INFERENCE_IMAGE_PULL_REF}") \\
  INFERENCE_ARCHITECTURE=$(shell_quote "${TARGET_ARCH}")
"
    if ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
      INFERENCE_PACKAGE_LINES+="make package-inference-manager-image-archive \\
  OUT_FILE=\"/workspace/.run/inference-manager-image.tar\"
INFERENCE_MANAGER_IMAGE_ARCHIVE_FOR_DEV=\"/workspace/.run/inference-manager-image.tar\"
INFERENCE_MANAGER_IMAGE_REF=\"\$(tr -d '\r\n' </workspace/.run/inference-manager-image.reference)\"
"
    fi
    INFERENCE_PACKAGE_LINES+="INFERENCE_IMAGE_ARCHIVE_FOR_DEV=\"/workspace/.run/inference-runtime-image.tar\"
INFERENCE_IMAGE_REF=\"\$(tr -d '\r\n' </workspace/.run/inference-runtime-image.reference)\"
"
  fi
  if ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
    INFERENCE_ARCHIVE_ARG_LINES="  --inference-version $(shell_quote "${INFERENCE_VERSION}") \\"$'\n'
    INFERENCE_ARCHIVE_ARG_LINES+="  --inference-runtime-image \"\${INFERENCE_IMAGE_ARCHIVE_FOR_DEV}\" \\"$'\n'
    INFERENCE_ARCHIVE_ARG_LINES+="  --inference-runtime-image-reference \"\${INFERENCE_IMAGE_REF}\" \\"$'\n'
    INFERENCE_ARCHIVE_ARG_LINES+="  --inference-manager-image \"\${INFERENCE_MANAGER_IMAGE_ARCHIVE_FOR_DEV}\" \\"$'\n'
    INFERENCE_ARCHIVE_ARG_LINES+="  --inference-manager-image-reference \"\${INFERENCE_MANAGER_IMAGE_REF}\" \\"$'\n'
  fi
fi
if appliance_pack_wanted acc-llm; then
  if [[ "${TARGET_ARCH}" == "arm64" ]]; then
    _acc_version="${VLLM_ARM64_VERSION}"
    _acc_image="${VLLM_ARM64_IMAGE_PULL_REF}"
  else
    _acc_version="${VLLM_VERSION}"
    _acc_image="${VLLM_IMAGE_PULL_REF}"
  fi
  if [[ "${INFERENCE_RUNTIME_FREEZE_HIT}" == "1" ]]; then
    INFERENCE_PACKAGE_LINES="# third-party-freeze hit: inference-runtime (vllm/${TARGET_ARCH})
INFERENCE_IMAGE_ARCHIVE_FOR_DEV=\"/workspace/.run/inference-runtime-image.tar\"
INFERENCE_IMAGE_REF=\"\$(tr -d '\r\n' </workspace/.run/inference-runtime-image.reference)\"
"
    if ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
      INFERENCE_PACKAGE_LINES+="make package-inference-manager-image-archive \\
  OUT_FILE=\"/workspace/.run/inference-manager-image.tar\"
INFERENCE_MANAGER_IMAGE_ARCHIVE_FOR_DEV=\"/workspace/.run/inference-manager-image.tar\"
INFERENCE_MANAGER_IMAGE_REF=\"\$(tr -d '\r\n' </workspace/.run/inference-manager-image.reference)\"
"
    fi
  else
    INFERENCE_PACKAGE_LINES="# Appliance vLLM runtime + thin manager (TARGET_ARCH=${TARGET_ARCH}).
make package-inference-runtime-image-archive \\
  OUT_FILE=\"/workspace/.run/inference-runtime-image.tar\" \\
  INFERENCE_VERSION=$(shell_quote "${_acc_version}") \\
  INFERENCE_SOURCE_IMAGE=$(shell_quote "${_acc_image}") \\
  INFERENCE_ENGINE=vllm \\
  INFERENCE_ARCHITECTURE=$(shell_quote "${TARGET_ARCH}")
"
    if ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
      INFERENCE_PACKAGE_LINES+="make package-inference-manager-image-archive \\
  OUT_FILE=\"/workspace/.run/inference-manager-image.tar\"
INFERENCE_MANAGER_IMAGE_ARCHIVE_FOR_DEV=\"/workspace/.run/inference-manager-image.tar\"
INFERENCE_MANAGER_IMAGE_REF=\"\$(tr -d '\r\n' </workspace/.run/inference-manager-image.reference)\"
"
    fi
    INFERENCE_PACKAGE_LINES+="INFERENCE_IMAGE_ARCHIVE_FOR_DEV=\"/workspace/.run/inference-runtime-image.tar\"
INFERENCE_IMAGE_REF=\"\$(tr -d '\r\n' </workspace/.run/inference-runtime-image.reference)\"
"
  fi
  if ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
    INFERENCE_ARCHIVE_ARG_LINES="  --inference-version $(shell_quote "${_acc_version}") \\"$'\n'
    INFERENCE_ARCHIVE_ARG_LINES+="  --inference-runtime-image \"\${INFERENCE_IMAGE_ARCHIVE_FOR_DEV}\" \\"$'\n'
    INFERENCE_ARCHIVE_ARG_LINES+="  --inference-runtime-image-reference \"\${INFERENCE_IMAGE_REF}\" \\"$'\n'
    INFERENCE_ARCHIVE_ARG_LINES+="  --inference-manager-image \"\${INFERENCE_MANAGER_IMAGE_ARCHIVE_FOR_DEV}\" \\"$'\n'
    INFERENCE_ARCHIVE_ARG_LINES+="  --inference-manager-image-reference \"\${INFERENCE_MANAGER_IMAGE_REF}\" \\"$'\n'
  fi
fi

if [[ "${NEED_OPEN_WEBUI_IMAGE:-0}" == "1" ]]; then
  OPEN_WEBUI_PATCH_FP="$(cat "${CODE_REPO_DIR}/services/open-webui/patches"/*.patch | sha256sum | awk '{print $1}')"
  OPEN_WEBUI_FREEZE_HIT=0
  TPF_FP_INPUTS=(
    "${UPSTREAM_COMMIT}"
    "${OPEN_WEBUI_PATCH_FP}"
    "${OPEN_WEBUI_NODE_IMAGE}"
    "${OPEN_WEBUI_PYTHON_IMAGE}"
    "${OPEN_WEBUI_UV_IMAGE}"
    "${HOST_ARCH}"
    "${TARGET_ARCH}"
    "USE_SLIM=true"
    "UID=10011"
    "GID=10011"
  )
  if ! tpf_active; then
    echo "build-full-bundle: WARNING: third-party freeze is inactive (mode=$(tpf_mode)); Open WebUI will run a full image build (Node frontend + uv pip of ~170 packages)." >&2
    echo "build-full-bundle: WARNING: seed only supplies source + node/python/uv bases. To skip that work on product builds, set build_flow.third_party_freeze.mode=auto and root=/var/cache/zon-third-party (then run make freeze-third-party once per TARGET_ARCH)." >&2
  fi
  set +e
  tpf_try_restore_oci "open-webui" "${CODE_REPO_DIR}/.run/open-webui-image.tar"
  _tpf_owui_rc=$?
  set -e
  if [[ "${_tpf_owui_rc}" -eq 0 ]]; then
    OPEN_WEBUI_FREEZE_HIT=1
    sync_bundled_oci_reference_sidecar \
      "${CODE_REPO_DIR}/.run/open-webui-image.tar" \
      "registry.local/open-webui" >/dev/null
    echo "build-full-bundle: third-party-freeze hit open-webui — skipping npm/uv image rebuild" >&2
    OPEN_WEBUI_PACKAGE_LINES="# third-party-freeze hit: open-webui
echo \"third-party-freeze: reusing open-webui OCI archive\" >&2
OPEN_WEBUI_IMAGE_REF=\"\$(tr -d '\r\n' </workspace/.run/open-webui-image.reference)\"
make package-open-webui-gateway-image-archive \\
  OUT_FILE=\"/workspace/.run/open-webui-gateway-image.tar\" \\
  RUNTIME_IMAGE=$(shell_quote "${CP_RUNTIME_IMAGE:-docker.io/library/alpine:3.24.1}")
OPEN_WEBUI_GATEWAY_IMAGE_REF=\"\$(tr -d '\r\n' </workspace/.run/open-webui-gateway-image.reference)\"
"
  elif [[ "${_tpf_owui_rc}" -eq 2 ]]; then
    exit 2
  else
    if tpf_active; then
      echo "build-full-bundle: third-party-freeze miss open-webui — full image rebuild (fingerprint changed or never stored after a successful package)" >&2
    fi
    OPEN_WEBUI_PACKAGE_LINES=$(cat <<OWUI_EOF
make package-open-webui-image-archive \\
  OPEN_WEBUI_SOURCE_DIR="/workspace/.run/open-webui-source" \\
  OPEN_WEBUI_NODE_IMAGE=$(shell_quote "${OPEN_WEBUI_NODE_IMAGE}") \\
  OPEN_WEBUI_PYTHON_IMAGE=$(shell_quote "${OPEN_WEBUI_PYTHON_IMAGE}") \\
  OPEN_WEBUI_UV_IMAGE=$(shell_quote "${OPEN_WEBUI_UV_IMAGE}") \\
  OPEN_WEBUI_RUN_GATE=1 \\
  OUT_FILE="/workspace/.run/open-webui-image.tar"
OPEN_WEBUI_IMAGE_REF="\$(tr -d '\r\n' </workspace/.run/open-webui-image.reference)"
make package-open-webui-gateway-image-archive \\
  OUT_FILE="/workspace/.run/open-webui-gateway-image.tar" \\
  RUNTIME_IMAGE=$(shell_quote "${CP_RUNTIME_IMAGE:-docker.io/library/alpine:3.24.1}")
OPEN_WEBUI_GATEWAY_IMAGE_REF="\$(tr -d '\r\n' </workspace/.run/open-webui-gateway-image.reference)"
OWUI_EOF
)
  fi
  OPEN_WEBUI_ARCHIVE_ARG_LINES='  --open-webui-image "${OPEN_WEBUI_IMAGE_ARCHIVE}" \
  --open-webui-image-reference "${OPEN_WEBUI_IMAGE_REF}" \
  --open-webui-gateway-image "${OPEN_WEBUI_GATEWAY_IMAGE_ARCHIVE}" \
  --open-webui-gateway-image-reference "${OPEN_WEBUI_GATEWAY_IMAGE_REF}" \
'
fi

DOCKERHUB_AUTH_FILE=""
trap 'rm -f "${DOCKERHUB_AUTH_FILE:-}"' EXIT
if ! offline_build_enabled && { [[ -n "${DOCKERHUB_USER:-}" ]] || [[ -n "${DOCKERHUB_TOKEN:-}" ]]; }; then
  [[ -n "${DOCKERHUB_USER:-}" && -n "${DOCKERHUB_TOKEN:-}" ]] || { echo "build-full-bundle: Docker Hub credentials require both DOCKERHUB_USER and DOCKERHUB_TOKEN" >&2; exit 2; }
  DOCKERHUB_AUTH_FILE="${CODE_REPO_DIR}/.run/dockerhub-auth.json"
  (umask 077; printf '%s' "${DOCKERHUB_TOKEN}" | podman login --authfile "${DOCKERHUB_AUTH_FILE}" --username "${DOCKERHUB_USER}" --password-stdin docker.io >/dev/null)
fi

DNS_PACKAGE_LINES=""
DNS_ARCHIVE_ARG_LINES=""
DNS_FREEZE_HIT=0
if [[ "${NEED_DNS_IMAGE:-0}" == "1" ]]; then
  TPF_FP_INPUTS=("${DNS_IMAGE_PULL_REF}" "${DNS_VERSION}" "${TARGET_ARCH}" "${CP_RUNTIME_IMAGE:-docker.io/library/alpine:3.24.1}")
  set +e
  tpf_try_restore_oci "dns-server" "${CODE_REPO_DIR}/.run/dns-server-image.tar"
  _tpf_dns_rc=$?
  set -e
  if [[ "${_tpf_dns_rc}" -eq 0 ]]; then
    DNS_FREEZE_HIT=1
    sync_bundled_oci_reference_sidecar \
      "${CODE_REPO_DIR}/.run/dns-server-image.tar" \
      "registry.local/coredns" >/dev/null
    DNS_PACKAGE_LINES="# third-party-freeze hit: dns-server
DNS_IMAGE_ARCHIVE_FOR_DEV=\"/workspace/.run/dns-server-image.tar\"
DNS_IMAGE_REF=\"\$(tr -d '\r\n' </workspace/.run/dns-server-image.reference)\"
"
  elif [[ "${_tpf_dns_rc}" -eq 2 ]]; then
    exit 2
  else
    DNS_PACKAGE_LINES=$(cat <<DNS_EOF
# Acquire CoreDNS before product image builds (catalog: dns capability).
# shellcheck disable=SC1091
source ./scripts/package/oci-pull.sh
DNS_RUNTIME_SOURCE_IMAGE=$(shell_quote "${CP_RUNTIME_IMAGE:-docker.io/library/alpine:3.24.1}")
DNS_RUNTIME_LOCAL_REF=$(shell_quote "${CP_RUNTIME_IMAGE:-docker.io/library/alpine:3.24.1}")
DNS_PACKAGE_ATTEMPTS=2
if bool_true "\${OFFLINE_BUILD:-0}"; then
  DNS_PACKAGE_ATTEMPTS=1
fi
for ((dns_package_attempt = 1; dns_package_attempt <= DNS_PACKAGE_ATTEMPTS; dns_package_attempt++)); do
  echo "build-full-bundle: CoreDNS acquisition attempt \${dns_package_attempt}/\${DNS_PACKAGE_ATTEMPTS} (before product image builds)" >&2
  if oci_skopeo_prefetch_docker "\${DNS_RUNTIME_SOURCE_IMAGE}" "\${DNS_RUNTIME_LOCAL_REF}" && \\
    make package-dns-server-image-archive \\
    OUT_FILE="/workspace/.run/dns-server-image.tar" \\
    DNS_VERSION=$(shell_quote "${DNS_VERSION}") \\
    DNS_SOURCE_IMAGE=$(shell_quote "${DNS_IMAGE_PULL_REF}") \\
    RUNTIME_IMAGE=$(shell_quote "${CP_RUNTIME_IMAGE}") \\
    RUNTIME_PREBAKED=$(shell_quote "${RUNTIME_PACKAGES_INSTALLED}"); then
    break
  fi
  if ((dns_package_attempt == DNS_PACKAGE_ATTEMPTS)); then
    echo "build-full-bundle: CoreDNS acquisition failed before product builds; giving up after \${DNS_PACKAGE_ATTEMPTS} package attempt(s)" >&2
    exit 1
  fi
  echo "build-full-bundle: transient CoreDNS acquisition failure; retrying only CoreDNS in 15s" >&2
  sleep 15
done
DNS_IMAGE_ARCHIVE_FOR_DEV="/workspace/.run/dns-server-image.tar"
DNS_IMAGE_REF="\$(tr -d '\r\n' </workspace/.run/dns-server-image.reference)"
DNS_EOF
)
  fi
  if ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
    DNS_ARCHIVE_ARG_LINES="  --dns-version $(shell_quote "${DNS_VERSION}") \\"$'\n'
    DNS_ARCHIVE_ARG_LINES+="  --dns-image \"\${DNS_IMAGE_ARCHIVE_FOR_DEV}\" \\"$'\n'
    DNS_ARCHIVE_ARG_LINES+="  --dns-image-reference \"\${DNS_IMAGE_REF}\" \\"$'\n'
  fi
fi

# Host-agentd is a foundation/lan-discovery artifact; the in-cluster
# appliance-host-agent binary is built only inside package-host-agent-image-archive.
# Cross-compile for product TARGET_ARCH: tooling runs host-native (amd64 on the
# build host) while arm64 packs must ship an aarch64 ELF (Exec format otherwise).
HOST_AGENTD_PACKAGE_LINES=""
if [[ "${NEED_HOST_AGENT_BINARY:-0}" == "1" ]]; then
  HOST_AGENTD_PACKAGE_LINES=$(cat <<'HOST_AGENTD_EOF'
# Foundation lan-discovery requires appliance-host-agentd for TARGET_ARCH.
make -C ./services/hostagent build-agentd GOOS=linux GOARCH="${TARGET_ARCH}"
python3 - ./services/hostagent/bin/appliance-host-agentd "${TARGET_ARCH}" <<'HOST_AGENTD_ARCH_PY'
import struct, sys

path, want = sys.argv[1], sys.argv[2]
with open(path, "rb") as f:
    hdr = f.read(20)
if len(hdr) < 20 or hdr[:4] != b"\x7fELF":
    raise SystemExit(f"host-agentd: {path} is not an ELF binary")
endian = "<" if hdr[5] == 1 else ">"
machine = struct.unpack_from(endian + "H", hdr, 18)[0]
want_machine = {"amd64": 62, "arm64": 183}.get(want)
if want_machine is None:
    raise SystemExit(f"host-agentd: unsupported TARGET_ARCH={want!r}")
if machine != want_machine:
    raise SystemExit(
        f"host-agentd: ELF e_machine={machine} does not match TARGET_ARCH={want} "
        f"(expected {want_machine}); packaging must pass GOARCH=${{TARGET_ARCH}}"
    )
print(f"host-agentd: ELF arch ok ({want})")
HOST_AGENTD_ARCH_PY
HOST_AGENTD_EOF
)
fi
HOST_AGENT_IMAGE_PACKAGE_LINES=""
HOST_AGENT_IMAGE_ARCHIVE_ARG_LINES=""
if [[ "${NEED_HOST_AGENT_IMAGE:-0}" == "1" ]]; then
  HOST_AGENT_IMAGE_PACKAGE_LINES=$(cat <<'HOST_EOF'
make package-host-agent-image-archive \
  OUT_FILE="${HOST_AGENT_IMAGE_OUT}" \
  REFERENCE_OUT_FILE="${HOST_AGENT_IMAGE_REF_FILE}" \
  IMAGE_TAG="${CODE_VERSION}" \
  GO_IMAGE=GO_IMAGE_PLACEHOLDER \
  RUNTIME_IMAGE=RUNTIME_IMAGE_PLACEHOLDER \
  RUNTIME_PREBAKED=RUNTIME_PREBAKED_PLACEHOLDER
HOST_AGENT_IMAGE_REF="$(tr -d '\r\n' < "${HOST_AGENT_IMAGE_REF_FILE}")"
HOST_EOF
)
  HOST_AGENT_IMAGE_PACKAGE_LINES="${HOST_AGENT_IMAGE_PACKAGE_LINES//GO_IMAGE_PLACEHOLDER/$(shell_quote "${CP_GO_IMAGE}")}"
  HOST_AGENT_IMAGE_PACKAGE_LINES="${HOST_AGENT_IMAGE_PACKAGE_LINES//RUNTIME_IMAGE_PLACEHOLDER/$(shell_quote "${CP_RUNTIME_IMAGE}")}"
  HOST_AGENT_IMAGE_PACKAGE_LINES="${HOST_AGENT_IMAGE_PACKAGE_LINES//RUNTIME_PREBAKED_PLACEHOLDER/$(shell_quote "${RUNTIME_PACKAGES_INSTALLED}")}"
  HOST_AGENT_IMAGE_ARCHIVE_ARG_LINES="  --host-agent-image \"\${HOST_AGENT_IMAGE_OUT}\" \\"$'\n'
  HOST_AGENT_IMAGE_ARCHIVE_ARG_LINES+="  --host-agent-image-reference \"\${HOST_AGENT_IMAGE_REF}\" \\"$'\n'
fi

ARTIFACT_SERVER_PACKAGE_LINES=""
ARTIFACT_SERVER_ARCHIVE_ARG_LINES=""
if [[ "${NEED_ARTIFACT_SERVER_IMAGE:-0}" == "1" ]] && ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
  ARTIFACT_SERVER_PACKAGE_LINES=$(cat <<ART_EOF
# Appliance-owned artifact-server wrapper (catalog: artifact capability).
make package-artifact-server-image-archive \\
  OUT_FILE="/workspace/.run/artifact-server-image.tar" \\
  TARGET_ARCH=$(shell_quote "${TARGET_ARCH}") \\
  ARTIFACT_SERVER_VERSION=$(shell_quote "${ARTIFACT_SERVER_VERSION}") \\
  ARTIFACT_SERVER_SOURCE_IMAGE=$(shell_quote "${ARTIFACT_SERVER_SOURCE_IMAGE}") \\
  RUNTIME_SOURCE_IMAGE=$(shell_quote "${ARTIFACT_RUNTIME_SOURCE_IMAGE}") \\
  RUNTIME_PACKAGES_INSTALLED=$(shell_quote "${RUNTIME_PACKAGES_INSTALLED}")
ARTIFACT_SERVER_IMAGE_ARCHIVE_FOR_DEV="/workspace/.run/artifact-server-image.tar"
ARTIFACT_SERVER_IMAGE_REF="\$(tr -d '\r\n' </workspace/.run/artifact-server-image.reference)"
ART_EOF
)
  ARTIFACT_SERVER_ARCHIVE_ARG_LINES="  --artifact-server-version $(shell_quote "${ARTIFACT_SERVER_VERSION}") \\"$'\n'
  ARTIFACT_SERVER_ARCHIVE_ARG_LINES+="  --artifact-server-image \"\${ARTIFACT_SERVER_IMAGE_ARCHIVE_FOR_DEV}\" \\"$'\n'
  ARTIFACT_SERVER_ARCHIVE_ARG_LINES+="  --artifact-server-image-reference \"\${ARTIFACT_SERVER_IMAGE_REF}\" \\"$'\n'
fi

# Foundation third-party OCI archives: restore from freeze before packaging so
# product rebuilds skip skopeo pull/export when fingerprints match.
BLOB_STORAGE_FREEZE_HIT=0
MESSAGE_BROKER_FREEZE_HIT=0
BLOB_STORAGE_PACKAGE_LINES=""
MESSAGE_BROKER_PACKAGE_LINES=""
TPF_FP_INPUTS=("${BLOB_STORAGE_EXPECTED_DIGEST}" "${BLOB_STORAGE_ARCHIVE_SHA256}" "${BLOB_STORAGE_VERSION}" "${TARGET_ARCH}")
set +e
tpf_try_restore_oci "blob-storage" "${CODE_REPO_DIR}/.run/blob-storage-image.tar"
_tpf_blob_rc=$?
set -e
verify_patched_blob_archive() {
  local archive="$1"
  printf '%s  %s\n' "${BLOB_STORAGE_ARCHIVE_SHA256}" "${archive}" | sha256sum -c -
  local ref
  ref="$(sync_bundled_oci_reference_sidecar "${archive}" registry.local/blob-storage)"
  [[ "${ref}" == "registry.local/blob-storage@${BLOB_STORAGE_EXPECTED_DIGEST}" ]] || {
    echo "build-full-bundle: patched blob-storage manifest digest mismatch" >&2
    return 1
  }
}
if [[ "${_tpf_blob_rc}" -eq 0 ]]; then
  BLOB_STORAGE_FREEZE_HIT=1
  verify_patched_blob_archive "${CODE_REPO_DIR}/.run/blob-storage-image.tar"
elif [[ "${_tpf_blob_rc}" -eq 2 ]]; then
  exit 2
elif offline_build_enabled; then
  require_seed_package blob-storage
  files_api_download "blob-storage/${BLOB_STORAGE_VERSION}/${TARGET_ARCH}/blob-storage-image.tar" "${CODE_REPO_DIR}/.run/blob-storage-image.tar"
  verify_patched_blob_archive "${CODE_REPO_DIR}/.run/blob-storage-image.tar"
else
  # The online and seed paths execute exactly the same pinned-source builder.
  blob_builder="${CODE_REPO_DIR}/.run/zon-minio-builder"
  mkdir -p "${blob_builder}/scripts" "${blob_builder}/patches"
  cp "${RELEASE_REPO_DIR}/deps/blob-storage/pins.env" "${blob_builder}/"
  cp "${RELEASE_REPO_DIR}/deps/blob-storage/scripts/"{build-archive.sh,build-binary.sh,assemble-oci.py,compress-layer.go} "${blob_builder}/scripts/"
  cp "${RELEASE_REPO_DIR}/deps/blob-storage/patches/0001-dry-run-preserve-dangling.patch" "${blob_builder}/patches/"
  BLOB_STORAGE_PACKAGE_LINES="TARGET_ARCH=$(shell_quote "${TARGET_ARCH}") bash /workspace/.run/zon-minio-builder/scripts/build-archive.sh \"\${BLOB_STORAGE_IMAGE_OUT}\" \"\${BLOB_STORAGE_IMAGE_REF_FILE}\"
"
fi
TPF_FP_INPUTS=("${MESSAGE_BROKER_SOURCE_IMAGE:-docker.io/library/nats:2.10.26-alpine}" "${TARGET_ARCH}")
set +e
tpf_try_restore_oci "message-broker" "${CODE_REPO_DIR}/.run/message-broker-image.tar"
_tpf_mb_rc=$?
set -e
if [[ "${_tpf_mb_rc}" -eq 0 ]]; then
  MESSAGE_BROKER_FREEZE_HIT=1
  sync_bundled_oci_reference_sidecar \
    "${CODE_REPO_DIR}/.run/message-broker-image.tar" \
    "registry.local/nats" >/dev/null
  MESSAGE_BROKER_PACKAGE_LINES="# third-party-freeze hit: message-broker
echo \"third-party-freeze: reusing message-broker OCI archive\" >&2
"
elif [[ "${_tpf_mb_rc}" -eq 2 ]]; then
  exit 2
else
  MESSAGE_BROKER_PACKAGE_LINES="make package-message-broker-image-archive \\
  OUT_FILE=\"\${MESSAGE_BROKER_IMAGE_OUT}\" \\
  REFERENCE_OUT_FILE=\"\${MESSAGE_BROKER_IMAGE_REF_FILE}\" \\
  MESSAGE_BROKER_SOURCE_IMAGE=$(shell_quote "${MESSAGE_BROKER_SOURCE_IMAGE:-docker.io/library/nats:2.10.26-alpine}")
"
fi

TPF_FP_INPUTS=("${POSTGIS_SOURCE_IMAGE}" "${TARGET_ARCH}")
set +e
tpf_try_restore_oci "postgis" "${CODE_REPO_DIR}/.run/postgis-image.tar"
_tpf_pg_rc=$?
set -e
if [[ "${_tpf_pg_rc}" -eq 0 ]]; then
  POSTGRES_FREEZE_HIT=1
  sync_bundled_oci_reference_sidecar \
    "${CODE_REPO_DIR}/.run/postgis-image.tar" \
    "registry.local/postgis" >/dev/null
  POSTGRES_PACKAGE_LINES="# third-party-freeze hit: postgis
echo \"third-party-freeze: reusing PostGIS OCI archive\" >&2
"
elif [[ "${_tpf_pg_rc}" -eq 2 ]]; then
  exit 2
else
  POSTGRES_PACKAGE_LINES="make package-postgis-image-archive \\
  OUT_FILE=\"\${POSTGRES_IMAGE_OUT}\" \\
  REFERENCE_OUT_FILE=\"\${POSTGRES_IMAGE_REF_FILE}\" \\
  POSTGIS_SOURCE_IMAGE=$(shell_quote "${POSTGIS_SOURCE_IMAGE}")
"
fi
POSTGIS_PACKAGE_LINES=""
POSTGIS_REQUIRED=0

if bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
  HOST_AGENTD_PACKAGE_LINES=""
  HOST_AGENT_IMAGE_PACKAGE_LINES=""
  HOST_AGENT_IMAGE_ARCHIVE_ARG_LINES=""
fi

PRODUCT_PACKAGE_LINES=""
CHANNEL_INTEGRATION_PACKAGE_LINES=""
CHANNEL_INTEGRATION_ARCHIVE_ARG_LINES=""
OFFERING_SVC_PACKAGE_LINES=""
OFFERING_SVC_ARCHIVE_ARG_LINES=""
PROVIDER_SVC_PACKAGE_LINES=""
PROVIDER_SVC_ARCHIVE_ARG_LINES=""
APPLICATION_IDENTITY_PACKAGE_LINES=""
APPLICATION_IDENTITY_ARCHIVE_ARG_LINES=""
AUTH_SERVICE_PACKAGE_LINES=""
AUTH_SERVICE_ARCHIVE_ARG_LINES=""
if [[ "${NEED_CHANNEL_INTEGRATION_IMAGE:-0}" == "1" ]] && ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
  CHANNEL_INTEGRATION_PACKAGE_LINES=$(cat <<CHANNEL_EOF
make package-channel-integration-image-archive OUT_FILE="\${CHANNEL_INTEGRATION_IMAGE_OUT}" IMAGE_TAG="\${CODE_VERSION}" \\
  REFERENCE_OUT_FILE="\${CHANNEL_INTEGRATION_IMAGE_REF_FILE}" \\
  GO_IMAGE=$(shell_quote "${CP_GO_IMAGE}") \\
  RUNTIME_IMAGE=$(shell_quote "${CP_RUNTIME_IMAGE}") \\
  RUNTIME_PREBAKED=$(shell_quote "${RUNTIME_PACKAGES_INSTALLED}")
CHANNEL_INTEGRATION_IMAGE_REF="\$(tr -d '\r\n' < "\${CHANNEL_INTEGRATION_IMAGE_REF_FILE}")"
CHANNEL_EOF
)
  CHANNEL_INTEGRATION_ARCHIVE_ARG_LINES='BUNDLED_IMAGE_ARGS+=(
  --extra-oci-image "${CHANNEL_INTEGRATION_IMAGE_OUT}"
  --extra-oci-image-reference "${CHANNEL_INTEGRATION_IMAGE_REF}"
)
'
fi
if [[ "${NEED_OFFERING_SVC_IMAGE:-0}" == "1" ]] && ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
  OFFERING_SVC_PACKAGE_LINES=$(cat <<OFFERING_SVC_EOF
make package-offering-svc-image-archive OUT_FILE="\${OFFERING_SVC_IMAGE_OUT}" IMAGE_TAG="\${CODE_VERSION}" \\
  REFERENCE_OUT_FILE="\${OFFERING_SVC_IMAGE_REF_FILE}" \\
  GO_IMAGE=$(shell_quote "${CP_GO_IMAGE}") \\
  RUNTIME_IMAGE=$(shell_quote "${CP_RUNTIME_IMAGE}") \\
  RUNTIME_PREBAKED=$(shell_quote "${RUNTIME_PACKAGES_INSTALLED}")
OFFERING_SVC_IMAGE_REF="\$(tr -d '\r\n' < "\${OFFERING_SVC_IMAGE_REF_FILE}")"
OFFERING_SVC_EOF
)
  OFFERING_SVC_ARCHIVE_ARG_LINES='BUNDLED_IMAGE_ARGS+=(
  --extra-oci-image "${OFFERING_SVC_IMAGE_OUT}"
  --extra-oci-image-reference "${OFFERING_SVC_IMAGE_REF}"
)
'
fi
if [[ "${NEED_PROVIDER_SVC_IMAGE:-0}" == "1" ]] && ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
  PROVIDER_SVC_PACKAGE_LINES=$(cat <<PROVIDER_SVC_EOF
make package-provider-svc-image-archive OUT_FILE="\${PROVIDER_SVC_IMAGE_OUT}" IMAGE_TAG="\${CODE_VERSION}" \\
  REFERENCE_OUT_FILE="\${PROVIDER_SVC_IMAGE_REF_FILE}" \\
  GO_IMAGE=$(shell_quote "${CP_GO_IMAGE}") \\
  RUNTIME_IMAGE=$(shell_quote "${CP_RUNTIME_IMAGE}") \\
  RUNTIME_PREBAKED=$(shell_quote "${RUNTIME_PACKAGES_INSTALLED}")
PROVIDER_SVC_IMAGE_REF="\$(tr -d '\r\n' < "\${PROVIDER_SVC_IMAGE_REF_FILE}")"
PROVIDER_SVC_EOF
)
  PROVIDER_SVC_ARCHIVE_ARG_LINES='BUNDLED_IMAGE_ARGS+=(
  --extra-oci-image "${PROVIDER_SVC_IMAGE_OUT}"
  --extra-oci-image-reference "${PROVIDER_SVC_IMAGE_REF}"
)
'
fi
if [[ "${NEED_APPLICATION_IDENTITY_IMAGE:-0}" == "1" ]] && ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
  APPLICATION_IDENTITY_PACKAGE_LINES=$(cat <<IDENTITY_EOF
make package-application-identity-image-archive OUT_FILE="\${APPLICATION_IDENTITY_IMAGE_OUT}" IMAGE_TAG="\${CODE_VERSION}" \\
  REFERENCE_OUT_FILE="\${APPLICATION_IDENTITY_IMAGE_REF_FILE}" \\
  GO_IMAGE=$(shell_quote "${CP_GO_IMAGE}") \\
  RUNTIME_IMAGE=$(shell_quote "${CP_RUNTIME_IMAGE}") \\
  RUNTIME_PREBAKED=$(shell_quote "${RUNTIME_PACKAGES_INSTALLED}")
APPLICATION_IDENTITY_IMAGE_REF="\$(tr -d '\r\n' < "\${APPLICATION_IDENTITY_IMAGE_REF_FILE}")"
IDENTITY_EOF
)
  APPLICATION_IDENTITY_ARCHIVE_ARG_LINES='BUNDLED_IMAGE_ARGS+=(
  --extra-oci-image "${APPLICATION_IDENTITY_IMAGE_OUT}"
  --extra-oci-image-reference "${APPLICATION_IDENTITY_IMAGE_REF}"
)
'
fi
if [[ "${NEED_AUTH_SERVICE_IMAGE:-0}" == "1" ]] && ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
  AUTH_SERVICE_PACKAGE_LINES=$(cat <<AUTH_EOF
make package-auth-service-image-archive OUT_FILE="\${AUTH_SERVICE_IMAGE_OUT}" IMAGE_TAG="\${CODE_VERSION}" \\
  REFERENCE_OUT_FILE="\${AUTH_SERVICE_IMAGE_REF_FILE}" \\
  GO_IMAGE=$(shell_quote "${CP_GO_IMAGE}") \\
  RUNTIME_IMAGE=$(shell_quote "${CP_RUNTIME_IMAGE}") \\
  RUNTIME_PREBAKED=$(shell_quote "${RUNTIME_PACKAGES_INSTALLED}")
AUTH_SERVICE_IMAGE_REF="\$(tr -d '\r\n' < "\${AUTH_SERVICE_IMAGE_REF_FILE}")"
AUTH_EOF
)
  AUTH_SERVICE_ARCHIVE_ARG_LINES='BUNDLED_IMAGE_ARGS+=(
  --extra-oci-image "${AUTH_SERVICE_IMAGE_OUT}"
  --extra-oci-image-reference "${AUTH_SERVICE_IMAGE_REF}"
)
'
fi
if ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
  if [[ -n "${ZON_UI_CANDIDATE_ARCHIVE:-}" ]]; then
    UI_PACKAGE_LINES='cp -- /workspace/.run/appliance-ui-candidate.tar "${UI_IMAGE_OUT}"'
  else
    # Online base pulls always verify TLS. Offline bases use the configured
    # LAN registry policy, including a cold nested Buildah image cache.
    UI_BUILD_TLS_VERIFY=true
    if offline_build_enabled; then
      case "$(printf '%s' "${DEV_REGISTRY_TLS_VERIFY:-true}" | tr '[:upper:]' '[:lower:]')" in
        0|false|no|off) UI_BUILD_TLS_VERIFY=false ;;
      esac
    fi
    UI_PACKAGE_LINES=$(cat <<UI_EOF
UI_BUILD_TIME="\$(date -u +%Y-%m-%dT%H:%M:%SZ)"
make -C /workspace/.run/standalone-ui image CONTAINER_RUNTIME=buildah \\
  UI_BUILD_TLS_VERIFY=$(shell_quote "${UI_BUILD_TLS_VERIFY}") \\
  TARGET_ARCH="\${TARGET_ARCH}" BUILDPLATFORM=linux/$(shell_quote "${HOST_ARCH}") \\
  UI_IMAGE="localhost/appliance-ui:\${CODE_VERSION}" VERSION="\${CODE_VERSION}" \\
  COMMIT=$(shell_quote "${UI_GIT_REVISION}") BUILD_TIME="\${UI_BUILD_TIME}" \\
  UI_NODE_IMAGE=$(shell_quote "${UI_NODE_IMAGE}") \\
  UI_GO_IMAGE=$(shell_quote "${UI_GO_IMAGE}") \\
  UI_RUNTIME_IMAGE=$(shell_quote "${UI_RUNTIME_IMAGE}") \\
  UI_WEB_DEPS_IMAGE=$(shell_quote "${UI_WEB_DEPS_IMAGE}") \\
  USE_PREBAKED_NPM=$(shell_quote "${RUNTIME_PACKAGES_INSTALLED}") \\
  RUNTIME_PREBAKED=$(shell_quote "${RUNTIME_PACKAGES_INSTALLED}")
rm -f -- "\${UI_IMAGE_OUT}"
skopeo copy --override-os linux --override-arch "\${TARGET_ARCH}" \\
  "containers-storage:localhost/appliance-ui:\${CODE_VERSION}" \\
  "oci-archive:\${UI_IMAGE_OUT}:localhost/appliance-ui:\${CODE_VERSION}"
python3 ./scripts/package/verify-oci-archive-build-metadata.py \\
  --archive "\${UI_IMAGE_OUT}" --binary-path appliance-ui --expect-version "\${CODE_VERSION}" \\
  --expect-commit $(shell_quote "${UI_GIT_REVISION}") --expect-build-time "\${UI_BUILD_TIME}" --label ui
UI_EOF
)
  fi
  PRODUCT_PACKAGE_LINES=$(cat <<PRODUCT_EOF
make package-control-plane-image-archive OUT_FILE="\${CONTROL_PLANE_IMAGE_OUT}" IMAGE_TAG="\${CODE_VERSION}" \\
  GO_IMAGE=$(shell_quote "${CP_GO_IMAGE}") \\
  RUNTIME_IMAGE=$(shell_quote "${CP_RUNTIME_IMAGE}") \\
  RUNTIME_PREBAKED=$(shell_quote "${RUNTIME_PACKAGES_INSTALLED}")
${UI_PACKAGE_LINES}
${HOST_AGENTD_PACKAGE_LINES}
${HOST_AGENT_IMAGE_PACKAGE_LINES}
${CHANNEL_INTEGRATION_PACKAGE_LINES}
${OFFERING_SVC_PACKAGE_LINES}
${PROVIDER_SVC_PACKAGE_LINES}
${APPLICATION_IDENTITY_PACKAGE_LINES}
${AUTH_SERVICE_PACKAGE_LINES}
PRODUCT_EOF
)
fi

ARCHIVE_RELEASE_INPUT_LINES=""
# Keep this expansion block non-empty even when PostGIS is not selected.  The
# generated dev script uses backslash-continued shell arguments; an empty
# expansion between two continued lines leaves a blank physical line and
# terminates the command.  When PostGIS is selected, append its two arguments
# before the always-present host-package arguments so every variant remains a
# single command.
# The platform database image is the PostGIS archive passed as --postgres-image.
# Do not also attach it as an extra OCI image.
POSTGIS_ARCHIVE_ARG_LINES='  "${HOST_PACKAGES_ARGS[@]}" \'
MINI_APP_ARCHIVE_ARGS=""
if [[ -n "${ZON_MINI_APP_INPUT_DIR:-}" ]]; then
  if [[ "${ZON_MINI_APP_INPUT_DIR}" != /* || "${ZON_MINI_APP_INPUT_DIR}" == *:* || ! -d "${ZON_MINI_APP_INPUT_DIR}" ]]; then
    echo 'build-full-bundle: ZON_MINI_APP_INPUT_DIR must be an existing absolute directory' >&2
    exit 2
  fi
  if ! appliance_pack_wanted app-stack && compgen -G "${ZON_MINI_APP_INPUT_DIR}/*.release.json" >/dev/null; then
    echo 'build-full-bundle: standalone mini-apps require the app-stack delivery pack' >&2
    exit 2
  fi
  MINI_APP_ARCHIVE_ARGS='--mini-app-input-dir /reviewed-mini-apps'
fi
if ! bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
  # Local assemble prefers the durable release-input directory (hardlinked OCI
  # archives). Skip the intermediate multi-GB release-input-*.tar.gz unless the
  # operator explicitly asks for a remote/fetchable tarball.
  ARCHIVE_RELEASE_INPUT_SKIP_ARG=""
  if ! bool_true "${ARCHIVE_RELEASE_INPUT_WRITE_TARBALL:-0}"; then
    ARCHIVE_RELEASE_INPUT_SKIP_ARG='--skip-tarball'
  fi
  ARCHIVE_RELEASE_INPUT_LINES=$(cat <<ARCHIVE_EOF
METADATA_BUNDLE_ARCHIVE_FOR_DEV="\$(bash ./scripts/package/generate-metadata-bundle.sh --software-version "\${CODE_VERSION}" --out-dir "/workspace/.run/metadata-bundle")"

${BUNDLED_IMAGE_ARG_LINES}
${CHANNEL_INTEGRATION_ARCHIVE_ARG_LINES}
${OFFERING_SVC_ARCHIVE_ARG_LINES}
${PROVIDER_SVC_ARCHIVE_ARG_LINES}
${APPLICATION_IDENTITY_ARCHIVE_ARG_LINES}
${AUTH_SERVICE_ARCHIVE_ARG_LINES}

RELEASE_INPUT_ARGS=(--out-file "/workspace/.run/release-input-${PRODUCT_VERSION}.tar.gz" ${ARCHIVE_RELEASE_INPUT_SKIP_ARG} ${MINI_APP_ARCHIVE_ARGS}${SUPPORTED_UPGRADE_ARGS} ${CNPG_CHART_ARG})
bash ./scripts/package/archive-release-input.sh \\
  "\${RELEASE_INPUT_ARGS[@]}" \\
  --code-version "\${CODE_VERSION}" \\
  --control-plane-image "\${CONTROL_PLANE_IMAGE_OUT}" \\
  --control-plane-image-reference "localhost/appliance-control-plane:\${CODE_VERSION}" \\
  --ui-image "\${UI_IMAGE_OUT}" \\
  --ui-image-reference "localhost/appliance-ui:\${CODE_VERSION}" \\
${HOST_AGENT_IMAGE_ARCHIVE_ARG_LINES}  --blob-storage-image "\${BLOB_STORAGE_IMAGE_OUT}" \\
  --blob-storage-image-reference "\${BLOB_STORAGE_IMAGE_REF}" \\
  --message-broker-image "\${MESSAGE_BROKER_IMAGE_OUT}" \\
  --message-broker-image-reference "\${MESSAGE_BROKER_IMAGE_REF}" \\
  --postgres-image "\${POSTGRES_IMAGE_OUT}" \\
  --postgres-image-reference "\${POSTGRES_IMAGE_REF}" \\
${POSTGIS_ARCHIVE_ARG_LINES}
  --k3s-version $(shell_quote "${K3S_VERSION}") \\
  --deployment-topology $(shell_quote "${DEPLOYMENT_TOPOLOGY}") \\
  --cloudflared-binary "/workspace/.run/cloudflared" \\
${ARTIFACT_SERVER_ARCHIVE_ARG_LINES}${DNS_ARCHIVE_ARG_LINES}${INFERENCE_ARCHIVE_ARG_LINES}${OPEN_WEBUI_ARCHIVE_ARG_LINES}  --metadata-bundle "\${METADATA_BUNDLE_ARCHIVE_FOR_DEV}" \\
  "\${BUNDLED_IMAGE_ARGS[@]}"
ARCHIVE_EOF
)
else
  ARCHIVE_RELEASE_INPUT_LINES=$(cat <<'ARCHIVE_EOF'
echo "freeze-third-party: skipping product images, metadata bundle, and archive-release-input"
ARCHIVE_EOF
)
fi

cat >"${CODE_DEV_SCRIPT_PATH}" <<EOF
#!/usr/bin/env bash
set -euo pipefail
# Product architecture for every package export in this container run.
export TARGET_ARCH=$(shell_quote "${TARGET_ARCH}")
export HOST_ARCH=$(shell_quote "${HOST_ARCH}")
export BUNDLE_IMAGE_ARCH=$(shell_quote "${BUNDLE_IMAGE_ARCH:-${TARGET_ARCH}}")
${DOCKERHUB_AUTH_FILE:+export REGISTRY_AUTH_FILE=/workspace/.run/dockerhub-auth.json}
cd /workspace
CONTROL_PLANE_IMAGE_OUT="/workspace/.run/control-plane-image.tar"
UI_IMAGE_OUT="/workspace/.run/appliance-ui-image.tar"
HOST_AGENT_IMAGE_OUT="/workspace/.run/appliance-host-agent-image.tar"
HOST_AGENT_IMAGE_REF_FILE="/workspace/.run/appliance-host-agent-image.reference"
BLOB_STORAGE_IMAGE_OUT="/workspace/.run/blob-storage-image.tar"
BLOB_STORAGE_IMAGE_REF_FILE="/workspace/.run/blob-storage-image.reference"
MESSAGE_BROKER_IMAGE_OUT="/workspace/.run/message-broker-image.tar"
MESSAGE_BROKER_IMAGE_REF_FILE="/workspace/.run/message-broker-image.reference"
POSTGRES_IMAGE_OUT="/workspace/.run/postgis-image.tar"
POSTGRES_IMAGE_REF_FILE="/workspace/.run/postgis-image.reference"
POSTGIS_IMAGE_OUT="/workspace/.run/postgis-image.tar"
POSTGIS_IMAGE_REF_FILE="/workspace/.run/postgis-image.reference"
POSTGIS_SOURCE_IMAGE=$(shell_quote "${POSTGIS_SOURCE_IMAGE}")
CHANNEL_INTEGRATION_IMAGE_OUT="/workspace/.run/channel-integration-image.tar"
CHANNEL_INTEGRATION_IMAGE_REF_FILE="/workspace/.run/channel-integration-image.reference"
CHANNEL_INTEGRATION_IMAGE_REF=""
OFFERING_SVC_IMAGE_OUT="/workspace/.run/offering-svc-image.tar"
OFFERING_SVC_IMAGE_REF_FILE="/workspace/.run/offering-svc-image.reference"
OFFERING_SVC_IMAGE_REF=""
PROVIDER_SVC_IMAGE_OUT="/workspace/.run/provider-svc-image.tar"
PROVIDER_SVC_IMAGE_REF_FILE="/workspace/.run/provider-svc-image.reference"
PROVIDER_SVC_IMAGE_REF=""
APPLICATION_IDENTITY_IMAGE_OUT="/workspace/.run/application-identity-image.tar"
APPLICATION_IDENTITY_IMAGE_REF_FILE="/workspace/.run/application-identity-image.reference"
APPLICATION_IDENTITY_IMAGE_REF=""
AUTH_SERVICE_IMAGE_OUT="/workspace/.run/auth-service-image.tar"
AUTH_SERVICE_IMAGE_REF_FILE="/workspace/.run/auth-service-image.reference"
AUTH_SERVICE_IMAGE_REF=""
OPEN_WEBUI_IMAGE_ARCHIVE="/workspace/.run/open-webui-image.tar"
OPEN_WEBUI_GATEWAY_IMAGE_ARCHIVE="/workspace/.run/open-webui-gateway-image.tar"
BUNDLED_IMAGE_ARGS=()
# Prefer the release/product version for image tags and the control-plane
# /version payload. Commit SHA stays in the separate Commit build field.
CODE_VERSION="\${CODE_VERSION:-$(shell_quote "${PRODUCT_VERSION}")}"
HOST_PACKAGES_DIR_FOR_DEV=$(shell_quote "${HOST_PACKAGES_DIR_FOR_DEV}")
HOST_PACKAGES_OS_VERSION=$(shell_quote "${OS_VERSION}")

bool_true() {
  local value="\${1:-}"
  case "\$(printf '%s' "\${value}" | tr '[:upper:]' '[:lower:]')" in
    1|true|yes|on) return 0 ;;
    *) return 1 ;;
  esac
}

echo "package-release-input: TARGET_ARCH=\${TARGET_ARCH} freeze_only=$(shell_quote "${FREEZE_THIRD_PARTY_ONLY}")"

${DNS_PACKAGE_LINES}

${PRODUCT_PACKAGE_LINES}
${BLOB_STORAGE_PACKAGE_LINES}BLOB_STORAGE_IMAGE_REF="\$(tr -d '\r\n' < "\${BLOB_STORAGE_IMAGE_REF_FILE}")"
${MESSAGE_BROKER_PACKAGE_LINES}MESSAGE_BROKER_IMAGE_REF="\$(tr -d '\r\n' < "\${MESSAGE_BROKER_IMAGE_REF_FILE}")"
${POSTGRES_PACKAGE_LINES}POSTGRES_IMAGE_REF="\$(tr -d '\r\n' < "\${POSTGRES_IMAGE_REF_FILE}")"
POSTGIS_IMAGE_REF=""
if [[ "$(shell_quote "${POSTGIS_REQUIRED}")" == "1" ]]; then
${POSTGIS_PACKAGE_LINES}
  if [[ ! -s "\${POSTGIS_IMAGE_OUT}" ]]; then
    make package-postgis-image-archive \\
      OUT_FILE="\${POSTGIS_IMAGE_OUT}" \\
      REFERENCE_OUT_FILE="\${POSTGIS_IMAGE_REF_FILE}" \\
      POSTGIS_SOURCE_IMAGE="\${POSTGIS_SOURCE_IMAGE}"
  fi
  test -s "\${POSTGIS_IMAGE_OUT}"
  test -s "\${POSTGIS_IMAGE_REF_FILE}"
  POSTGIS_IMAGE_REF="\$(tr -d '\r\n' < "\${POSTGIS_IMAGE_REF_FILE}")"
fi
# Super-set: always pass host-packages (packages staged at install; services off).
HOST_PACKAGES_ARGS=(
  --host-packages-dir "\${HOST_PACKAGES_DIR_FOR_DEV}"
  --host-packages-os-version "\${HOST_PACKAGES_OS_VERSION}"
)

${ARTIFACT_SERVER_PACKAGE_LINES}

${INFERENCE_PACKAGE_LINES}

${OPEN_WEBUI_PACKAGE_LINES}

${ARCHIVE_RELEASE_INPUT_LINES}
EOF
chmod +x "${CODE_DEV_SCRIPT_PATH}"

# Tooling image for make/dev-run (DEV_* / OFFLINE_BUILD already exported above).
export DEV_IMAGE="${BUILDER_PULL_REF:-${DEV_IMAGE:-}}"
# Individual upstream packaging helpers own narrowly scoped retries. Never
# replay the complete no-cache product build because one late registry transfer
# failed; that hid the real error and wasted several minutes per attempt.
make -C "${CODE_REPO_DIR}" DEV_IMAGE="${DEV_IMAGE}" OFFLINE_BUILD="${OFFLINE_BUILD}" \
  TARGET_ARCH="${TARGET_ARCH}" \
  DEV_MINI_APP_INPUT_DIR="${ZON_MINI_APP_INPUT_DIR:-}" \
  dev-run SCRIPT="${CODE_DEV_SCRIPT_REL}"
rm -f "${DOCKERHUB_AUTH_FILE}"

# Persist third-party packaging outputs into the durable freeze after a miss.
if tpf_active; then
  if [[ "${INFERENCE_RUNTIME_FREEZE_HIT:-0}" != "1" && -f "${CODE_REPO_DIR}/.run/inference-runtime-image.tar" ]]; then
    if appliance_pack_wanted acc-llm; then
      if [[ "${TARGET_ARCH}" == "arm64" ]]; then
        TPF_FP_INPUTS=("${VLLM_ARM64_IMAGE_PULL_REF}" "vllm" "${VLLM_ARM64_VERSION}" "${TARGET_ARCH}")
      else
        TPF_FP_INPUTS=("${VLLM_IMAGE_PULL_REF}" "vllm" "${VLLM_VERSION}" "${TARGET_ARCH}")
      fi
    elif appliance_pack_wanted std-llm; then
      TPF_FP_INPUTS=("${INFERENCE_IMAGE_PULL_REF}" "ollama" "${INFERENCE_VERSION}" "${TARGET_ARCH}")
    else
      TPF_FP_INPUTS=()
    fi
    if [[ ${#TPF_FP_INPUTS[@]} -gt 0 ]]; then
      sync_bundled_oci_reference_sidecar \
        "${CODE_REPO_DIR}/.run/inference-runtime-image.tar" \
        "registry.local/inference-runtime" >/dev/null || true
      tpf_store_oci "inference-runtime" "${CODE_REPO_DIR}/.run/inference-runtime-image.tar" || true
    fi
  fi
  if [[ "${DNS_FREEZE_HIT:-0}" != "1" && -f "${CODE_REPO_DIR}/.run/dns-server-image.tar" ]]; then
    TPF_FP_INPUTS=("${DNS_IMAGE_PULL_REF}" "${DNS_VERSION}" "${TARGET_ARCH}" "${CP_RUNTIME_IMAGE:-docker.io/library/alpine:3.24.1}")
    sync_bundled_oci_reference_sidecar \
      "${CODE_REPO_DIR}/.run/dns-server-image.tar" \
      "registry.local/coredns" >/dev/null || true
    tpf_store_oci "dns-server" "${CODE_REPO_DIR}/.run/dns-server-image.tar" || true
  fi
  if [[ "${BLOB_STORAGE_FREEZE_HIT:-0}" != "1" && -f "${CODE_REPO_DIR}/.run/blob-storage-image.tar" ]]; then
    TPF_FP_INPUTS=("${BLOB_STORAGE_EXPECTED_DIGEST}" "${BLOB_STORAGE_ARCHIVE_SHA256}" "${BLOB_STORAGE_VERSION}" "${TARGET_ARCH}")
    verify_patched_blob_archive "${CODE_REPO_DIR}/.run/blob-storage-image.tar"
    tpf_store_oci "blob-storage" "${CODE_REPO_DIR}/.run/blob-storage-image.tar" || true
  fi
  if [[ "${MESSAGE_BROKER_FREEZE_HIT:-0}" != "1" && -f "${CODE_REPO_DIR}/.run/message-broker-image.tar" ]]; then
    TPF_FP_INPUTS=("${MESSAGE_BROKER_SOURCE_IMAGE:-docker.io/library/nats:2.10.26-alpine}" "${TARGET_ARCH}")
    sync_bundled_oci_reference_sidecar \
      "${CODE_REPO_DIR}/.run/message-broker-image.tar" \
      "registry.local/nats" >/dev/null || true
    tpf_store_oci "message-broker" "${CODE_REPO_DIR}/.run/message-broker-image.tar" || true
  fi
  if [[ "${POSTGRES_FREEZE_HIT:-0}" != "1" && -f "${CODE_REPO_DIR}/.run/postgis-image.tar" ]]; then
    TPF_FP_INPUTS=("${POSTGIS_SOURCE_IMAGE}" "${TARGET_ARCH}")
    sync_bundled_oci_reference_sidecar \
      "${CODE_REPO_DIR}/.run/postgis-image.tar" \
      "registry.local/postgis" >/dev/null || true
    tpf_store_oci "postgis" "${CODE_REPO_DIR}/.run/postgis-image.tar" || true
  fi
  if [[ "${NEED_OPEN_WEBUI_IMAGE:-0}" == "1" \
    && "${OPEN_WEBUI_FREEZE_HIT:-0}" != "1" \
    && -f "${CODE_REPO_DIR}/.run/open-webui-image.tar" ]]; then
    OPEN_WEBUI_PATCH_FP="$(cat "${CODE_REPO_DIR}/services/open-webui/patches"/*.patch | sha256sum | awk '{print $1}')"
    TPF_FP_INPUTS=(
      "${UPSTREAM_COMMIT}"
      "${OPEN_WEBUI_PATCH_FP}"
      "${OPEN_WEBUI_NODE_IMAGE}"
      "${OPEN_WEBUI_PYTHON_IMAGE}"
      "${OPEN_WEBUI_UV_IMAGE}"
      "${HOST_ARCH}"
      "${TARGET_ARCH}"
      "USE_SLIM=true"
      "UID=10011"
      "GID=10011"
    )
    sync_bundled_oci_reference_sidecar \
      "${CODE_REPO_DIR}/.run/open-webui-image.tar" \
      "registry.local/open-webui" >/dev/null || true
    tpf_store_oci "open-webui" "${CODE_REPO_DIR}/.run/open-webui-image.tar" || true
  fi
  tpf_refresh_manifest || true
fi

if bool_true "${FREEZE_THIRD_PARTY_ONLY}"; then
  echo
  echo "freeze-third-party: complete"
  echo "  arch: ${TARGET_ARCH}"
  echo "  root: ${THIRD_PARTY_FREEZE_ROOT}/${TARGET_ARCH}"
  if [[ -f "$(tpf_arch_root)/manifest.yaml" ]]; then
    echo "  manifest: $(tpf_arch_root)/manifest.yaml"
  fi
  exit 0
fi

if [[ -f "${CODE_RELEASE_INPUT_TAR}" ]]; then
  link_or_copy_file "${CODE_RELEASE_INPUT_TAR}" "${RELEASE_INPUT_TAR}"
else
  # Default path skips the intermediate release-input-*.tar.gz; assemble uses
  # CODE_RELEASE_INPUT_DIR (hardlinked OCI tree) instead.
  rm -f "${RELEASE_INPUT_TAR}"
fi
if [[ "${NEED_ARTIFACT_SERVER_IMAGE:-0}" == "1" ]]; then
  ARTIFACT_SERVER_IMAGE_REF="$(tr -d '\r\n' < "${CODE_REPO_DIR}/.run/artifact-server-image.reference")"
fi

fetch_k3s_inputs "${INPUTS_DIR}"
if [[ "${K3S_VERSION}" == "${CNPG_K3S_VERSION}" ]]; then
  cnpg_binary_sha_var="CNPG_K3S_BINARY_SHA256_${TARGET_ARCH}"
  cnpg_airgap_sha_var="CNPG_K3S_AIRGAP_SHA256_${TARGET_ARCH}"
  printf '%s  %s\n' "${!cnpg_binary_sha_var}" "${INPUTS_DIR}/k3s" | sha256sum -c -
  printf '%s  %s\n' "${!cnpg_airgap_sha_var}" "${INPUTS_DIR}/k3s-airgap-images-${TARGET_ARCH}.tar.zst" | sha256sum -c -
fi
if [[ -n "${VALUES_FILE_SOURCE}" ]]; then
  stage_file "${VALUES_FILE_SOURCE}" "${INPUTS_DIR}/values-minimal.yaml" "values file"
fi

cp "${DEFAULTS_FILE}" "${CONFIG_OUT}"
set_env_var "${CONFIG_OUT}" WORKDIR "${WORKSPACE}"
set_env_var "${CONFIG_OUT}" RELEASE_SIGNING_KEY_DIR "${RELEASE_SIGNING_KEY_DIR:-}"
set_env_var "${CONFIG_OUT}" PRODUCT_VERSION "${PRODUCT_VERSION}"
set_env_var "${CONFIG_OUT}" OS_VERSION "${OS_VERSION}"
set_env_var "${CONFIG_OUT}" K3S_VERSION "${K3S_VERSION}"
# Prefer the durable release-input directory for local assemble so we never
# gunzip/extract a multi-gigabyte intermediate tarball. Optional tarball only
# when ARCHIVE_RELEASE_INPUT_WRITE_TARBALL=1.
if [[ -d "${CODE_RELEASE_INPUT_DIR}" && -f "${CODE_RELEASE_INPUT_DIR}/release-input.json" ]]; then
  set_env_var "${CONFIG_OUT}" RELEASE_INPUT_SOURCE "${CODE_RELEASE_INPUT_DIR}"
elif [[ -f "${RELEASE_INPUT_TAR}" ]]; then
  set_env_var "${CONFIG_OUT}" RELEASE_INPUT_SOURCE "${RELEASE_INPUT_TAR}"
else
  echo "build-full-bundle: missing release-input directory ${CODE_RELEASE_INPUT_DIR} and tarball ${RELEASE_INPUT_TAR}" >&2
  exit 1
fi
set_env_var "${CONFIG_OUT}" RELEASE_INPUT_VERSION ""
set_env_var "${CONFIG_OUT}" RELEASE_INPUT_FETCH_TEMPLATE ""
set_env_var "${CONFIG_OUT}" CTL_REPO_SOURCE "${CTL_REPO_DIR}"
set_env_var "${CONFIG_OUT}" INPUTS_DIR "${INPUTS_DIR}"
set_env_var "${CONFIG_OUT}" SAMPLE_MODE "0"
set_env_var "${CONFIG_OUT}" HELM_BINARY "${HELM_BINARY}"
set_env_var "${CONFIG_OUT}" HELM_VERSION "${HELM_VERSION}"
set_env_var "${CONFIG_OUT}" K3S_BINARY "${INPUTS_DIR}/k3s"
set_env_var "${CONFIG_OUT}" K3S_AIRGAP_IMAGES "${INPUTS_DIR}/k3s-airgap-images-${TARGET_ARCH}.tar.zst"
set_env_var "${CONFIG_OUT}" OFFLINE_BUILD "${OFFLINE_BUILD}"
set_env_var "${CONFIG_OUT}" APPLIANCE_PACKS "${APPLIANCE_PACKS}"
set_env_var "${CONFIG_OUT}" TARGET_ARCH "${TARGET_ARCH}"
# Assemble only needs DEV_* for offline files API. Online tooling registry must
# not be written here — it is not the LAN Artifact Server.
if offline_build_enabled; then
  set_env_var "${CONFIG_OUT}" DEV_REGISTRY "${DEV_REGISTRY}"
  set_env_var "${CONFIG_OUT}" DEV_REGISTRY_TOKEN "${DEV_REGISTRY_TOKEN}"
  set_env_var "${CONFIG_OUT}" DEV_REGISTRY_TLS_VERIFY "${DEV_REGISTRY_TLS_VERIFY:-true}"
else
  set_env_var "${CONFIG_OUT}" DEV_REGISTRY ""
  set_env_var "${CONFIG_OUT}" DEV_REGISTRY_TOKEN ""
  set_env_var "${CONFIG_OUT}" DEV_REGISTRY_TLS_VERIFY "true"
fi
if [[ -n "${VALUES_FILE_SOURCE}" ]]; then
  set_env_var "${CONFIG_OUT}" VALUES_FILE "${INPUTS_DIR}/values-minimal.yaml"
else
  set_env_var "${CONFIG_OUT}" VALUES_FILE ""
fi

echo "generated bundle config:"
echo "  ${CONFIG_OUT}"

make -C "${RELEASE_REPO_DIR}" product-bundle CONFIG="${CONFIG_OUT}"

EXPORTED_ARCHIVES=()
if appliance_pack_wanted foundation; then
  create_gzip_tarball "${BUNDLE_ARCHIVE}" "$(dirname "${BUNDLE_DIR}")" "$(basename "${BUNDLE_DIR}")"
  EXPORTED_ARCHIVES+=("${BUNDLE_ARCHIVE}")
fi
if appliance_pack_wanted app-stack; then
  create_gzip_tarball "${APP_STACK_ARCHIVE}" "$(dirname "${APP_STACK_BUNDLE_DIR}")" "$(basename "${APP_STACK_BUNDLE_DIR}")"
  EXPORTED_ARCHIVES+=("${APP_STACK_ARCHIVE}")
fi
if appliance_pack_wanted provider-stack; then
  create_gzip_tarball "${PROVIDER_STACK_ARCHIVE}" "$(dirname "${PROVIDER_STACK_BUNDLE_DIR}")" "$(basename "${PROVIDER_STACK_BUNDLE_DIR}")"
  EXPORTED_ARCHIVES+=("${PROVIDER_STACK_ARCHIVE}")
fi
if appliance_pack_wanted geo-stack; then
  create_gzip_tarball "${GEO_STACK_ARCHIVE}" "$(dirname "${GEO_STACK_BUNDLE_DIR}")" "$(basename "${GEO_STACK_BUNDLE_DIR}")"
  EXPORTED_ARCHIVES+=("${GEO_STACK_ARCHIVE}")
fi
if appliance_pack_wanted storage-network; then
  create_gzip_tarball "${STORAGE_NETWORK_ARCHIVE}" "$(dirname "${STORAGE_NETWORK_BUNDLE_DIR}")" "$(basename "${STORAGE_NETWORK_BUNDLE_DIR}")"
  EXPORTED_ARCHIVES+=("${STORAGE_NETWORK_ARCHIVE}")
fi
if appliance_pack_wanted deviceuser; then
  create_gzip_tarball "${DEVICEUSER_ARCHIVE}" "$(dirname "${DEVICEUSER_BUNDLE_DIR}")" "$(basename "${DEVICEUSER_BUNDLE_DIR}")"
  EXPORTED_ARCHIVES+=("${DEVICEUSER_ARCHIVE}")
fi
if appliance_pack_wanted std-llm; then
  create_gzip_tarball "${CPU_LLM_ARCHIVE}" "$(dirname "${CPU_LLM_BUNDLE_DIR}")" "$(basename "${CPU_LLM_BUNDLE_DIR}")"
  EXPORTED_ARCHIVES+=("${CPU_LLM_ARCHIVE}")
fi
if appliance_pack_wanted acc-llm; then
  create_gzip_tarball "${ACC_LLM_ARCHIVE}" "$(dirname "${ACC_LLM_BUNDLE_DIR}")" "$(basename "${ACC_LLM_BUNDLE_DIR}")"
  EXPORTED_ARCHIVES+=("${ACC_LLM_ARCHIVE}")
fi
if appliance_pack_wanted open-webui; then
  create_gzip_tarball "${OPEN_WEBUI_ARCHIVE}" "$(dirname "${OPEN_WEBUI_BUNDLE_DIR}")" "$(basename "${OPEN_WEBUI_BUNDLE_DIR}")"
  EXPORTED_ARCHIVES+=("${OPEN_WEBUI_ARCHIVE}")
fi
cp "${WORKSPACE}/keys/release-signing.pub" "${PUBLIC_KEY_EXPORT}"

python3 "${SCRIPT_DIR}/write-release-index.py" "${RELEASE_INDEX}" "${PRODUCT_VERSION}" "${TARGET_ARCH}" \
  "${CODE_REPO_DIR}/metadata-bundle/base/profiles/catalog.yaml" \
	"${CODE_REPO_DIR}/metadata-bundle/base/capabilities/catalog.yaml" \
  "${CODE_REPO_DIR}/metadata-bundle/base/packages/catalog.yaml" \
  ${APPLIANCE_PACKS_RESOLVED} \
  "$(basename "${BUNDLE_ARCHIVE}")" \
  "$(basename "${APP_STACK_ARCHIVE}")" \
  "$(basename "${PROVIDER_STACK_ARCHIVE}")" \
  "$(basename "${GEO_STACK_ARCHIVE}")" \
  "$(basename "${STORAGE_NETWORK_ARCHIVE}")" \
  "$(basename "${DEVICEUSER_ARCHIVE}")" \
  "$(basename "${CPU_LLM_ARCHIVE}")" \
  "$(basename "${ACC_LLM_ARCHIVE}")" \
  "$(basename "${OPEN_WEBUI_ARCHIVE}")"

echo
if [[ -f "${RELEASE_INPUT_TAR}" ]]; then
  echo "release-input tarball:"
  echo "  ${RELEASE_INPUT_TAR}"
  echo
else
  echo "release-input tarball: skipped (dir assemble; set ARCHIVE_RELEASE_INPUT_WRITE_TARBALL=1 to write)"
  echo
fi
echo "release-input directory:"
if [[ -d "${CODE_RELEASE_INPUT_DIR}" && -f "${CODE_RELEASE_INPUT_DIR}/release-input.json" ]]; then
  echo "  ${CODE_RELEASE_INPUT_DIR}"
elif [[ -d "${WORKSPACE}/release-input" && -f "${WORKSPACE}/release-input/release-input.json" ]]; then
  echo "  ${WORKSPACE}/release-input"
else
  echo "  ${CODE_RELEASE_INPUT_DIR}"
fi
echo
echo "final packs (${APPLIANCE_PACKS_RESOLVED}) TARGET_ARCH=${TARGET_ARCH}:"
if appliance_pack_wanted foundation; then
  echo "  ${BUNDLE_DIR}"
fi
if appliance_pack_wanted app-stack; then
  echo "  ${APP_STACK_BUNDLE_DIR}"
fi
if appliance_pack_wanted provider-stack; then
  echo "  ${PROVIDER_STACK_BUNDLE_DIR}"
fi
if appliance_pack_wanted storage-network; then
  echo "  ${STORAGE_NETWORK_BUNDLE_DIR}"
fi
if appliance_pack_wanted deviceuser; then
  echo "  ${DEVICEUSER_BUNDLE_DIR}"
fi
if appliance_pack_wanted std-llm; then
  echo "  ${CPU_LLM_BUNDLE_DIR}"
fi
if appliance_pack_wanted acc-llm; then
  echo "  ${ACC_LLM_BUNDLE_DIR}"
fi
if appliance_pack_wanted open-webui; then
  echo "  ${OPEN_WEBUI_BUNDLE_DIR}"
fi
echo
if [[ -n "${ARTIFACT_SERVER_IMAGE_REF}" ]]; then
  echo "bundled artifact-server image:"
  echo "  ${ARTIFACT_SERVER_IMAGE_REF}"
  echo
fi
echo "generated bundle config:"
echo "  ${WORKSPACE}/generated/product-bundle.env"
echo
echo "exported customer delivery files:"
for archive in "${EXPORTED_ARCHIVES[@]}"; do
  echo "  ${archive}"
done
echo "  ${RELEASE_INDEX}"
echo "  ${PUBLIC_KEY_EXPORT}"
echo
echo "next step on the build machine:"
echo "  # PRODUCT_VERSION defaults from configs/default-product-version"
echo "  # export dir is \$RELEASE_WORK_ROOT/export"
echo "  # uploads to https://\$DEV_REGISTRY/api/v1/files/appliance/<version>/<arch>/"
echo "  export RELEASE_WORK_ROOT=${RELEASE_WORK_ROOT}"
echo "  # DEV_REGISTRY + DEV_REGISTRY_TOKEN (+ DEV_IMAGE_REPO / TLS) from build"
echo "  # publish follows export/release-index.yaml (same packs as this build)"
echo "  bash ./scripts/publish-release.sh"
echo "optional:"
echo "  bash ./scripts/publish-release.sh --latest-alias"
echo "  PRODUCT_VERSION=<override>"
echo "  APPLIANCE_PACKS=all  # default: every delivery pack"
