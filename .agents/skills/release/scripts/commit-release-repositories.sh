#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == --help ]]; then
  echo 'usage: commit-release-repositories.sh WORKSPACE RELEASE_BRANCH MESSAGE [UPDATE_UI_PIN]'
  exit 0
fi

workspace=${1:?workspace is required}
release_branch=${2:?release branch is required}
message=${3:?commit message is required}
update_ui_pin=${4:-false}
repos=(appliance-code appliance-ctl appliance-ui appliance-release)
release_dir="${workspace}/appliance-release"

fail() {
  printf 'release commit: %s\n' "$*" >&2
  exit 1
}

check_paths() {
  local path
  while IFS= read -r -d '' path; do
    case "${path##*/}" in
      .env.example|.env.sample|.env.template) ;;
      .env|.env.*|*.pem|*.key|*.p12|*.pfx|*.token|id_rsa|id_ed25519|credentials.json|service-account.json|secrets.json)
        fail "${1##*/} has a likely secret among its pending paths: ${path}"
        ;;
    esac
  done
}

for name in "${repos[@]}"; do
  repo="${workspace}/${name}"
  [[ -d "${repo}/.git" || -f "${repo}/.git" ]] || fail "missing Git checkout: ${repo}"
  branch="$(git -C "${repo}" symbolic-ref --quiet --short HEAD)" || fail "${name} needs a local branch"
  if [[ "${name}" != appliance-ui ]]; then
    expected=main
    if [[ "${name}" == appliance-release ]]; then expected="${release_branch}"; fi
    [[ "${branch}" == "${expected}" ]] || fail "${name} must be on ${expected} (current branch ${branch})"
    git -C "${repo}" remote get-url origin >/dev/null || fail "${name} needs an origin remote"
    if git -C "${repo}" show-ref --verify --quiet "refs/remotes/origin/${branch}"; then
      git -C "${repo}" merge-base --is-ancestor "refs/remotes/origin/${branch}" HEAD ||
        fail "${name} must include origin/${branch} before a release"
    fi
    make --no-print-directory -C "${repo}" clean
  fi
  git -C "${repo}" diff --check
  git -C "${repo}" diff --cached --check
  check_paths "${repo}" < <(git -C "${repo}" status --porcelain -z --untracked-files=all --no-renames |
    while IFS= read -r -d '' entry; do printf '%s\0' "${entry:3}"; done)
done

for name in "${repos[@]}"; do
  repo="${workspace}/${name}"
  if [[ "${name}" == appliance-release && "${update_ui_pin}" == true ]]; then
    source "${release_dir}/configs/signed-sources.env"
    ui_dir="${workspace}/appliance-ui"
    code_dir="${workspace}/appliance-code"
    revision="$(git -C "${ui_dir}" rev-parse HEAD)"
    [[ "$(git -C "${ui_dir}" show HEAD:openapi/PLATFORM_REVISION)" == "${PLATFORM_GIT_REVISION}" ]] ||
      fail 'the selected UI commit was generated for a different platform revision'
    ui_contract="$(git -C "${ui_dir}" rev-parse HEAD:public/api-contract-v1.json)"
    platform_contract="$(git -C "${code_dir}" rev-parse "${PLATFORM_GIT_REVISION}:services/controlplane-ui/public/api-contract-v1.json")"
    [[ "${ui_contract}" == "${platform_contract}" ]] || fail 'the selected UI commit has a different API contract'
    if [[ "${revision}" != "${UI_GIT_REVISION}" ]]; then
      python3 - "${repo}/configs/signed-sources.env" "${revision}" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
text, count = re.subn(r"^UI_GIT_REVISION=[0-9a-f]{40}$", "UI_GIT_REVISION=" + sys.argv[2],
                      path.read_text(), flags=re.MULTILINE)
if count != 1:
    sys.exit("release commit: expected one UI_GIT_REVISION")
path.write_text(text)
PY
    fi
  fi
  if [[ -n "$(git -C "${repo}" status --porcelain)" ]]; then
    git -C "${repo}" add -A
    git -C "${repo}" diff --cached --check
    git -C "${repo}" commit -m "${message}"
  fi
  printf '%s %s\n' "${name}" "$(git -C "${repo}" rev-parse HEAD)"
done

# The internal UI route is a Git checkout transferred to the build host.
# Only the repositories already published by this workflow use Git origin.
for name in appliance-code appliance-ctl appliance-release; do
  repo="${workspace}/${name}"
  branch="$(git -C "${repo}" symbolic-ref --short HEAD)"
  published="$(git -C "${repo}" rev-parse --verify --quiet "refs/remotes/origin/${branch}" || true)"
  if [[ "${published}" == "$(git -C "${repo}" rev-parse HEAD)" ]]; then
    continue
  fi
  git -C "${repo}" push origin "HEAD:refs/heads/${branch}"
done
