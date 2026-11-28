#!/usr/bin/env bash
# Apply one narrowly-scoped, deterministic repair for a known packaging
# command-generation defect. The release loop commits/pushes separately after
# this script returns success; this script must never push or mutate remotes.
set -Eeuo pipefail

usage() {
  cat <<'EOF'
usage: repair-release-failure.sh --release-log PATH --repo-root PATH

Apply a safe local repair when the release log proves that the generated
archive-release-input command received an empty argument caused by malformed
continued optional-argument generation.
EOF
}

die() {
  echo "repair-release-failure: $*" >&2
  exit 2
}

RELEASE_LOG=""
REPO_ROOT=""
while (($#)); do
  case "$1" in
    --release-log)
      (($# >= 2)) || die "$1 requires a path"
      RELEASE_LOG=$2
      shift 2
      ;;
    --repo-root)
      (($# >= 2)) || die "$1 requires a path"
      REPO_ROOT=$2
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

[[ -f "$RELEASE_LOG" ]] || die "release log not found: $RELEASE_LOG"
[[ -d "$REPO_ROOT" ]] || die "repo root not found: $REPO_ROOT"

# Do not edit source for an unrelated failure. This signature is emitted by
# archive-release-input before its usage text.
if ! grep -Eqi 'archive-release-input: unknown argument:' "$RELEASE_LOG"; then
  exit 3
fi

TARGET="$REPO_ROOT/appliance-release/scripts/build-full-bundle.sh"
[[ -f "$TARGET" ]] || die "packaging generator not found: $TARGET"

python3 - "$TARGET" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
changed = False

# A prior repair escaped the runtime reference inside a value that is already
# injected into the generated script. Remove that extra escape so the generated
# script expands POSTGIS_IMAGE_REF at execution time.
bad_ref = r'''  POSTGIS_ARCHIVE_ARG_LINES+=$'\n  --extra-oci-image-reference "\${POSTGIS_IMAGE_REF}" \\' '''.rstrip()
good_ref = r'''  POSTGIS_ARCHIVE_ARG_LINES+=$'\n  --extra-oci-image-reference "${POSTGIS_IMAGE_REF}" \\' '''.rstrip()
if bad_ref in text:
    text = text.replace(bad_ref, good_ref, 1)
    changed = True

# A previous repair placed host-package arguments after the optional block's
# trailing backslash. In the PostGIS case that escapes the following spaces
# and passes a whitespace argument to archive-release-input. Keep the
# host-package arguments inside a block that is always non-empty instead.
old_block = re.compile(
    r'POSTGIS_ARCHIVE_ARG_LINES=""\n'
    r'if \[\[ "\$\{NEED_POSTGIS_IMAGE:-0\}" == "1" \]\]; then\n'
    r'  POSTGIS_ARCHIVE_ARG_LINES=.*\n'
    r'  POSTGIS_ARCHIVE_ARG_LINES\+=.*\n'
    r'fi',
    re.MULTILINE,
)
new_block = r'''POSTGIS_ARCHIVE_ARG_LINES='  "${HOST_PACKAGES_ARGS[@]}" \'
if [[ "${NEED_POSTGIS_IMAGE:-0}" == "1" ]]; then
  POSTGIS_ARCHIVE_ARG_LINES='  --extra-oci-image "${POSTGIS_IMAGE_OUT}" \'
  POSTGIS_ARCHIVE_ARG_LINES+=$'\n  --extra-oci-image-reference "${POSTGIS_IMAGE_REF}" \\'
  POSTGIS_ARCHIVE_ARG_LINES+=$'\n  "${HOST_PACKAGES_ARGS[@]}" \\'
fi'''
match = old_block.search(text)
if match:
    text = text[:match.start()] + new_block + text[match.end():]
    changed = True

bad_template = '${POSTGIS_ARCHIVE_ARG_LINES}  "\\${HOST_PACKAGES_ARGS[@]}" \\\\'
if bad_template in text:
    text = text.replace(bad_template, '${POSTGIS_ARCHIVE_ARG_LINES}', 1)
    changed = True

if not changed:
    print("repair-release-failure: archive argument generation already repaired")
    raise SystemExit(3)

path.write_text(text, encoding="utf-8")
print(f"repair-release-failure: repaired {path}")
PY
