#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Fixed layout under either supported bundle-store transport.
readonly PUBLISH_PATH_PREFIX="appliance"
readonly PUBLISH_FILES_PATH="/api/v1/files"

usage() {
  cat <<'EOF'
usage: publish-release.sh [options]

Publish already-built customer delivery files from scripts/build-full-bundle.sh.
Normal operation uses the authenticated appliance file API. First-appliance
bootstrap may copy into a build-host HTTP document root until that API exists.

Uploads to:
  https://$DEV_REGISTRY/api/v1/files/appliance/<version>/<arch>/

Normal appliance_files mode (default):
  DEV_REGISTRY              Artifact/dev registry host (no scheme)
  DEV_REGISTRY_TOKEN        Bearer token with files write access

Bootstrap static_http mode:
  PUBLISH_MODE=static_http
  PUBLISH_PUBLIC_BASE_URL   URL serving PUBLISH_STATIC_ROOT
  PUBLISH_STATIC_ROOT       Absolute local document root (not /)

Optional environment:
  DEV_REGISTRY_TLS_VERIFY   true|false (default: true). false → curl -k
  RELEASE_WORK_ROOT         Build root; export is $RELEASE_WORK_ROOT/export
                            (default: ${TMPDIR:-/tmp}/appliance-build)
  PRODUCT_VERSION           Override configs/default-product-version

Publishes the delivery packs listed in export/release-index.yaml. Foundation is
mandatory; a profile can only be installed when its capability packages were
published in that release.

Options:
  --release-work-root DIR   Same as RELEASE_WORK_ROOT
  --product-version VERSION Same as PRODUCT_VERSION
  --latest-alias            Also upload under appliance/latest/<arch>/
  --help                    Show this help

Example (after bootstrap + build-full-bundle on the build host):
  export DEV_REGISTRY=artifact-dns-1.example.internal
  export DEV_REGISTRY_TOKEN=…
  export DEV_REGISTRY_TLS_VERIFY=false
  export RELEASE_WORK_ROOT=/home/zonsys/appliance-build
  bash ./scripts/publish-release.sh

First-appliance bootstrap example (serve the root separately):
  export PUBLISH_MODE=static_http
  export PUBLISH_PUBLIC_BASE_URL=http://192.168.1.152:28081
  export PUBLISH_STATIC_ROOT=/home/zonsys/releases
  bash ./scripts/publish-release.sh
EOF
}

RELEASE_WORK_ROOT="${RELEASE_WORK_ROOT-}"
PRODUCT_VERSION="${PRODUCT_VERSION-}"
LATEST_ALIAS="0"
PUBLISH_MODE="${PUBLISH_MODE:-appliance_files}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --release-work-root)
      RELEASE_WORK_ROOT="${2:-}"
      shift 2
      ;;
    --product-version)
      PRODUCT_VERSION="${2:-}"
      shift 2
      ;;
    --latest-alias)
      LATEST_ALIAS="1"
      shift 1
      ;;
    --export-dir|--mode|--server|--remote-root|--path-prefix|--public-base-url|--ssh-port)
      echo "publish-release: $1 is no longer supported." >&2
      echo "publish-release: select the destination through environment/config, not CLI transport flags." >&2
      exit 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "publish-release: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

require_var() {
  local name="$1"
  if [[ -z "${!name:-}" ]]; then
    echo "publish-release: ${name} is required" >&2
    usage >&2
    exit 2
  fi
}

require_file() {
  local path="$1"
  local label="$2"
  if [[ ! -f "${path}" ]]; then
    echo "publish-release: missing ${label}: ${path}" >&2
    exit 1
  fi
}

trim_trailing_slashes() {
  local value="$1"
  while [[ "${value}" != "/" && "${value}" == */ ]]; do
    value="${value%/}"
  done
  printf '%s\n' "${value}"
}

if [[ -z "${PRODUCT_VERSION}" ]]; then
  PRODUCT_VERSION="$(tr -d '[:space:]' < "${RELEASE_REPO_DIR}/configs/default-product-version" 2>/dev/null || true)"
fi
[[ -n "${PRODUCT_VERSION}" ]] || {
  echo "publish-release: missing PRODUCT_VERSION and configs/default-product-version" >&2
  exit 2
}

if [[ -z "${RELEASE_WORK_ROOT}" ]]; then
  RELEASE_WORK_ROOT="${TMPDIR:-/tmp}/appliance-build"
fi

