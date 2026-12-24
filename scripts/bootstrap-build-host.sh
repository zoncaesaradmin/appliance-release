#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
usage: bootstrap-build-host.sh

One-time interactive host bootstrap for appliance-code's dev-container flow.

Run this once on each Linux build machine before using:
  bash ./scripts/build-full-bundle.sh

Required environment (unified DEV_* tooling identity):
  DEV_REGISTRY / DEV_IMAGE_REPO / DEV_REGISTRY_USER / DEV_REGISTRY_TOKEN
  Optional: DEV_IMAGE_NAME (default dev-build), DEV_IMAGE_TAG (default latest),
            DEV_REGISTRY_TLS_VERIFY (default true)

Optional environment:
  CODE_REPO_SOURCE        Source repo/URL for appliance-code
  RELEASE_WORK_ROOT        Build root. Default: ${TMPDIR:-/tmp}/appliance-build

Example:
  export DEV_REGISTRY=ghcr.io
  export DEV_IMAGE_REPO=zoncaesaradmin/development-container
  export DEV_REGISTRY_USER=myuser
  export DEV_REGISTRY_TOKEN=xxxxxxxx
  bash ./scripts/bootstrap-build-host.sh
EOF
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
  exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DEFAULTS_FILE="${RELEASE_REPO_DIR}/configs/product-bundle.ci.env"

USER_CODE_REPO_SOURCE="${CODE_REPO_SOURCE-}"
USER_RELEASE_WORK_ROOT="${RELEASE_WORK_ROOT-}"

set -a
# shellcheck disable=SC1090
source "${DEFAULTS_FILE}"
set +a
source "${RELEASE_REPO_DIR}/configs/signed-sources.env"
source "${SCRIPT_DIR}/lib/pinned-source.sh"

RELEASE_WORK_ROOT="${USER_RELEASE_WORK_ROOT:-${TMPDIR:-/tmp}/appliance-build}"
CODE_REPO_SOURCE="${USER_CODE_REPO_SOURCE:-${RELEASE_WORK_ROOT}/sources/appliance-code}"

REPOS_DIR="${RELEASE_WORK_ROOT}/repos"
CODE_REPO_DIR="${REPOS_DIR}/appliance-code"

require_var() {
  local name="$1"
  if [[ -z "${!name:-}" ]]; then
    echo "bootstrap-build-host: ${name} is required" >&2
    usage >&2
    exit 2
  fi
}

require_var CODE_REPO_SOURCE
require_var DEV_REGISTRY
require_var DEV_IMAGE_REPO
require_var DEV_REGISTRY_USER
require_var DEV_REGISTRY_TOKEN
DEV_IMAGE_NAME="${DEV_IMAGE_NAME:-dev-build}"
DEV_IMAGE_TAG="${DEV_IMAGE_TAG:-latest}"
DEV_REGISTRY_TLS_VERIFY="${DEV_REGISTRY_TLS_VERIFY:-true}"
export DEV_REGISTRY DEV_IMAGE_REPO DEV_IMAGE_NAME DEV_IMAGE_TAG
export DEV_REGISTRY_USER DEV_REGISTRY_TOKEN DEV_REGISTRY_TLS_VERIFY

mkdir -p "${REPOS_DIR}"
stage_pinned_source "${CODE_REPO_SOURCE}" "${PLATFORM_GIT_REVISION}" "${CODE_REPO_DIR}"

echo "bootstrap-build-host: using appliance-code at:"
echo "  ${CODE_REPO_DIR}"
echo "bootstrap-build-host: running one-time host bootstrap commands"

DEV_REGISTRY_AUTH_FILE="${DEV_REGISTRY_AUTH_FILE:-${HOME}/.config/containers/auth.json}"
export DEV_REGISTRY_AUTH_FILE
mkdir -p "$(dirname "${DEV_REGISTRY_AUTH_FILE}")"
(
  umask 077
  printf '%s\n' "${DEV_REGISTRY_TOKEN}" | podman login --tls-verify="${DEV_REGISTRY_TLS_VERIFY}" \
    --authfile "${DEV_REGISTRY_AUTH_FILE}" --username "${DEV_REGISTRY_USER}" --password-stdin \
    "${DEV_REGISTRY_HOST:-${DEV_REGISTRY}}"
)
make -C "${CODE_REPO_DIR}" dev-sudo-setup

echo
echo "bootstrap-build-host: host bootstrap completed"
echo "bootstrap-build-host: next step:"
echo "  bash ${RELEASE_REPO_DIR}/scripts/build-full-bundle.sh"
