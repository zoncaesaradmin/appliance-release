#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "${ROOT}/../.." && pwd)"
source "${REPO_ROOT}/scripts/deps-common.sh"
source "${REPO_ROOT}/scripts/lib/target-arch.sh"
target_arch_resolve
# Cross-compile with the pinned Go compiler. On a host without Go use the
# native-architecture tooling container, not a foreign-architecture build VM.
if ! command -v go >/dev/null 2>&1; then
  target="${TARGET_ARCH}"
  TARGET_ARCH="$(deps_host_arch)" bash "${REPO_ROOT}/scripts/run-in-dev-build.sh" env TARGET_ARCH="${target}" bash /workspace/deps/blob-storage/scripts/build.sh
  exit
fi
mkdir -p "${ROOT}/.staging"
bash "${ROOT}/scripts/build-archive.sh" "${ROOT}/.staging/blob-storage-${TARGET_ARCH}.tar" "${ROOT}/.staging/blob-storage-${TARGET_ARCH}.reference"
