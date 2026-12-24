#!/usr/bin/env bash
# Locate workstation checkouts and explicitly configured build-host sources.

zon_workspace_root() {
  if [[ "${ZON_WS:-}" != /* ]]; then
    echo 'Set ZON_WS to an absolute workspace directory, such as export ZON_WS="$HOME/ws"' >&2
    return 2
  fi
  if [[ ! -d "${ZON_WS}" ]]; then
    echo "ZON_WS directory does not exist: ${ZON_WS}" >&2
    return 2
  fi
  (cd "${ZON_WS}" && pwd -P)
}

zon_workspace_repo() {
  local name="$1" workspace
  workspace="$(zon_workspace_root)" || return
  if [[ ! -d "${workspace}/${name}" ]]; then
    echo "Missing ${name} checkout under ZON_WS: ${workspace}/${name}" >&2
    return 2
  fi
  (cd "${workspace}/${name}" && pwd -P)
}

zon_seed_code_repo() {
  if [[ -z "${RELEASE_WORK_ROOT:-}" ]]; then
    zon_workspace_repo appliance-code
    return
  fi
  if [[ "${RELEASE_WORK_ROOT}" == /* && -d "${RELEASE_WORK_ROOT}/sources/appliance-code" ]]; then
    (cd "${RELEASE_WORK_ROOT}/sources/appliance-code" && pwd -P)
    return
  fi
  if [[ "${RELEASE_WORK_ROOT}" != /* || ! -d "${RELEASE_WORK_ROOT}/repos/appliance-code" ]]; then
    echo "Expected the synchronized appliance-code checkout at RELEASE_WORK_ROOT/repos/appliance-code: ${RELEASE_WORK_ROOT}" >&2
    return 2
  fi
  (cd "${RELEASE_WORK_ROOT}/repos/appliance-code" && pwd -P)
}
