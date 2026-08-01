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

validate_restore_compose_config() {
  local mode="$1"
  local env_file="$2"
  local description="$3"
  parse_env_file "${env_file}"
  validate_env_map
  build_compose_args "${mode}" "${env_file}"
  local platform
  platform="$(get_docker_platform)"
  if ! env -i \
    PATH="${PATH}" HOME="${HOME:-}" USER="${USER:-}" TMPDIR="${TMPDIR:-/tmp}" TERM="${TERM:-xterm}" \
    DOCKER_HOST="${DOCKER_HOST:-}" DOCKER_CONTEXT="${DOCKER_CONTEXT:-}" \
    DOCKER_CERT_PATH="${DOCKER_CERT_PATH:-}" DOCKER_TLS_VERIFY="${DOCKER_TLS_VERIFY:-}" \
    DOCKER_DEFAULT_PLATFORM="${platform}" BUZZ_DOCKER_PLATFORM="${platform}" \
    docker compose "${COMPOSE_CMD_ARGS[@]}" config --quiet; then
    return 1
  fi
  log_info "Validated ${description} Compose render."
}

run_restore() {
  local archive_path=""
  local confirm_project=""
  local allow_public_exposure=0
  local resume_restore=0

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --confirm-project)
        [[ $# -lt 2 ]] && die 2 "--confirm-project requires a project name value"
        confirm_project="$2"
        shift 2
        ;;
      --allow-public-exposure)
        allow_public_exposure=1
        shift
        ;;
      --resume)
        resume_restore=1
        shift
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
    die 2 "Usage: ./buzz-deploy restore /path/to/archive.tar.gz --confirm-project ${PROJECT_NAME:-buzz-prod} [--allow-public-exposure] [--resume]"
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
  local journal_file="${STATE_DIR}/restore-in-progress.json"
  local prior_resume_stage=""
  local resume_mode=""
  local resume_deployment_id=""
  local upgrade_journal="${STATE_DIR}/upgrade-in-progress.json"
  if [[ -f "${upgrade_journal}" && ${resume_restore} -eq 0 ]]; then
    local recovered_bundle=""
    if ! recovered_bundle="$(python3 - "${upgrade_journal}" "${expected_project}" <<'EOF'
import json, sys
with open(sys.argv[1]) as source:
    journal = json.load(source)
if journal.get("phase") not in {"RECOVERING_ACTIVE", "RECOVERED_ACTIVE"}:
    raise SystemExit(1)
if journal.get("project_name") != sys.argv[2]:
    raise SystemExit(1)
bundle = journal.get("active_runtime_bundle")
lock = journal.get("active_lock_snapshot")
if not isinstance(bundle, str) or not isinstance(lock, str):
    raise SystemExit(1)
print(bundle)
print(lock)
EOF
)"; then
      die 4 "Restore refused: upgrade recovery journal lacks a valid active-A runtime bundle."
    fi
    activate_runtime_bundle "$(sed -n '1p' <<< "${recovered_bundle}")" "$(sed -n '2p' <<< "${recovered_bundle}")"
  fi
  if [[ ${resume_restore} -eq 1 ]]; then
    if [[ ! -f "${journal_file}" || -L "${journal_file}" ]]; then
      die 4 "Restore --resume requires a regular incomplete restore journal: ${journal_file}"
    fi
    local resume_context
    if ! resume_context="$(python3 - "${journal_file}" "${archive_path}" "${STATE_DIR}" "${expected_project}" <<'EOF'
import json, os, re, sys
journal_path, archive_path, state_dir, project = sys.argv[1:]
with open(journal_path) as source:
    journal = json.load(source)
expected = {
    "schema", "phase", "archive_path", "timestamp", "project_name",
    "exposure_mode", "expected_deployment_id", "staging_dir", "restore_plan",
}
if set(journal) != expected:
    raise SystemExit("journal schema mismatch")
if journal["schema"] != "buzz-deploy-restore-transaction/v1" or journal["phase"] != "RECOVERY_REQUIRED":
    raise SystemExit("journal is not resumable")
if journal["project_name"] != project:
    raise SystemExit("journal project mismatch")
if os.path.realpath(journal["archive_path"]) != os.path.realpath(archive_path):
    raise SystemExit("journal archive mismatch")
state_tmp = os.path.realpath(os.path.join(state_dir, "tmp"))
stage = os.path.realpath(journal["staging_dir"])
if not stage.startswith(state_tmp + os.sep) or not os.path.isdir(stage) or os.path.islink(journal["staging_dir"]):
    raise SystemExit("journal staging path is unsafe")
