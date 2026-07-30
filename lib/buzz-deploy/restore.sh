#!/usr/bin/env bash
# lib/buzz-deploy/restore.sh - Guarded full restore workflow with preflight archive & store validation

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

  if [[ -L "${archive_path}" ]]; then
    die 4 "Backup archive must not be a symlink: ${archive_path}"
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

  log_info "Executing complete preflight verification of restore archive ${archive_path}..."

  # Structural preflight check before unpacking archive
  local struct_code=0
  validate_archive_structure_python "${archive_path}" || struct_code=$?
  if [[ ${struct_code} -ne 0 ]]; then
    die 4 "Unsafe restore archive structure (code ${struct_code}): header/symlink/traversal/duplicate rejected"
  fi

  ensure_state_dir
  local restore_timestamp
  restore_timestamp="$(date +%s%N)"
  RESTORE_TMPDIR="${STATE_DIR}/tmp/restore-stage-${restore_timestamp}"
  mkdir -p "${RESTORE_TMPDIR}"
  chmod 0700 "${RESTORE_TMPDIR}"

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

  # 1. Verify checksums before any state mutation
  (
    cd "${RESTORE_TMPDIR}"
    sha256sum -c SHA256SUMS >/dev/null
  )

  # 2. Validate staged .env file BEFORE stopping anything
  if [[ ! -f "${RESTORE_TMPDIR}/.env" ]]; then
    die 4 "Restore preflight failed: missing .env file in backup archive"
  fi

  parse_env_file "${RESTORE_TMPDIR}/.env"
  validate_env_map
  local restore_mode="${PARSED_ENV[EXPOSURE_MODE]:-local}"
  local staged_buzz_image="${PARSED_ENV[BUZZ_IMAGE]}"

  local current_commit=""
  current_commit="$(python3 - "${REPO_ROOT}/deploy/upstream.lock.json" << 'EOF'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
print(d.get("upstream", {}).get("commit", ""))
EOF
)"

  # 3. Parse and validate manifest.json (against expected project, upstream commit, relay image, mode, & required components)
  local mf_valid=0
  python3 - "${RESTORE_TMPDIR}/manifest.json" "${expected_project}" "${current_commit}" "${staged_buzz_image}" "${restore_mode}" << 'EOF' || mf_valid=$?
import json, sys

mf_path = sys.argv[1]
expected_proj = sys.argv[2]
expected_commit = sys.argv[3]
expected_image = sys.argv[4]
staged_mode = sys.argv[5]

with open(mf_path) as f:
    mf = json.load(f)

if mf.get("format_version") != 1:
    sys.exit(1)

if mf.get("project_name") != expected_proj:
    sys.exit(2)

if mf.get("upstream_commit") and mf.get("upstream_commit") != expected_commit:
    sys.exit(5)

if mf.get("relay_image") and mf.get("relay_image") != expected_image:
    sys.exit(6)

if mf.get("exposure_mode") != staged_mode:
    sys.exit(7)

comps = mf.get("components", {})
required = ["postgres", "redis", "minio", "git"]
for r in required:
    if not comps.get(r):
        sys.exit(3)

if staged_mode == "public-tls":
    if not comps.get("caddy_data") or not comps.get("caddy_config"):
        sys.exit(4)

