#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib/pinned-source.sh"

temp="$(mktemp -d)"
trap 'rm -rf -- "${temp}"' EXIT
repo="${temp}/source checkout"
dest="${temp}/build checkout"
git init -q "${repo}"
printf 'reviewed\n' > "${repo}/asset"
git -C "${repo}" add asset
git -C "${repo}" -c user.name=Verifier -c user.email=verifier@example.test commit -qm 'Review source'
revision="$(git -C "${repo}" rev-parse HEAD)"
printf 'later commit\n' > "${repo}/asset"
git -C "${repo}" add asset
git -C "${repo}" -c user.name=Verifier -c user.email=verifier@example.test commit -qm 'Later source'
printf 'local edit\n' > "${repo}/asset"

stage_pinned_source "${repo}" "${revision}" "${dest}" >/dev/null
[[ "$(cat "${dest}/asset")" == reviewed ]]
[[ "$(git -C "${dest}" rev-parse HEAD)" == "${revision}" ]]
if stage_pinned_source "${repo}" "$(printf '%040d' 0)" "${dest}" >/dev/null 2>&1; then
  echo 'Unavailable pin was accepted.' >&2
  exit 1
fi
[[ "$(cat "${dest}/asset")" == reviewed ]]
[[ "$(cat "${repo}/asset")" == 'local edit' ]]
