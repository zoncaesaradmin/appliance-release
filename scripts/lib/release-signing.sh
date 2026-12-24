#!/usr/bin/env bash

# Resolve the existing key pair before any workspace can be rebuilt.
resolve_release_signing_key_dir() {
  local key_dir="$1"
  local work_root="$2"
  local resolved_dir private_public supplied_public

  resolved_dir="$(python3 - "${key_dir}" "${work_root}" <<'PY'
from pathlib import Path
import sys

directory = Path(sys.argv[1])
work_root = Path(sys.argv[2]).resolve()
try:
    if not directory.is_absolute() or not directory.is_dir():
        raise ValueError("use an absolute directory containing the release signing key pair")
    directory = directory.resolve(strict=True)
    if directory == work_root or work_root in directory.parents:
        raise ValueError("keep the signing key pair outside the release workspace")
    for name in ("release-signing.key", "release-signing.pub"):
        key = (directory / name).resolve(strict=True)
        if key == work_root or work_root in key.parents:
            raise ValueError("keep the signing key pair outside the release workspace")
        if not key.is_file():
            raise ValueError(f"{name} must be a regular file")
        if name.endswith(".key") and key.stat().st_mode & 0o077:
            raise ValueError("the private key must be readable only by its owner")
except (OSError, ValueError) as error:
    sys.exit(f"release signing: {error}")
print(directory)
PY
)" || return 2

  if ! private_public="$(openssl pkey -in "${resolved_dir}/release-signing.key" -pubout </dev/null 2>/dev/null)" ||
     ! supplied_public="$(openssl pkey -pubin -in "${resolved_dir}/release-signing.pub" -pubout 2>/dev/null)" ||
     [[ "${private_public}" != "${supplied_public}" ]]; then
    echo 'release signing: the configured private and public keys must be readable and match' >&2
    return 2
  fi

  printf '%s\n' "${resolved_dir}"
}
