#!/usr/bin/env bash
# Build-host artifact collection only; consumes the existing log detections.
# Requires common.sh and the product fs-link helper. Source selection, artifact
# validation and optional pack policy remain owned by the existing worker.

artifact_reuse_note() {
  # Collection can also be exercised independently of the reporting driver.
  if [[ -n "${RELEASE_STAGE_JOURNAL:-}" ]]; then
    release_stage_note "$1" "$2"
  fi
}

copy_local_path() {
  local src="$1"
  local dest="$2"
  [[ -n "${src}" ]] || return 0
  if [[ -d "${src}" ]]; then
    link_or_copy_tree "${src}" "${dest}"
    return 0
  fi
  if [[ -e "${src}" ]]; then
    ensure_dir "${dest}"
    link_or_copy_file "${src}" "${dest}/$(basename "${src}")"
    return 0
  fi
  log "warning: path not found for collection: ${src}"
}

extract_archive_into_dir() {
  local archive_path="$1"
  local output_dir="$2"
  rm -rf "${output_dir}"
  ensure_dir "${output_dir}"
  tar -C "${output_dir}" -xzf "${archive_path}"
}

find_first_file() {
  local search_dir="$1"
  local pattern="$2"
  python3 - "${search_dir}" "${pattern}" <<'PY'
from pathlib import Path
import sys
search_dir = Path(sys.argv[1])
pattern = sys.argv[2]
if search_dir.is_dir():
    matches = sorted(search_dir.glob(pattern))
    if matches:
        print(matches[0])
PY
}

find_pack_dir() {
  local pack_suffix="$1"
  local candidate
  # Prefer unpacked pack directories from the build (hardlink/reuse).
  for candidate in ${DETECTED_PACK_DIRS:-}; do
    if [[ -d "${candidate}" && "${candidate}" == *"-${pack_suffix}" ]]; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
  return 1
}

materialize_pack_root() {
  local pack_suffix="$1"
  local dest="$2"
  local pack_dir=""
  local archive=""
  if pack_dir="$(find_pack_dir "${pack_suffix}")"; then
    artifact_reuse_note "pack:${pack_suffix}" 'unpacked build tree available; link/copy existing verified artifacts'
    link_or_copy_tree "${pack_dir}" "${dest}" || return 2
    return 0
  fi
  case "${pack_suffix}" in
    app-stack|provider-stack)
      archive="$(find_first_file "${RUN_DIR}/artifacts/export" "*-${pack_suffix}-${TARGET_ARCH}.tar.gz")" || return 2
      ;;
    *)
      archive="$(find_first_file "${RUN_DIR}/artifacts/export" "*-${pack_suffix}.tar.gz")" || return 2
      ;;
  esac
  if [[ -n "${archive}" && -f "${archive}" ]]; then
    artifact_reuse_note "pack:${pack_suffix}" 'unpacked tree absent; extract existing export archive'
    extract_archive_into_dir "${archive}" "${dest}" || return 2
    return 0
  fi
  artifact_reuse_note "pack:${pack_suffix}" 'optional pack absent from detected output/export'
  return 1
}

