#!/usr/bin/env bash
# lib/buzz-deploy/backup.sh - Consistent maintenance-quiesced backups and strict verification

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

  if [[ -L "${output_dir}" ]]; then
    die 4 "Backup output directory '${output_dir}' must not be a symlink."
  fi

  if [[ ! -d "${output_dir}" ]]; then
    local old_umask
    old_umask="$(umask)"
    umask 077
    mkdir -p "${output_dir}"
    chmod 0700 "${output_dir}"
    umask "${old_umask}"
  fi

  # Ownership & permissions check on existing output directory
  local current_uid dir_uid dir_mode
  current_uid="$(id -u)"
  dir_uid="$(stat -c "%u" "${output_dir}" 2>/dev/null || stat -f "%u" "${output_dir}")"
  if [[ "${dir_uid}" != "${current_uid}" && "${current_uid}" != "0" ]]; then
    die 4 "Backup output directory '${output_dir}' is owned by UID ${dir_uid}, expected UID ${current_uid}."
  fi

  dir_mode="$(stat -c "%a" "${output_dir}" 2>/dev/null || stat -f "%Lp" "${output_dir}")"
  if [[ "${dir_mode}" =~ [2367]$ || "${dir_mode}" =~ [2367].$ ]]; then
    die 4 "Backup output directory '${output_dir}' permissions (${dir_mode}) are unsafe (group/world writable)."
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
  local tmp_tar="${output_dir}/.${archive_name}.tmp"

  if [[ -f "${target_archive}" || -L "${target_archive}" ]]; then
    die 4 "Target backup archive '${target_archive}' already exists or is a symlink."
  fi
  if [[ -f "${tmp_tar}" || -L "${tmp_tar}" ]]; then
    die 4 "Temporary backup archive '${tmp_tar}' already exists or is a symlink."
  fi

  # Stage in temporary directory under STATE_DIR
  ensure_state_dir
  local stage_dir="${STATE_DIR}/tmp/backup-stage-${timestamp}"
  mkdir -p "${stage_dir}/data"
  chmod 0700 "${stage_dir}" "${stage_dir}/data"

  log_info "Preparing backup archive ${archive_name}..."

  # Install recovery handling BEFORE stopping any service
  local relay_was_running=0
  local caddy_was_running=0
  local backup_failed=0
  local recovery_failed=0

  if run_docker_compose ps --services --filter "status=running" 2>/dev/null | grep -q "^relay$"; then
    relay_was_running=1
  fi
  if [[ "${mode}" == "public-tls" ]] && run_docker_compose ps --services --filter "status=running" 2>/dev/null | grep -q "^caddy$"; then
    caddy_was_running=1
  fi

  cleanup_backup_trap() {
    if [[ ${relay_was_running} -eq 1 || ${caddy_was_running} -eq 1 ]]; then
      log_info "Restoring previous running state..."
      if ! run_docker_compose up -d --wait >/dev/null 2>&1; then
        log_err "CRITICAL: Failed to restore services to running state following backup."
        recovery_failed=1
      fi
    fi
    rm -rf "${stage_dir}" 2>/dev/null || true
    if [[ -f "${tmp_tar}" ]]; then
      rm -f "${tmp_tar}" 2>/dev/null || true
    fi
  }
  trap cleanup_backup_trap EXIT

  # Copy configuration file .env
  cp "${env_file}" "${stage_dir}/.env"
  chmod 0600 "${stage_dir}/.env"

  # Quiesce application writes (stop relay and caddy)
  if [[ ${relay_was_running} -eq 1 || ${caddy_was_running} -eq 1 ]]; then
    log_info "Quiescing application writes (stopping relay/caddy)..."
    if [[ "${mode}" == "public-tls" ]]; then
      if ! run_docker_compose stop relay caddy; then
        die 5 "Failed to stop relay and caddy services for backup quiescence."
      fi
    else
      if ! run_docker_compose stop relay; then
        die 5 "Failed to stop relay service for backup quiescence."
      fi
    fi
  fi

  # Export 1: Postgres logical dump
  log_info "Exporting Postgres logical database..."
  local pg_user="${PARSED_ENV[POSTGRES_USER]:-buzz}"
  local pg_db="${PARSED_ENV[POSTGRES_DB]:-buzz}"
  if ! run_docker_compose exec -T postgres pg_dump -U "${pg_user}" -d "${pg_db}" -Fc > "${stage_dir}/data/postgres.dump"; then
    die 5 "Postgres export failed"
  fi
  if [[ ! -s "${stage_dir}/data/postgres.dump" ]]; then
    die 5 "Postgres export produced empty file"
  fi

  # Export 2: Redis snapshot
  log_info "Exporting Redis RDB snapshot..."
  if ! run_docker_compose exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli SAVE' >/dev/null; then
    die 5 "Redis SAVE command failed"
  fi
  if ! run_docker_compose exec -T redis cat /data/dump.rdb > "${stage_dir}/data/redis.rdb"; then
    die 5 "Redis RDB export failed"
  fi
  if [[ ! -s "${stage_dir}/data/redis.rdb" ]]; then
    die 5 "Redis RDB export produced empty file"
  fi

  # Export 3: MinIO volume contents using dedicated helper container with mounted volume
  log_info "Exporting MinIO media storage data..."
  if ! run_docker_compose run --rm --no-deps helper tar -czf - -C /target/minio . > "${stage_dir}/data/minio.tar.gz"; then
    die 5 "MinIO data export failed"
  fi
  if [[ ! -s "${stage_dir}/data/minio.tar.gz" ]]; then
    die 5 "MinIO export produced empty archive"
  fi

  # Export 4: Git repository data using dedicated helper container with mounted volume
  log_info "Exporting Git repository storage data..."
  if ! run_docker_compose run --rm --no-deps helper tar -czf - -C /target/git . > "${stage_dir}/data/git.tar.gz"; then
    die 5 "Git data export failed"
  fi
  if [[ ! -s "${stage_dir}/data/git.tar.gz" ]]; then
    die 5 "Git export produced empty archive"
  fi

  # Export 5 & 6: Caddy data and config volumes (mandatory in public-tls mode)
  local has_caddy_backup=false
  if [[ "${mode}" == "public-tls" ]]; then
    log_info "Exporting Caddy TLS state and config data..."
    if ! run_docker_compose run --rm --no-deps helper tar -czf - -C /target/caddy-data . > "${stage_dir}/data/caddy_data.tar.gz"; then
      die 5 "Caddy data volume export failed"
    fi
    if ! run_docker_compose run --rm --no-deps helper tar -czf - -C /target/caddy-config . > "${stage_dir}/data/caddy_config.tar.gz"; then
      die 5 "Caddy config volume export failed"
    fi
    if [[ ! -s "${stage_dir}/data/caddy_data.tar.gz" || ! -s "${stage_dir}/data/caddy_config.tar.gz" ]]; then
      die 5 "Caddy export produced empty archive file"
    fi
    has_caddy_backup=true
  fi

  # Read dynamic upstream commit SHA from lock file
  local current_commit=""
  current_commit="$(python3 - "${REPO_ROOT}/deploy/upstream.lock.json" << 'EOF'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
