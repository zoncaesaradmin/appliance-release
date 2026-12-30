#!/usr/bin/env bash
set -euo pipefail

if [[ "${1:-}" == --help ]]; then
  echo 'usage: commit-release-repositories.sh WORKSPACE RELEASE_BRANCH MESSAGE [UPDATE_SOURCE_PINS]'
  exit 0
fi

workspace=${1:?workspace is required}
release_branch=${2:?release branch is required}
message=${3:?commit message is required}
update_source_pins=${4:-true}
repos=(appliance-code appliance-ctl appliance-ui appliance-release)
active_run_dir="${RELEASE_SOURCE_RUN_DIR:-}"
if [[ -n "$active_run_dir" ]]; then
  active_run_dir="$(cd "$active_run_dir" && pwd -P)"
fi

fail() {
  printf 'release commit: %s\n' "$*" >&2
  exit 1
}

is_known_vendored_fixture() {
  local repo="$1" path="$2"
  # minio-go/v7 v7.0.90 ships a credential-process example with dummy values.
  # Allow only the exact upstream file so modified credentials still fail.
  [[ "${repo##*/}" == appliance-ctl &&
    "$path" == vendor/github.com/minio/minio-go/v7/pkg/credentials/credentials.json &&
    -f "$repo/$path" && ! -L "$repo/$path" ]] || return 1
  python3 - "$repo/$path" <<'PYCODE'
import hashlib
from pathlib import Path
import sys

digest = hashlib.sha256(Path(sys.argv[1]).read_bytes()).hexdigest()
sys.exit(digest != "dfaa21c7caa1017b92db202830224dc645fc908766deabaf9586b5018927ea8c")
PYCODE
}

check_whitespace() {
  local repo="$1"
  shift
  # The Go dependency tree preserves upstream files byte-for-byte. Enforce
  # whitespace on owned sources, while secret-path checks still cover vendor.
  if [[ "${repo##*/}" == appliance-ctl ]]; then
    git -C "$repo" diff "$@" --check -- . ':(exclude)vendor/**'
  else
    git -C "$repo" diff "$@" --check
  fi
}

check_paths() {
  local path
  while IFS= read -r -d '' path; do
    case "${path##*/}" in
      .env.example|.env.sample|.env.template) ;;
      .env|.env.*|*.pem|*.key|*.p12|*.pfx|*.token|id_rsa|id_ed25519|credentials.json|service-account.json|secrets.json)
        if is_known_vendored_fixture "$1" "$path"; then continue; fi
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
  fi
  git -C "${repo}" remote get-url origin >/dev/null || fail "${name} needs an origin remote"
  if git -C "${repo}" show-ref --verify --quiet "refs/remotes/origin/${branch}"; then
    git -C "${repo}" merge-base --is-ancestor "refs/remotes/origin/${branch}" HEAD ||
      fail "${name} must include origin/${branch} before a release"
  fi
  # Preserve the direct runner's existing evidence, even for a report
  # directory explicitly placed in one of the product checkouts.
  if [[ "$active_run_dir/" == "$(cd "$repo" && pwd -P)/"* ]]; then
    git -C "$repo" check-ignore -q -- "$active_run_dir/" ||
      fail "report directory $active_run_dir must be outside the checkout or Git-ignored before automatic commits"
  elif [[ "${name}" != appliance-ui ]]; then
    make --no-print-directory -C "${repo}" clean
  fi
  check_whitespace "${repo}"
  check_whitespace "${repo}" --cached
  check_paths "${repo}" < <(git -C "${repo}" status --porcelain -z --untracked-files=all --no-renames |
    while IFS= read -r -d '' entry; do printf '%s\0' "${entry:3}"; done)
done