plan = os.path.realpath(journal["restore_plan"])
if not plan.startswith(stage + os.sep) or not os.path.isfile(plan) or os.path.islink(journal["restore_plan"]):
    raise SystemExit("journal RestorePlan path is unsafe")
if journal["exposure_mode"] not in {"local", "public-tls"}:
    raise SystemExit("journal mode is invalid")
if not re.fullmatch(r"sha256:[0-9a-f]{64}", journal["expected_deployment_id"]):
    raise SystemExit("journal deployment identity is invalid")
print(stage)
print(journal["exposure_mode"])
print(journal["expected_deployment_id"])
EOF
)"; then
      die 4 "Restore resume journal validation failed; no Docker resources were modified."
    fi
    prior_resume_stage="$(sed -n '1p' <<< "${resume_context}")"
    resume_mode="$(sed -n '2p' <<< "${resume_context}")"
    resume_deployment_id="$(sed -n '3p' <<< "${resume_context}")"
    require_stable_active_deployment "restore-resume"
  else
    require_stable_active_deployment "restore"
  fi

  local current_env
  current_env="$(get_runtime_env_file)"
  if [[ ! -f "${current_env}" || -L "${current_env}" ]]; then
    die 4 "A valid local deployment configuration is required before restore."
  fi
  parse_env_file "${current_env}"
  validate_env_map
  local restore_mode="${PARSED_ENV[EXPOSURE_MODE]}"

  log_info "Executing complete preflight verification of restore archive ${archive_path}..."

  ensure_state_dir
  local restore_timestamp
  restore_timestamp="$(date +%s%N)"
  RESTORE_TMPDIR="${STATE_DIR}/tmp/restore-stage-${restore_timestamp}"
  RESTORE_PLAN_FILE="${RESTORE_TMPDIR}/restore-plan.json"
  local archive_evidence_file="${RESTORE_TMPDIR}/archive-evidence.json"
  local expected_lock_snapshot="${RESTORE_TMPDIR}/expected-lock.json"
  mkdir -p "${RESTORE_TMPDIR}"
  chmod 0700 "${RESTORE_TMPDIR}"

  cleanup_preflight_stage() {
    if [[ -n "${RESTORE_TMPDIR:-}" && -d "${RESTORE_TMPDIR}" ]]; then
      rm -rf -- "${RESTORE_TMPDIR}"
    fi
  }

  local lock_file="${STATE_DIR}/active-lock.json"
  if [[ ! -f "${lock_file}" ]]; then
    lock_file="${REPO_ROOT}/deploy/upstream.lock.json"
  fi
  cp "${lock_file}" "${expected_lock_snapshot}"
  chmod 0400 "${expected_lock_snapshot}"

  local plan_args=(
    build
    --project "${expected_project}"
    --mode "${restore_mode}"
    --config "${current_env}"
    --state-dir "${STATE_DIR}"
    --expected-lock "${expected_lock_snapshot}"
    --output "${RESTORE_PLAN_FILE}"
  )
  if [[ ${allow_public_exposure} -eq 1 ]]; then
    plan_args+=(--allow-public-exposure)
  fi
  if ! python3 "${SCRIPT_DIR}/restore_plan.py" "${plan_args[@]}"; then
    cleanup_preflight_stage || die 4 "Restore plan cleanup failed after local plan rejection."
    die 4 "Local restore plan validation failed. No Docker resources were modified."
  fi
  activate_runtime_lock_override "${expected_lock_snapshot}" "${RESTORE_TMPDIR}"

  # FULL PREFLIGHT BARRIER - NO CONTAINER / VOLUME / ENV / STATE MUTATION UNTIL SUCCESS
  if ! python3 "${SCRIPT_DIR}/archive_protocol.py" validate \
    --archive "${archive_path}" \
    --staging-dir "${RESTORE_TMPDIR}" \
    --expected-project "${expected_project}" \
    --expected-mode "${restore_mode}" \
    --lock-file "${expected_lock_snapshot}" \
    --output-plan "${archive_evidence_file}"; then
    cleanup_preflight_stage || die 4 "Restore stage cleanup failed after archive rejection."
    die 4 "Restore preflight validation failed for ${archive_path}. No containers, volumes, or state were modified."
  fi

  # Re-run the shell configuration contract on staged input, then render that
  # exact staged configuration. Both are read-only Docker preflight operations.
  if ! validate_restore_compose_config "${restore_mode}" "${RESTORE_TMPDIR}/payload/config.env" "archive evidence"; then
    cleanup_preflight_stage || die 4 "Restore stage cleanup failed after Compose rejection."
    die 4 "Staged Compose configuration is invalid. No Docker resources were modified."
  fi

  if ! python3 "${SCRIPT_DIR}/restore_plan.py" validate-compatibility \
    --plan "${RESTORE_PLAN_FILE}" \
    --archive-evidence "${archive_evidence_file}" \
    --current-config "${current_env}"; then
    cleanup_preflight_stage || die 4 "Restore stage cleanup failed after plan mismatch."
    die 4 "Archive evidence is incompatible with the local restore plan. No Docker resources were modified."
  fi

  if [[ ${resume_restore} -eq 1 ]]; then
    if ! python3 - "${RESTORE_PLAN_FILE}" "${resume_mode}" "${resume_deployment_id}" <<'EOF'
