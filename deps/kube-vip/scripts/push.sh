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
deps_verify_pinned_oci_archive "${archive}" "${expected}"
deps_files_upload "${archive}" "kube-vip/${KUBE_VIP_VERSION}/${TARGET_ARCH}/kube-vip-image.tar"
