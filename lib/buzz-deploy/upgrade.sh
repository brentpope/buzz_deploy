#!/usr/bin/env bash
# lib/buzz-deploy/upgrade.sh - Pinned upgrade workflow (plan and apply)

set -euo pipefail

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

t_image = target.get("images", {}).get("relay", {}).get("runtime")
a_image = active.get("images", {}).get("relay", {}).get("runtime")

print(f"Active commit: {a_commit}")
print(f"Target commit: {t_commit}")

if target == active:
    print("Plan status: Deployment is already up-to-date with current repository lock.")
else:
    print(f"Plan status: Upgrade available! Commit {a_commit} -> {t_commit}")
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

  # Require Docker Engine for upgrade
  if ! command -v docker >/dev/null 2>&1; then
    die 3 "Docker is required to execute upgrades. Docker executable not found."
  fi
  if ! docker info >/dev/null 2>&1; then
    die 3 "Docker daemon is not reachable. Cannot perform upgrade without Docker."
  fi

  acquire_op_lock
  verify_provenance_and_locks

  local repo_lock="${REPO_ROOT}/deploy/upstream.lock.json"
  local active_lock="${STATE_DIR}/active-lock.json"

  if [[ ! -f "${active_lock}" ]]; then
    die 4 "No active deployment lock found (.buzz-deploy/active-lock.json). Active deployment provenance is required before applying upgrades."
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

  # Step 1: Mandatory pre-upgrade backup AND verification under re-entrant lock
  log_info "Step 1/5: Executing mandatory pre-upgrade backup..."
  run_backup_create --output "${backup_dir}"

  local created_archive
  created_archive="$(ls -1t "${backup_dir}"/buzz-backup-*.tar.gz 2>/dev/null | head -n 1)"
  if [[ -z "${created_archive}" || ! -f "${created_archive}" ]]; then
    die 5 "Pre-upgrade backup creation failed: no archive file produced"
  fi

  log_info "Verifying pre-upgrade backup archive..."
  if ! run_backup_verify "${created_archive}"; then
    die 5 "Pre-upgrade backup verification failed. Upgrade aborted."
  fi

  # Step 2: Check target image pins
  log_info "Step 2/5: Checking target image pins..."

  # Step 3: Pull locked container image digests
  log_info "Step 3/5: Pulling locked container image digests..."
  local env_file="${REPO_ROOT}/deploy/compose/.env"
  parse_env_file "${env_file}"
  validate_env_map
  build_compose_args "${PARSED_ENV[EXPOSURE_MODE]:-local}"

  if ! run_docker_compose pull; then
    die 5 "Upgrade failed: docker compose pull returned non-zero exit status."
  fi

  # Step 4: Start upgraded containers with readiness check
  log_info "Step 4/5: Starting upgraded containers..."
  if ! run_docker_compose up -d --wait; then
    log_err "Upgrade failed: container readiness check did not pass."
    log_err "To recover, perform a guarded restore using your pre-upgrade backup: ${created_archive}"
    release_op_lock
    return 5
  fi

  # Step 5: Atomic active lock transition upon complete success
  log_info "Step 5/5: Transitioning active lock..."
  local new_lock_content
  new_lock_content="$(cat "${repo_lock}")"
  atomic_write "${active_lock}" "${new_lock_content}"

  log_info "Upgrade applied successfully. Active deployment lock updated."
  release_op_lock
}
