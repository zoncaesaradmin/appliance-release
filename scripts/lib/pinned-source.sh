#!/usr/bin/env bash

# Stage the exact Git object, excluding local edits and ignored build outputs.
# Do not change a checkout supplied by the operator.
stage_pinned_source() (
  set -euo pipefail
  local source="$1" revision="$2" dest="$3" stage
  if [[ ! "${revision}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "pinned source: expected a full Git revision for ${source}" >&2
    return 2
  fi
  mkdir -p -- "$(dirname -- "${dest}")"
  stage="$(mktemp -d "${dest}.stage.XXXXXX")"
  trap 'rm -rf -- "${stage}"' EXIT
  git -C "${stage}" init --quiet
  git -C "${stage}" fetch --quiet --depth 1 -- "${source}" "${revision}"
  git -C "${stage}" checkout --quiet --detach FETCH_HEAD
  if [[ "$(git -C "${stage}" rev-parse HEAD)" != "${revision}" ]]; then
    echo "pinned source: checkout of ${source} does not match ${revision}" >&2
    return 2
  fi
  if [[ -d "${source}" && "${source}" -ef "${dest}" ]]; then
    echo "pinned source: source and destination must be separate: ${dest}" >&2
    return 2
  fi
  rm -rf -- "${dest}"
  mv -- "${stage}" "${dest}"
  printf 'Pinned %s at %s\n' "${dest}" "${revision}"
)