print(d.get("upstream", {}).get("commit", ""))
EOF
)"

  if [[ -z "${current_commit}" ]]; then
    die 4 "Failed to read upstream commit from deploy/upstream.lock.json"
  fi

  # Create manifest.json with store completion status
  cat <<EOF > "${stage_dir}/manifest.json"
{
  "format_version": 1,
  "created_at": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "project_name": "${PROJECT_NAME:-buzz-prod}",
  "exposure_mode": "${mode}",
  "upstream_commit": "${current_commit}",
  "relay_image": "${PARSED_ENV[BUZZ_IMAGE]}",
  "components": {
    "postgres": true,
    "redis": true,
    "minio": true,
    "git": true,
    "caddy_data": ${has_caddy_backup},
    "caddy_config": ${has_caddy_backup}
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

  # Create temporary archive file exclusively (fail-closed if file exists or is symlink)
  python3 - "${tmp_tar}" << 'EOF'
import sys, os
path = sys.argv[1]
if os.path.exists(path) or os.path.islink(path):
    sys.exit(1)
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
os.close(fd)
EOF

  (
    cd "${stage_dir}"
    tar -czf "${tmp_tar}" .
  )

  # Verify the staged archive BEFORE final publication rename
  log_info "Verifying staged backup archive before publication..."
  if ! run_backup_verify "${tmp_tar}"; then
    die 5 "Staged backup verification failed. Archive will not be published."
  fi

  mv -f "${tmp_tar}" "${target_archive}"
  chmod 0600 "${target_archive}"

  log_info "Backup created successfully at ${target_archive} (mode 0600)"

  # Remove trap and restore running state
  trap - EXIT
  cleanup_backup_trap

  if [[ ${recovery_failed} -eq 1 ]]; then
    die 5 "Backup succeeded but service recovery failed."
  fi

  release_op_lock
}

# Preflight archive members and nested archives for unsafe headers, links, or traversal
validate_archive_structure_python() {
  local archive_path="$1"
  python3 - "${archive_path}" << 'EOF'
import tarfile, sys, os

archive_path = sys.argv[1]

if not os.path.exists(archive_path) or os.path.islink(archive_path):
    sys.exit(1)

allowed_outer = {
    ".",
    ".env",
    "manifest.json",
    "SHA256SUMS",
    "data",
    "data/postgres.dump",
    "data/redis.rdb",
    "data/minio.tar.gz",
    "data/git.tar.gz",
    "data/caddy_data.tar.gz",
    "data/caddy_config.tar.gz"
}

seen_members = set()

with tarfile.open(archive_path, "r:*") as tar:
    for member in tar.getmembers():
        name = member.name
        norm = os.path.normpath(name)
        if norm.startswith("./"):
            norm = norm[2:]

        if member.issym() or member.islnk() or member.isfifo() or member.isdev() or member.ischr() or member.isblk():
            sys.exit(2)

        if ".." in name or name.startswith("/") or norm.startswith("/"):
            sys.exit(3)

        if norm in seen_members:
            sys.exit(4)
        seen_members.add(norm)

        if norm not in allowed_outer and not norm.startswith("data/"):
            sys.exit(5)

sys.exit(0)
EOF
}

# Preflight nested inner data archives (minio, git, caddy_data, caddy_config)
validate_nested_archive_python() {
  local nested_tar_path="$1"
  python3 - "${nested_tar_path}" << 'EOF'
import tarfile, sys, os

nested_path = sys.argv[1]

if not os.path.exists(nested_path) or os.path.islink(nested_path):
    sys.exit(1)

seen_members = set()

with tarfile.open(nested_path, "r:*") as tar:
    for member in tar.getmembers():
        name = member.name
        if member.issym() or member.islnk() or member.isfifo() or member.isdev() or member.ischr() or member.isblk():
            sys.exit(2)
        if ".." in name or name.startswith("/"):
            sys.exit(3)
        if name in seen_members:
            sys.exit(4)
        seen_members.add(name)

sys.exit(0)
EOF
}

run_backup_verify() {
  if [[ $# -eq 0 ]]; then
    die 2 "Usage: ./buzz-deploy backup verify /path/to/archive.tar.gz"
  fi

  local archive_path="$1"
  if [[ ! -f "${archive_path}" ]]; then
    die 2 "Backup archive file not found: ${archive_path}"
  fi

  if [[ -L "${archive_path}" ]]; then
    die 4 "Backup archive must not be a symlink: ${archive_path}"
  fi

  log_info "Verifying backup archive ${archive_path}..."

  # Structural preflight check before extraction
  local struct_code=0
  validate_archive_structure_python "${archive_path}" || struct_code=$?
  if [[ ${struct_code} -ne 0 ]]; then
    die 4 "Unsafe backup archive structure (code ${struct_code}): header/symlink/traversal/duplicate rejected"
  fi

  ensure_state_dir
  local verify_timestamp
  verify_timestamp="$(date +%s%N)"
  VERIFY_TMPDIR="${STATE_DIR}/tmp/verify-${verify_timestamp}"
  mkdir -p "${VERIFY_TMPDIR}"
  chmod 0700 "${VERIFY_TMPDIR}"

  cleanup_verify() {
    if [[ -n "${VERIFY_TMPDIR:-}" && -d "${VERIFY_TMPDIR}" ]]; then
      rm -rf "${VERIFY_TMPDIR}" 2>/dev/null || true
    fi
  }
  trap cleanup_verify RETURN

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

  # Check data store files presence and non-zero size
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

  # Check Postgres dump header magic (PGDMP)
  local pg_header
  pg_header="$(head -c 5 "${VERIFY_TMPDIR}/data/postgres.dump" 2>/dev/null || echo "")"
  if [[ "${pg_header}" != "PGDMP" ]]; then
    die 4 "Corrupt backup: postgres.dump does not have valid Postgres custom dump header"
  fi

  # Check Redis RDB header magic (REDIS)
  local redis_header
  redis_header="$(head -c 5 "${VERIFY_TMPDIR}/data/redis.rdb" 2>/dev/null || echo "")"
  if [[ "${redis_header}" != "REDIS" ]]; then
    die 4 "Corrupt backup: redis.rdb does not have valid Redis RDB header"
  fi

  # Validate nested inner archives
  validate_nested_archive_python "${VERIFY_TMPDIR}/data/minio.tar.gz" || die 4 "Corrupt or unsafe nested archive minio.tar.gz"
  validate_nested_archive_python "${VERIFY_TMPDIR}/data/git.tar.gz" || die 4 "Corrupt or unsafe nested archive git.tar.gz"

  if [[ -f "${VERIFY_TMPDIR}/data/caddy_data.tar.gz" ]]; then
    validate_nested_archive_python "${VERIFY_TMPDIR}/data/caddy_data.tar.gz" || die 4 "Corrupt or unsafe nested archive caddy_data.tar.gz"
  fi
  if [[ -f "${VERIFY_TMPDIR}/data/caddy_config.tar.gz" ]]; then
    validate_nested_archive_python "${VERIFY_TMPDIR}/data/caddy_config.tar.gz" || die 4 "Corrupt or unsafe nested archive caddy_config.tar.gz"
  fi

  log_info "Backup archive ${archive_path} checksums, manifest, and data store components verified successfully."
  cleanup_verify
}
