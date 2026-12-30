#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
source "${REPO_ROOT}/scripts/deps-common.sh"
source "${REPO_ROOT}/scripts/lib/target-arch.sh"
source "${ROOT}/pins.env"
target_arch_resolve
case "${TARGET_ARCH}" in
  amd64) expected="${KUBE_VIP_DIGEST_AMD64}" ;;
  arm64) expected="${KUBE_VIP_DIGEST_ARM64}" ;;
esac
archive="${ROOT}/.staging/kube-vip-${TARGET_ARCH}.tar"
deps_export_pinned_oci_archive "${UPSTREAM_IMAGE}" "${TARGET_ARCH}" "${archive}" registry.local/kube-vip:bundled
deps_verify_pinned_oci_archive "${archive}" "${expected}"