import json, sys
with open(sys.argv[1]) as source:
    plan = json.load(source)
if plan["exposure_mode"] != sys.argv[2] or plan["expected_deployment_id"] != sys.argv[3]:
    raise SystemExit(1)
EOF
    then
      cleanup_preflight_stage || die 4 "Restore stage cleanup failed after resume mismatch."
      die 4 "Restore resume journal is incompatible with the current local plan. No Docker resources were modified."
    fi
  fi

  # The staged archive configuration is compatibility evidence, never the
  # selected local target configuration. Render the actual local target too.
  if ! validate_restore_compose_config "${restore_mode}" "${current_env}" "local target"; then
    cleanup_preflight_stage || die 4 "Restore stage cleanup failed after local Compose rejection."
    die 4 "Local target Compose configuration is invalid. No Docker resources were modified."
  fi

  log_info "Archive preflight validation passed completely. Beginning deployment mutation..."

  # Post-barrier: create a transaction journal. Failures after this boundary
  # preserve both the staged data and an explicit recovery-required state.
  local restore_mutation_started=0
  local restore_complete=0

  write_restore_journal() {
    local phase="$1"
    local journal_content
    journal_content="$(python3 - "${phase}" "${archive_path}" "${restore_mode}" "${RESTORE_PLAN_FILE}" "${RESTORE_TMPDIR}" <<'EOF'
import datetime, json, sys
with open(sys.argv[4]) as source:
    plan = json.load(source)
print(json.dumps({
    "schema": "buzz-deploy-restore-transaction/v1",
    "phase": sys.argv[1],
    "archive_path": sys.argv[2],
    "timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "project_name": plan["project_name"],
    "exposure_mode": sys.argv[3],
    "expected_deployment_id": plan["expected_deployment_id"],
    "staging_dir": sys.argv[5],
    "restore_plan": sys.argv[4],
}, sort_keys=True))
EOF
)" || return 1
    atomic_write "${journal_file}" "${journal_content}"
  }

  restore_transaction_exit() {
    local original_status=$?
    local trap_status=0
    trap - EXIT
    if [[ ${restore_mutation_started:-0} -eq 1 && ${restore_complete:-0} -eq 0 ]]; then
      if ! write_restore_journal "RECOVERY_REQUIRED"; then
        log_err "CRITICAL: Failed to record restore recovery-required state."
        trap_status=4
      fi
      log_err "Restore mutation did not complete; journal and staging data were preserved for recovery."
    fi
    if [[ ${original_status} -ne 0 ]]; then
      exit "${original_status}"
    fi
    exit "${trap_status}"
  }
  trap restore_transaction_exit EXIT

  write_restore_journal "PRE_MUTATION" || die 4 "Failed to create restore transaction journal."
  restore_mutation_started=1
  write_restore_journal "MUTATION" || die 4 "Failed to enter restore mutation state."

  # Step 2: Stop and remove current project containers (preserve volumes initially)
  log_info "Stopping and removing existing project containers..."
  if [[ -f "${current_env}" ]]; then
    parse_env_file "${current_env}"
    local old_mode="${PARSED_ENV[EXPOSURE_MODE]:-local}"
    build_compose_args "${old_mode}" "${current_env}"
    run_docker_compose down --remove-orphans || die 4 "Failed to stop the locally planned project before restore."
  fi

  # Step 3: Remove planned managed volumes
  log_info "Removing managed target store volumes..."
  local -a target_vols=()
  mapfile -t target_vols < <(python3 - "${RESTORE_PLAN_FILE}" <<'EOF'
import json, sys
with open(sys.argv[1]) as source:
    plan = json.load(source)
for volume in plan["volumes_to_recreate"]:
    print(volume)
EOF
)

  local phys_vol
  for phys_vol in "${target_vols[@]}"; do
    if docker volume inspect "${phys_vol}" >/dev/null 2>&1; then
      docker volume rm "${phys_vol}" || die 4 "Failed to remove managed volume ${phys_vol}."
    fi
  done

  # Step 4: Reassert the locally selected configuration. Archive configuration
  # is never installed or used to choose the destructive target topology.
  parse_env_file "${current_env}"
  validate_env_map
  build_compose_args "${restore_mode}" "${current_env}"

  # Step 5: Create target topology (creates Compose volumes with correct labels)
  log_info "Creating target Compose topology..."
  if ! run_docker_compose up --no-start; then
    die 4 "Failed to create target Compose topology for restore."
  fi

  # Step 6: Import Git, Redis, and Caddy payloads into stopped volumes using utility runner
  log_info "Restoring Git repository storage data..."
  run_filesystem_utility "${restore_mode}" "${current_env}" "buzz-git-data" "git" "rw" "${RESTORE_TMPDIR}/payload" "ro" "/target_host" restore-git \
    || die 4 "Failed to restore Git payload."

  log_info "Restoring Redis RDB snapshot..."
  # The digest-pinned Redis 7 image runs as UID 999/GID 1000 and prioritizes
  # its multipart AOF when append-only mode is enabled. Install the RDB as both
  # the conventional snapshot and the AOF base with least-privilege modes.
  run_filesystem_utility "${restore_mode}" "${current_env}" "buzz-redis-data" "redis" "rw" "${RESTORE_TMPDIR}/payload" "ro" "/target_host" restore-redis \
    || die 4 "Failed to restore Redis payload."

  if [[ "${restore_mode}" == "public-tls" ]]; then
    log_info "Restoring Caddy TLS data..."
    run_filesystem_utility "${restore_mode}" "${current_env}" "buzz-caddy-data" "caddy-data" "rw" "${RESTORE_TMPDIR}/payload" "ro" "/target_host" restore-caddy-data \
      || die 4 "Failed to restore Caddy data payload."

    log_info "Restoring Caddy config..."
    run_filesystem_utility "${restore_mode}" "${current_env}" "buzz-caddy-config" "caddy-config" "rw" "${RESTORE_TMPDIR}/payload" "ro" "/target_host" restore-caddy-config \
      || die 4 "Failed to restore Caddy config payload."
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

  log_info "Restoring MinIO objects..."
  mkdir -p "${RESTORE_TMPDIR}/minio_extracted"
  run_filesystem_utility "${restore_mode}" "${current_env}" "buzz-postgres-data" "postgres" "ro" "${RESTORE_TMPDIR}" "rw" "/target_host" extract-minio \
    || die 4 "Failed to unpack minio.objects.tar."

  run_minio_utility "${restore_mode}" "${current_env}" "${RESTORE_TMPDIR}/minio_extracted" minio-restore \
    || die 4 "Failed to mirror objects to MinIO."

  rm -rf "${RESTORE_TMPDIR}/minio_extracted"

  write_restore_journal "RECOVERY" || die 4 "Failed to enter restore recovery validation state."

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
  local active_lock_content
  active_lock_content="$(cat "${expected_lock_snapshot}")"
  atomic_write "${STATE_DIR}/active-lock.json" "${active_lock_content}"

  write_restore_journal "COMPLETE" || die 4 "Failed to record completed restore state."
  mv -f "${journal_file}" "${STATE_DIR}/last-restore.json"
  if [[ -f "${STATE_DIR}/upgrade-in-progress.json" ]]; then
    rm -f -- "${STATE_DIR}/upgrade-in-progress.json"
  fi
  restore_complete=1
  cleanup_preflight_stage || die 4 "Restore completed but transaction staging cleanup failed."
  if [[ -n "${prior_resume_stage}" && "${prior_resume_stage}" != "${RESTORE_TMPDIR}" && -d "${prior_resume_stage}" ]]; then
    rm -rf -- "${prior_resume_stage}" || die 4 "Restore completed but prior recovery staging cleanup failed."
  fi
  trap - EXIT

  log_info "Full store restore and readiness validation completed successfully."
  release_op_lock
}