sys.exit(0)
EOF

  if [[ ${mf_valid} -eq 1 ]]; then
    die 4 "Restore preflight failed: manifest format_version unsupported"
  elif [[ ${mf_valid} -eq 2 ]]; then
    die 4 "Restore preflight failed: manifest project_name mismatch"
  elif [[ ${mf_valid} -eq 3 ]]; then
    die 4 "Restore preflight failed: manifest missing required data store components"
  elif [[ ${mf_valid} -eq 4 ]]; then
    die 4 "Restore preflight failed: public-tls manifest missing required Caddy data/config components"
  elif [[ ${mf_valid} -eq 5 ]]; then
    die 4 "Restore preflight failed: manifest upstream commit mismatch"
  elif [[ ${mf_valid} -eq 6 ]]; then
    die 4 "Restore preflight failed: manifest relay image digest pin mismatch"
  elif [[ ${mf_valid} -eq 7 ]]; then
    die 4 "Restore preflight failed: manifest exposure mode does not match staged .env exposure mode"
  fi

  # 4. Check data store files presence and non-zero size
  if [[ ! -s "${RESTORE_TMPDIR}/data/postgres.dump" ]]; then
    die 4 "Restore preflight failed: missing or empty data/postgres.dump"
  fi
  if [[ ! -s "${RESTORE_TMPDIR}/data/redis.rdb" ]]; then
    die 4 "Restore preflight failed: missing or empty data/redis.rdb"
  fi
  if [[ ! -s "${RESTORE_TMPDIR}/data/minio.tar.gz" ]]; then
    die 4 "Restore preflight failed: missing or empty data/minio.tar.gz"
  fi
  if [[ ! -s "${RESTORE_TMPDIR}/data/git.tar.gz" ]]; then
    die 4 "Restore preflight failed: missing or empty data/git.tar.gz"
  fi

  # 5. Check Postgres dump header magic (PGDMP)
  local pg_hdr
  pg_hdr="$(head -c 5 "${RESTORE_TMPDIR}/data/postgres.dump" 2>/dev/null || echo "")"
  if [[ "${pg_hdr}" != "PGDMP" ]]; then
    die 4 "Restore preflight failed: postgres.dump does not have valid Postgres custom dump header"
  fi

  # 6. Check Redis RDB header magic (REDIS)
  local r_hdr
  r_hdr="$(head -c 5 "${RESTORE_TMPDIR}/data/redis.rdb" 2>/dev/null || echo "")"
  if [[ "${r_hdr}" != "REDIS" ]]; then
    die 4 "Restore preflight failed: redis.rdb does not have valid Redis RDB header"
  fi

  # 7. Validate nested inner archives
  validate_nested_archive_python "${RESTORE_TMPDIR}/data/minio.tar.gz" || die 4 "Restore preflight failed: invalid minio.tar.gz"
  validate_nested_archive_python "${RESTORE_TMPDIR}/data/git.tar.gz" || die 4 "Restore preflight failed: invalid git.tar.gz"

  if [[ -f "${RESTORE_TMPDIR}/data/caddy_data.tar.gz" ]]; then
    validate_nested_archive_python "${RESTORE_TMPDIR}/data/caddy_data.tar.gz" || die 4 "Restore preflight failed: invalid caddy_data.tar.gz"
  fi
  if [[ -f "${RESTORE_TMPDIR}/data/caddy_config.tar.gz" ]]; then
    validate_nested_archive_python "${RESTORE_TMPDIR}/data/caddy_config.tar.gz" || die 4 "Restore preflight failed: invalid caddy_config.tar.gz"
  fi

  log_info "Preflight validation passed completely. Stopping current running containers..."

  # Stop running stack cleanly using current production environment
  local env_file="${REPO_ROOT}/deploy/compose/.env"
  if [[ -f "${env_file}" ]]; then
    parse_env_file "${env_file}"
    local current_mode="${PARSED_ENV[EXPOSURE_MODE]:-local}"
    build_compose_args "${current_mode}"
    if ! run_docker_compose down; then
      die 5 "Failed to stop running container stack prior to restore."
    fi
  fi

  # Use staged environment and topology during volume cleanup and static store import
  export BUZZ_COMPOSE_ENV_FILE="${RESTORE_TMPDIR}/.env"

  log_info "Clearing existing data store volumes to ensure exact restoration..."
  if ! run_docker_compose run --rm --no-deps helper sh -c 'rm -rf /target/postgres/* /target/postgres/.* 2>/dev/null || true'; then
    die 5 "Postgres data volume cleanup failed."
  fi
  if ! run_docker_compose run --rm --no-deps helper sh -c 'rm -rf /target/redis/* /target/redis/.* 2>/dev/null || true'; then
    die 5 "Redis data volume cleanup failed."
  fi
  if ! run_docker_compose run --rm --no-deps helper sh -c 'rm -rf /target/minio/* /target/minio/.* 2>/dev/null || true'; then
    die 5 "MinIO data volume cleanup failed."
  fi
  if ! run_docker_compose run --rm --no-deps helper sh -c 'rm -rf /target/git/* /target/git/.* 2>/dev/null || true'; then
    die 5 "Git data volume cleanup failed."
  fi

  if [[ "${restore_mode}" == "public-tls" ]]; then
    if ! run_docker_compose run --rm --no-deps helper sh -c 'rm -rf /target/caddy-data/* /target/caddy-data/.* /target/caddy-config/* /target/caddy-config/.* 2>/dev/null || true'; then
      die 5 "Caddy data volume cleanup failed."
    fi
  fi

  # Import static store archives using helper container while target stores remain STOPPED
  log_info "Restoring MinIO media objects into clean volume..."
  if ! run_docker_compose run --rm --no-deps -v "${RESTORE_TMPDIR}/data/minio.tar.gz:/tmp/minio.tar.gz:ro" helper tar -xzf /tmp/minio.tar.gz -C /target/minio; then
    die 5 "Failed to restore MinIO media data"
  fi

  log_info "Restoring Git repositories into clean volume..."
  if ! run_docker_compose run --rm --no-deps -v "${RESTORE_TMPDIR}/data/git.tar.gz:/tmp/git.tar.gz:ro" helper tar -xzf /tmp/git.tar.gz -C /target/git; then
    die 5 "Failed to restore Git repository data"
  fi

  log_info "Restoring Redis snapshot into clean volume..."
  if ! run_docker_compose run --rm --no-deps -v "${RESTORE_TMPDIR}/data/redis.rdb:/tmp/redis.rdb:ro" helper cp /tmp/redis.rdb /target/redis/dump.rdb; then
    die 5 "Failed to restore Redis dataset"
  fi

  if [[ "${restore_mode}" == "public-tls" ]]; then
    if [[ -f "${RESTORE_TMPDIR}/data/caddy_data.tar.gz" ]]; then
      log_info "Restoring Caddy TLS certificate state..."
      if ! run_docker_compose run --rm --no-deps -v "${RESTORE_TMPDIR}/data/caddy_data.tar.gz:/tmp/caddy_data.tar.gz:ro" helper tar -xzf /tmp/caddy_data.tar.gz -C /target/caddy-data; then
        die 5 "Failed to restore Caddy data volume"
      fi
    fi
    if [[ -f "${RESTORE_TMPDIR}/data/caddy_config.tar.gz" ]]; then
      log_info "Restoring Caddy configuration state..."
      if ! run_docker_compose run --rm --no-deps -v "${RESTORE_TMPDIR}/data/caddy_config.tar.gz:/tmp/caddy_config.tar.gz:ro" helper tar -xzf /tmp/caddy_config.tar.gz -C /target/caddy-config; then
        die 5 "Failed to restore Caddy config volume"
      fi
    fi
  fi

  # Promote staged .env and protected state to production
  log_info "Restoring configuration file .env..."
  cp "${RESTORE_TMPDIR}/.env" "${env_file}"
  chmod 0600 "${env_file}"

  local public_accepted="false"
  [[ "${restore_mode}" == "public-tls" ]] && public_accepted="true"
  local state_file="${STATE_DIR}/state.env"
  local state_content
  state_content=$(cat <<EOF
EXPOSURE_MODE=${restore_mode}
PUBLIC_EXPOSURE_ACCEPTED=${public_accepted}
INITIALIZED_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
SCHEMA_VERSION=1
EOF
)
  atomic_write "${state_file}" "${state_content}"

  unset BUZZ_COMPOSE_ENV_FILE

  parse_env_file "${env_file}"
  validate_env_map
  build_compose_args "${restore_mode}"

  # Start database container and load logical dump
  log_info "Starting database and storage services..."
  if ! run_docker_compose up -d postgres redis minio; then
    die 5 "Failed to start database and storage containers for restore."
  fi

  log_info "Restoring Postgres database..."
  local pg_user="${PARSED_ENV[POSTGRES_USER]:-buzz}"
  local pg_db="${PARSED_ENV[POSTGRES_DB]:-buzz}"
  local tries=0
  until run_docker_compose exec -T postgres pg_isready -U "${pg_user}" -d "${pg_db}" >/dev/null 2>&1; do
    tries=$((tries + 1))
    if [[ ${tries} -gt 30 ]]; then
      die 5 "Postgres failed to become ready during restore"
    fi
    sleep 1
  done

  if ! run_docker_compose exec -T postgres pg_restore -U "${pg_user}" -d "${pg_db}" < "${RESTORE_TMPDIR}/data/postgres.dump"; then
    die 5 "Postgres data restoration failed"
  fi

  # Start full application stack
  log_info "Starting full application stack..."
  if ! run_docker_compose up -d --wait; then
    die 5 "Restored stack failed container readiness checks."
  fi

  log_info "Full store restore and readiness validation completed successfully."
  release_op_lock
}
