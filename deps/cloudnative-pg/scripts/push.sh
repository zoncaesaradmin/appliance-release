#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO_ROOT="$(cd "${ROOT}/../.." && pwd)"
source "${REPO_ROOT}/scripts/deps-common.sh"
source "${REPO_ROOT}/scripts/lib/target-arch.sh"
source "${ROOT}/pins.env"
target_arch_resolve
[[ "$(cat "${ROOT}/.staging/local-ref")" == "${TARGET_ARCH}" ]] || { echo 'cloudnative-pg: build the requested architecture first' >&2; exit 1; }
archive="${ROOT}/.staging/cloudnative-pg-${CNPG_CHART_VERSION}.tgz"
printf '%s  %s\n' "${CNPG_CHART_SHA256}" "${archive}" | sha256sum -c -
deps_push_oci "localhost/build-cache/cnpg-operator:${CNPG_VERSION}-${TARGET_ARCH}" "$(deps_build_cache_ref cnpg-operator "${CNPG_VERSION}-${TARGET_ARCH}")"
deps_push_oci "localhost/build-cache/cnpg-postgis:${CNPG_POSTGIS_TAG}-${TARGET_ARCH}" "$(deps_build_cache_ref cnpg-postgis "${CNPG_POSTGIS_TAG}-${TARGET_ARCH}")"
deps_files_upload "${archive}" "cloudnative-pg/${CNPG_CHART_VERSION}/cloudnative-pg-${CNPG_CHART_VERSION}.tgz"
