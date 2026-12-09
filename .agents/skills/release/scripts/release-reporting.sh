#!/usr/bin/env bash
# Stage evidence is observational: callers retain their command/error policy.

release_reporting_init() {
  RELEASE_REPORTING_SCOPE="$1"
  RELEASE_STAGE_JOURNAL="${RUN_DIR}/metadata/stages-${1}.jsonl"
  RELEASE_ACTIVE_STAGE=""
  python3 "${SCRIPT_DIR}/release_stage.py" "${RELEASE_STAGE_JOURNAL}" init - -
  trap 'release_reporting_exit "$?"' EXIT
}

release_stage_begin() {
  release_stage_finish 0
  RELEASE_ACTIVE_STAGE="$(python3 "${SCRIPT_DIR}/release_stage.py" \
    "${RELEASE_STAGE_JOURNAL}" begin "$1" "$2")"
}

release_stage_finish() {
  if [[ -n "${RELEASE_ACTIVE_STAGE:-}" ]]; then
    python3 "${SCRIPT_DIR}/release_stage.py" \
      "${RELEASE_STAGE_JOURNAL}" finish "${RELEASE_ACTIVE_STAGE}" "$1"
    RELEASE_ACTIVE_STAGE=""
  fi
}

release_stage_skip() {
  release_stage_finish 0
  python3 "${SCRIPT_DIR}/release_stage.py" \
    "${RELEASE_STAGE_JOURNAL}" skip "$1" "$2"
}

release_stage_note() {
  python3 "${SCRIPT_DIR}/release_stage.py" \
    "${RELEASE_STAGE_JOURNAL}" note "$1" "$2"
}

release_reporting_exit() {
  local status="$1"
  trap - EXIT
  set +e
  release_stage_finish "${status}"
  if [[ "${RELEASE_REPORTING_SCOPE:-}" == build-host && "${status}" != 0 ]]; then
    # The devhost already captures worker output. Return bounded timing facts
    # through that channel even when no successful build receipt exists.
    python3 "${SCRIPT_DIR}/release_stage.py" "${RELEASE_STAGE_JOURNAL}" snapshot - -
  fi
  # Also retain an honest report when a stage fails before it writes metadata.
  # This does not turn a failed operation into success or initiate recovery.
  if [[ "${RELEASE_REPORT_ON_EXIT:-false}" == true ]]; then
    python3 "${SCRIPT_DIR}/summarize-release-run.py" \
      --run-dir "${RUN_DIR}" --exit-code "${status}" \
      >"${RUN_DIR}/logs/release-report.log" 2>&1
    local report_status=$?
    if [[ "${status}" == 0 && "${report_status}" != 0 ]]; then
      status="${report_status}"
    fi
  fi
  exit "${status}"
}
