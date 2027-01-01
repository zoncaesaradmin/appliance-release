#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "${ROOT}/pins.env"
if [[ $# -ne 2 ]]; then echo 'usage: build-archive.sh OCI_ARCHIVE REFERENCE_FILE' >&2; exit 2; fi
case "${TARGET_ARCH:-}" in
  amd64) expected="${MINIO_OCI_DIGEST_AMD64}" archive_sha="${MINIO_ARCHIVE_SHA256_AMD64}" ;;
  arm64) expected="${MINIO_OCI_DIGEST_ARM64}" archive_sha="${MINIO_ARCHIVE_SHA256_ARM64}" ;;
  *) echo 'blob-storage: TARGET_ARCH must be amd64 or arm64' >&2; exit 2 ;;
esac
scratch="$(mktemp -d)"
trap 'rm -rf -- "${scratch}"' EXIT
curl -fsSL --retry 2 "${MINIO_SOURCE_URL}" -o "${scratch}/upstream.tar.gz"
bash "${ROOT}/scripts/build-binary.sh" "${scratch}/minio" "${scratch}/upstream.tar.gz"
python3 "${ROOT}/scripts/assemble-oci.py" "${scratch}/minio" "${scratch}/upstream.tar.gz" "${ROOT}" "${TARGET_ARCH}" "${MINIO_RELEASE}" "${MINIO_PATCH_COMMIT_ID}" "${scratch}/image.tar" "${scratch}/image.reference"
python3 - "${scratch}/image.tar" "${archive_sha}" <<'PY'
import hashlib, sys
with open(sys.argv[1], 'rb') as stream:
    value = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b''):
        value.update(block)
if value.hexdigest() != sys.argv[2]:
    raise SystemExit(f'blob-storage: patched OCI archive is not the reviewed artifact: {value.hexdigest()}')
PY
[[ "$(cat "${scratch}/image.reference")" == "registry.local/blob-storage@${expected}" ]] || { echo 'blob-storage: reviewed OCI manifest digest mismatch' >&2; exit 1; }
mkdir -p "$(dirname "$1")" "$(dirname "$2")"
mv "${scratch}/image.tar" "$1"
mv "${scratch}/image.reference" "$2"
