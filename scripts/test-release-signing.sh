#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == --help ]]; then
  echo 'usage: test-release-signing.sh'
  exit 0
fi

scripts="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
temp="$(mktemp -d)"
trap 'rm -rf -- "${temp}"' EXIT
temp="$(cd "${temp}" && pwd -P)"
keys="${temp}/reviewed keys"
mkdir "${keys}"
umask 077
openssl genpkey -algorithm Ed25519 -out "${keys}/release-signing.key"
openssl pkey -in "${keys}/release-signing.key" -pubout -out "${keys}/release-signing.pub"
printf '#!/usr/bin/env bash\nexit 0\n' > "${temp}/test-executable"
chmod 0700 "${temp}/test-executable"

init_workspace() {
  TARGET_ARCH=amd64 RELEASE_SIGNING_KEY_DIR="${keys}" bash "${scripts}/init-bundle-workspace.sh" \
    --workdir "$1" --zonctl-binary "${temp}/test-executable" --helm-binary "${temp}/test-executable" >"${temp}/output" 2>&1
}

for workdir in "${temp}/first" "${temp}/second"; do
  init_workspace "${workdir}" || { cat "${temp}/output" >&2; exit 1; }
  cmp "${keys}/release-signing.pub" "${workdir}/keys/release-signing.pub"
  [[ ! -e "${workdir}/keys/release-signing.key" ]]
  python3 - "${workdir}" "${keys}/release-signing.key" <<'PY'
import json
from pathlib import Path
import sys

for config in Path(sys.argv[1]).glob("bundle-assembly.*.json"):
    assert json.loads(config.read_text())["signingPrivateKeyPath"] == sys.argv[2], config
PY
done

# A key in the workspace would be lost when the build clears its outputs.
if init_workspace "${temp}"; then
  echo 'Accepted a signing key inside the workspace' >&2
  exit 1
fi
grep -Fq 'outside the release workspace' "${temp}/output"

if SUPPORTED_UPGRADE_SOURCES='' RELEASE_SIGNING_KEY_DIR="${keys}" \
   RELEASE_WORK_ROOT="${temp}/build" TARGET_ARCH=amd64 OFFLINE_BUILD=0 \
   bash "${scripts}/build-full-bundle.sh" >"${temp}/output" 2>&1; then
  echo 'Accepted a signing key without an explicit upgrade source' >&2
  exit 1
fi
grep -Fq 'requires explicit SUPPORTED_UPGRADE_SOURCES' "${temp}/output"

mv "${keys}/release-signing.pub" "${temp}/expected.pub"
if init_workspace "${temp}/missing"; then
  echo 'Used a replacement key when the configured pair was incomplete' >&2
  exit 1
fi
[[ ! -e "${temp}/missing/keys/release-signing.key" ]]
openssl genpkey -algorithm Ed25519 -out "${temp}/another.key"
openssl pkey -in "${temp}/another.key" -pubout -out "${keys}/release-signing.pub"
if init_workspace "${temp}/mismatch"; then
  echo 'Accepted a mismatched signing key pair' >&2
  exit 1
fi
grep -Fq 'keys must be readable and match' "${temp}/output"
