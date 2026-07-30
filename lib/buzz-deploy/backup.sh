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
        [[ $# -lt 2 ]] && die 2 "--output requires a path argument"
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

  # 1. Destination path safety and canonicalization
  if [[ "${output_dir}" != /* ]]; then
    die 2 "--output path must be an absolute path starting with '/'"
  fi

  if [[ ! -d "${output_dir}" ]]; then
    mkdir -p "${output_dir}"
    chmod 0700 "${output_dir}"
  fi

  local abs_output abs_repo
  abs_output="$(realpath "${output_dir}")"
  abs_repo="$(realpath "${REPO_ROOT}")"

  if [[ "${abs_output}" == "${abs_repo}" || "${abs_output}" == "${abs_repo}"/* ]]; then
    die 4 "Backup output directory '${output_dir}' must be outside the repository worktree."
  fi

  # 2. Require Docker Engine for backup
  if ! command -v docker >/dev/null 2>&1; then
    die 3 "Docker is required to create a verified full data backup. Docker executable not found."
  fi
  if ! docker info >/dev/null 2>&1; then
    die 3 "Docker daemon is not reachable. Cannot perform backup without Docker."
  fi

  acquire_op_lock
  verify_provenance_and_locks

  local env_file="${REPO_ROOT}/deploy/compose/.env"
  if [[ ! -f "${env_file}" ]]; then
    die 4 "Configuration file .env missing; run './buzz-deploy init' before backing up."
  fi
  parse_env_file "${env_file}"
  validate_env_map

  local mode="${PARSED_ENV[EXPOSURE_MODE]:-local}"
  build_compose_args "${mode}"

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

  # Copy configuration file .env (never copy untrusted compose files into backup bundle)
  cp "${env_file}" "${stage_dir}/.env"
  chmod 0600 "${stage_dir}/.env"

  # Quiesce application writes
  local relay_was_running=0
  if docker compose "${COMPOSE_CMD_ARGS[@]}" ps --services --filter "status=running" 2>/dev/null | grep -q "relay"; then
    relay_was_running=1
    log_info "Quiescing application writes (stopping relay/caddy)..."
    if [[ "${mode}" == "public-tls" ]]; then
      docker compose "${COMPOSE_CMD_ARGS[@]}" stop relay caddy
    else
      docker compose "${COMPOSE_CMD_ARGS[@]}" stop relay
    fi
  fi

  cleanup_backup_trap() {
    if [[ ${relay_was_running} -eq 1 ]]; then
      log_info "Restoring previous running state..."
      if [[ "${mode}" == "public-tls" ]]; then
        docker compose "${COMPOSE_CMD_ARGS[@]}" start relay caddy 2>/dev/null || true
      else
        docker compose "${COMPOSE_CMD_ARGS[@]}" start relay 2>/dev/null || true
      fi
    fi
    rm -rf "${stage_dir}" 2>/dev/null || true
  }
  trap cleanup_backup_trap EXIT

  # Export 1: Postgres logical dump
  log_info "Exporting Postgres logical database..."
  local pg_user="${PARSED_ENV[POSTGRES_USER]:-buzz}"
  local pg_db="${PARSED_ENV[POSTGRES_DB]:-buzz}"
  if ! docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T postgres pg_dump -U "${pg_user}" -d "${pg_db}" -Fc > "${stage_dir}/data/postgres.dump"; then
    die 5 "Postgres export failed"
  fi
  if [[ ! -s "${stage_dir}/data/postgres.dump" ]]; then
    die 5 "Postgres export produced empty file"
  fi

  # Export 2: Redis snapshot (use REDISCLI_AUTH env var to avoid CLI password exposure)
  log_info "Exporting Redis RDB snapshot..."
  if ! docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T -e REDISCLI_AUTH="${PARSED_ENV[REDIS_PASSWORD]}" redis redis-cli SAVE >/dev/null; then
    die 5 "Redis SAVE command failed"
  fi
  if ! docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T redis cat /data/dump.rdb > "${stage_dir}/data/redis.rdb"; then
    die 5 "Redis RDB export failed"
  fi
  if [[ ! -s "${stage_dir}/data/redis.rdb" ]]; then
    die 5 "Redis RDB export produced empty file"
  fi

  # Export 3: MinIO volume contents
  log_info "Exporting MinIO media storage data..."
  if ! docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T minio tar -czf - -C /data . > "${stage_dir}/data/minio.tar.gz"; then
    die 5 "MinIO data export failed"
  fi
  if [[ ! -s "${stage_dir}/data/minio.tar.gz" ]]; then
    die 5 "MinIO export produced empty archive"
  fi

  # Export 4: Git repository data
  log_info "Exporting Git repository storage data..."
  if ! docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T relay tar -czf - -C /data/git . > "${stage_dir}/data/git.tar.gz"; then
    die 5 "Git data export failed"
  fi
  if [[ ! -s "${stage_dir}/data/git.tar.gz" ]]; then
    die 5 "Git export produced empty archive"
  fi

  # Export 5: Caddy data volume (if public-tls mode)
  local has_caddy_backup=false
  if [[ "${mode}" == "public-tls" ]]; then
    log_info "Exporting Caddy TLS state data..."
    if docker compose "${COMPOSE_CMD_ARGS[@]}" ps --services | grep -q "caddy"; then
      if docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T caddy tar -czf - -C /data . > "${stage_dir}/data/caddy.tar.gz" 2>/dev/null; then
        has_caddy_backup=true
      fi
    fi
  fi

  # Create manifest.json with store completion status
  cat <<EOF > "${stage_dir}/manifest.json"
{
  "format_version": 1,
  "created_at": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "project_name": "${PROJECT_NAME:-buzz-prod}",
  "exposure_mode": "${mode}",
  "upstream_commit": "c9aa55505c544c608ff71648bbfd21b235637f19",
  "relay_image": "${PARSED_ENV[BUZZ_IMAGE]}",
  "components": {
    "postgres": true,
    "redis": true,
    "minio": true,
    "git": true,
    "caddy": ${has_caddy_backup}
  }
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

  ensure_state_dir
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

  # Verify data stores presence and non-zero size
  if [[ ! -s "${VERIFY_TMPDIR}/data/postgres.dump" ]]; then
    die 4 "Corrupt backup: missing or empty postgres.dump"
  fi
  if [[ ! -s "${VERIFY_TMPDIR}/data/redis.rdb" ]]; then
    die 4 "Corrupt backup: missing or empty redis.rdb"
  fi
  if [[ ! -s "${VERIFY_TMPDIR}/data/minio.tar.gz" ]]; then
    die 4 "Corrupt backup: missing or empty minio.tar.gz"
  fi
  if [[ ! -s "${VERIFY_TMPDIR}/data/git.tar.gz" ]]; then
    die 4 "Corrupt backup: missing or empty git.tar.gz"
  fi

  log_info "Backup archive ${archive_path} checksums, manifest, and data store components verified successfully."
}
