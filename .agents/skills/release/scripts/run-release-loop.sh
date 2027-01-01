#!/usr/bin/env bash
# Run the complete repository commit -> build/publish -> install loop.
#
# This is an orchestration wrapper.  The product release path remains
# run-release-from-devhost.sh; this script adds automatic dependency seeding and retry handling around it.
set -Eeuo pipefail
set +H

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "${SCRIPT_DIR}/common.sh"

usage() {
  cat <<'EOF'
usage: run-release-loop.sh \
  --config PATH \
  --build-publish-config PATH \
  --install-config PATH \
  [--verify-local] \
  [--force-application-refresh | --clean-reinstall-preserve-data | --clean-reinstall-discard-data]

Run the configured workflow on the current devhost:
  1. run run-release-from-devhost.sh (prepare sources, build/publish/install/verify)
  2. repair known deterministic packaging failures or seed dependencies
  3. retry the release after verified recovery

Set ZON_WS to the absolute workstation directory containing the four repositories.
The three paths are the existing role configs. The wrapper derives the commit
preparation, build host, remote checkout path,
architecture, and dependency seed command itself. In offline mode, a failed
build that looks like a missing build input automatically seeds dependencies on
the build host before retrying. A known archive-release-input
argument-generation failure is repaired locally before the next
commit/release attempt.

This command never edits a remote host except through the existing release
runner and the automatic dependency seed. Other failures stop with preserved
logs for the agent/operator to inspect and fix before rerunning the same
three-config command. Install-stage failures may reuse verified build artifacts;
post-install verification failures never trigger another install or reset.
The optional application-refresh and clean-reinstall
flags are forwarded to the release runner on every retry. They are mutually
exclusive and never enabled by default.
Application refresh uses the installed version when no version is specified.
The devhost ensures locked Zonapp assets are mirrored before offline app builds.
--verify-local opts in to local tests and coverage; deployment skips them by default.
EOF
}

die() {
  echo "run-release-loop: $*" >&2
  exit 2
}

