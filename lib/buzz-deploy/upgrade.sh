#!/usr/bin/env bash
# lib/buzz-deploy/upgrade.sh - Pinned upgrade workflow (plan and apply)

set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/buzz-deploy/common.sh
source "${SCRIPT_DIR}/common.sh"
# shellcheck source=lib/buzz-deploy/compose.sh
source "${SCRIPT_DIR}/compose.sh"
# shellcheck source=lib/buzz-deploy/backup.sh
source "${SCRIPT_DIR}/backup.sh"

run_upgrade() {
  if [[ $# -eq 0 ]]; then
    die 2 "Usage: ./buzz-deploy upgrade <plan|apply> [options]"
  fi

  local action="$1"
  shift

  case "${action}" in
    plan)
      run_upgrade_plan "$@"
      ;;
    apply)
      run_upgrade_apply "$@"
      ;;
    *)
      die 2 "Unknown upgrade action: ${action}"
      ;;
  esac
}

run_upgrade_plan() {
  log_info "Running upgrade plan..."

  local repo_lock="${REPO_ROOT}/deploy/upstream.lock.json"
  local active_lock="${STATE_DIR}/active-lock.json"

  verify_provenance_and_locks

  if [[ ! -f "${repo_lock}" ]]; then
    die 2 "Repository lock file missing: ${repo_lock}"
  fi

  if [[ ! -f "${active_lock}" ]]; then
    die 4 "No active deployment lock found (.buzz-deploy/active-lock.json). Deployment must be initialized and started first with './buzz-deploy up'."
  fi

  python3 - "${repo_lock}" "${active_lock}" << 'EOF'
import json, sys

repo_path = sys.argv[1]
active_path = sys.argv[2]

with open(repo_path) as f:
    target = json.load(f)

with open(active_path) as f:
    active = json.load(f)

t_commit = target.get("upstream", {}).get("commit")
a_commit = active.get("upstream", {}).get("commit")

t_images = {k: v.get("runtime") for k, v in target.get("images", {}).items()}
a_images = {k: v.get("runtime") for k, v in active.get("images", {}).items()}

print(f"Active upstream commit: {a_commit}")
print(f"Target upstream commit: {t_commit}")

print("\n--- Image Digest Comparison ---")
all_svcs = sorted(set(t_images.keys()) | set(a_images.keys()))
for svc in all_svcs:
    a_img = a_images.get(svc, "(absent)")
    t_img = t_images.get(svc, "(absent)")
    if a_img == t_img:
        print(f"  {svc}: unchanged ({t_img[:25]}...)")
    else:
        print(f"  {svc}: CHANGED\n    active: {a_img}\n    target: {t_img}")

if target == active:
    print("\nPlan status: Deployment is already up-to-date with current repository lock.")
else:
    print(f"\nPlan status: Upgrade available! Transition from commit {a_commit} -> {t_commit}")
EOF
}

