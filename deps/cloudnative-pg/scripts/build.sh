#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "${ROOT}/../.." && pwd)"
source "${REPO_ROOT}/scripts/deps-common.sh"
source "${REPO_ROOT}/scripts/lib/target-arch.sh"
source "${ROOT}/pins.env"
target_arch_resolve
mkdir -p "${ROOT}/.staging"
operator="localhost/build-cache/cnpg-operator:${CNPG_VERSION}-${TARGET_ARCH}"
operand="localhost/build-cache/cnpg-postgis:${CNPG_POSTGIS_TAG}-${TARGET_ARCH}"
deps_mirror_oci "${CNPG_OPERATOR_IMAGE}" "${operator}" "" "${TARGET_ARCH}"
deps_mirror_oci "${CNPG_POSTGIS_IMAGE}" "${operand}" "" "${TARGET_ARCH}"
archive="${ROOT}/.staging/cloudnative-pg-${CNPG_CHART_VERSION}.tgz"
curl -fsSL "${CNPG_CHART_URL}" -o "${archive}"
printf '%s  %s\n' "${CNPG_CHART_SHA256}" "${archive}" | sha256sum -c -
printf '%s\n' "${TARGET_ARCH}" > "${ROOT}/.staging/local-ref"
