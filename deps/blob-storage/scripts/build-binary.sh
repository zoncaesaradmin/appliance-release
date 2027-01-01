#!/usr/bin/env bash
# Build the exact reviewed MinIO source patch. Used by both seed and online
# packaging. The optional archive is the pinned corresponding source tarball.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "${ROOT}/pins.env"
if [[ $# -ne 2 ]]; then echo 'usage: build-binary.sh OUT SOURCE_ARCHIVE' >&2; exit 2; fi
OUT="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
SOURCE="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
case "${TARGET_ARCH:-}" in
  amd64) expected="${MINIO_SHA256_AMD64}" ;;
  arm64) expected="${MINIO_SHA256_ARM64}" ;;
  *) echo 'blob-storage: TARGET_ARCH must be amd64 or arm64' >&2; exit 2 ;;
esac
patch_file="${ROOT}/patches/0001-dry-run-preserve-dangling.patch"
# Python validates bytes without relying on BSD versus GNU sha256sum.
python3 - "${SOURCE}" "${MINIO_SOURCE_SHA256}" "${patch_file}" "${MINIO_PATCH_SHA256}" <<'PY'
import hashlib, pathlib, sys
for path, expected in zip(sys.argv[1::2], sys.argv[2::2]):
    with pathlib.Path(path).open('rb') as stream:
        digest = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
        actual = digest.hexdigest()
    if actual != expected:
        raise SystemExit(f'blob-storage: checksum mismatch: {path}')
PY
scratch="$(mktemp -d)"
trap 'rm -rf -- "${scratch}"' EXIT
mkdir "${scratch}/src"
tar -xzf "${SOURCE}" -C "${scratch}/src" --strip-components=1
cd "${scratch}/src"
patch -p1 -F 0 -t < "${patch_file}"
ldflags="-s -w -buildid= -X github.com/minio/minio/cmd.Version=${MINIO_UPSTREAM_VERSION} -X github.com/minio/minio/cmd.ReleaseTag=${MINIO_RELEASE} -X github.com/minio/minio/cmd.CommitID=${MINIO_PATCH_COMMIT_ID} -X github.com/minio/minio/cmd.ShortCommitID=${MINIO_PATCH_COMMIT_ID:0:12} -X github.com/minio/minio/cmd.CopyrightYear=2025"
# Pin the Go compiler and module checksums. Seed preparation and online builds
# fetch public Go tooling/dependencies; offline packaging reads the exact
# seeded OCI archive and never invokes this builder.
GOENV=off GOWORK=off CGO_ENABLED=0 GOTOOLCHAIN="go${MINIO_GO_VERSION}" GOOS=linux GOARCH="${TARGET_ARCH}" \
  GOAMD64=v1 GOARM64=v8.0 GOFLAGS='' GOPROXY=https://proxy.golang.org,direct GOSUMDB=sum.golang.org GOPRIVATE='' GONOSUMDB='' GOINSECURE='' \
  go build -mod=readonly -tags kqueue -trimpath -buildvcs=false -ldflags "${ldflags}" -o "${OUT}" .
python3 - "${OUT}" "${expected}" <<'PY'
import hashlib, pathlib, sys
with pathlib.Path(sys.argv[1]).open('rb') as stream:
    digest = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b''):
        digest.update(block)
    actual = digest.hexdigest()
if actual != sys.argv[2]:
    raise SystemExit(f'blob-storage: patched binary is not the reviewed build: {actual}')
PY