run_upgrade_apply() {
  local backup_dir=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --backup-dir)
        [[ $# -lt 2 ]] && die 2 "--backup-dir requires a path argument"
        backup_dir="$2"
        shift 2
        ;;
      *)
        die 2 "Unknown option for upgrade apply: $1"
        ;;
    esac
  done

  if [[ -z "${backup_dir}" ]]; then
    die 2 "--backup-dir /absolute/path is required for 'upgrade apply'"
  fi

  if ! command -v docker >/dev/null 2>&1; then
    die 3 "Docker is required to execute upgrades. Docker executable not found."
  fi
  if ! docker info >/dev/null 2>&1; then
    die 3 "Docker daemon is not reachable. Cannot perform upgrade without Docker."
  fi

  acquire_op_lock
  require_stable_active_deployment "upgrade"

  local repo_lock="${REPO_ROOT}/deploy/upstream.lock.json"
  local active_lock="${STATE_DIR}/active-lock.json"

  if [[ ! -f "${active_lock}" ]]; then
    die 4 "No active deployment lock found (.buzz-deploy/active-lock.json). Active deployment provenance is required before applying upgrades."
  fi

  local journal_file="${STATE_DIR}/upgrade-in-progress.json"
  if [[ -f "${journal_file}" ]]; then
    die 4 "An upgrade operation is already in progress or failed. Resolve journal ${journal_file} before retrying upgrade."
  fi

  # Validate upgrade path target & transition requirement
  local up_valid=0
  python3 - "${repo_lock}" "${active_lock}" << 'EOF' || up_valid=$?
import json, sys

repo_path = sys.argv[1]
active_path = sys.argv[2]

try:
    with open(repo_path) as f:
        target = json.load(f)
    with open(active_path) as f:
        active = json.load(f)
except Exception:
    sys.exit(1)

t_commit = target.get("upstream", {}).get("commit")
a_commit = active.get("upstream", {}).get("commit")

if not t_commit or not a_commit:
    sys.exit(1)

if target == active:
    sys.exit(2)

sys.exit(0)
EOF

  if [[ ${up_valid} -eq 1 ]]; then
    die 4 "Invalid active or target deployment lock structure."
  elif [[ ${up_valid} -eq 2 ]]; then
    log_info "Deployment is already up-to-date with current repository lock."
    release_op_lock
    return 0
  fi

  # Freeze active A before any backup code can consult mutable repository B.
  ensure_state_dir
  local upgrade_timestamp
  upgrade_timestamp="$(date +%s%N)"
  local transaction_dir="${STATE_DIR}/tmp/upgrade-${upgrade_timestamp}"
  local active_snapshot="${transaction_dir}/active-A-lock.json"
  local active_bundle="${transaction_dir}/active-A-bundle"
  mkdir -p "${transaction_dir}"
  chmod 0700 "${transaction_dir}"
  cp "${active_lock}" "${active_snapshot}"
  chmod 0400 "${active_snapshot}"
  if ! python3 "${SCRIPT_DIR}/archive_protocol.py" validate-lock --lock-file "${active_snapshot}" >/dev/null; then
    die 4 "Active A lock snapshot failed exact schema validation."
  fi
  if [[ ! -d "${STATE_DIR}/active-bundle" ]]; then
    die 4 "Active A runtime bundle is unavailable; upgrade cannot guarantee recovery."
  fi
  cp -a "${STATE_DIR}/active-bundle" "${active_bundle}"
  validate_active_runtime_bundle "${active_bundle}" "${active_snapshot}"

  local active_hash repo_hash
  active_hash="$(sha256sum "${active_snapshot}" | awk '{print $1}')"
  repo_hash="$(sha256sum "${repo_lock}" | awk '{print $1}')"

  # Step 1: Mandatory pre-upgrade backup AND verification
  log_info "Step 1/5: Executing mandatory pre-upgrade backup of active deployment..."
  activate_runtime_bundle "${active_bundle}" "${active_snapshot}"
  run_backup_create --output "${backup_dir}" --active-lock-snapshot "${active_snapshot}"
  clear_runtime_bundle
  clear_runtime_lock_override

  local created_archive="${CREATED_BACKUP_ARCHIVE:-}"
  if [[ -z "${created_archive}" || ! -f "${created_archive}" ]]; then
    die 4 "Pre-upgrade backup creation failed: no archive file produced"
  fi

  log_info "Verifying pre-upgrade backup archive..."
  if ! run_backup_verify "${created_archive}" --expected-lock "${active_snapshot}"; then
    die 4 "Pre-upgrade backup verification failed. Upgrade aborted."
  fi

  # Step 2: Write upgrade journal
  log_info "Step 2/5: Creating upgrade journal..."
  write_upgrade_journal() {
    local phase="$1"
    local failure_reason="${2:-}"
    local journal_content
    journal_content="$(python3 - "${phase}" "${active_hash}" "${repo_hash}" "${created_archive}" "${active_snapshot}" "${failure_reason}" "${active_bundle}" "${PROJECT_NAME:-buzz-prod}" <<'EOF'
import datetime, json, sys
record = {
    "schema": "buzz-deploy-upgrade-transaction/v1",
    "phase": sys.argv[1],
    "active_deployment_id": "sha256:" + sys.argv[2],
    "target_deployment_id": "sha256:" + sys.argv[3],
    "backup_archive": sys.argv[4],
    "active_lock_snapshot": sys.argv[5],
    "active_runtime_bundle": sys.argv[7],
    "project_name": sys.argv[8],
    "timestamp": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
if sys.argv[6]:
    record["failure_reason"] = sys.argv[6]
print(json.dumps(record, sort_keys=True))
EOF
)" || return 1
    atomic_write "${journal_file}" "${journal_content}"
  }
  write_upgrade_journal "PRE_UPGRADE" || die 4 "Failed to create upgrade journal."

  recover_active_a() {
    local reason="$1"
    write_upgrade_journal "RECOVERING_ACTIVE" "${reason}" || die 4 "Failed to record active A recovery state."
    activate_runtime_bundle "${active_bundle}" "${active_snapshot}"
    if ! run_restore "${created_archive}" --confirm-project "${PROJECT_NAME:-buzz-prod}"; then
      write_upgrade_journal "RECOVERY_FAILED" "${reason}" || log_err "CRITICAL: Could not record failed A recovery."
      die 4 "Target B failed and the A-bound four-store restore did not complete. Journal, bundle, and A backup were preserved."
    fi
    write_upgrade_journal "RECOVERED_ACTIVE" "${reason}" || die 4 "Active A was restored but recovery state could not be recorded."
    log_err "Target B failed; all four stores and the immutable runtime bundle for active A were restored and started."
  }

  # Step 3: Pull target images
  log_info "Step 3/5: Pulling locked container image digests for target..."
  local env_file="${REPO_ROOT}/deploy/compose/.env"
  clear_runtime_bundle
  clear_runtime_lock_override
  parse_env_file "${env_file}"
  validate_env_map
  build_compose_args "${PARSED_ENV[EXPOSURE_MODE]:-local}"

  if ! run_docker_compose pull; then
    recover_active_a "target image pull failed"
    die 4 "Upgrade failed: docker compose pull returned non-zero exit status."
  fi

  # Step 4: Start upgraded containers with readiness check
  log_info "Step 4/5: Starting upgraded containers..."
  if ! run_docker_compose up -d --wait; then
    log_err "Upgrade failed: target container readiness check did not pass."
    log_err "Active lock remains unchanged. Upgrade journal ${journal_file} preserved."
    log_err "To recover, perform a guarded restore using your pre-upgrade backup: ${created_archive}"
    recover_active_a "target readiness failed"
    die 4 "Target readiness check failed during upgrade; active A was restarted."
  fi

  # Step 5: Atomic active lock transition upon complete readiness success
  log_info "Step 5/5: Transitioning active lock to target..."
  local new_lock_content
  new_lock_content="$(cat "${repo_lock}")"
  record_active_runtime_bundle "${repo_lock}"
  atomic_write "${active_lock}" "${new_lock_content}"
  rm -f -- "${journal_file}"
  rm -rf -- "${transaction_dir}"

  log_info "Upgrade applied successfully. Active deployment lock updated."
  release_op_lock
}
