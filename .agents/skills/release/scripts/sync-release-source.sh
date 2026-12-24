#!/usr/bin/env bash

# Stream a shallow, exact Git checkout to the build host. The developer tree,
# unrelated Git history and local Git configuration stay on the devhost.
sync_release_source() (
  set -euo pipefail
  local host="$1" repo="$2" revision="$3" destination="$4"
  local scratch remote_command
  scratch="$(mktemp -d)"
  trap 'rm -rf -- "${scratch}"' EXIT
  git -C "${scratch}" init --quiet
  git -C "${scratch}" fetch --quiet --depth 1 -- "${repo}" "${revision}"
  git -C "${scratch}" update-ref --no-deref HEAD "${revision}"

  remote_command="$(cat <<'REMOTE'
set -euo pipefail
umask 077
destination="$1"
revision="$2"
mkdir -p -- "$(dirname -- "${destination}")"
stage="$(mktemp -d "${destination}.stage.XXXXXX")"
trap 'rm -rf -- "${stage}"' EXIT
tar -xzf - -C "${stage}"
[[ "$(git -C "${stage}" rev-parse HEAD)" == "${revision}" ]]
git -C "${stage}" reset --quiet --hard "${revision}"
rm -rf -- "${destination}"
mv -- "${stage}" "${destination}"
printf 'Synchronized %s at %s\n' "${destination}" "${revision}"
REMOTE
)"
  COPYFILE_DISABLE=1 tar -czf - -C "${scratch}" .git |
    ssh -q -T "${host}" "bash -c $(shell_quote "${remote_command}") sync-release-source $(shell_quote "${destination}") $(shell_quote "${revision}")"
)