log() {
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

shell_quote() {
  local value=${1-}
  printf "'%s'" "${value//\'/\'\"\'\"\'}"
}

resolve_path() {
  local value=${1-} base=${2-"$PWD"}
  [[ -n "$value" ]] || { printf '\n'; return; }
  case "$value" in
    "~") value="$HOME" ;;
    "~/"*) value="$HOME/${value#~/}" ;;
  esac
  if [[ "$value" != /* ]]; then
    value="$base/$value"
  fi
  printf '%s\n' "$value"
}

run_logged() {
  local log_path=$1
  shift
  set +e
  "$@" 2>&1 | tee "$log_path"
  local status=${PIPESTATUS[0]}
  set -e
  return "$status"
}

run_release() {
  local log_path=$1
  local args=(
    --config "$DEVHOST_CONFIG"
    --build-publish-config "$BUILD_PUBLISH_CONFIG"
    --install-config "$INSTALL_CONFIG"
  )
  if bool_true "$VERIFY_LOCAL"; then
    args+=(--verify-local)
  fi
  if bool_true "$FORCE_APPLICATION_REFRESH"; then
    args+=(--force-application-refresh)
  fi
  if bool_true "$CLEAN_REINSTALL_PRESERVE_DATA"; then
    args+=(--clean-reinstall-preserve-data)
  fi
  if bool_true "$CLEAN_REINSTALL_DISCARD_DATA"; then
    args+=(--clean-reinstall-discard-data)
  fi
  # Keep the complete release run outside all four repositories. The source
  # preparation helper runs `make clean` in the product checkouts before
  # each fresh build.
  local attempt_run_dir="${RUN_DIR}/attempt-${ATTEMPT}/release-run"
  local verified_local_run_dir=""
  if bool_true "$VERIFY_LOCAL"; then
    verified_local_run_dir="${RUN_DIR}/attempt-${ATTEMPT}"
  fi
  if [[ -n "${REUSE_BUILD_RUN_DIR:-}" ]]; then
    RELEASE_RUN_DIR="${attempt_run_dir}" \
      RELEASE_VERIFIED_LOCAL_RUN_DIR="${verified_local_run_dir}" \
      RELEASE_REUSE_BUILD_RUN_DIR="${REUSE_BUILD_RUN_DIR}" \
      run_logged "$log_path" bash "$RELEASE_RUNNER" "${args[@]}"
  else
    RELEASE_RUN_DIR="${attempt_run_dir}" \
      RELEASE_VERIFIED_LOCAL_RUN_DIR="${verified_local_run_dir}" \
      run_logged "$log_path" bash "$RELEASE_RUNNER" "${args[@]}"
  fi
}

run_repair() {
  local release_log=$1
  local repair_log=$2
  run_logged "$repair_log" bash "$REPAIR_SCRIPT" \
    --release-log "$release_log" \
    --repo-root "$REPO_ROOT"
}

is_seedable_failure() {
  local log_path=$1
  [[ "$BUILD_FLOW_MODE" == offline ]] || return 1
  # This is a command-generation/source defect, not a missing dependency. Let
  # the deterministic repair hook handle it instead of wasting a seed retry.
  grep -Eiq 'archive-release-input: unknown argument:' "$log_path" && return 1
  grep -Eiq \
    'OFFLINE_BUILD=1.*LAN build-cache (miss|unreachable)|missing LAN build-cache|LAN build-cache (miss|unreachable)|unable to resolve seeded image|manifest unknown|pull access denied|authentication required|unauthorized.*(registry|repository)' \
    "$log_path"
}

reusable_build_run_dir() {
  local log_path=$1
  [[ -f "$log_path" ]] || return 1
  grep -Fq '── install' "$log_path" || return 1
  local candidate=""
  candidate="$(awk -F= '/run-dir=/{value=$2} END {print value}' "$log_path" | tr -d '\r')"
  [[ -n "$candidate" ]] || return 1
  [[ -f "$candidate/metadata/build-publish.json" ]] || return 1
  if bool_true "$CLEAN_REINSTALL_PRESERVE_DATA" || [[ "$(resolve_install_bundle_transport "$INSTALL_CONFIG")" == "devhost_scp" ]]; then
    [[ -d "$candidate/artifacts/export" ]] || return 1
  fi
  printf '%s\n' "$candidate"
}

run_seed_deps() {
  local log_path=$1
  local remote_exports=""
  remote_exports="$(render_export_assignments_from_current_env "${DEPS_ENV_NAMES[@]}")"
  local remote_command="set -euo pipefail
${remote_exports}
cd $(shell_quote "$REMOTE_REPO_PATH")
RELEASE_WORK_ROOT=$(shell_quote "$REMOTE_BUILD_ROOT") TARGET_ARCH=$(shell_quote "$TARGET_ARCH") UI_NPM_SOURCE_DIR=$(shell_quote "$UI_SOURCE_OVERRIDE") make seed-build-deps"
  run_logged "$log_path" ssh "$BUILD_HOST" "$remote_command"
}

DEVHOST_CONFIG=""
BUILD_PUBLISH_CONFIG=""
INSTALL_CONFIG=""
FORCE_APPLICATION_REFRESH="false"
CLEAN_REINSTALL_PRESERVE_DATA="false"
CLEAN_REINSTALL_DISCARD_DATA="false"
VERIFY_LOCAL="false"
while (($#)); do
  case "$1" in
    --config)
      (($# >= 2)) || die "$1 requires a path"
      DEVHOST_CONFIG=$2
      shift 2
      ;;
    --build-publish-config)
      (($# >= 2)) || die "$1 requires a path"
      BUILD_PUBLISH_CONFIG=$2
      shift 2
      ;;
    --install-config)
      (($# >= 2)) || die "$1 requires a path"
      INSTALL_CONFIG=$2
      shift 2
      ;;
    --force-application-refresh)
      FORCE_APPLICATION_REFRESH="true"
      shift
      ;;
    --verify-local)
      VERIFY_LOCAL="true"
      shift
      ;;
    --clean-reinstall-preserve-data)
      CLEAN_REINSTALL_PRESERVE_DATA="true"
      shift
      ;;
    --clean-reinstall-discard-data)
      CLEAN_REINSTALL_DISCARD_DATA="true"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1 (see --help)"
      ;;
  esac
done

[[ -n "$DEVHOST_CONFIG" ]] || die "requires --config PATH"
[[ -n "$BUILD_PUBLISH_CONFIG" ]] || die "requires --build-publish-config PATH"
[[ -n "$INSTALL_CONFIG" ]] || die "requires --install-config PATH"
if bool_true "$FORCE_APPLICATION_REFRESH" && (bool_true "$CLEAN_REINSTALL_PRESERVE_DATA" || bool_true "$CLEAN_REINSTALL_DISCARD_DATA"); then
  die "--force-application-refresh cannot be combined with a clean-reinstall flag"
fi
if bool_true "$CLEAN_REINSTALL_PRESERVE_DATA" && bool_true "$CLEAN_REINSTALL_DISCARD_DATA"; then
  die "--clean-reinstall-preserve-data and --clean-reinstall-discard-data are mutually exclusive"
fi
DEVHOST_CONFIG=$(resolve_path "$DEVHOST_CONFIG")
BUILD_PUBLISH_CONFIG=$(resolve_path "$BUILD_PUBLISH_CONFIG")
INSTALL_CONFIG=$(resolve_path "$INSTALL_CONFIG")
for path in "$DEVHOST_CONFIG" "$BUILD_PUBLISH_CONFIG" "$INSTALL_CONFIG"; do
  [[ -f "$path" ]] || die "release config not found: $path"
done

# Production AWS dispatch is one approved deployment job. It consumes a
# reviewed export and owns a durable cluster lease; the development retry and
# dependency-seeding loop must never replay a production mutation.
target_mode="$(config_get_optional "$DEVHOST_CONFIG" target_host.mode || true)"
case "$target_mode" in ""|ssh|aws_private) ;; *) die "unknown target_host.mode: $target_mode" ;; esac
if [[ "$target_mode" == aws_private ]]; then
  aws_args=(deploy --config "$DEVHOST_CONFIG" --build-publish-config "$BUILD_PUBLISH_CONFIG" --install-config "$INSTALL_CONFIG")
  if bool_true "$VERIFY_LOCAL"; then aws_args+=(--verify-local); fi
  if bool_true "$FORCE_APPLICATION_REFRESH"; then aws_args+=(--force-application-refresh); fi
  if bool_true "$CLEAN_REINSTALL_PRESERVE_DATA"; then aws_args+=(--clean-reinstall-preserve-data); fi
  if bool_true "$CLEAN_REINSTALL_DISCARD_DATA"; then aws_args+=(--clean-reinstall-discard-data); fi
  exec python3 "$(skill_release_repo_root "$SCRIPT_DIR")/scripts/aws-private-release.py" "${aws_args[@]}"
fi

require_devhost_release_checkout "$SCRIPT_DIR"
REPO_ROOT="$(zon_workspace_root)"
RELEASE_ROOT="$(zon_workspace_repo appliance-release)"
code_repo_dir="$(zon_workspace_repo appliance-code)"
zon_workspace_repo appliance-ctl >/dev/null
zon_workspace_repo appliance-ui >/dev/null

RELEASE_RUNNER="$RELEASE_ROOT/.agents/skills/release/scripts/run-release-from-devhost.sh"
[[ -f "$RELEASE_RUNNER" ]] || die "release runner not found: $RELEASE_RUNNER"
REPAIR_SCRIPT="$RELEASE_ROOT/.agents/skills/release/scripts/repair-release-failure.sh"
[[ -x "$REPAIR_SCRIPT" ]] || die "release repair script not found or not executable: $REPAIR_SCRIPT"

BUILD_HOST=$(config_get "$DEVHOST_CONFIG" "build_host.alias")
BUILD_FLOW_MODE=$(resolve_build_flow_mode "$BUILD_PUBLISH_CONFIG")
TARGET_ARCH=$(resolve_target_arch_from_config "$BUILD_PUBLISH_CONFIG")
REMOTE_BUILD_ROOT=$(resolve_build_publish_remote_build_root "$BUILD_PUBLISH_CONFIG")
REMOTE_REPO_PATH=$(derive_remote_repo_path_from_build_root "$REMOTE_BUILD_ROOT")
UI_SOURCE_OVERRIDE="$(config_get_optional "$BUILD_PUBLISH_CONFIG" build_flow.ui_source_dir || true)"
DEPS_ENV_NAMES=()
while IFS= read -r env_name; do
  [[ -n "$env_name" ]] && DEPS_ENV_NAMES+=("$env_name")
done < <(collect_build_publish_env_names "$BUILD_PUBLISH_CONFIG")

MAX_ATTEMPTS=3
SEED_ATTEMPTED=false
REUSE_BUILD_RUN_DIR=""
RUN_ROOT="$HOME/.run/appliance-release-loop"
[[ -d "$RELEASE_ROOT" ]] || die "release_root does not exist: $RELEASE_ROOT"
case "$RUN_ROOT/" in
  "$RELEASE_ROOT/.run/"*)
    die "run_root must not be under release_root/.run because release cleanup may remove that directory"
    ;;
esac
RUN_ID=$(date -u +%Y%m%dT%H%M%SZ)
RUN_DIR="$RUN_ROOT/$RUN_ID"
mkdir -p "$RUN_DIR"

log "devhost-config=$DEVHOST_CONFIG"
log "build-publish-config=$BUILD_PUBLISH_CONFIG"
log "install-config=$INSTALL_CONFIG"
log "force-application-refresh=$FORCE_APPLICATION_REFRESH"
log "verify-local=$VERIFY_LOCAL"
log "clean-reinstall-preserve-data=$CLEAN_REINSTALL_PRESERVE_DATA"
log "clean-reinstall-discard-data=$CLEAN_REINSTALL_DISCARD_DATA"
log "run-dir=$RUN_DIR"
log "repo-root=$REPO_ROOT"
log "build-host=$BUILD_HOST build-mode=$BUILD_FLOW_MODE target-arch=$TARGET_ARCH"

cat >"$RUN_DIR/inputs.env" <<EOF
REPO_ROOT=$(shell_quote "$REPO_ROOT")
RELEASE_RUNNER=$(shell_quote "$RELEASE_RUNNER")
DEVHOST_CONFIG=$(shell_quote "$DEVHOST_CONFIG")
BUILD_PUBLISH_CONFIG=$(shell_quote "$BUILD_PUBLISH_CONFIG")
INSTALL_CONFIG=$(shell_quote "$INSTALL_CONFIG")
FORCE_APPLICATION_REFRESH=$(shell_quote "$FORCE_APPLICATION_REFRESH")
VERIFY_LOCAL=$(shell_quote "$VERIFY_LOCAL")
CLEAN_REINSTALL_PRESERVE_DATA=$(shell_quote "$CLEAN_REINSTALL_PRESERVE_DATA")
CLEAN_REINSTALL_DISCARD_DATA=$(shell_quote "$CLEAN_REINSTALL_DISCARD_DATA")
EOF

for ((ATTEMPT=1; ATTEMPT<=MAX_ATTEMPTS; ATTEMPT++)); do
  ATTEMPT_DIR="$RUN_DIR/attempt-$ATTEMPT"
  mkdir -p "$ATTEMPT_DIR"
  # Fail before commit/push, SSH, dependency seeding or installation. Keep
  # this attempt's log outside checkouts cleaned by the commit helper.
  if bool_true "$VERIFY_LOCAL"; then
    if ! (verify_local_if_requested true "$code_repo_dir" "$ATTEMPT_DIR"); then
      echo "attempt=$ATTEMPT stage=localVerification status=failed" >"$ATTEMPT_DIR/status"
      die "local verification failed before commit/push; inspect $ATTEMPT_DIR/logs/local-verification.log"
    fi
  fi
  log "attempt $ATTEMPT/$MAX_ATTEMPTS: prepare sources, build, publish, install, verify"
  RELEASE_LOG="$ATTEMPT_DIR/release.log"
  if run_release "$RELEASE_LOG"; then
    echo "attempt=$ATTEMPT stage=release status=success" >"$ATTEMPT_DIR/status"
    printf 'RELEASE_LOOP_OK\nrun_dir=%s\nattempt=%s\n' "$RUN_DIR" "$ATTEMPT"
    exit 0
  fi

  echo "attempt=$ATTEMPT stage=release status=failed" >"$ATTEMPT_DIR/status"
  log "attempt $ATTEMPT failed; release log=$RELEASE_LOG"
  if [[ -n "$(config_get_optional "$INSTALL_CONFIG" "install.recovery_set_path" || true)" || -n "$(config_get_optional "$INSTALL_CONFIG" "install.recovery_key_file" || true)" ]]; then
    die "portable recovery failed; resume the same signed release and recovery set after inspecting $RELEASE_LOG"
  fi

  if grep -Fq '── prepareSources' "$RELEASE_LOG" && ! grep -Fq '── buildPublish' "$RELEASE_LOG"; then
    echo "attempt=$ATTEMPT stage=prepareSources status=failed" >"$ATTEMPT_DIR/status"
    die "source preparation failed; inspect $RELEASE_LOG"
  fi
  # Installation has completed by this boundary. Repeating it cannot repair
  # a verification assertion and may repeat an explicitly destructive reset.
  if grep -Eq '── (targetVerify|clientVerify)' "$RELEASE_LOG"; then
    die "post-install verification failed; preserving the installed state. Fix the source/config issue before rerunning; inspect $RELEASE_LOG"
  fi
  if ((ATTEMPT == MAX_ATTEMPTS)); then
    die "release failed on final attempt; inspect $RELEASE_LOG"
  fi

  # After a portable cutover starts, retries must reuse its signed export
  # and journal. Never repair sources, seed, or build a different release here.
  if bool_true "$CLEAN_REINSTALL_PRESERVE_DATA" && grep -Fq '── install' "$RELEASE_LOG"; then
    if candidate_run_dir="$(reusable_build_run_dir "$RELEASE_LOG")"; then
      REUSE_BUILD_RUN_DIR="$candidate_run_dir"
      log "attempt $ATTEMPT: resuming portable clean reinstall with ${REUSE_BUILD_RUN_DIR}"
      continue
    fi
    die "clean reinstall interrupted; original signed export and recovery journal are required; inspect $RELEASE_LOG"
  fi

  if run_repair "$RELEASE_LOG" "$ATTEMPT_DIR/repair.log"; then
    REUSE_BUILD_RUN_DIR=""
    echo "attempt=$ATTEMPT stage=repair status=applied" >>"$ATTEMPT_DIR/status"
    log "attempt $ATTEMPT: applied deterministic source repair; retrying release"
    continue
  else
    repair_status=$?
    if ((repair_status != 3)); then
      echo "attempt=$ATTEMPT stage=repair status=failed" >>"$ATTEMPT_DIR/status"
      die "automatic source repair failed; see $ATTEMPT_DIR/repair.log"
    fi
  fi

  if [[ "$SEED_ATTEMPTED" == false ]] && is_seedable_failure "$RELEASE_LOG"; then
    REUSE_BUILD_RUN_DIR=""
    log "attempt $ATTEMPT: offline dependency inputs look incomplete; running seed-build-deps on $BUILD_HOST"
    if ! run_seed_deps "$ATTEMPT_DIR/deps.log"; then
      echo "attempt=$ATTEMPT stage=deps status=failed" >>"$ATTEMPT_DIR/status"
      die "automatic dependency seeding failed; see $ATTEMPT_DIR/deps.log"
    fi
    SEED_ATTEMPTED=true
    continue
  fi

  if [[ -z "${REUSE_BUILD_RUN_DIR}" ]]; then
    if candidate_run_dir="$(reusable_build_run_dir "$RELEASE_LOG")"; then
      REUSE_BUILD_RUN_DIR="$candidate_run_dir"
      echo "attempt=$ATTEMPT stage=build-reuse status=selected run_dir=$REUSE_BUILD_RUN_DIR" >>"$ATTEMPT_DIR/status"
      log "attempt $ATTEMPT: build/publish succeeded; retrying install with the same signed bundle at $REUSE_BUILD_RUN_DIR"
      continue
    fi
  fi

  die "release failed; inspect $RELEASE_LOG, fix the source/config issue, and rerun the same three-config command"
done

die "workflow ended without a successful release"
