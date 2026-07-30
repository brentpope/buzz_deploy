#!/usr/bin/env bash
# lib/buzz-deploy/restore.sh - Guarded full restore workflow with strict archive member validation

set -euo pipefail

run_restore() {
  local archive_path=""
  local confirm_project=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --confirm-project)
        [[ $# -lt 2 ]] && die 2 "--confirm-project requires a project name value"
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

  # Require exact project name confirmation
  local expected_project="${PROJECT_NAME:-buzz-prod}"
  if [[ "${confirm_project}" != "${expected_project}" ]]; then
    die 4 "Destructive restore requires '--confirm-project ${expected_project}' confirmation string."
  fi

  # Require Docker Engine for restore
  if ! command -v docker >/dev/null 2>&1; then
    die 3 "Docker is required to execute full store restoration. Docker executable not found."
  fi
  if ! docker info >/dev/null 2>&1; then
    die 3 "Docker daemon is not reachable. Cannot perform restore without Docker."
  fi

  acquire_op_lock
  verify_provenance_and_locks

  log_info "Preflight verification of restore archive ${archive_path}..."

  ensure_state_dir
  local restore_timestamp
  restore_timestamp="$(date +%s)"
  RESTORE_TMPDIR="${STATE_DIR}/tmp/restore-stage-${restore_timestamp}"
  mkdir -p "${RESTORE_TMPDIR}"

  cleanup_restore_stage() {
    if [[ -n "${RESTORE_TMPDIR:-}" && -d "${RESTORE_TMPDIR}" ]]; then
      rm -rf "${RESTORE_TMPDIR}" 2>/dev/null || true
    fi
  }
  trap cleanup_restore_stage EXIT

  # Whitelist member check before extraction
  local members
  members="$(tar -tzf "${archive_path}")"
  local line
  while IFS= read -r line; do
    [[ -z "${line}" ]] && continue
    # Normalize path
    local clean_line="${line#./}"
    clean_line="${clean_line%/}"
    [[ -z "${clean_line}" ]] && continue

    # Traversal check
    if [[ "${line}" == *".."* || "${line}" == /* ]]; then
      die 4 "Corrupt/malicious backup archive: path traversal detected '${line}'"
    fi

    # Whitelist pattern check: .env, manifest.json, SHA256SUMS, data/*
    case "${clean_line}" in
      .env|manifest.json|SHA256SUMS|data|data/*)
        ;;
      *)
        die 4 "Untrusted backup archive member rejected: '${clean_line}'. Archives cannot supply executable scripts or Compose files."
        ;;
    esac
  done <<< "${members}"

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

  # Check data stores presence
  if [[ ! -s "${RESTORE_TMPDIR}/data/postgres.dump" ]]; then
    die 4 "Restore preflight failed: missing or empty data/postgres.dump"
  fi
  if [[ ! -s "${RESTORE_TMPDIR}/data/redis.rdb" ]]; then
    die 4 "Restore preflight failed: missing or empty data/redis.rdb"
  fi

  # Stop running stack
  local env_file="${REPO_ROOT}/deploy/compose/.env"
  if [[ -f "${env_file}" ]]; then
    parse_env_file "${env_file}"
    local current_mode="${PARSED_ENV[EXPOSURE_MODE]:-local}"
    log_info "Stopping current running containers prior to restore..."
    build_compose_args "${current_mode}"
    docker compose "${COMPOSE_CMD_ARGS[@]}" down 2>/dev/null || true
  fi

  # 1. Restore configuration file .env
  log_info "Restoring configuration file .env..."
  cp "${RESTORE_TMPDIR}/.env" "${env_file}"
  chmod 0600 "${env_file}"

  parse_env_file "${env_file}"
  validate_env_map
  local mode="${PARSED_ENV[EXPOSURE_MODE]:-local}"
  build_compose_args "${mode}"

  # 2. Start data store containers for restoration
  log_info "Starting database and storage services..."
  docker compose "${COMPOSE_CMD_ARGS[@]}" up -d postgres redis minio

  # 3. Restore Postgres data
  log_info "Restoring Postgres database..."
  local pg_user="${PARSED_ENV[POSTGRES_USER]:-buzz}"
  local pg_db="${PARSED_ENV[POSTGRES_DB]:-buzz}"
  # Wait for postgres readiness
  local tries=0
  until docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T postgres pg_isready -U "${pg_user}" -d "${pg_db}" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [[ ${tries} -gt 30 ]]; then
      die 5 "Postgres failed to become ready during restore"
    fi
    sleep 1
  done

  docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T postgres pg_restore -U "${pg_user}" -d "${pg_db}" --clean --if-exists < "${RESTORE_TMPDIR}/data/postgres.dump" 2>/dev/null || \
    docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T postgres pg_restore -U "${pg_user}" -d "${pg_db}" < "${RESTORE_TMPDIR}/data/postgres.dump"

  # 4. Restore Redis data
  log_info "Restoring Redis dataset..."
  docker compose "${COMPOSE_CMD_ARGS[@]}" stop redis
  docker compose "${COMPOSE_CMD_ARGS[@]}" cp "${RESTORE_TMPDIR}/data/redis.rdb" redis:/data/dump.rdb
  docker compose "${COMPOSE_CMD_ARGS[@]}" start redis

  # 5. Restore MinIO data
  log_info "Restoring MinIO media objects..."
  if [[ -s "${RESTORE_TMPDIR}/data/minio.tar.gz" ]]; then
    docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T minio tar -xzf - -C /data < "${RESTORE_TMPDIR}/data/minio.tar.gz"
  fi

  # 6. Restore Git repository data
  log_info "Restoring Git repositories..."
  docker compose "${COMPOSE_CMD_ARGS[@]}" up -d relay
  if [[ -s "${RESTORE_TMPDIR}/data/git.tar.gz" ]]; then
    docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T relay tar -xzf - -C /data/git < "${RESTORE_TMPDIR}/data/git.tar.gz"
  fi

  # 7. Restore Caddy state if applicable
  if [[ "${mode}" == "public-tls" && -s "${RESTORE_TMPDIR}/data/caddy.tar.gz" ]]; then
    log_info "Restoring Caddy TLS certificate state..."
    docker compose "${COMPOSE_CMD_ARGS[@]}" up -d caddy
    docker compose "${COMPOSE_CMD_ARGS[@]}" exec -T caddy tar -xzf - -C /data < "${RESTORE_TMPDIR}/data/caddy.tar.gz"
  fi

  # 8. Start full stack and run readiness validation
  log_info "Starting full application stack..."
  if ! docker compose "${COMPOSE_CMD_ARGS[@]}" up -d --wait; then
    die 5 "Restored stack failed container readiness checks."
  fi

  log_info "Full store restore and readiness validation completed successfully."
  release_op_lock
}