PUBLISH_MODE="$(printf '%s' "${PUBLISH_MODE}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
case "${PUBLISH_MODE}" in
  appliance_files)
    require_var DEV_REGISTRY
    require_var DEV_REGISTRY_TOKEN
    registry_host="$(printf '%s' "${DEV_REGISTRY}" | tr -d '[:space:]')"
    registry_host="${registry_host#https://}"
    registry_host="${registry_host#http://}"
    registry_host="${registry_host%/}"
    [[ -n "${registry_host}" ]] || {
      echo "publish-release: DEV_REGISTRY resolved empty" >&2
      exit 2
    }
    PUBLIC_BASE_URL="https://${registry_host}${PUBLISH_FILES_PATH}"
    ;;
  static_http)
    require_var PUBLISH_PUBLIC_BASE_URL
    require_var PUBLISH_STATIC_ROOT
    PUBLIC_BASE_URL="$(trim_trailing_slashes "${PUBLISH_PUBLIC_BASE_URL}")"
    case "${PUBLIC_BASE_URL}" in
      http://*|https://*) ;;
      *) echo "publish-release: PUBLISH_PUBLIC_BASE_URL must use http:// or https://" >&2; exit 2 ;;
    esac
    [[ "${PUBLISH_STATIC_ROOT}" == /* && "${PUBLISH_STATIC_ROOT}" != "/" ]] || {
      echo "publish-release: PUBLISH_STATIC_ROOT must be an absolute directory other than /" >&2
      exit 2
    }
    ;;
  *)
    echo "publish-release: PUBLISH_MODE must be appliance_files or static_http (got ${PUBLISH_MODE:-empty})" >&2
    exit 2
    ;;
esac
PATH_PREFIX="${PUBLISH_PATH_PREFIX}"

RELEASE_WORK_ROOT="$(cd "$(dirname "${RELEASE_WORK_ROOT}")" && pwd)/$(basename "${RELEASE_WORK_ROOT}")"
EXPORT_DIR="${RELEASE_WORK_ROOT}/export"
RELEASE_INDEX="${EXPORT_DIR}/release-index.yaml"
PUBLIC_KEY_FILE="${EXPORT_DIR}/release-signing.pub"
CHECKSUM_FILE="${EXPORT_DIR}/sha256sum.txt"
INSTALL_HELPER="${SCRIPT_DIR}/install-release.sh"
INSTALL_HELPER_PUBLISHED="install-release.sh"

if [[ ! -d "${EXPORT_DIR}" ]]; then
  echo "publish-release: export directory not found: ${EXPORT_DIR} (set RELEASE_WORK_ROOT)" >&2
  exit 1
fi

require_file "${RELEASE_INDEX}" "release index"
require_file "${PUBLIC_KEY_FILE}" "release signing public key"
require_file "${INSTALL_HELPER}" "install helper script"

RELEASE_INDEX_SELECTION="$(python3 - "${RELEASE_INDEX}" "${PRODUCT_VERSION}" <<'PY'
from pathlib import Path
import sys

try:
    import yaml  # type: ignore
except ImportError:
    yaml = None

text = Path(sys.argv[1]).read_text(encoding="utf-8")
packs = []
pack_ids = []
architecture = ""
if yaml is not None:
    data = yaml.safe_load(text) or {}
    architecture = str(data.get("architecture") or "").strip()
    for item in data.get("packs") or []:
        pack_ids.append(str((item or {}).get("id") or "").strip())
        name = str((item or {}).get("filename") or "").strip()
        if name:
            packs.append(name)
else:
    # Minimal fallback without PyYAML: read "filename:" lines under packs.
    in_packs = False
    for line in text.splitlines():
        if line.startswith("architecture:"):
            architecture = line.split(":", 1)[1].strip()
            continue
        if line.startswith("packs:"):
            in_packs = True
            continue
        if in_packs and line and not line.startswith(" ") and not line.startswith("\t"):
            break
        if in_packs and line.strip().startswith("- id:"):
            pack_ids.append(line.split("id:", 1)[1].strip())
        if in_packs and "filename:" in line:
            packs.append(line.split("filename:", 1)[1].strip())
if architecture not in {"amd64", "arm64"}:
    raise SystemExit("publish-release: release index must declare architecture amd64|arm64")
known = {"foundation", "app-stack", "provider-stack", "geo-stack", "storage-network", "deviceuser", "std-llm", "acc-llm", "open-webui"}
if not pack_ids or "foundation" not in pack_ids:
    raise SystemExit("publish-release: release index must include the mandatory foundation pack")
if any(pack not in known for pack in pack_ids) or len(pack_ids) != len(set(pack_ids)):
    raise SystemExit("publish-release: release index contains an unknown or duplicate delivery pack")
if len(packs) != len(pack_ids) or len(packs) != len(set(packs)) or any(not name for name in packs):
    raise SystemExit("publish-release: release index must provide one unique archive filename per delivery pack")
version = sys.argv[2]
for name, pack_id in zip(packs, pack_ids):
    if name != f"appliance-{version}-{pack_id}-{architecture}.tar.gz":
        raise SystemExit(f"publish-release: archive filename does not match the version, pack and architecture: {name}")
print(architecture)
print("\n".join(packs))
PY
)"
RELEASE_ARCH="${RELEASE_INDEX_SELECTION%%$'\n'*}"
PACK_FILENAMES=()
while IFS= read -r pack_filename; do
  [[ -n "${pack_filename}" ]] || continue
  PACK_FILENAMES+=("${pack_filename}")
done <<<"${RELEASE_INDEX_SELECTION#*$'\n'}"

RELEASE_FILE_PAYLOADS=()
for pack_file in "${PACK_FILENAMES[@]}"; do
  require_file "${EXPORT_DIR}/${pack_file}" "pack archive ${pack_file}"
  RELEASE_FILE_PAYLOADS+=("${EXPORT_DIR}/${pack_file}")
done
RELEASE_FILE_PAYLOADS+=("${RELEASE_INDEX}" "${PUBLIC_KEY_FILE}")

CHECKSUM_TARGETS=()
for payload in "${RELEASE_FILE_PAYLOADS[@]}"; do
  CHECKSUM_TARGETS+=("$(basename "${payload}")")
done
if command -v shasum >/dev/null 2>&1; then
  (
    cd "${EXPORT_DIR}"
    shasum -a 256 "${CHECKSUM_TARGETS[@]}"
  ) > "${CHECKSUM_FILE}"
else
  (
    cd "${EXPORT_DIR}"
    sha256sum "${CHECKSUM_TARGETS[@]}"
  ) > "${CHECKSUM_FILE}"
fi

stamp_helper() {
  local src="$1" dest="$2"
  python3 - "${src}" "${dest}" "${PRODUCT_VERSION}" "${PATH_PREFIX}" "${PUBLIC_BASE_URL}" <<'PY'
from pathlib import Path
import sys

src, dest, version, path_prefix, base_url = sys.argv[1:6]
text = Path(src).read_text(encoding="utf-8")

def stamp(text: str, name: str, value: str) -> str:
    needle = f'{name}=""'
    if needle not in text:
        raise SystemExit(f"publish-release: stamp target {name}=\"\" not found in helper")
    return text.replace(needle, f'{name}="{value}"', 1)

text = stamp(text, "PRODUCT_VERSION_EMBEDDED", version)
text = stamp(text, "PATH_PREFIX_EMBEDDED", path_prefix)
text = stamp(text, "BASE_URL_EMBEDDED", base_url)
Path(dest).write_text(text, encoding="utf-8")
PY
  chmod +x "${dest}"
  if ! grep -q "PRODUCT_VERSION_EMBEDDED=\"${PRODUCT_VERSION}\"" "${dest}"; then
    echo "publish-release: failed to stamp PRODUCT_VERSION_EMBEDDED into ${dest}" >&2
    exit 1
  fi
  if ! grep -q "PATH_PREFIX_EMBEDDED=\"${PATH_PREFIX}\"" "${dest}"; then
    echo "publish-release: failed to stamp PATH_PREFIX_EMBEDDED into ${dest}" >&2
    exit 1
  fi
  if ! grep -Fq "BASE_URL_EMBEDDED=\"${PUBLIC_BASE_URL}\"" "${dest}"; then
    echo "publish-release: failed to stamp BASE_URL_EMBEDDED into ${dest}" >&2
    exit 1
  fi
}

curl_upload_file() {
  local src="$1"
  local url="$2"
  local -a curl_args=(-sS -X POST)
  local http_code body
  local tls_verify="${DEV_REGISTRY_TLS_VERIFY:-true}"
  case "$(printf '%s' "${tls_verify}" | tr '[:upper:]' '[:lower:]')" in
    0|false|no|off)
      curl_args+=(-k)
      ;;
  esac
  if [[ -n "${PUBLISH_CACERT:-}" ]]; then
    curl_args+=(--cacert "${PUBLISH_CACERT}")
  fi
  body="$(mktemp)"
  # Stream with -T. Do not use --data-binary @file: curl loads the whole
  # payload into memory and OOMs on multi-GB appliance bundles.
  http_code="$(
    curl "${curl_args[@]}" \
      -o "${body}" -w "%{http_code}" \
      -H "Authorization: Bearer ${DEV_REGISTRY_TOKEN}" \
      -H "Content-Type: application/octet-stream" \
      -T "${src}" \
      "${url}"
  )"
  if [[ "${http_code}" != 200 && "${http_code}" != 201 ]]; then
    echo "publish-release: upload failed http=${http_code} src=${src} url=${url}" >&2
    if [[ -s "${body}" ]]; then
      head -c 512 "${body}" >&2 || true
      echo >&2
    fi
    rm -f "${body}"
    return 22
  fi
  cat "${body}"
  rm -f "${body}"
}

upload_payloads_to_api_dir() {
  local remote_dir="$1"
  local payload=""
  for payload in "${RELEASE_PAYLOADS[@]}"; do
    curl_upload_file "${payload}" "${remote_dir}/$(basename "${payload}")" >/dev/null
  done
}

copy_payloads_to_static_dir() {
  local destination="$1"
  local payload=""
  install -d -m 0755 "${destination}"
  for payload in "${RELEASE_PAYLOADS[@]}"; do
    if [[ "$(basename "${payload}")" == "${INSTALL_HELPER_PUBLISHED}" ]]; then
      install -m 0755 "${payload}" "${destination}/$(basename "${payload}")"
    else
      install -m 0644 "${payload}" "${destination}/$(basename "${payload}")"
    fi
  done
}

PUBLIC_BASE_URL="$(trim_trailing_slashes "${PUBLIC_BASE_URL}")"
PUBLISH_STAGE_DIR="$(mktemp -d "${EXPORT_DIR}/.publish-stage.XXXXXX")"
trap 'rm -rf "${PUBLISH_STAGE_DIR}"' EXIT
PUBLISHED_INSTALL_HELPER="${PUBLISH_STAGE_DIR}/${INSTALL_HELPER_PUBLISHED}"
stamp_helper "${INSTALL_HELPER}" "${PUBLISHED_INSTALL_HELPER}"
RELEASE_FILE_PAYLOADS+=(
  "${CHECKSUM_FILE}"
)
RELEASE_PAYLOADS=(
  "${RELEASE_FILE_PAYLOADS[@]}"
  "${PUBLISHED_INSTALL_HELPER}"
)

VERSION_PATH="${PATH_PREFIX}/${PRODUCT_VERSION}/${RELEASE_ARCH}"
LATEST_PATH="${PATH_PREFIX}/latest/${RELEASE_ARCH}"
REMOTE_VERSION_DIR="${PUBLIC_BASE_URL}/${VERSION_PATH}"
if [[ "${PUBLISH_MODE}" == "appliance_files" ]]; then
  upload_payloads_to_api_dir "${REMOTE_VERSION_DIR}"
  if [[ "${LATEST_ALIAS}" == "1" ]]; then
    upload_payloads_to_api_dir "${PUBLIC_BASE_URL}/${LATEST_PATH}"
  fi
  echo "published release files via appliance file API:"
else
  STATIC_ROOT="$(trim_trailing_slashes "${PUBLISH_STATIC_ROOT}")"
  copy_payloads_to_static_dir "${STATIC_ROOT}/${VERSION_PATH}"
  if [[ "${LATEST_ALIAS}" == "1" ]]; then
    copy_payloads_to_static_dir "${STATIC_ROOT}/${LATEST_PATH}"
  fi
  echo "published release files to static HTTP document root ${STATIC_ROOT}:"
fi
for payload in "${RELEASE_FILE_PAYLOADS[@]}"; do
  echo "  ${REMOTE_VERSION_DIR}/$(basename "${payload}")"
done
echo
echo "published embedded-etcd coordinator helper:"
echo "  ${REMOTE_VERSION_DIR}/${INSTALL_HELPER_PUBLISHED}"
echo
echo "Do not run this helper directly. Configure this published"
echo "location as the release runner's bundle store, then run the signed"
echo "embedded-etcd stage/finalize coordinator against either one or three targets."
