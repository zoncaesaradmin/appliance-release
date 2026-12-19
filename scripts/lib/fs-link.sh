#!/usr/bin/env bash
# Shared hardlink/reflink helpers for large release artifacts on the build host.
# Prefer linking over rewriting multi-gigabyte OCI archives and pack tarballs.
# shellcheck shell=bash

link_or_copy_file() {
  local src="$1"
  local dest="$2"
  if [[ -z "${src}" || -z "${dest}" ]]; then
    echo "link_or_copy_file: SRC and DEST are required" >&2
    return 2
  fi
  if [[ ! -f "${src}" ]]; then
    echo "link_or_copy_file: source file not found: ${src}" >&2
    return 1
  fi
  mkdir -p "$(dirname "${dest}")"
  rm -f "${dest}"
  if ln "${src}" "${dest}" 2>/dev/null; then
    return 0
  fi
  if cp --reflink=auto "${src}" "${dest}" 2>/dev/null; then
    return 0
  fi
  cp -f "${src}" "${dest}"
}

link_or_copy_tree() {
  local src="$1"
  local dest="$2"
  if [[ -z "${src}" || -z "${dest}" ]]; then
    echo "link_or_copy_tree: SRC_DIR and DEST_DIR are required" >&2
    return 2
  fi
  if [[ ! -d "${src}" ]]; then
    echo "link_or_copy_tree: source directory not found: ${src}" >&2
    return 1
  fi
  rm -rf "${dest}"
  mkdir -p "$(dirname "${dest}")"
  if cp -al "${src}" "${dest}" 2>/dev/null; then
    return 0
  fi
  if command -v rsync >/dev/null 2>&1; then
    mkdir -p "${dest}"
    rsync -a "${src}/" "${dest}/"
    return 0
  fi
  cp -a "${src}" "${dest}"
}

# create_gzip_tarball DEST_ARCHIVE PARENT_DIR ENTRY_NAME
# Prefer pigz when available for multi-gigabyte pack archives; fall back to gzip.
# PACK_GZIP_LEVEL defaults to 1 (fast) for LAN publish; override to 6 for size.
create_gzip_tarball() (
  local dest="$1"
  local parent="$2"
  local entry="$3"
  local level="${PACK_GZIP_LEVEL:-1}"
  if [[ -z "${dest}" || -z "${parent}" || -z "${entry}" ]]; then
    echo "create_gzip_tarball: DEST PARENT ENTRY are required" >&2
    return 2
  fi
  if [[ -d "${dest}" ]]; then
    printf 'create_gzip_tarball: archive destination is a directory: %s\n' "${dest}" >&2
    return 1
  fi
  local output_dir staging status
  output_dir="$(dirname "${dest}")"
  mkdir -p "${output_dir}" || return
  local -a compression=(-z)
  if command -v pigz >/dev/null 2>&1; then
    compression=(-I "pigz -${level}")
  fi
  # Stage on the destination filesystem so a failed write leaves no partial pack.
  if staging="$(mktemp -d "${output_dir}/.pack-archive.XXXXXX")"; then
    trap 'rm -rf -- "${staging}"' EXIT
    if tar -C "${parent}" "${compression[@]}" -cf "${staging}/pack.tar.gz" "${entry}" &&
      mv -f -- "${staging}/pack.tar.gz" "${dest}"; then
      return 0
    else
      status=$?
    fi
  else
    status=$?
  fi
  printf 'create_gzip_tarball: could not export %s\n' "${dest}" >&2
  df -h "${output_dir}" >&2 || true
  return "${status}"
)
