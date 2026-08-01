#!/usr/bin/env bash
# lib/buzz-deploy/restore.sh - Guarded full restore workflow with preflight archive & store validation

set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/buzz-deploy/common.sh
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=lib/buzz-deploy/compose.sh
source "${SCRIPT_DIR}/compose.sh"
# shellcheck source=lib/buzz-deploy/utility_runner.sh
source "${SCRIPT_DIR}/utility_runner.sh"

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

  if [[ -L "${archive_path}" ]]; then
    die 4 "Backup archive must not be a symlink: ${archive_path}"
  fi

  local expected_project="${PROJECT_NAME:-buzz-prod}"
  if [[ "${confirm_project}" != "${expected_project}" ]]; then
    die 4 "Destructive restore requires '--confirm-project ${expected_project}' confirmation string."
  fi

  if ! command -v docker >/dev/null 2>&1; then
    die 3 "Docker is required to execute full store restoration. Docker executable not found."
  fi
  if ! docker info >/dev/null 2>&1; then
    die 3 "Docker daemon is not reachable. Cannot perform restore without Docker."
  fi

  acquire_op_lock
  verify_provenance_and_locks

  log_info "Executing complete preflight verification of restore archive ${archive_path}..."

  ensure_state_dir
  local restore_timestamp
  restore_timestamp="$(date +%s%N)"
  RESTORE_TMPDIR="${STATE_DIR}/tmp/restore-stage-${restore_timestamp}"
  RESTORE_PLAN_FILE="${RESTORE_TMPDIR}/restore-plan.json"
  mkdir -p "${RESTORE_TMPDIR}"
  chmod 0700 "${RESTORE_TMPDIR}"

  cleanup_preflight_stage() {
    if [[ -n "${RESTORE_TMPDIR:-}" && -d "${RESTORE_TMPDIR}" ]]; then
      rm -rf "${RESTORE_TMPDIR}" 2>/dev/null || true
    fi
  }

  local lock_file="${REPO_ROOT}/deploy/upstream.lock.json"

  # Detect exposure_mode in staged archive manifest to pass expected_mode to validator
  local restore_mode
  restore_mode="$(python3 - "${archive_path}" << 'EOF'
import tarfile, json, sys
try:
    with tarfile.open(sys.argv[1], "r:*") as t:
        m = t.extractfile("manifest.json")
        d = json.load(m)
        print(d.get("exposure_mode", "local"))
except Exception:
    print("local")
