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
  verify_provenance_and_locks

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

  # Step 1: Mandatory pre-upgrade backup AND verification
  log_info "Step 1/5: Executing mandatory pre-upgrade backup of active deployment..."
  run_backup_create --output "${backup_dir}"

  local created_archive
  created_archive="$(ls -1t "${backup_dir}"/buzz-backup-*.tar.gz 2>/dev/null | head -n 1)"
  if [[ -z "${created_archive}" || ! -f "${created_archive}" ]]; then
    die 4 "Pre-upgrade backup creation failed: no archive file produced"
  fi

  log_info "Verifying pre-upgrade backup archive..."
  if ! run_backup_verify "${created_archive}"; then
    die 4 "Pre-upgrade backup verification failed. Upgrade aborted."
  fi

  # Calculate lock hashes
  local active_hash repo_hash
  active_hash="$(sha256sum "${active_lock}" | awk '{print $1}')"
  repo_hash="$(sha256sum "${repo_lock}" | awk '{print $1}')"

  # Step 2: Write upgrade journal
  log_info "Step 2/5: Creating upgrade journal..."
  local journal_content
  journal_content=$(cat <<EOF
{
  "phase": "PRE_UPGRADE",
  "active_lock_sha256": "${active_hash}",
  "target_lock_sha256": "${repo_hash}",
  "backup_archive": "${created_archive}",
  "timestamp": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
}
EOF
)
  atomic_write "${journal_file}" "${journal_content}"

  # Step 3: Pull target images
  log_info "Step 3/5: Pulling locked container image digests for target..."
  local env_file="${REPO_ROOT}/deploy/compose/.env"
  parse_env_file "${env_file}"
  validate_env_map
  build_compose_args "${PARSED_ENV[EXPOSURE_MODE]:-local}"

  if ! run_docker_compose pull; then
    die 4 "Upgrade failed: docker compose pull returned non-zero exit status."
  fi

  # Step 4: Start upgraded containers with readiness check
  log_info "Step 4/5: Starting upgraded containers..."
  if ! run_docker_compose up -d --wait; then
    log_err "Upgrade failed: target container readiness check did not pass."
    log_err "Active lock remains unchanged. Upgrade journal ${journal_file} preserved."
    log_err "To recover, perform a guarded restore using your pre-upgrade backup: ${created_archive}"
    die 4 "Target readiness check failed during upgrade. Deployment state is indeterminate."
  fi

  # Step 5: Atomic active lock transition upon complete readiness success
  log_info "Step 5/5: Transitioning active lock to target..."
  local new_lock_content
  new_lock_content="$(cat "${repo_lock}")"
  atomic_write "${active_lock}" "${new_lock_content}"
  rm -f "${journal_file}"

  log_info "Upgrade applied successfully. Active deployment lock updated."
  release_op_lock
}