# Import reviewed generated artifacts only when they differ. In the common
# case the product commit merely advances and the checked-in UI already has
# its matching contract, so pairing needs no npm installation or regeneration.
sync_ui_contract() (
  local code_dir="$1" ui_dir="$2" revision="$3" stage
  stage="$(mktemp -d "${TMPDIR:-/tmp}/release-ui-contract.XXXXXX")"
  trap 'rm -rf -- "$stage"' EXIT
  git -C "$code_dir" archive "$revision" docs/openapi/control-plane-v1.yaml \
    docs/openapi/public docs/openapi/provider-settings-schema.generated.mjs | tar -xf - -C "$stage"
  local contract="$stage/docs/openapi"
  contract_matches() {
    cmp -s "$contract/control-plane-v1.yaml" "$ui_dir/openapi/control-plane-v1.yaml" &&
      cmp -s "$contract/public/api-contract-v1.json" "$ui_dir/public/api-contract-v1.json" &&
      diff -qr "$contract/public/api-contracts/v1" "$ui_dir/public/api-contracts/v1" >/dev/null &&
      cmp -s "$contract/provider-settings-schema.generated.mjs" "$ui_dir/src/workspaces/provider/api/provider-settings-schema.generated.mjs"
  }
  if ! contract_matches; then
    echo "release commit: importing UI contract for platform $revision"
    if [[ ! -x "$ui_dir/node_modules/.bin/openapi-typescript" ]]; then
      (cd "$ui_dir" && npm ci)
    fi
    (cd "$ui_dir" && bash scripts/import-platform-contract.sh "$code_dir" "$revision")
  fi
  contract_matches || fail "UI generated contract does not match platform $revision"
  printf '%s\n' "$revision" > "$ui_dir/openapi/PLATFORM_REVISION"
)

code_dir="${workspace}/appliance-code"
ui_dir="${workspace}/appliance-ui"
for name in "${repos[@]}"; do
  repo="${workspace}/${name}"
  if [[ "${update_source_pins}" == true ]]; then
    if [[ "$name" == appliance-ui ]]; then
      sync_ui_contract "$code_dir" "$ui_dir" "$(git -C "$code_dir" rev-parse HEAD)"
    elif [[ "$name" == appliance-release ]]; then
      platform_revision="$(git -C "$code_dir" rev-parse HEAD)"
      ui_revision="$(git -C "$ui_dir" rev-parse HEAD)"
      [[ "$(git -C "$ui_dir" show HEAD:openapi/PLATFORM_REVISION)" == "$platform_revision" ]] ||
        fail 'the selected UI commit was generated for a different platform revision'
      [[ "$(git -C "$ui_dir" rev-parse HEAD:public/api-contract-v1.json)" == "$(git -C "$code_dir" rev-parse HEAD:docs/openapi/public/api-contract-v1.json)" ]] ||
        fail 'the selected UI commit has a different API contract'
      python3 - "$repo/configs/signed-sources.env" "$platform_revision" "$ui_revision" <<'PYCODE'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
text = path.read_text()
for name, revision in zip(("PLATFORM_GIT_REVISION", "UI_GIT_REVISION"), sys.argv[2:]):
    text, count = re.subn(rf"^{name}=[0-9a-f]{{40}}$", f"{name}={revision}", text, flags=re.MULTILINE)
    if count != 1:
        sys.exit(f"release commit: expected one {name}")
if text != path.read_text():
    path.write_text(text)
PYCODE
      echo "release commit: signed platform $platform_revision and UI $ui_revision"
    fi
  fi
  if [[ -n "$(git -C "${repo}" status --porcelain)" ]]; then
    check_paths "${repo}" < <(git -C "${repo}" status --porcelain -z --untracked-files=all --no-renames |
      while IFS= read -r -d '' entry; do printf '%s\0' "${entry:3}"; done)
    git -C "${repo}" add -A
    check_whitespace "${repo}" --cached
    git -C "${repo}" commit -m "${message}"
  fi
  printf '%s %s\n' "${name}" "$(git -C "${repo}" rev-parse HEAD)"
done

for name in "${repos[@]}"; do
  repo="${workspace}/${name}"
  branch="$(git -C "${repo}" symbolic-ref --short HEAD)"
  published="$(git -C "${repo}" rev-parse --verify --quiet "refs/remotes/origin/${branch}" || true)"
  if [[ "${published}" == "$(git -C "${repo}" rev-parse HEAD)" ]]; then
    continue
  fi
  git -C "${repo}" push origin "HEAD:refs/heads/${branch}"
done