EOF
)"

  # FULL PREFLIGHT BARRIER - NO CONTAINER / VOLUME / ENV / STATE MUTATION UNTIL SUCCESS
  if ! python3 "${SCRIPT_DIR}/archive_protocol.py" validate \
    --archive "${archive_path}" \
    --staging-dir "${RESTORE_TMPDIR}" \
    --expected-project "${expected_project}" \
    --expected-mode "${restore_mode}" \
    --lock-file "${lock_file}" \
    --output-plan "${RESTORE_PLAN_FILE}"; then
    cleanup_preflight_stage
    die 4 "Restore preflight validation failed for ${archive_path}. No containers, volumes, or state were modified."
  fi

  log_info "Archive preflight validation passed completely. Beginning deployment mutation..."

  # Post-barrier: Write restore journal and backup current .env
  local journal_file="${STATE_DIR}/restore-in-progress.json"
  local env_backup_dir="${STATE_DIR}/recovery-env-${restore_timestamp}"
  mkdir -p "${env_backup_dir}"
  chmod 0700 "${env_backup_dir}"

  local current_env="${REPO_ROOT}/deploy/compose/.env"
  if [[ -f "${current_env}" ]]; then
    cp "${current_env}" "${env_backup_dir}/.env.bak"
    chmod 0600 "${env_backup_dir}/.env.bak"
  fi

  local journal_content
  journal_content=$(cat <<EOF
{
  "phase": "PRE_MUTATION",
  "archive_path": "${archive_path}",
  "timestamp": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "mode": "${restore_mode}"
}
EOF
)
  atomic_write "${journal_file}" "${journal_content}"

  # Step 2: Stop and remove current project containers (preserve volumes initially)
  log_info "Stopping and removing existing project containers..."
  if [[ -f "${current_env}" ]]; then
    parse_env_file "${current_env}"
    local old_mode="${PARSED_ENV[EXPOSURE_MODE]:-local}"
    build_compose_args "${old_mode}" "${current_env}"
    run_docker_compose down --remove-orphans 2>/dev/null || true
  fi

  # Step 3: Remove planned managed volumes
  log_info "Removing managed target store volumes..."
  local target_vols=("buzz-postgres-data" "buzz-redis-data" "buzz-minio-data" "buzz-git-data")
  if [[ "${restore_mode}" == "public-tls" ]]; then
    target_vols+=("buzz-caddy-data" "buzz-caddy-config")
  fi

  for vk in "${target_vols[@]}"; do
    local phys_vol="${expected_project}_${vk}"
    if docker volume inspect "${phys_vol}" >/dev/null 2>&1; then
      docker volume rm "${phys_vol}" 2>/dev/null || die 4 "Failed to remove managed volume ${phys_vol}."
    fi
  done

  # Step 4: Install staged .env
  log_info "Installing staged environment configuration..."
  cp "${RESTORE_TMPDIR}/payload/config.env" "${current_env}"
  chmod 0600 "${current_env}"

  parse_env_file "${current_env}"
  validate_env_map
  build_compose_args "${restore_mode}" "${current_env}"

  # Update journal phase
  journal_content=$(cat <<EOF
{
  "phase": "VOLUMES_RECREATED",
  "archive_path": "${archive_path}",
  "timestamp": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "mode": "${restore_mode}"
}
EOF
)
  atomic_write "${journal_file}" "${journal_content}"

  # Step 5: Create target topology (creates Compose volumes with correct labels)
  log_info "Creating target Compose topology..."
  if ! run_docker_compose up --no-start; then
    die 4 "Failed to create target Compose topology for restore."
  fi

  # Step 6: Import Git, Redis, and Caddy payloads into stopped volumes using utility runner
  log_info "Restoring Git repository storage data..."
  run_filesystem_utility "${restore_mode}" "${current_env}" "buzz-git-data" "git" "rw" "${RESTORE_TMPDIR}/payload" "ro" "/target_host" sh -c "
    cd /target/volume && tar -xf /target_host/git.volume.tar
  " || die 4 "Failed to restore Git payload."

  log_info "Restoring Redis RDB snapshot..."
  # The digest-pinned Redis 7 image runs as UID 999/GID 1000 and prioritizes
  # its multipart AOF when append-only mode is enabled. Install the RDB as both
  # the conventional snapshot and the AOF base with least-privilege modes.
  run_filesystem_utility "${restore_mode}" "${current_env}" "buzz-redis-data" "redis" "rw" "${RESTORE_TMPDIR}/payload" "ro" "/target_host" sh -c "
    rm -rf /target/volume/* &&
    install -o 999 -g 1000 -m 0640 /target_host/redis.rdb /target/volume/dump.rdb &&
    install -d -o 999 -g 1000 -m 0750 /target/volume/appendonlydir &&
    install -o 999 -g 1000 -m 0640 /target_host/redis.rdb /target/volume/appendonlydir/appendonly.aof.1.base.rdb &&
    printf '%s\n' 'file appendonly.aof.1.base.rdb seq 1 type b' > /target/volume/appendonlydir/appendonly.aof.manifest &&
    chown 999:1000 /target/volume/appendonlydir/appendonly.aof.manifest &&
    chmod 0640 /target/volume/appendonlydir/appendonly.aof.manifest
  " || die 4 "Failed to restore Redis payload."

  if [[ "${restore_mode}" == "public-tls" ]]; then
    log_info "Restoring Caddy TLS data..."
    run_filesystem_utility "${restore_mode}" "${current_env}" "buzz-caddy-data" "caddy-data" "rw" "${RESTORE_TMPDIR}/payload" "ro" "/target_host" sh -c "
      cd /target/volume && tar -xf /target_host/caddy-data.volume.tar
    " || die 4 "Failed to restore Caddy data payload."

    log_info "Restoring Caddy config..."
    run_filesystem_utility "${restore_mode}" "${current_env}" "buzz-caddy-config" "caddy-config" "rw" "${RESTORE_TMPDIR}/payload" "ro" "/target_host" sh -c "
      cd /target/volume && tar -xf /target_host/caddy-config.volume.tar
    " || die 4 "Failed to restore Caddy config payload."
  fi

  # Step 7: Initialize and restore PostgreSQL
  log_info "Starting PostgreSQL store..."
  if ! run_docker_compose up -d postgres; then
    die 4 "Failed to start postgres service for restore."
  fi

  local pg_user="${PARSED_ENV[POSTGRES_USER]:-buzz}"
  local pg_db="${PARSED_ENV[POSTGRES_DB]:-buzz}"
  local tries=0
  until run_docker_compose exec -T postgres pg_isready -U "${pg_user}" -d "${pg_db}" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [[ ${tries} -gt 30 ]]; then
      die 4 "Postgres failed to become ready during restore."
    fi
    sleep 1
  done

  log_info "Restoring PostgreSQL database dump..."
  if ! run_docker_compose exec -T postgres pg_restore -U "${pg_user}" -d "${pg_db}" --exit-on-error --clean --if-exists --no-owner --no-privileges < "${RESTORE_TMPDIR}/payload/postgresql.dump"; then
    die 4 "PostgreSQL restore failed."
  fi

  # Step 8: Start MinIO and import objects via API
  log_info "Starting MinIO storage service..."
  if ! run_docker_compose up -d minio minio-init; then
    die 4 "Failed to start MinIO service."
  fi

  local s3_key="${PARSED_ENV[BUZZ_S3_ACCESS_KEY]}"
  local s3_sec="${PARSED_ENV[BUZZ_S3_SECRET_KEY]}"
  local s3_bucket="${PARSED_ENV[BUZZ_S3_BUCKET]:-buzz-media}"

  log_info "Restoring MinIO objects..."
  mkdir -p "${RESTORE_TMPDIR}/minio_extracted"
  run_filesystem_utility "${restore_mode}" "${current_env}" "buzz-postgres-data" "postgres" "ro" "${RESTORE_TMPDIR}" "rw" "/target_host" sh -c "
    cd /target_host/minio_extracted && tar -xf /target_host/payload/minio.objects.tar
  " || die 4 "Failed to unpack minio.objects.tar."

  run_minio_utility "${restore_mode}" "${current_env}" "${RESTORE_TMPDIR}/minio_extracted" sh -c "
    mc alias set myminio http://minio:9000 '${s3_key}' '${s3_sec}' >/dev/null &&
    mc mirror /staging/ myminio/'${s3_bucket}'
  " || die 4 "Failed to mirror objects to MinIO."

  rm -rf "${RESTORE_TMPDIR}/minio_extracted"

  # Step 9: Start complete stack & check health
  log_info "Starting full application stack..."
  if ! run_docker_compose up -d --wait; then
    die 4 "Restored stack failed container health/readiness checks."
  fi

  # Step 10: Store-native post-import validations
  log_info "Validating store integrity post-restore..."
  if ! run_docker_compose exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli ping' | grep -q "PONG"; then
    die 4 "Post-restore Redis health validation failed."
  fi

  # Step 11: Update active provenance lock and clear journals
  local lock_file="${REPO_ROOT}/deploy/upstream.lock.json"
  cp "${lock_file}" "${STATE_DIR}/active-lock.json"
  chmod 0600 "${STATE_DIR}/active-lock.json"

  rm -f "${journal_file}"
  rm -rf "${env_backup_dir}"
  cleanup_preflight_stage

  log_info "Full store restore and readiness validation completed successfully."
  release_op_lock
}