collect_release_artifacts() {
  local local_release_input_archive="" local_bundle_archive=""
  if [[ -n "${DETECTED_EXPORT_DIR}" ]]; then
    REMOTE_EXPORT_DIR="${DETECTED_EXPORT_DIR}"
  fi
  copy_local_path "${REMOTE_EXPORT_DIR}" "${RUN_DIR}/artifacts/export"

  # Prefer the durable host release-input directory (hardlink tree). Fall back to
  # linking/extracting a tarball only when ARCHIVE_RELEASE_INPUT_WRITE_TARBALL=1.
  if [[ -n "${DETECTED_RELEASE_INPUT_DIR}" && -d "${DETECTED_RELEASE_INPUT_DIR}" && -f "${DETECTED_RELEASE_INPUT_DIR}/release-input.json" ]]; then
    artifact_reuse_note release-input 'durable release-input directory available; reuse tree'
    log "collecting release-input directory ${DETECTED_RELEASE_INPUT_DIR}"
    link_or_copy_tree "${DETECTED_RELEASE_INPUT_DIR}" "${RUN_DIR}/artifacts/release-input"
  elif [[ -n "${DETECTED_RELEASE_INPUT_TAR}" && -f "${DETECTED_RELEASE_INPUT_TAR}" ]]; then
    artifact_reuse_note release-input 'durable directory absent; extract detected release-input archive'
    log "collecting release-input tarball ${DETECTED_RELEASE_INPUT_TAR}"
    copy_local_path "${DETECTED_RELEASE_INPUT_TAR}" "${RUN_DIR}/artifacts/release-input-src"
    local_release_input_archive="$(find_first_file "${RUN_DIR}/artifacts/release-input-src" "*.tar.gz")"
    if [[ -z "${local_release_input_archive}" ]]; then
      local_release_input_archive="$(find_first_file "${RUN_DIR}/artifacts/release-input-src" "*.tgz")"
    fi
    if [[ -n "${local_release_input_archive}" ]]; then
      extract_archive_into_dir "${local_release_input_archive}" "${RUN_DIR}/artifacts/release-input"
    elif [[ -d "${RUN_DIR}/artifacts/release-input-src" ]]; then
      rm -rf "${RUN_DIR}/artifacts/release-input"
      mv "${RUN_DIR}/artifacts/release-input-src" "${RUN_DIR}/artifacts/release-input"
    fi
  else
    log "warning: no release-input directory or tarball detected from build log"
  fi

  local_bundle_archive=""
  if [[ -n "${DETECTED_BUNDLE_ARCHIVE}" ]]; then
    local_bundle_archive="${RUN_DIR}/artifacts/export/$(basename "${DETECTED_BUNDLE_ARCHIVE}")"
  fi
  if [[ -z "${local_bundle_archive}" || ! -f "${local_bundle_archive}" ]]; then
    local_bundle_archive="$(find_first_file "${RUN_DIR}/artifacts/export" "*-foundation-*.tar.gz")"
    if [[ -z "${local_bundle_archive}" || ! -f "${local_bundle_archive}" ]]; then
      local_bundle_archive="$(find_first_file "${RUN_DIR}/artifacts/export" "*-foundation.tar.gz")"
    fi
  fi
  if materialize_pack_root "foundation" "${RUN_DIR}/artifacts/bundle"; then
    :
  elif [[ -n "${local_bundle_archive}" && -f "${local_bundle_archive}" ]]; then
    extract_archive_into_dir "${local_bundle_archive}" "${RUN_DIR}/artifacts/bundle"
  elif [[ -n "${DETECTED_BUNDLE_DIR}" ]]; then
    copy_local_path "${DETECTED_BUNDLE_DIR}" "${RUN_DIR}/artifacts/bundle"
  fi

}

validate_collected_release_artifacts() {
  if [[ ! -d "${RUN_DIR}/artifacts/release-input" || ! -d "${RUN_DIR}/artifacts/bundle" ]]; then
    local missing=()
    [[ -d "${RUN_DIR}/artifacts/release-input" ]] || missing+=("release-input")
    [[ -d "${RUN_DIR}/artifacts/bundle" ]] || missing+=("bundle")
    fail "missing ${missing[*]} artifacts for validation under ${RUN_DIR}/artifacts (detected dir=${DETECTED_RELEASE_INPUT_DIR:-} tar=${DETECTED_RELEASE_INPUT_TAR:-})"
  fi
  log "validating release-input against foundation pack"
  python3 "${SCRIPT_DIR}/validate-release-artifacts.py" \
    --pack foundation --require-postgres \
    --release-input-root "${RUN_DIR}/artifacts/release-input" \
    --bundle-root "${RUN_DIR}/artifacts/bundle" \
    >"${RUN_DIR}/logs/release-artifact-validation.json"

  local pack
  for pack in storage-network deviceuser geo-stack std-llm acc-llm open-webui video app-stack provider-stack; do
    if materialize_pack_root "${pack}" "${RUN_DIR}/artifacts/${pack}-bundle"; then
      log "validating release-input against ${pack} pack"
      python3 "${SCRIPT_DIR}/validate-release-artifacts.py" \
        --pack "${pack}" \
        --release-input-root "${RUN_DIR}/artifacts/release-input" \
        --bundle-root "${RUN_DIR}/artifacts/${pack}-bundle" \
        >"${RUN_DIR}/logs/release-artifact-validation-${pack}.json"
    elif [[ "$?" != 1 ]]; then
      fail "could not collect delivery pack '${pack}' for validation"
    fi
  done
}
