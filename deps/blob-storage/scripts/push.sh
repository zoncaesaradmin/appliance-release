#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "${ROOT}/../.." && pwd)"
source "${REPO_ROOT}/scripts/deps-common.sh"
source "${REPO_ROOT}/scripts/lib/target-arch.sh"
source "${ROOT}/pins.env"
target_arch_resolve
case "${TARGET_ARCH}" in
  amd64) expected="${MINIO_OCI_DIGEST_AMD64}" archive_sha="${MINIO_ARCHIVE_SHA256_AMD64}" ;;
  arm64) expected="${MINIO_OCI_DIGEST_ARM64}" archive_sha="${MINIO_ARCHIVE_SHA256_ARM64}" ;;
esac
archive="${ROOT}/.staging/blob-storage-${TARGET_ARCH}.tar"
deps_verify_pinned_oci_archive "${archive}" "${expected}"
python3 - "${archive}" "${archive_sha}" <<'PY'
import hashlib, sys
with open(sys.argv[1], 'rb') as stream:
    value = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b''):
        value.update(block)
if value.hexdigest() != sys.argv[2]:
    raise SystemExit('blob-storage: seed archive checksum mismatch')
PY
deps_files_upload "${archive}" "blob-storage/${MINIO_RELEASE}/${TARGET_ARCH}/blob-storage-image.tar"
