#!/usr/bin/env bash
# lib/buzz-deploy/backup.sh - Consistent maintenance-quiesced backups and strict verification

set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/buzz-deploy/common.sh
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=lib/buzz-deploy/compose.sh
source "${SCRIPT_DIR}/compose.sh"
# shellcheck source=lib/buzz-deploy/utility_runner.sh
source "${SCRIPT_DIR}/utility_runner.sh"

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
  local supplied_active_lock=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --output)
        [[ $# -lt 2 ]] && die 2 "--output requires a path argument"
        output_dir="$2"
        shift 2
        ;;
      --active-lock-snapshot)
        [[ $# -lt 2 ]] && die 2 "--active-lock-snapshot requires a path argument"
        supplied_active_lock="$2"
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

  if ! command -v docker >/dev/null 2>&1; then
    die 3 "Docker is required to create a verified full data backup. Docker executable not found."
  fi
  if ! docker info >/dev/null 2>&1; then
    die 3 "Docker daemon is not reachable. Cannot perform backup without Docker."
  fi

  acquire_op_lock
  verify_provenance_and_locks

  if [[ -n "${supplied_active_lock}" ]]; then
    require_stable_active_deployment "upgrade-backup"
    if ! cmp -s "${supplied_active_lock}" "${STATE_DIR}/active-lock.json"; then
      die 4 "Supplied backup lock snapshot does not match immutable active A."
    fi
  else
    require_stable_active_deployment "backup"
  fi

  local backup_lock_file
  if [[ -n "${supplied_active_lock}" ]]; then
    backup_lock_file="${supplied_active_lock}"
  else
    backup_lock_file="${STATE_DIR}/active-lock.json"
  fi
  if [[ ! -f "${backup_lock_file}" || -L "${backup_lock_file}" ]]; then
    die 4 "A regular immutable active deployment lock is required for backup: ${backup_lock_file}"
  fi
  if ! python3 "${SCRIPT_DIR}/archive_protocol.py" validate-lock --lock-file "${backup_lock_file}" >/dev/null; then
    die 4 "Active deployment lock is invalid: ${backup_lock_file}"
  fi
  if [[ -z "${supplied_active_lock}" ]] && ! cmp -s "${backup_lock_file}" "${REPO_ROOT}/deploy/upstream.lock.json"; then
    die 4 "Active deployment lock diverges from the repository lock; generic backup refused."
  fi

  # Utility images used during the snapshot are selected from the same
  # immutable deployment identity as the archive provenance.
  UTILITY_LOCK_FILE_OVERRIDE="${backup_lock_file}"

  local env_file
  env_file="$(get_runtime_env_file)"
  if [[ ! -f "${env_file}" ]]; then
    die 4 "Configuration file .env missing; run './buzz-deploy init' before backing up."
  fi
  parse_env_file "${env_file}"
  validate_env_map

  local mode="${PARSED_ENV[EXPOSURE_MODE]:-local}"
  build_compose_args "${mode}" "${env_file}"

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

  ensure_state_dir
  local stage_dir="${STATE_DIR}/tmp/backup-stage-${timestamp}"
  mkdir -p "${stage_dir}/metadata" "${stage_dir}/payload" "${stage_dir}/minio_raw"
  chmod 0700 "${stage_dir}" "${stage_dir}/metadata" "${stage_dir}/payload" "${stage_dir}/minio_raw"

  log_info "Preparing backup archive ${archive_name}..."

  local relay_was_running=0
  local caddy_was_running=0
  local recovery_failed=0

  if run_docker_compose ps --services --filter "status=running" 2>/dev/null | grep -q "^relay$"; then
    relay_was_running=1
  fi
  if [[ "${mode}" == "public-tls" ]] && run_docker_compose ps --services --filter "status=running" 2>/dev/null | grep -q "^caddy$"; then
    caddy_was_running=1
  fi

  cleanup_backup_trap() {
    if [[ ${relay_was_running:-0} -eq 1 || ${caddy_was_running:-0} -eq 1 ]]; then
      log_info "Restoring previous running state..."
      local services_to_restart=()
      [[ ${relay_was_running:-0} -eq 1 ]] && services_to_restart+=(relay)
      [[ ${caddy_was_running:-0} -eq 1 ]] && services_to_restart+=(caddy)
      if ! run_docker_compose start --wait "${services_to_restart[@]}"; then
        log_err "CRITICAL: Failed to restart ingress services following backup."
        recovery_failed=1
      fi
    fi
    if [[ -n "${stage_dir:-}" && -e "${stage_dir}" ]] && ! rm -rf -- "${stage_dir}"; then
      log_err "Failed to remove backup transaction staging directory '${stage_dir}'."
      recovery_failed=1
    fi
    if [[ -n "${tmp_tar:-}" && -f "${tmp_tar}" ]]; then
      if ! rm -f -- "${tmp_tar}"; then
        log_err "Failed to remove unpublished backup archive '${tmp_tar}'."
        recovery_failed=1
      fi
    fi
    return 0
  }
  trap cleanup_backup_trap EXIT

  # Copy current lock to metadata/source-lock.json
  cp "${backup_lock_file}" "${stage_dir}/metadata/source-lock.json"
  chmod 0600 "${stage_dir}/metadata/source-lock.json"

  # Copy config.env
  cp "${env_file}" "${stage_dir}/payload/config.env"
  chmod 0600 "${stage_dir}/payload/config.env"

  # Quiesce ingress writers (stop relay and caddy)
  if [[ ${relay_was_running} -eq 1 || ${caddy_was_running} -eq 1 ]]; then
    log_info "Quiescing application writes (stopping relay/caddy)..."
    if [[ "${mode}" == "public-tls" ]]; then
      if ! run_docker_compose stop relay caddy; then
        die 4 "Failed to stop relay and caddy services for backup quiescence."
      fi
    else
      if ! run_docker_compose stop relay; then
        die 4 "Failed to stop relay service for backup quiescence."
      fi
    fi
  fi

  # Export 1: Postgres logical dump
  log_info "Exporting Postgres logical database..."
  local pg_user="${PARSED_ENV[POSTGRES_USER]:-buzz}"
  local pg_db="${PARSED_ENV[POSTGRES_DB]:-buzz}"
  if ! run_docker_compose exec -T postgres pg_dump -U "${pg_user}" -d "${pg_db}" -Fc --no-owner --no-acl > "${stage_dir}/payload/postgresql.dump"; then
    die 4 "Postgres export failed"
  fi
  if [[ ! -s "${stage_dir}/payload/postgresql.dump" ]]; then
    die 4 "Postgres export produced empty file"
  fi

  # Export 2: Redis snapshot
  log_info "Exporting Redis RDB snapshot..."
  if ! run_docker_compose exec -T redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli SAVE' >/dev/null; then
    die 4 "Redis SAVE command failed"
  fi

  run_filesystem_utility "${mode}" "${env_file}" "buzz-redis-data" "redis" "ro" "${stage_dir}/payload" "rw" "/target_host" backup-redis \
    || die 4 "Failed to copy dump.rdb from Redis volume."

  if [[ ! -s "${stage_dir}/payload/redis.rdb" ]]; then
    die 4 "Redis RDB export produced empty file"
  fi

  # Export 3: MinIO objects via MinIO client over network
  log_info "Exporting MinIO media objects..."
  local s3_bucket="${PARSED_ENV[BUZZ_S3_BUCKET]:-buzz-media}"

  run_minio_utility "${mode}" "${env_file}" "${stage_dir}/minio_raw" minio-backup \
    || die 4 "MinIO mc mirror failed."

  # Generate minio-inventory.json and minio.objects.tar
  python3 - "${stage_dir}/minio_raw" "${stage_dir}/metadata/minio-inventory.json" "${s3_bucket}" << 'EOF'
import os, json, hashlib, sys
raw_dir = sys.argv[1]
inv_path = sys.argv[2]
bucket = sys.argv[3]

items = []
total_bytes = 0

for root, dirs, files in os.walk(raw_dir):
    for f in sorted(files):
        full = os.path.join(root, f)
        rel = os.path.relpath(full, raw_dir).replace("\\", "/")
        sz = os.path.getsize(full)
        total_bytes += sz
        with open(full, "rb") as fp:
            h = hashlib.sha256(fp.read()).hexdigest()
        items.append({"key": rel, "size_bytes": sz, "sha256": h})

inv = {
    "bucket": bucket,
    "versioning": False,
    "retention": False,
    "encryption": False,
    "object_count": len(items),
    "total_bytes": total_bytes,
    "objects": items
}

with open(inv_path, "w") as fp:
    json.dump(inv, fp, indent=2)
EOF

  run_filesystem_utility "${mode}" "${env_file}" "buzz-minio-data" "minio" "ro" "${stage_dir}" "rw" "/target_host" backup-minio-tar \
    || die 4 "Failed to create minio.objects.tar."

  rm -rf "${stage_dir}/minio_raw"

  # Export 4: Git repository storage data
  log_info "Exporting Git repository storage data..."
  run_filesystem_utility "${mode}" "${env_file}" "buzz-git-data" "git" "ro" "${stage_dir}/payload" "rw" "/target_host" backup-git \
    || die 4 "Git data export failed."

  # Generate git-inventory.json
  python3 - "${stage_dir}/payload/git.volume.tar" "${stage_dir}/metadata/git-inventory.json" << 'EOF'
import tarfile, json, sys
tar_path = sys.argv[1]
out_inv = sys.argv[2]

entries = []
with tarfile.open(tar_path, "r:*") as t:
    for m in t.getmembers():
        entries.append({
            "name": m.name,
            "size": m.size,
            "mode": m.mode,
            "isdir": m.isdir()
        })

inv = {
    "volume_format_version": 1,
    "entry_count": len(entries),
    "entries": entries
}
with open(out_inv, "w") as fp:
    json.dump(inv, fp, indent=2)
EOF

  # Export 5 & 6: Caddy data and config volumes (public-tls mode only)
  if [[ "${mode}" == "public-tls" ]]; then
    log_info "Exporting Caddy TLS state and config data..."
    run_filesystem_utility "${mode}" "${env_file}" "buzz-caddy-data" "caddy-data" "ro" "${stage_dir}/payload" "rw" "/target_host" backup-caddy-data \
      || die 4 "Caddy data volume export failed."

    run_filesystem_utility "${mode}" "${env_file}" "buzz-caddy-config" "caddy-config" "ro" "${stage_dir}/payload" "rw" "/target_host" backup-caddy-config \
      || die 4 "Caddy config volume export failed."

    # Inventories for caddy
    cat <<EOF > "${stage_dir}/metadata/caddy-data-inventory.json"
{ "volume_format_version": 1 }
EOF
    cat <<EOF > "${stage_dir}/metadata/caddy-config-inventory.json"
{ "volume_format_version": 1 }
EOF
  fi

  # Compute source lock sha256
  local lock_sha
  lock_sha="$(sha256sum "${backup_lock_file}" | awk '{print $1}')"

  local current_commit
  current_commit="$(python3 - "${backup_lock_file}" << 'EOF'
import json, sys
with open(sys.argv[1]) as f:
    d = json.load(f)
print(d.get("upstream", {}).get("commit", ""))
EOF
)"

  # Create manifest.json with exact sha256 and size_bytes for all components
  python3 - "${stage_dir}" "${PROJECT_NAME:-buzz-prod}" "${mode}" "${current_commit}" "${lock_sha}" "${s3_bucket}" << 'EOF'
import os, json, hashlib, sys

stage_dir = sys.argv[1]
proj = sys.argv[2]
mode = sys.argv[3]
commit = sys.argv[4]
lock_sha = sys.argv[5]
bucket = sys.argv[6]

lock_path = os.path.join(stage_dir, "metadata/source-lock.json")
with open(lock_path) as f:
    lock_data = json.load(f)

rel_components = [
    "metadata/source-lock.json",
    "metadata/minio-inventory.json",
    "metadata/git-inventory.json",
    "payload/config.env",
    "payload/postgresql.dump",
    "payload/redis.rdb",
    "payload/minio.objects.tar",
    "payload/git.volume.tar"
]

if mode == "public-tls":
    rel_components.extend([
        "metadata/caddy-data-inventory.json",
        "metadata/caddy-config-inventory.json",
        "payload/caddy-data.volume.tar",
        "payload/caddy-config.volume.tar"
    ])

components_map = {}
media_types = {
    "metadata/source-lock.json": "application/json",
    "metadata/minio-inventory.json": "application/json",
    "metadata/git-inventory.json": "application/json",
    "payload/config.env": "text/plain",
    "payload/postgresql.dump": "application/vnd.postgresql.custom",
    "payload/redis.rdb": "application/x-redis-rdb",
    "payload/minio.objects.tar": "application/x-tar",
    "payload/git.volume.tar": "application/x-tar",
    "metadata/caddy-data-inventory.json": "application/json",
    "metadata/caddy-config-inventory.json": "application/json",
    "payload/caddy-data.volume.tar": "application/x-tar",
    "payload/caddy-config.volume.tar": "application/x-tar"
}
for rel in rel_components:
    full_p = os.path.join(stage_dir, rel)
    sz = os.path.getsize(full_p)
    with open(full_p, "rb") as fp:
        h = hashlib.sha256(fp.read()).hexdigest()
    components_map[rel] = {
        "media_type": media_types[rel],
        "size_bytes": sz,
        "sha256": h
    }

manifest = {
    "protocol": "buzz-deploy-backup/v2",
    "protocol_version": "2.0.0",
    "created_at": os.popen("date -u +'%Y-%m-%dT%H:%M:%SZ'").read().strip(),
    "wrapper_version": "1.0.0",
    "project_name": proj,
    "exposure_mode": mode,
    "deployment_id": "sha256:" + lock_sha,
    "upstream_commit": commit,
    "source_lock_sha256": lock_sha,
    "images": {k: v.get("runtime") for k, v in lock_data.get("images", {}).items()},
    "utilities": {k: v.get("runtime") for k, v in lock_data.get("utilities", {}).items()},
    "stores": {
        "postgresql": {"db": "buzz", "user": "buzz", "major_version": 17, "dump_kind": "custom"},
        "redis": {"major_version": 7, "format": "rdb"},
        "minio": {"volume_format_version": 1, "bucket": bucket},
        "git": {"volume_format_version": 1}
    },
    "components": components_map
}

if mode == "public-tls":
    manifest["stores"]["caddy"] = {"volume_format_version": 1}

manifest_path = os.path.join(stage_dir, "manifest.json")
with open(manifest_path, "w") as fp:
    json.dump(manifest, fp, indent=2)
EOF

  chmod 0600 "${stage_dir}/manifest.json"

  # Use archive_protocol.py to build outer archive
  python3 "${SCRIPT_DIR}/archive_protocol.py" create --staging-dir "${stage_dir}" --output-archive "${tmp_tar}" || die 4 "Failed to create archive using archive_protocol.py"

  # Verify the staged archive BEFORE final publication rename
  log_info "Verifying staged backup archive before publication..."
  if ! run_backup_verify "${tmp_tar}" --expected-lock "${backup_lock_file}"; then
    die 4 "Staged backup verification failed. Archive will not be published."
  fi

  mv -f "${tmp_tar}" "${target_archive}"
  chmod 0600 "${target_archive}"

  log_info "Backup created successfully at ${target_archive} (mode 0600)"
  CREATED_BACKUP_ARCHIVE="${target_archive}"

  trap - EXIT
  cleanup_backup_trap

  if [[ ${recovery_failed} -eq 1 ]]; then
    die 4 "Backup succeeded but service recovery failed."
  fi

  release_op_lock
}

run_backup_verify() {
  if [[ $# -eq 0 ]]; then
    die 2 "Usage: ./buzz-deploy backup verify /path/to/archive.tar.gz"
  fi

  local archive_path="$1"
  shift
  local expected_lock=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --expected-lock)
        [[ $# -lt 2 ]] && die 2 "--expected-lock requires a path argument"
        expected_lock="$2"
        shift 2
        ;;
      *)
        die 2 "Unknown backup verify option: $1"
        ;;
    esac
  done
  if [[ ! -f "${archive_path}" ]]; then
    die 2 "Backup archive file not found: ${archive_path}"
  fi

  if [[ -L "${archive_path}" ]]; then
    die 4 "Backup archive must not be a symlink: ${archive_path}"
  fi

  log_info "Verifying backup archive ${archive_path}..."

  ensure_state_dir
  local verify_timestamp
  verify_timestamp="$(date +%s%N)"
  VERIFY_TMPDIR="${STATE_DIR}/tmp/verify-${verify_timestamp}"
  mkdir -p "${VERIFY_TMPDIR}"
  chmod 0700 "${VERIFY_TMPDIR}"

  local verify_cleanup_failed=0
  cleanup_verify() {
    if [[ -n "${VERIFY_TMPDIR:-}" && -d "${VERIFY_TMPDIR}" ]]; then
      if ! rm -rf -- "${VERIFY_TMPDIR}"; then
        log_err "Failed to remove backup verification staging directory '${VERIFY_TMPDIR}'."
        verify_cleanup_failed=1
      fi
    fi
    return 0
  }
  trap cleanup_verify RETURN

  if [[ -z "${expected_lock}" ]]; then
    expected_lock="${STATE_DIR}/active-lock.json"
  fi
  if [[ ! -f "${expected_lock}" || -L "${expected_lock}" ]]; then
    die 4 "Backup verification requires an explicit trusted active lock: ${expected_lock}"
  fi

  local env_file="${REPO_ROOT}/deploy/compose/.env"
  parse_env_file "${env_file}"
  validate_env_map
  local mode="${PARSED_ENV[EXPOSURE_MODE]}"
  local proj="${PROJECT_NAME:-buzz-prod}"

  if ! python3 "${SCRIPT_DIR}/archive_protocol.py" validate \
    --archive "${archive_path}" \
    --staging-dir "${VERIFY_TMPDIR}" \
    --expected-project "${proj}" \
    --expected-mode "${mode}" \
    --lock-file "${expected_lock}"; then
    die 4 "Backup verification failed for ${archive_path}"
  fi

  log_info "Backup archive ${archive_path} checksums, manifest, and data store components verified successfully."
  cleanup_verify
  if [[ ${verify_cleanup_failed} -ne 0 ]]; then
    die 4 "Backup verification succeeded but transaction cleanup failed."
  fi
}
