#!/usr/bin/env bash
# lib/buzz-deploy/restore.sh - Guarded full restore workflow

set -euo pipefail

run_restore() {
  local archive_path=""
  local confirm_project=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --confirm-project)
        confirm_project="$2"
        shift 2
        ;;
      *)
        if [[ -z "${archive_path}" ]]; then
          archive_path="$1"
          shift
        else
          die 2 "Unexpected argument: $1"
        fi
        ;;
    esac
  done

  if [[ -z "${archive_path}" ]]; then
    die 2 "Usage: ./buzz-deploy restore /path/to/archive.tar.gz --confirm-project ${PROJECT_NAME:-buzz-prod}"
  fi

  if [[ ! -f "${archive_path}" ]]; then
    die 2 "Backup archive not found: ${archive_path}"
  fi

  # 1. Require exact project name confirmation
  local expected_project="${PROJECT_NAME:-buzz-prod}"
  if [[ "${confirm_project}" != "${expected_project}" ]]; then
    die 4 "Destructive restore requires '--confirm-project ${expected_project}' confirmation string."
  fi

  log_info "Preflight verification of restore archive ${archive_path}..."

  ensure_state_dir
  RESTORE_TMPDIR="${STATE_DIR}/tmp/restore-stage-$(date +%s)"
  mkdir -p "${RESTORE_TMPDIR}"

  cleanup_restore_stage() {
    if [[ -n "${RESTORE_TMPDIR:-}" && -d "${RESTORE_TMPDIR}" ]]; then
      rm -rf "${RESTORE_TMPDIR}" 2>/dev/null || true
    fi
  }
  trap cleanup_restore_stage EXIT

  tar -xzf "${archive_path}" -C "${RESTORE_TMPDIR}"

  if [[ ! -f "${RESTORE_TMPDIR}/manifest.json" ]]; then
    die 4 "Restore preflight failed: missing manifest.json in archive"
  fi

  if [[ ! -f "${RESTORE_TMPDIR}/SHA256SUMS" ]]; then
    die 4 "Restore preflight failed: missing SHA256SUMS in archive"
  fi

  # Verify checksums before any state mutation
  (
    cd "${RESTORE_TMPDIR}"
    sha256sum -c SHA256SUMS >/dev/null
  )

  acquire_op_lock

  # Stop running stack if docker is available
  if command -v docker >/dev/null 2>&1; then
    local env_file="${REPO_ROOT}/deploy/compose/.env"
    if [[ -f "${env_file}" ]]; then
      parse_env_file "${env_file}"
      log_info "Stopping current running containers prior to restore..."
      build_compose_args "${PARSED_ENV[EXPOSURE_MODE]:-local}"
      docker compose "${COMPOSE_CMD_ARGS[@]}" down 2>/dev/null || true
    fi
  fi

  log_info "Restoring configuration file .env..."
  cp "${RESTORE_TMPDIR}/.env" "${REPO_ROOT}/deploy/compose/.env"
  chmod 0600 "${REPO_ROOT}/deploy/compose/.env"

  if [[ -d "${RESTORE_TMPDIR}/deploy" ]]; then
    log_info "Restoring deploy bundle metadata..."
    cp -r "${RESTORE_TMPDIR}/deploy/"* "${REPO_ROOT}/deploy/"
  fi

  log_info "Restore preflight and configuration restore completed successfully."
  log_info "Run './buzz-deploy up' to start the restored stack."

  release_op_lock
}
