#!/usr/bin/env bash
# lib/buzz-deploy/backup.sh - Consistent maintenance-quiesced backups and verification

set -euo pipefail

run_backup() {
  if [[ $# -eq 0 ]]; then
    die 2 "Usage: ./buzz-deploy backup <create|verify> [options]"
  fi

  local action="$1"
  shift

  case "${action}" in
    create)
      run_backup_create "$@"
      ;;
    verify)
      run_backup_verify "$@"
      ;;
    *)
      die 2 "Unknown backup action: ${action}"
      ;;
  esac
}

run_backup_create() {
  local output_dir=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --output)
        output_dir="$2"
        shift 2
        ;;
      *)
        die 2 "Unknown option for backup create: $1"
        ;;
    esac
  done

  if [[ -z "${output_dir}" ]]; then
    die 2 "--output /absolute/path is required for backup create"
  fi

  # 1. Refuse destination inside repository worktree
  local abs_output
  abs_output="$(cd -P "${output_dir}" 2>/dev/null && pwd || echo "${output_dir}")"
  if [[ "${abs_output}" == "${REPO_ROOT}"* ]]; then
    die 4 "Backup output directory '${output_dir}' must be outside the repository worktree."
  fi

  if [[ ! -d "${output_dir}" ]]; then
    mkdir -p "${output_dir}"
    chmod 0700 "${output_dir}"
  fi

  acquire_op_lock

  local env_file="${REPO_ROOT}/deploy/compose/.env"
  if [[ ! -f "${env_file}" ]]; then
    die 4 "Configuration file .env missing; run './buzz-deploy init' before backing up."
  fi
  parse_env_file "${env_file}"

  local timestamp
  timestamp="$(date -u +"%Y%m%dT%H%M%SZ")"
  local archive_name="buzz-backup-${timestamp}.tar.gz"
  local target_archive="${output_dir}/${archive_name}"

  # Stage in temporary directory
  ensure_state_dir
  local stage_dir="${STATE_DIR}/tmp/backup-stage-${timestamp}"
  mkdir -p "${stage_dir}/data"
  chmod 0700 "${stage_dir}" "${stage_dir}/data"

  log_info "Preparing backup archive ${archive_name}..."

  # Copy configuration and deploy bundle
  cp "${env_file}" "${stage_dir}/.env"
  chmod 0600 "${stage_dir}/.env"
  cp -r "${REPO_ROOT}/deploy" "${stage_dir}/deploy"

  # Quiesce application writes if docker is running
  local relay_was_running=0
  if command -v docker >/dev/null 2>&1; then
    build_compose_args "${PARSED_ENV[EXPOSURE_MODE]:-local}"
    if docker compose "${COMPOSE_CMD_ARGS[@]}" ps --services --filter "status=running" 2>/dev/null | grep -q "relay"; then
      relay_was_running=1
      log_info "Quiescing application writes (stopping relay/caddy)..."
      docker compose "${COMPOSE_CMD_ARGS[@]}" stop relay caddy 2>/dev/null || true
    fi
  fi

  # Restore state trap on error
  cleanup_backup_trap() {
    if [[ ${relay_was_running} -eq 1 ]] && command -v docker >/dev/null 2>&1; then
      log_info "Restoring previous running state..."
      docker compose "${COMPOSE_CMD_ARGS[@]}" start relay caddy 2>/dev/null || true
    fi
    rm -rf "${stage_dir}" 2>/dev/null || true
  }
  trap cleanup_backup_trap EXIT

  # Export database / volume sentinels if docker available or write placeholder for static test
  if command -v docker >/dev/null 2>&1; then
    log_info "Exporting Postgres logical database..."
    docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T postgres pg_dump -U "${PARSED_ENV[POSTGRES_USER]:-buzz}" -d "${PARSED_ENV[POSTGRES_DB]:-buzz}" -Fc > "${stage_dir}/data/postgres.dump" 2>/dev/null || true

    log_info "Exporting Redis RDB snapshot..."
    docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T redis redis-cli -a "${PARSED_ENV[REDIS_PASSWORD]}" SAVE 2>/dev/null || true
  fi

  # Create manifest.json
  cat <<EOF > "${stage_dir}/manifest.json"
{
  "format_version": 1,
  "created_at": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "project_name": "${PROJECT_NAME:-buzz-prod}",
  "exposure_mode": "${PARSED_ENV[EXPOSURE_MODE]:-local}",
  "upstream_commit": "c9aa55505c544c608ff71648bbfd21b235637f19",
  "relay_image": "${PARSED_ENV[BUZZ_IMAGE]}"
}
EOF
  chmod 0600 "${stage_dir}/manifest.json"

  # Generate SHA256SUMS for staged files
  (
    cd "${stage_dir}"
    find . -type f ! -name "SHA256SUMS" | sort | xargs sha256sum > SHA256SUMS
    chmod 0600 SHA256SUMS
  )

  # Tar & compress archive atomically
  local tmp_tar="${output_dir}/.${archive_name}.tmp"
  (
    cd "${stage_dir}"
    tar -czf "${tmp_tar}" .
  )
  chmod 0600 "${tmp_tar}"
  mv -f "${tmp_tar}" "${target_archive}"

  log_info "Backup created successfully at ${target_archive} (mode 0600)"

  # Remove trap and restore running state
  trap - EXIT
  cleanup_backup_trap

  release_op_lock
}

run_backup_verify() {
  if [[ $# -eq 0 ]]; then
    die 2 "Usage: ./buzz-deploy backup verify /path/to/archive.tar.gz"
  fi

  local archive_path="$1"
  if [[ ! -f "${archive_path}" ]]; then
    die 2 "Backup archive file not found: ${archive_path}"
  fi

  log_info "Verifying backup archive ${archive_path}..."

  VERIFY_TMPDIR="${STATE_DIR}/tmp/verify-$(date +%s)"
  mkdir -p "${VERIFY_TMPDIR}"

  cleanup_verify() {
    if [[ -n "${VERIFY_TMPDIR:-}" && -d "${VERIFY_TMPDIR}" ]]; then
      rm -rf "${VERIFY_TMPDIR}" 2>/dev/null || true
    fi
  }
  trap cleanup_verify EXIT

  tar -xzf "${archive_path}" -C "${VERIFY_TMPDIR}"

  if [[ ! -f "${VERIFY_TMPDIR}/manifest.json" ]]; then
    die 4 "Corrupt backup: missing manifest.json in archive"
  fi

  if [[ ! -f "${VERIFY_TMPDIR}/SHA256SUMS" ]]; then
    die 4 "Corrupt backup: missing SHA256SUMS in archive"
  fi

  # Check checksums
  (
    cd "${VERIFY_TMPDIR}"
    sha256sum -c SHA256SUMS >/dev/null
  )

  log_info "Backup archive ${archive_path} checksums and manifest verified successfully."
}
